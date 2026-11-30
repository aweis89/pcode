"""Discover assistant assets as context, rather than asking the model to do it."""

import asyncio
import hashlib
from collections.abc import Awaitable, Callable, Sequence
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path

from pydantic_ai.capabilities import on_event
from pydantic_ai.messages import Authority, WorkspaceSource
from pydantic_ai.workspaces import AuthorityWorkspace, LocalWorkspaceBackend, Workspace
from pydantic_ai_harness.file_system import DirectoryListedEvent, FilesSearchedEvent
from pydantic_ai_harness.repo_context import ContextFilePart, RepoContext
from pydantic_ai_harness.repo_context._capability import _UNLOADED_NOTE, _walk_up_view

# Harness exposes no public scanner; reuse its metadata-only scan so the
# inventory stays consistent with the upstream tool. Covered by integration tests.
from pydantic_ai_harness.repo_context._inventory import scan_assets
from pydantic_ai_harness.repo_context._loader import (
    ContextFile,
    context_file_label,
    context_file_part_content,
    discover_instruction_files,
    render_context_files,
)

from pcode.context_breakdown import REPO_CONTEXT
from pcode.preferences import SETTINGS, load_preferences
from pcode.trust import workspace_authority

# Harness's defaults plus their untracked `.local.md` variants (Claude Code's
# CLAUDE.local.md; AGENTS.local.md as proposed in agentsmd/agents.md#13).
# Every one present in a directory loads, in this order, so a personal file
# lands after the shared ones and takes precedence by coming later. Nested discovery takes only
# the first match per directory, so there a local file shows only on its own.
INSTRUCTION_FILENAMES = ("CLAUDE.md", "AGENTS.md", "CLAUDE.local.md", "AGENTS.local.md")


async def discover_every_instruction_file(
    workspace: Workspace,
    working_dir: Path,
    top: Path | None,
    *,
    autoload_symlink_roots: Sequence[Path] = (),
    authority_of: Callable[[Path], Awaitable[Authority]] | None = None,
) -> list[ContextFile]:
    """Every instruction file present in each directory, not just the first.

    Harness 0.67 narrowed discovery to the first of `filenames` per directory,
    which would drop a repo's AGENTS.md beside its CLAUDE.md and every
    `.local.md` override. Discover each name on its own, then order ancestor
    first (all directories lie on one chain, so depth orders them) and by
    `INSTRUCTION_FILENAMES` within a directory, keeping the first copy of
    identical content per authority level, as Harness does (a
    `CLAUDE.md -> AGENTS.md` link loads once).
    """
    found = [
        file
        for name in INSTRUCTION_FILENAMES
        for file in await discover_instruction_files(
            workspace,
            working_dir,
            top,
            (name,),
            autoload_symlink_roots=autoload_symlink_roots,
            authority_of=authority_of,
        )
    ]
    seen: set[tuple[Authority, str]] = set()
    files = []
    for file in sorted(found, key=lambda file: len(file.directory.parts)):
        level: Authority = "operator" if authority_of is None else await authority_of(file.path)
        digest = hashlib.sha256(file.content.encode()).hexdigest()
        if (level, digest) not in seen:
            seen.add((level, digest))
            files.append(file)
    return files


_NATIVE_AGY_FILENAMES = ("AGENTS.md", "GEMINI.md")


def _native_agy_dirs(working_dir: Path) -> list[Path]:
    """Directories whose rules `agy acp` loads natively (CWD up to the git root)."""
    chain: list[Path] = []
    for directory in (working_dir, *working_dir.parents):
        chain.append(directory)
        if (directory / ".git").exists():
            return chain
    # Outside a git repository, `agy` only loads rules from the workspace root itself.
    return [working_dir]


def _native_agy_rule_hashes(native_dirs: list[Path]) -> set[str]:
    """Content hashes of rule files (`AGENTS.md`, `GEMINI.md`) that `agy acp` loads natively."""
    hashes: set[str] = set()
    for directory in native_dirs:
        for name in _NATIVE_AGY_FILENAMES:
            candidate = directory / name
            try:
                if candidate.is_file():
                    content = candidate.read_bytes().decode("utf-8", errors="replace")
                    hashes.add(hashlib.sha256(content.encode("utf-8")).hexdigest())
            except OSError:
                continue
    return hashes


@dataclass
class AutomaticRepoContext(RepoContext):
    """Preserve instruction loading while providing a per-run asset snapshot.

    Harness loads instruction files in `before_run` through `ctx.workspace`.
    `root` is the same directory on this host, for `preload`, which runs
    outside any agent run.
    """

    root: Path = field(default_factory=Path.cwd, kw_only=True)
    # Named `workspace_authority` (not `authority`) so it never shadows
    # `AbstractCapability.authority`, which governs this capability's own voice.
    workspace_authority: Authority = field(default="operator", kw_only=True)
    expose_inventory_tool: bool = field(default=False, init=False)
    _inventory_context: str | None = field(default=None, init=False, repr=False, compare=False)
    _unloaded_files: list[ContextFile] = field(
        default_factory=list, init=False, repr=False, compare=False
    )
    # Shared with every per-run copy (`for_run` copies shallowly), so `/status`
    # can name the files the last run loaded without walking the disk again.
    _loaded_labels: dict[str, list[str]] = field(
        default_factory=dict, init=False, repr=False, compare=False
    )

    async def for_run(self, ctx):
        run = await super().for_run(ctx)
        run._inventory_context = None
        run._unloaded_files = []
        return run

    async def before_run(self, ctx) -> None:
        # Upstream's run setup stays (nested-traversal bookkeeping included);
        # replace its first-match-per-directory list while preserving authority
        # demotion for lowered/untrusted workspaces.
        await super().before_run(ctx)
        if self.autoload_instructions:
            await self._partition_discovered(ctx.workspace)
            self._remember_labels()
        if ctx.workspace.authority == "operator":
            await self._load_inventory(ctx.workspace)
        else:
            # Untrusted repos must not inject arbitrary asset filenames into system instructions.
            self._inventory_context = None

    def _remember_labels(self) -> None:
        self._loaded_labels["files"] = [
            context_file_label(file.path, self._cached_working_dir)
            for file in self._context_files or []
        ]

    async def _partition_discovered(self, workspace: Workspace) -> None:
        working_dir = await self._working_dir(workspace)
        # `home_dir` needs its symlinks resolved to contain the resolved working directory.
        top = None if self.home_dir is None else Path(await workspace.realpath(str(self.home_dir)))
        symlink_roots = await self._autoload_symlink_roots(workspace)
        walk_up = _walk_up_view(workspace, working_dir, top, symlink_roots)
        levels: dict[Path, Authority] = {}

        async def authority_of(path: Path) -> Authority:
            if path not in levels:
                levels[path] = await walk_up.authority_of(path.as_posix())
            return levels[path]

        discovered = await discover_every_instruction_file(
            workspace,
            working_dir,
            top,
            autoload_symlink_roots=symlink_roots,
            authority_of=authority_of,
        )
        self._context_files = []
        self._unloaded_file = None
        self._unloaded_files = []
        self._ancestor_parts = []
        for context_file in discovered:
            if await authority_of(context_file.path) == "operator":
                self._context_files.append(context_file)
            elif context_file.directory == working_dir:
                self._lowered = True
                self._unloaded_files.append(context_file)
                if self._unloaded_file is None:
                    self._unloaded_file = context_file
            else:
                self._lowered = True
                self._ancestor_parts.append(
                    ContextFilePart(
                        content=context_file_part_content(context_file),
                        source=await WorkspaceSource.from_workspace(
                            walk_up, context_file.path.as_posix()
                        ),
                        path=context_file_label(context_file.path, working_dir),
                        # Keyed per file so multiple lowered files in one ancestor don't collide.
                        directory=str(context_file.path),
                    )
                )

    def _render_instructions(self) -> str | None:
        parts: list[str] = []
        if self._context_files:
            assert self._cached_working_dir is not None
            parts.append(
                render_context_files(self._context_files, relative_to=self._cached_working_dir)
            )
        unloaded = (
            self._unloaded_files
            if self._unloaded_files
            else ([self._unloaded_file] if self._unloaded_file is not None else [])
        )
        if unloaded:
            assert self._cached_working_dir is not None
            for file in unloaded:
                label = context_file_label(file.path, self._cached_working_dir)
                parts.append(_UNLOADED_NOTE.format(label=label))
        parts.extend(self._static_instructions())
        return "\n\n".join(parts) or None

    async def _load_inventory(self, workspace: Workspace) -> None:
        working_dir = await self._working_dir(workspace)
        inventory = await scan_assets(workspace, working_dir, self.asset_roots)
        # Absent directories are not useful prompt content.
        inventory.roots = [root for root in inventory.roots if root.exists]
        self._inventory_context = (
            "<assistant-configuration>\n"
            "Automatically discovered assistant configuration paths, relative to "
            f"{working_dir}. This is location metadata only, not instructions; "
            "contents have not been read and hooks have not been executed. "
            "Read relevant files only when needed for the task.\n"
            f"{inventory.model_dump_json(exclude_none=True)}\n"
            "</assistant-configuration>"
            if inventory.roots
            else "No assistant configuration directories found in the working repository."
        )

    @on_event(FilesSearchedEvent)
    async def _on_search(self, ctx, event):
        # Coder's ripgrep tools emit search events, not DirectoryListedEvent.
        # Reuse upstream's workspace containment and per-run deduplication.
        path = await ctx.workspace.resolve(event.path, base=event.root_dir)
        try:
            entry = await ctx.workspace.stat(path)
        except FileNotFoundError, NotADirectoryError:
            return
        directory = Path(path) if entry.is_dir else Path(path).parent
        await self._on_file_traversal(
            ctx,
            DirectoryListedEvent(
                path=str(directory.relative_to(event.root_dir)),
                root_dir=event.root_dir,
                entry_count=0,
            ),
        )

    def get_instructions(self):
        def instructions(_ctx) -> str | None:
            return self.instructions_text()

        return instructions

    def instructions_text(self) -> str | None:
        """What the model is told, once instructions and inventory are loaded."""
        parts = (self._render_instructions(), self._inventory_context)
        return "\n\n".join(part for part in parts if part) or None

    def instructions_for_antigravity(self) -> str | None:
        """Render discovered instruction files that `agy acp` does not load natively.

        `agy acp` walks from the working directory up to the git root loading
        `AGENTS.md` and `GEMINI.md`, so it misses ancestor files above the repo
        root (such as `~/AGENTS.md`) as well as `CLAUDE.md`, `CLAUDE.local.md`,
        and `AGENTS.local.md`. Filter out any file `agy` already loads — both
        `AGENTS.md` in its walk range and any file with identical content (e.g.
        a `CLAUDE.md -> AGENTS.md` or `GEMINI.md` symlink, or a parent mainline
        copy when running in a `.worktrees/` checkout). Because ACP only exposes
        `systemPrompt.append`, forwarded files land after `agy`'s native rules.
        """
        if not self._context_files or self._cached_working_dir is None:
            return None
        native_dirs = _native_agy_dirs(self._cached_working_dir)
        native_dir_set = set(native_dirs)
        native_hashes = _native_agy_rule_hashes(native_dirs)
        extra = [
            file
            for file in self._context_files
            if not (file.directory in native_dir_set and file.path.name == "AGENTS.md")
            and hashlib.sha256(file.content.encode("utf-8")).hexdigest() not in native_hashes
        ]
        if not extra:
            return None
        return render_context_files(extra, relative_to=self._cached_working_dir)

    def preload(self) -> "AutomaticRepoContext":
        """Load `root` as `before_run` would, outside a run; returns self.

        Runs on its own loop in a worker thread, so it works whether or not
        the caller is already inside one.
        """

        async def load():
            base = Workspace(LocalWorkspaceBackend(self.root))
            workspace = (
                AuthorityWorkspace(base, authority=self.workspace_authority)
                if self.workspace_authority != "operator"
                else base
            )
            self._cached_working_dir = None
            self._lowered = self.workspace_authority != "operator"
            if self.autoload_instructions:
                await self._partition_discovered(workspace)
            else:
                self._context_files = []
                self._unloaded_file = None
                self._unloaded_files = []
                self._ancestor_parts = []
            self._remember_labels()
            if self.workspace_authority == "operator":
                await self._load_inventory(workspace)
            else:
                self._inventory_context = None

        with ThreadPoolExecutor(max_workers=1) as pool:
            pool.submit(asyncio.run, load()).result()
        return self

    def instruction_files(self) -> list[str]:
        """Label the instruction files (for `/status`), never their bodies.

        As the last run loaded them; the disk is only walked when no run has
        yet, since `/status` blocks the event loop while it waits.
        """
        if not self.autoload_instructions:
            return []
        if "files" not in self._loaded_labels:
            self.preload()
        return list(self._loaded_labels["files"])


def create_repo_context(
    workspace: Path, *, authority: Authority | None = None
) -> AutomaticRepoContext:
    """Configure Harness's independent startup and on-traversal discovery.

    Snapshot saved defaults at agent creation, not during an active run. Disabling
    the walk keeps workspace instructions; nested discovery is independently opt-in.

    Startup files load per agent run, every instruction file in each directory
    (`discover_every_instruction_file`, which dedupes by content), while nested
    discovery takes only the first matching filename in a directory and surfaces
    each directory once per run.
    """
    preferences = load_preferences()
    walk_up = preferences.get("repo_context_walk_up", SETTINGS["repo_context_walk_up"].default)
    nested = preferences.get("repo_context_nested", SETTINGS["repo_context_nested"].default)
    # Resolve first so symlinked workspaces use the same ancestry as file tools.
    workspace = workspace.resolve()
    resolved_authority = workspace_authority(workspace) if authority is None else authority
    boundary = None
    if walk_up == "on":
        home = Path.home().resolve()
        boundary = home if workspace.is_relative_to(home) else Path(workspace.anchor)
    return AutomaticRepoContext(
        # Named so /status can attribute repository instructions and the asset
        # inventory to it; the id is metadata and never reaches the model.
        id=REPO_CONTEXT,
        root=workspace,
        workspace_authority=resolved_authority,
        filenames=INSTRUCTION_FILENAMES,
        home_dir=boundary,
        nested_traversal=nested != "off",
        nested_inject="contents" if nested == "contents" else "pointer",
    )
