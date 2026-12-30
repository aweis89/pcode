"""Discover assistant assets as context, rather than asking the model to do it."""

import asyncio
import hashlib
import threading
from collections.abc import Awaitable, Callable, Sequence
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field, replace
from pathlib import Path
from types import SimpleNamespace
from typing import Any, cast

from pydantic_ai.capabilities import on_event
from pydantic_ai.messages import Authority
from pydantic_ai.workspaces import AuthorityWorkspace, LocalWorkspaceBackend, Workspace
from pydantic_ai_harness._workspace import workspace_path
from pydantic_ai_harness.file_system import DirectoryListedEvent, FilesSearchedEvent
from pydantic_ai_harness.repo_context import RepoContext
from pydantic_ai_harness.repo_context._capability import (
    _UNLOADED_NOTE,
    _render_instruction_sections,
    _render_loaded_items,
    _resolve_symlink_roots,
)

# Harness exposes no public scanner; reuse its metadata-only scan so the
# inventory stays consistent with the upstream tool. Covered by integration tests.
from pydantic_ai_harness.repo_context._inventory import scan_assets
from pydantic_ai_harness.repo_context._loader import (
    ContextFile,
    LoadedContextFile,
    context_file_label,
    discover_autoload_files,
    find_root,
)

from pcode.context_breakdown import REPO_CONTEXT
from pcode.preferences import SETTINGS, load_preferences
from pcode.trust import workspace_authority
from pcode.worktree import repo_scope

# Harness's defaults plus their untracked `.local.md` variants (Claude Code's
# CLAUDE.local.md; AGENTS.local.md as proposed in agentsmd/agents.md#13).
# Every one present in a directory loads, in this order, so a personal file
# lands after the shared ones and takes precedence by coming later. Nested discovery takes only
# the first match per directory, so there a local file shows only on its own.
INSTRUCTION_FILENAMES = ("CLAUDE.md", "AGENTS.md", "CLAUDE.local.md", "AGENTS.local.md")

# One `preload` at a time: `/status` on the event loop and the host's session
# context in a worker thread can both ask before any run has loaded the files.
_PRELOAD_LOCK = threading.Lock()


async def discover_every_instruction_file(
    workspace: Workspace,
    working_dir: Path,
    top: Path | None,
    filenames: Sequence[str],
    *,
    autoload_symlink_roots: Sequence[Path] = (),
    authority_of: Callable[[Path], Awaitable[Authority]] | None = None,
) -> list[LoadedContextFile]:
    """Every instruction file present in each walk-up directory, not just the first.

    Harness 0.67 narrowed discovery to the first of `filenames` per directory,
    which would drop a repo's AGENTS.md beside its CLAUDE.md and every
    `.local.md` override. Discover each name on its own, then order ancestor
    first (all directories lie on one chain, so depth orders them) and by
    `filenames` within a directory; `dedupe` then keeps the first copy of
    identical content per authority level, as Harness does (a
    `CLAUDE.md -> AGENTS.md` link loads once).
    """
    # Harness dedupes each walk before returning it. Split at the linked root so
    # even an identical branch copy keeps its precedence over intermediate rules.
    linked = await asyncio.to_thread(nested_checkout, working_dir, top) if top else None
    walks = [(working_dir, top)]
    if linked:
        root, _ = linked
        walks = [(root.parent, top), (working_dir, root)]
    # Keep the requested name: Harness labels an approved symlink by its target.
    found: list[tuple[str, LoadedContextFile]] = []
    for start, boundary in walks:
        for name in filenames:
            files, _ = await discover_autoload_files(
                workspace,
                start,
                boundary,
                (name,),
                autoload_symlink_roots=autoload_symlink_roots,
                authority_of=authority_of,
            )
            for item in files:
                if start != working_dir:
                    item = replace(item, label=context_file_label(item.file.path, working_dir))
                found.append((name, item))
    found.sort(key=lambda pair: len(pair[1].file.directory.parts))
    if linked:
        return prefer_worktree_rules(found, *linked)
    return [item for _, item in found]


def nested_checkout(working_dir: Path, top: Path) -> tuple[Path, Path] | None:
    """The linked root and its main checkout, only when both lie on this walk."""
    for root in (working_dir, *working_dir.parents):
        if root == top:
            break
        git = root / ".git"
        if not git.exists():
            continue
        if not git.is_file():
            break
        main = repo_scope(root)
        if main in root.parents and main.is_relative_to(top) and main != Path.home().resolve():
            return root, main
        break
    return None


def prefer_worktree_rules(
    found: list[tuple[str, LoadedContextFile]], root: Path, main: Path
) -> list[LoadedContextFile]:
    """Keep the branch at its own depth and inherit main's local overrides there."""
    # Never let an absent, rejected or lower-authority file displace a rule.
    branch = {
        (name, item.authority)
        for name, item in found
        if item.file.directory == root and name in ("AGENTS.md", "CLAUDE.md")
    }
    authorities = {authority for _, authority in branch}
    shared, inherited, nested = [], [], []
    for name, item in found:
        directory = item.file.directory
        local = name.endswith(".local.md")
        if directory == main and (name, item.authority) in branch:
            continue
        if directory == main and local and item.authority in authorities:
            inherited.append(item)
        elif (directory == root and local) or root in directory.parents:
            nested.append(item)
        else:
            shared.append(item)
    return shared + inherited + nested


def trust_home_rules(items: Sequence[LoadedContextFile]) -> list[LoadedContextFile]:
    """Load files directly in `~` as instructions, even from an untrusted folder.

    They are the user's own standing rules, not something the folder shipped.
    Directories between home and the workspace keep the folder's authority.
    """
    home = Path.home().resolve()
    return [
        replace(item, authority="operator") if item.file.directory == home else item
        for item in items
    ]


def dedupe(items: Sequence[LoadedContextFile]) -> list[LoadedContextFile]:
    """Keep the first copy of each content per authority level."""
    seen: set[tuple[Authority, str]] = set()
    kept = []
    for item in items:
        key = (item.authority, hashlib.sha256(item.file.content.encode()).hexdigest())
        if key not in seen:
            seen.add(key)
            kept.append(item)
    return kept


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

    filenames: Sequence[str] = INSTRUCTION_FILENAMES
    root: Path = field(default_factory=Path.cwd, kw_only=True)
    # Named `workspace_authority` (not `authority`) so it never shadows
    # `AbstractCapability.authority`, which governs this capability's own voice.
    workspace_authority: Authority = field(default="operator", kw_only=True)
    # No inventory tool: the inventory rides the instructions instead.
    tools: Sequence[str] = field(default=(), init=False)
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
        # Upstream's run setup stays (authority partitioning and nested-traversal
        # bookkeeping included); `_discover_autoload` swaps in every file per directory.
        await super().before_run(ctx)
        self._remember_labels()
        if ctx.workspace.authority == "operator":
            await self._load_inventory(ctx.workspace)
        else:
            # Untrusted repos must not inject arbitrary asset filenames into system instructions.
            self._inventory_context = None

    def _remember_labels(self) -> None:
        # Operator-voice files only, as /status has always listed them.
        self._loaded_labels["files"] = [item.label for item in self._context_files or []]
        # The same files by path, for Pcode.app, which opens them.
        self._loaded_labels["paths"] = [
            item.file.path.as_posix() for item in self._context_files or []
        ]

    async def _discover_autoload(self, workspace: Workspace, working_dir: Path):
        # Upstream resolves extra sources and the authority view; keep its
        # extras and replace its first-match-per-directory walk-up.
        found, loaded_extra_dirs, view = await super()._discover_autoload(workspace, working_dir)
        top: Path | None = None
        if self.home_dir is not None:
            # `home_dir` needs its symlinks resolved to contain the resolved working directory.
            top = Path(await workspace.realpath(workspace_path(Path(self.home_dir))))
        elif self.walk_up == "repo_root":
            top = await find_root(workspace, working_dir, self.root_markers)
        elif self.walk_up == "all":
            top = Path(working_dir.anchor)

        async def authority_of(path: Path) -> Authority:
            return await view.authority_of(path.as_posix())

        walk_up = await discover_every_instruction_file(
            workspace,
            working_dir,
            top,
            self.filenames,
            autoload_symlink_roots=await _resolve_symlink_roots(
                workspace, self.autoload_symlink_roots
            ),
            authority_of=authority_of,
        )
        discovered = dedupe(
            [item for item in found if item.source == "before"]
            + trust_home_rules(walk_up)
            + [item for item in found if item.source == "after"]
        )
        # Upstream notes only the last lowered working-directory file; note them all.
        # A side effect, but upstream's other caller (`_inventory_loaded_files`)
        # needs the inventory tool, which this class forces off (`tools=()`).
        self._unloaded_files = [
            item.file
            for item in discovered
            if item.authority != "operator"
            and item.source == "walk_up"
            and item.file.directory == working_dir
        ]
        return discovered, loaded_extra_dirs, view

    def _render_instructions(self) -> str | None:
        parts: list[str] = []
        if self._context_files:
            parts.extend(_render_instruction_sections(self._context_files, lowered=self._lowered))
        for file in self._unloaded_files:
            assert self._cached_working_dir is not None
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

    def loaded_instructions(self) -> str | None:
        """Every discovered instruction file, for an agent that may load none itself."""
        return self._render_instructions()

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
            item
            for item in self._context_files
            if not (item.file.directory in native_dir_set and item.file.path.name == "AGENTS.md")
            and hashlib.sha256(item.file.content.encode("utf-8")).hexdigest() not in native_hashes
        ]
        if not extra:
            return None
        return _render_loaded_items(extra)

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
            # Reset what `for_run` would, then run the same setup as a run.
            self._cached_working_dir = None
            self._lowered = self.workspace_authority != "operator"
            self._context_files = []
            self._unloaded_file = None
            self._unloaded_files = []
            self._data_parts = []
            self._loaded_dirs = set()
            # `before_run` reads only `workspace` and `messages` off the context;
            # recheck when bumping Harness, since nothing else pins it.
            ctx = SimpleNamespace(workspace=workspace, messages=[])
            await self.before_run(cast(Any, ctx))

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
        with _PRELOAD_LOCK:
            if "files" not in self._loaded_labels:
                self.preload()
        return list(self._loaded_labels["files"])

    def instruction_paths(self) -> list[str]:
        """The same files as `instruction_files`, as absolute paths, outermost first.

        Walks the disk when no run has loaded them yet, so call it off the event loop.
        """
        if not self.autoload_instructions:
            return []
        with _PRELOAD_LOCK:
            if "paths" not in self._loaded_labels:
                self.preload()
        return list(self._loaded_labels["paths"])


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
        # Harness defaults to 'repo_root' since 0.82; "off" means no walk-up at all.
        walk_up=None,
        nested_traversal=nested != "off",
        nested_inject="contents" if nested == "contents" else "pointer",
    )
