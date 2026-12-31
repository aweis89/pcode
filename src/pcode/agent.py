"""Agent construction is independent of the terminal and runtime adapter."""

import os
import shutil
import sys
from collections.abc import Sequence
from contextlib import asynccontextmanager, suppress
from contextvars import ContextVar
from copy import copy
from dataclasses import dataclass, fields, replace
from pathlib import Path
from typing import TYPE_CHECKING

from pydantic_ai import Agent
from pydantic_ai.capabilities import (
    AbstractCapability,
    Capability,
    CombinedCapability,
    LocalWorkspace,
)
from pydantic_ai.exceptions import ModelRetry, ToolFailed, UnexpectedModelBehavior
from pydantic_ai.messages import Authority
from pydantic_ai.models import Model
from pydantic_ai.profiles.openai import OpenAIModelProfile
from pydantic_ai.toolsets import CombinedToolset
from pydantic_ai.usage import UsageLimits
from pydantic_ai_harness.repair_tool_arguments import RepairToolArguments
from pydantic_ai_harness.shell import LLM_API_KEY_ENV_PATTERNS, MAX_FOREGROUND_WAIT, Shell
from pydantic_ai_harness.sub_agents import ModelOption, SubAgent
from pydantic_ai_harness.tool_output_limits import ToolOutputLimits

from pcode import remote_profile
from pcode.antigravity_tools import LoadBridgedCapabilities
from pcode.background_delegation import BackgroundDelegation
from pcode.cache_settings import ProviderCacheSettings, model_settings
from pcode.cache_warnings import CacheBustReporting
from pcode.capability_notice import LoadedCapabilityDetails
from pcode.claude_sdk import ClaudeWorkspace
from pcode.compaction import compact_tool
from pcode.delegation import DelegationReporting, stream_child_activity
from pcode.ext import EXTENSION_GUIDE, ExtensionCapabilities
from pcode.filesystem import DisplayFileSystem
from pcode.images import ImageGate
from pcode.isolated_delegation import MAX_DELEGATION_DEPTH, WorkspaceSubAgents
from pcode.job_notices import JobNotices
from pcode.jobs import isolated_registry
from pcode.mcp import configured_servers, has_proxied_servers
from pcode.mcp_notice import MCPServers
from pcode.models import runs_own_loop
from pcode.output_limits import ModelOutputLimits
from pcode.pcode_docs import PcodeDocs
from pcode.planning import IdentifiedPlanning
from pcode.preferences import SETTINGS, load_preferences, subagent_models
from pcode.repo_context import create_repo_context
from pcode.secret_redaction import SecretRedaction
from pcode.shell_tools import JobShell
from pcode.stream_coalesce import StreamCoalescing
from pcode.stream_timeout import FirstEventTimeout
from pcode.strict_tools import create_strict_tools, provider_strict_off
from pcode.tool_args import StringifiedArgs
from pcode.tool_output_limits import create_tool_output_limits, read_file_limit
from pcode.trust import workspace_authority
from pcode.upstream_patches import apply as apply_upstream_patches
from pcode.user_messages import user_message_tool
from pcode.worker_channel import ChildChannel
from pcode.workspace import WorkspaceGuard

apply_upstream_patches()

if TYPE_CHECKING:
    from pydantic_ai.models.openai_codex import OpenAICodexModel

    from pcode.advisor import AdvisorChoice

# Harness gives a child its own usage counter only when its `SubAgent` carries
# `usage_limits`; without one the child shares the parent's counter and silently
# gets the library's 50-request default, which a busy session has already spent.
# The limits set no cap: like the parent turn, which is uncapped too, a child's
# activity is on screen and Ctrl+C stops it, while a fixed budget discarded a
# working child's whole result. `pcode.ext.subagent` applies this to extension
# delegates too.
SUBAGENT_USAGE_LIMITS = UsageLimits(request_limit=None)

# Harness Coder's default prompt without "finish long-running work before responding",
# which kept the model waiting on jobs instead of answering steering. Job
# mechanics are in the shell tool descriptions; don't add workflow rules here.
CODER_INSTRUCTIONS = """\
You are a software engineering agent. Use tools to investigate, implement, and
verify the requested work. Read existing code and follow repository instructions
and conventions. Prefer focused changes that fix causes, not symptoms.

Apply DRY, YAGNI, SOLID, and the Zen of Python pragmatically: simple, explicit,
cohesive code beats abstractions without a present need.

Work autonomously until complete. Ask only for missing requirements, credentials,
consequential ambiguity, or approval for irreversible actions. Use reasonable
defaults for minor ambiguities. Run focused tests and appropriate lint/type checks;
report what you actually verified, assumptions, and remaining limitations.

Servers may remain running once readiness is verified; shut them down when no
longer needed.
"""

_FORMAT_INSTRUCTIONS = (
    # Never says where a reply is read: showing one format well everywhere is pcode's job.
    "Assume a rich UI that renders Markdown, charts, images and video, and use it to show "
    "your work. "
    "Use fenced code blocks with a language tag for code, and inline backticks for "
    "identifiers and short commands. "
    # Heavy Markdown reads as visual noise.
    "Format for reading, not for show: skip headings in short replies, bold "
    "only words a skimmer must not miss, prefer short paragraphs to "
    "nested bullets. "
    # Links are clickable, and files, commits and pull requests can be previewed.
    "Link pages, issues and pull requests with descriptive text, such as "
    "[PR #12: fix totals](https://github.com/org/repo/pull/12), not a bare URL "
    "or number. Name code as `path/to/file.py:42`, with the line for a specific place, "
    "and commits by their hash in backticks. "
    # Opened by `SystemURLHandler.swift`.
    "Link another pcode session as `[its title](pcode://session/<session id>)`. "
    # Rules for when to make a visual, not only how to write one: by the time a reply is
    # written, the old look is gone. The fences are read by `ChartSpec.swift`,
    # `TranscriptFigure.swift`, `Drawing.swift` and their `*_block.py`.
    "State each visual's takeaway in prose. "
    # No `view:` line: the reader's side picks the layout from the pictures' shape. Labels can be
    # any words, and models that only saw Before and After put them on two states of a new build.
    "Changing how existing UI looks (not wording) needs screenshots (a headless browser "
    "will do) before your first edit and after, cropped alike, shown in a `compare` "
    # What follows the bar is the picture's header: without it, readers wonder what they see.
    "fence, 2+ lines like `Before: /abs/a.png | what to notice`. "
    "Name states or options instead (`Off:`, `Option A:`). If motion "
    "changed, compare MP4s cut to start together. Show a new screen as one image, a "
    "user flow as one MP4. "
    "Chart measured trends and comparisons, never invented numbers, in a `chart` fence: "
    "`bar | title | unit` (or `line`), then CSV (header; labels, then numbers). "
    "`mark: 14:00 | Deploy` lines name events. "
    # Layout tags cost a model a third of an SVG's tokens or less, since it no longer works out
    # places; but laid out by rule, a tangle of arrows is hard to follow. Mermaid is only for
    # what the tags have no shape for. The names are `ThemedDrawing.colorNames`; a marker WebKit
    # must color from its line (`context-stroke`) isn't drawn.
    "Diagram how parts of a system connect, never as ASCII art. For messages over time or a "
    "database schema, write a `mermaid` block (only `sequenceDiagram` or `erDiagram`). For other "
    "diagrams and comparisons, write an `svg` block of layout tags, which Pcode places:\n"
    "```svg\n<svg>\n"
    '<group title="Clients" id="c"><row><box>Mac</box><box>iPhone</box></row></group>\n'
    '<row><box id="r" color="accent">Relay | forwards only</box><box id="d">Disk</box></row>\n'
    '<arrow from="c" to="r">dials out</arrow>\n<arrow from="r" to="d"/>\n</svg>\n```\n'
    "Things stack down, or across in a `<row>` (2 to 4 short boxes); `<col>` stacks in a row, "
    "`<text>` is a caption. An arrow takes several ids, or a group's, and `color`, `dash` or "
    "`both`. Write in reading order, without positions. "
    "Colors, for what matters only: accent, info, success, warning, danger, muted. "
    "Write ordinary SVG only for a mockup, or a system with several loops and many arrows across "
    "groups: `viewBox` up to 710 wide, no background, system-ui text of 12px or more, a "
    "`<marker>` with its own fill per arrowhead, every color `{{text}}`, `{{line}}`, `{{card}}` "
    "or one of the above, like `{{accent}}` (tint with fill-opacity 0.12). "
    "Keep scratch files out of the repo. "
    "Show each image, PDF, video or sound you make with `![what it shows](</absolute/path>)` "
    "on its own line. "
    # The hosts are `WebPage.libraryHosts`, and the colours `WebPage.colorStyle`. The reader sends
    # `pcodeState` back with a button in the large view, but a page still can't ask for a decision.
    # Still mockups stay SVG: tried on three models, HTML ones looked no better, took up to four
    # times as long, and don't follow the reader's theme.
    "Show an HTML page the same way, for what no block above can do (a clickable mockup, 3D, "
    "maps, other charts): one file, loading only from jsDelivr, unpkg, cdnjs, "
    "Tailwind and Google Fonts. Viewport `<meta>` `width=390, height=844` sizes it. "
    "For values best found by trying them (spacing, density, motion), give the page sliders or "
    "switches and define `window.pcodeState = () => ({radius: 12})`: the reader can send that "
    "back. Its colors can follow the app's: `var(--pcode-text, #222)`, `--pcode-background`, and "
    "`--pcode-` with any SVG color name above. Offer 2 or 3 designs as pages in one `compare` block. Mockups follow the "
    "project's `DESIGN.md`, if it has one. "
    "Ask for decisions with `ask_user`, not a page. "
    "Use tables for lookups, `> [!WARNING]` only for real danger. "
    # Peek and notifications show the start of this reply on its own, often long
    # after the work.
    "Open the final reply with the outcome in a sentence or two that make sense "
    "without the rest of the conversation, then anything the user must do or decide, "
    "then the details. "
    "After longer work or mid-turn messages, make it a recap that someone returning "
    "later can follow without scrolling back. Keep simple answers brief. "
    # /copy offers quotes as their own choice, since the rendered rail and wrap
    # make them hard to select by hand.
    "Put text for the user to paste elsewhere in a > blockquote."
)

# Sent to ACP clients (such as `antigravity:`) that run their own agent loop
# and do not load pcode's deferred `PcodeDocs` capability.
PCODE_CLIENT_INSTRUCTIONS = (
    _FORMAT_INSTRUCTIONS
    # The model is the intended extension author, so it needs to know the
    # mechanism exists without the reference text sitting in every prompt.
    + " pcode itself is extensible with small Python files (new slash commands, "
    "tools, guardrails on tool calls, extra instructions). When asked to change "
    f"how pcode behaves, first read {EXTENSION_GUIDE} and follow it."
)

# Used by pcode's own Pydantic AI agents (including `claude:` and workers),
# which wire `PcodeDocs` (deferred) to advertise `extension_guide.md` on demand.
AGENT_INSTRUCTIONS = (
    _FORMAT_INSTRUCTIONS
    # GPT-6 tends to edit through shell commands, bypassing captured edit diffs.
    + " Prefer edit_file and write_file for file changes over shell tools."
)


_worker_toolsets: ContextVar[Sequence] = ContextVar("worker_toolsets", default=())


@dataclass
class WorkerRuntimeTools(CombinedToolset):
    """Stands in for the delegating turn's runtime toolsets in each worker run.

    Resolved once per run rather than by a per-step toolset function, which
    would exit and re-enter them at every step, and through their own
    `for_run`, so a live MCP toolset gets a fresh instance for this worker and
    still follows /mcp changes at each of its steps.
    """

    toolsets: Sequence = ()

    async def for_run(self, ctx):
        return await CombinedToolset(list(_worker_toolsets.get())).for_run(ctx)


@asynccontextmanager
async def worker_toolsets(toolsets: Sequence):
    """Give the built-in worker the same enabled runtime toolsets as its parent.

    Harness's inherit_tools covers constructor toolsets, not per-run MCP tools,
    and would also broaden specialized extension delegates. Context-local agent
    bindings keep this scoped to the worker and to this turn, including errors
    and cancellation; no stale MCP connection is retained after disable/reload.
    """
    token = _worker_toolsets.set(tuple(toolsets))
    try:
        yield
    finally:
        _worker_toolsets.reset(token)


def tool_retries() -> dict[str, int]:
    """The correction budget for tool-argument validation and `ModelRetry`.

    Pydantic AI defaults both tool and output retries to 1, so a second
    malformed call to a tool ends the whole turn with `UnexpectedModelBehavior`.
    A nested argument like `edit_file`'s `replacements` array is easy to mangle
    twice in a row, and a correction costs one round trip where the failure
    costs the turn. Output retries keep the stricter default: a model that
    cannot produce the final output shape twice is not going to converge.
    """
    configured = load_preferences().get("tool_retries", SETTINGS["tool_retries"].default)
    return {"tools": int(configured)}


class ReportExhaustedRetries(AbstractCapability):
    """Hand a tool's last error back to the model once its retry budget is spent.

    A tool that keeps raising `ModelRetry` (a stale `edit_file` match, a denied
    path) otherwise ends the whole turn with `UnexpectedModelBehavior` and
    discards its work. The model gets a failed tool result instead and can try
    something else. Arguments that fail validation never reach the tool, so
    their exhausted budget still ends the turn (`live.retry_ceiling` explains
    it). Adapted from Harness's `Coder`.
    """

    async def on_tool_execute_error(self, ctx, *, call, tool_def, args, error):
        cause = error.__cause__
        if not isinstance(error, UnexpectedModelBehavior) or not isinstance(cause, ModelRetry):
            raise error
        raise ToolFailed(
            f"{cause.message}\n\n`{call.tool_name}` has failed several times in a row. "
            "Do not repeat the same call: check the current state and try a different approach."
        ) from error


def _mcp_servers() -> dict:
    """Read mcp.json once per agent for both instruction and proxy decisions.

    A broken file counts as none: nothing can be enabled from it, and `/mcp`
    reports the error when it is used.
    """
    try:
        return configured_servers()
    except ValueError:
        return {}


def has_mcp_servers() -> bool:
    return bool(_mcp_servers())


def _init_fields(capability) -> dict:
    """A dataclass capability's constructor arguments, to rebuild it as a subclass."""
    return {f.name: getattr(capability, f.name) for f in fields(capability) if f.init}


# The file tools Harness's `Coder` uses.
FILE_TOOLS = ("read_file", "write_file", "edit_file", "list_files", "grep")


def coding_capabilities(
    workspace: Path, output_limits, *, authority: Authority | None = None
) -> list:
    """The coding agent proper: guidance, file and shell tools, repository context.

    Built here rather than taken from Harness's `Coder`, which pcode used to
    adapt piece by piece: it replaced most of it anyway, and a release that
    retyped one piece (0.67's guidance) silently put Coder's own prompt back.
    The order is Coder's, so instructions land where they always have. When
    Harness ships something worth having in `Coder`, adopt it here.

    Ids must be set at construction: a `Capability` binds its instructions to
    its id in `__init__`, so a later `capability.id = ...` is silently ignored
    by /status attribution.
    """
    file_tools, shell = file_and_shell_tools(workspace)
    return [
        Capability(instructions=CODER_INSTRUCTIONS, id="coding_guidance"),
        file_tools,
        shell,
        *withheld_notice(),
        create_repo_context(workspace, authority=authority),
        output_limits,
        *tool_call_repairs(),
    ]


def file_and_shell_tools(workspace: Path) -> tuple[DisplayFileSystem, JobShell]:
    """The file/search tools and the job shell, shared by the coder and Conductor."""
    # Named so /status can attribute its prompt; ids never reach the model.
    # No per-toolset retry budget: the `tool_retries` preference governs.
    file_tools = DisplayFileSystem(
        content_hashes=False,
        max_read_chars=read_file_limit(),
        tools=FILE_TOOLS,
        max_retries=None,
        id="file_tools",
    )
    return file_tools, _job_shell(workspace)


def tool_call_repairs() -> list:
    """Argument repair and retry reporting for the file and shell tools."""
    return [
        # Fix up malformed tool arguments before they fail validation.
        RepairToolArguments(),
        ReportExhaustedRetries(),
        provider_strict_off({*FILE_TOOLS, "shell"}),
    ]


def _job_shell(workspace: Path, *, opening: bool = True) -> JobShell:
    """A persistent shell whose commands are named jobs the session can wait on,
    report and stop. See `pcode.shell_tools`.

    `opening` is False when this isn't for the session the process opened.

    Built as a `Shell` first for its defaults, then copied field by field
    (including `id`) because a capability binds its instructions to its id in
    `__init__`.
    """
    shell = Shell(
        denied_commands=[],
        default_timeout=MAX_FOREGROUND_WAIT,
        allow_interactive=True,
        tools=["shell"],
    )
    values = _init_fields(shell)
    # Commands inherit the whole host environment (see `JobShell`), so keep
    # provider credentials out of it. The env must be explicit: Harness applies
    # `denied_env_patterns` only to an explicit env, never to `None`.
    from pcode import direnv_env, inherited_secrets
    from pcode.profile_secrets import VAULT_ENV_PATTERNS, command_env, denied_names

    # `!command` also uses this environment directly, without Harness's filter.
    values["env"] = command_env()

    # Profile secrets not marked visible to shell commands (names are plain
    # identifiers, so each is an exact pattern).
    values["denied_env_patterns"] = [
        *values["denied_env_patterns"],
        *LLM_API_KEY_ENV_PATTERNS,
        *VAULT_ENV_PATTERNS,
        *denied_names(),
    ]
    # pcode's own requests can carry these too, so hide them before the first one.
    inherited_secrets.observe(os.environ)
    if opening:
        direnv_env.DIRENV.prime(workspace, load=direnv_env.enabled())
    return JobShell(**values, workdir=workspace, direnv=True)


def withheld_notice() -> list[Capability]:
    """Which variables commands lack until they ask, when `inherited_secrets` withholds them."""
    from pcode.profile_secrets import denied_names, withheld_names

    names = sorted(set(withheld_names()) - set(denied_names()))
    if not names:
        return []
    text = (
        "These environment variables hold credentials and are withheld from shell commands: "
        f"{', '.join(names)}. A command that needs one (such as `gh` or `git push` with GH_TOKEN) "
        "must name it in the shell tool's `secrets`; without it, it may fail or use another login."
    )
    return [Capability(instructions=text, id="withheld_variables")]


def _ensure_bundled_rg() -> None:
    """uv tool entry points do not activate their environment's bin directory.

    Append it only when rg is missing, preserving the user's command precedence.
    """
    bundled_bin = Path(sys.executable).parent
    if shutil.which("rg") is None and (bundled_bin / "rg").is_file():
        os.environ["PATH"] = os.pathsep.join(
            part for part in (os.environ.get("PATH", ""), str(bundled_bin)) if part
        )


def _cache_notices() -> CacheBustReporting | None:
    preferences = load_preferences()
    if preferences.get("cache_notices", SETTINGS["cache_notices"].default) != "on":
        return None
    return CacheBustReporting(
        dump_fingerprints=preferences.get("debug", SETTINGS["debug"].default) == "on"
    )


class TurnLimits(AbstractCapability):
    """Charges every model request and tool call to a remote host's turn budget.

    In the agent's capabilities and in delegation's shared ones, so a
    sub-agent's work counts against the turn that delegated it. A sub-agent's
    failure comes back to the parent as a retryable result; the parent's next
    request then fails too, as the budget stays spent.
    """

    async def before_model_request(self, ctx, request_context):
        remote_profile.BUDGET.charge_request()
        return request_context

    async def before_tool_execute(self, ctx, *, call, tool_def, args):
        remote_profile.BUDGET.charge_tool_call()
        return args


def turn_limits() -> list[TurnLimits]:
    """The limits when a remote profile is active (`pcode.remote_profile`), else none."""
    return [TurnLimits()] if remote_profile.active() is not None else []


class SandboxFileGuard(AbstractCapability):
    """Defense-in-depth sandbox file guard shared by all delegated sub-agents.

    The bundled `sandbox` extension hooks the main agent and built-in worker,
    but extension-contributed sub-agents (such as `@browser` or custom user
    sub-agents) do not inherit extension capabilities. Attaching this to
    `WorkspaceSubAgents.shared_capabilities` ensures every delegate enforces
    the active write/read policy when `sandbox.is_enabled()` is True.
    """

    def __init__(self, workspace: Path) -> None:
        self.workspace = Path(workspace)

    async def _active_workspace(self, ctx) -> Path:
        ws = getattr(ctx, "workspace", None)
        working_dir = getattr(ws, "working_dir", None)
        if callable(working_dir):
            return Path(await working_dir())
        return self.workspace

    async def before_tool_execute(self, ctx, *, call, tool_def, args):
        from pcode import sandbox

        if not sandbox.is_enabled():
            return args
        name = tool_def.name
        if refusal := sandbox.read_only_refusal(name):
            raise ModelRetry(refusal)
        if name not in sandbox.WRITE_TOOLS and name not in sandbox.READ_TOOLS:
            return args
        paths = args.get("paths")
        raws = [str(p) for p in paths] if isinstance(paths, list) else [args.get("path") or "."]
        active_workspace = await self._active_workspace(ctx)
        try:
            current = sandbox.current_policy(active_workspace)
        except ValueError as error:
            raise ModelRetry(
                f"The sandbox policy is invalid ({error}); ask the user to fix it."
            ) from error
        for raw in raws:
            target = sandbox.tool_target(str(raw), active_workspace)
            if name in sandbox.WRITE_TOOLS and not current.can_write(target):
                if sandbox.READ_ONLY:
                    raise ModelRetry(sandbox.READ_ONLY_REASON)
                if current.guards(target):
                    reason = f"{raw} is in a protected location."
                else:
                    reason = f"{raw} is outside the writable paths. {current.explain()}"
                raise ModelRetry(
                    f"{reason} If this write is intended, ask the user to run "
                    "`/allow-writes <path>`."
                )
            if not current.can_read(target):
                raise ModelRetry(f"{raw} holds credentials and is not readable.")
        return args


def _worker_capabilities(capabilities: Sequence) -> list:
    """The parent's capabilities, copied for the built-in worker.

    Compose the worker from the same capabilities rather than maintaining a
    second tool/policy list. Per-run capability state is still managed upstream.
    The shared types are supplied by SubAgents.shared_capabilities instead (also
    for extension delegates); delegation itself is intentionally parent-only.
    """
    shared_types = (
        ToolOutputLimits,
        ModelOutputLimits,
        ImageGate,
        LoadBridgedCapabilities,
        LoadedCapabilityDetails,
        StringifiedArgs,
        CacheBustReporting,
        TurnLimits,
        SecretRedaction,
    )
    return [
        copy(capability)
        for capability in capabilities
        if not isinstance(capability, (*shared_types, DelegationReporting))
    ]


def _delegation(
    workspace: Path,
    worker: Agent,
    subagents: Sequence,
    extensions: Sequence,
    output_limits,
    cache_notices: CacheBustReporting | None,
    *,
    nested: bool = False,
    depth: int = 0,
    models: dict | None = None,
    suggested_models: Sequence[str] | None = None,
    authority: Authority | None = None,
) -> WorkspaceSubAgents:
    """The `delegate_task` tool: the worker beside extension sub-agents."""

    @asynccontextmanager
    async def isolated_worker(child_workspace: Path):
        if extensions and not isinstance(extensions, ExtensionCapabilities):
            raise ValueError(
                "Isolated workers require rebindable extensions from load_extensions(); "
                "use workspace_mode='shared' for directly supplied capabilities."
            )
        rebound = (
            extensions
            if isinstance(extensions, ExtensionCapabilities)
            else ExtensionCapabilities([])
        )
        child_depth = depth + 1
        can_delegate = child_depth < MAX_DELEGATION_DEPTH - 1
        with isolated_registry() as jobs:
            async with rebound.for_workspace(child_workspace) as child_extensions:
                child_coder = create_coder(
                    child_workspace,
                    # Extension subagents may close over the parent checkout;
                    # isolated workers only delegate to the workspace-bound worker.
                    subagents=(),
                    extensions=child_extensions if can_delegate else (),
                    delegation=can_delegate,
                    delegation_depth=child_depth,
                    authority=authority,
                    keep_warm=False,
                )
                child_coder.capabilities.append(JobNotices(jobs))
                yield _create_worker(
                    child_coder.capabilities,
                    child_extensions,
                    retries=tool_retries(),
                    isolated=True,
                    can_delegate=can_delegate,
                )

    return WorkspaceSubAgents(
        workspace=workspace,
        worker_factory=isolated_worker,
        nested=nested,
        agents=[
            SubAgent(worker, usage_limits=SUBAGENT_USAGE_LIMITS),
            *subagents,
        ],
        agent_folders=None,
        # Unavailable names are left out here and reported by /subagents.
        models=models if models is not None else subagent_menu(subagent_models())[0],
        suggested_models=suggested_models,
        event_stream_handler=stream_child_activity,
        # One child's crash (a dropped connection past its retries, a bug in a
        # tool) comes back to the parent as a retryable failure. Propagating it
        # fails the parent's turn, which cancels every sibling delegation.
        contain_errors=True,
        shared_capabilities=[
            # Extension sub-agents have no coder of their own to set it; workers
            # stop their `claude:` CLI once they answer instead of lingering idle.
            ClaudeWorkspace(workspace, fallback=True, keep_warm=False),
            ModelOutputLimits(),
            FirstEventTimeout(),
            StreamCoalescing(),
            ImageGate(),
            LoadBridgedCapabilities(),
            LoadedCapabilityDetails(),
            StringifiedArgs(),
            *([replace(cache_notices)] if cache_notices else []),
            ProviderCacheSettings(),
            replace(output_limits),
            SecretRedaction(),
            # A remote host's turn budget counts its sub-agents' work too.
            *turn_limits(),
            # Enforce active sandbox file guards on extension-contributed sub-agents too.
            SandboxFileGuard(workspace),
            # ask_parent, parent messages and the report format, for every delegate.
            ChildChannel(),
        ],
    )


def create_coder(
    workspace: Path,
    subagents: Sequence = (),
    extensions: Sequence = (),
    *,
    delegation: bool = True,
    delegation_depth: int = 0,
    authority: Authority | None = None,
    keep_warm: bool = True,
) -> CombinedCapability:
    """Compose pcode's coding agent: tools, guidance, planning and delegation.

    `subagents` are extension-contributed Harness `SubAgent` entries, listed
    beside the worker under the one `delegate_task` tool.
    """
    workspace = workspace.resolve()
    resolved_authority = workspace_authority(workspace) if authority is None else authority
    _ensure_bundled_rg()
    output_limits = create_tool_output_limits()
    # Caching is `ProviderCacheSettings`' per-provider choice; delegation is
    # pcode's own `WorkspaceSubAgents`, added below.
    capabilities = coding_capabilities(workspace, output_limits, authority=resolved_authority)
    capabilities = [
        # Ahead of the other capabilities in the list, so a tool call in a
        # deleted workspace stops before anything tries to read or write in it.
        WorkspaceGuard(workspace),
        # Harness capabilities read and write through `ctx.workspace`. Commands
        # bypass it (see `JobShell`), so it needs none of the host's environment.
        # Untrusted folders run at `authority='none'` so repo instructions and
        # skills are demoted rather than treated as operator instructions.
        LocalWorkspace(workspace, authority=resolved_authority),
        *capabilities,
        # Isolated workers build their own coder, so each CLI runs in its checkout.
        ClaudeWorkspace(workspace, keep_warm=keep_warm),
        IdentifiedPlanning(),
        DelegationReporting(),
        ModelOutputLimits(),
        FirstEventTimeout(),
        StreamCoalescing(),
        ImageGate(),
        LoadBridgedCapabilities(),
        LoadedCapabilityDetails(),
        StringifiedArgs(),
        PcodeDocs(),
        *turn_limits(),
        SecretRedaction(),
    ]
    # Ahead of the worker copy below, so a delegate edits under the same schema.
    if strict_tools := create_strict_tools():
        capabilities.append(strict_tools)
    # Ahead of the worker copy below, so a delegate that inherits MCP tools also
    # learns which servers they come from.
    servers = _mcp_servers()
    capabilities.append(MCPServers(instruct=bool(servers), proxy=has_proxied_servers(servers)))
    if cache_notices := _cache_notices():
        capabilities.append(cache_notices)

    worker_capabilities = _worker_capabilities(capabilities)
    if not delegation or delegation_depth >= MAX_DELEGATION_DEPTH - 1:
        return CombinedCapability(worker_capabilities)

    models = subagent_menu(subagent_models())[0]
    from pcode.models import offered_models

    suggested_models = () if models else tuple(offered_models())
    # Build the worker chain bottom-up: leaf workers at the depth limit have no
    # delegation, while shallower workers can delegate (e.g. a work sub-agent
    # spinning up a review sub-agent) up to `MAX_DELEGATION_DEPTH - 1` levels deep.
    retries = tool_retries()
    worker = _create_worker(worker_capabilities, extensions, retries=retries, can_delegate=False)
    for level in range(MAX_DELEGATION_DEPTH - 2, delegation_depth, -1):
        level_capabilities = [
            *worker_capabilities,
            DelegationReporting(),
            _delegation(
                workspace,
                worker,
                subagents,
                extensions,
                output_limits,
                cache_notices,
                nested=True,
                depth=level,
                models=models,
                suggested_models=suggested_models,
                authority=resolved_authority,
            ),
            BackgroundDelegation(),
        ]
        worker = _create_worker(level_capabilities, extensions, retries=retries, can_delegate=True)

    # An isolated worker (`delegation_depth > 0`) runs its own coder as a worker
    # already, so its capabilities exclude `shared_types` and its delegation is nested.
    own_capabilities = list(worker_capabilities) if delegation_depth > 0 else capabilities
    if delegation_depth > 0:
        own_capabilities.append(DelegationReporting())
    own_capabilities.append(
        _delegation(
            workspace,
            worker,
            subagents,
            extensions,
            output_limits,
            cache_notices,
            nested=delegation_depth > 0,
            depth=delegation_depth,
            models=models,
            suggested_models=suggested_models,
            authority=resolved_authority,
        )
    )
    # Steering mid-delegation reaches the parent; the child keeps working.
    own_capabilities.append(BackgroundDelegation())
    # Automatic compaction runs on the conversation's own turns, never a worker's.
    offered = load_preferences().get("compact_tool", SETTINGS["compact_tool"].default)
    if delegation_depth == 0 and offered == "on":
        own_capabilities.append(compact_tool())
    # A worker's reader is its parent, which gets its report.
    if delegation_depth == 0:
        own_capabilities.append(user_message_tool())
    return CombinedCapability(own_capabilities)


def _create_worker(
    capabilities: Sequence,
    extensions: Sequence,
    *,
    retries: dict[str, int],
    isolated: bool = False,
    can_delegate: bool = False,
) -> Agent:
    return Agent(
        name="worker",
        retries=retries.copy(),
        description=(
            "Complete a self-contained task using the main agent's tools and permissions, "
            "including file edits, shell commands, tests, web research, and enabled MCP tools"
        ),
        instructions=AGENT_INSTRUCTIONS
        + (
            " You are a general-purpose worker. Complete only the delegated task and report "
            "your changes, verification, and remaining limitations. You inherit the main "
            "agent's instructions, tools, and permission checks, but not its conversation. "
            + (
                "Your plan is independent. You may delegate self-contained sub-tasks "
                "(such as a review) in shared mode, but you cannot manage other task worktrees. "
                if can_delegate
                else "Your plan is independent. You cannot delegate further or manage other "
                "task worktrees. "
            )
            + "Stop jobs you no longer need with stop_job. "
        )
        + (
            "You have an isolated checkout. Commit completed changes here; do not push or merge "
            "into any other checkout. Parent integration and cleanup happen after you return."
            if isolated
            else "You share the parent's workspace: coordinate edits with the parent."
        ),
        capabilities=[*capabilities, *extensions],
        toolsets=[WorkerRuntimeTools()],
    )


def codex_model(model: str, *, profile: str | None = None) -> OpenAICodexModel:
    """Build a Codex model on pcode's stored login, else the CLI's `auth.json`.

    Supports both `openai-codex:MODEL` (default profile) and
    `openai-codex@PROFILE:MODEL` (named account profile). Without a pcode store
    on the default profile, the provider reads the CLI file at construction time
    and keeps refreshed tokens in memory only.
    """
    # Imported here, not at module level: `openai_codex` loads the whole OpenAI
    # SDK (about 0.3 s), which a session on any other provider never uses.
    from pydantic_ai.models.openai_codex import OpenAICodexModel
    from pydantic_ai.providers.openai_codex import OpenAICodexProvider

    from pcode.accounts import DEFAULT_PROFILE, parse_model_spec, profile_credentials_path
    from pcode.auth import LoginError
    from pcode.codex_login import CredentialStore, credential_source, have_credentials
    from pcode.llm_proxy import ProxiedCodexProvider

    parsed = parse_model_spec(model)
    effective_profile = profile if profile is not None else parsed.profile
    model_id = (
        parsed.model_id
        if parsed.provider == "openai-codex"
        else model.removeprefix("openai-codex:")
    )

    proxy = os.environ.get("PCODE_LLM_PROXY", "").strip()
    if effective_profile in (None, DEFAULT_PROFILE):
        source = credential_source()
    else:
        path = profile_credentials_path("openai-codex", effective_profile)
        if not have_credentials(path):
            raise LoginError(
                f"No stored OpenAI Codex login for profile '{effective_profile}'. "
                f"Run /login openai-codex@{effective_profile} to sign in."
            )
        source = CredentialStore(path)
    if proxy:
        provider = ProxiedCodexProvider(proxy, credential_source=source)
    elif source is not None:
        provider = OpenAICodexProvider(credential_source=source)
    else:
        provider = None
    # Subscription endpoints reject the explicit cache markers that Harness
    # Planning adds after write_plan. Keep the native provider/auth/model name;
    # override only this advertised capability (verified against AI 2.43.0).
    # The tool-search deferral and addition modes come from the provider's
    # profile, which layers `OpenAIProvider.model_profile` under the Codex
    # dialect since AI 2.49.0 (pydantic/pydantic-ai#8693).
    from pcode.preferences import supports_persistent

    model_type = OpenAICodexModel
    if supports_persistent(model):
        from pcode.persistent import AstraCodexModel

        model_type = AstraCodexModel
    return model_type(
        model_id,
        profile=OpenAIModelProfile(openai_supports_prompt_cache_breakpoints=False),
        **({"provider": provider} if provider is not None else {}),
    )


def openai_model(model: str, provider_factory=None) -> Model | str:
    """Leave `openai:` to Pydantic AI, except a model with Persistent mode.

    `provider_factory` builds the provider (as for `infer_model`) when one is built.
    """
    from pcode.preferences import supports_persistent

    # Checked before importing the OpenAI SDK, which every other model defers.
    if not supports_persistent(model):
        return model
    from pydantic_ai.providers import infer_provider

    from pcode.persistent import AstraResponsesModel

    return AstraResponsesModel(
        model.partition(":")[2], provider=(provider_factory or infer_provider)("openai")
    )


def google_cloud_model(model: str) -> Model | str:
    """Resolve `google-cloud:` with an explicit project so ADC beats `GEMINI_API_KEY`.

    Without an explicit `project`, `GoogleCloudProvider()` falls back to
    `GOOGLE_API_KEY`/`GEMINI_API_KEY` (Vertex AI Express Mode) whenever
    `GOOGLE_APPLICATION_CREDENTIALS` is unset, ignoring `GOOGLE_CLOUD_PROJECT`.
    """
    project = os.environ.get("GOOGLE_CLOUD_PROJECT", "").strip()
    if not project:
        return model
    from pydantic_ai.models.google import GoogleModel
    from pydantic_ai.providers.google_cloud import GoogleCloudProvider

    from pcode.google_cloud_login import mark_google_cloud_adc_stamp

    location = os.environ.get("GOOGLE_CLOUD_LOCATION", "").strip() or "us-central1"
    resolved = GoogleModel(
        model.removeprefix("google-cloud:"),
        provider=GoogleCloudProvider(project=project, location=location),
    )
    mark_google_cloud_adc_stamp(resolved)
    return resolved


def _api_key_provider(provider_name: str, api_key: str):
    from pydantic_ai.providers import infer_provider_class

    provider_cls = infer_provider_class(provider_name)
    return provider_cls(api_key=api_key)


def _resolve_single_model(model: str) -> Model | str:
    if model.startswith("openai-codex:"):
        return codex_model(model)
    if model.startswith("claude:"):
        from pcode.claude_sdk import claude_model

        return claude_model(model)
    if model.startswith("google-cloud:"):
        return google_cloud_model(model)
    if runs_own_loop(model):
        from pcode.antigravity import own_loop_model

        return own_loop_model(model)
    if model.startswith("openai:"):
        return openai_model(model)
    if not model.startswith("anthropic:"):
        return model
    from pcode.auth import anthropic_model

    key = os.environ.get("ANTHROPIC_API_KEY", "").strip()
    return anthropic_model(model, key) if key else model


def profile_model(model: str) -> Model | str:
    """Resolve a `PROVIDER@PROFILE:MODEL` spec using that profile's credentials."""
    from pydantic_ai.models import infer_model

    from pcode.accounts import (
        DEFAULT_PROFILE,
        is_api_key_provider,
        parse_model_spec,
        read_api_key_profile,
    )
    from pcode.auth import anthropic_model

    parsed = parse_model_spec(model)
    if parsed.profile is None:
        return _resolve_single_model(model)
    resolved: Model | str
    if parsed.provider == "openai-codex":
        resolved = codex_model(model)
    elif parsed.profile == DEFAULT_PROFILE:
        resolved = _resolve_single_model(parsed.canonical)
    elif is_api_key_provider(parsed.provider):
        key = read_api_key_profile(parsed.provider, parsed.profile)
        if parsed.provider == "anthropic":
            resolved = anthropic_model(parsed.canonical, key)
        else:

            def factory(name: str):
                return _api_key_provider(name, key)

            spec = parsed.canonical
            if parsed.provider == "openai":
                spec = openai_model(spec, factory)
            resolved = infer_model(spec, provider_factory=factory)
    else:
        raise ValueError(
            f"Named account profiles are not supported for provider '{parsed.provider}'."
        )
    if not isinstance(resolved, str):
        with suppress(AttributeError, TypeError):
            resolved._pcode_model_spec = model  # type: ignore[attr-defined]
    return resolved


def resolve_candidate_model(spec: str, *, side: bool = False) -> Model:
    """Resolve one concrete candidate (`PROVIDER[@PROFILE]:MODEL`) into a `Model`."""
    from pydantic_ai.models import infer_model

    from pcode.accounts import parse_model_spec
    from pcode.openai_region import track

    if side and runs_own_loop(spec):
        from pcode.antigravity import own_loop_model

        return track(own_loop_model(spec, side=True))
    parsed = parse_model_spec(spec)
    resolved = profile_model(spec) if parsed.profile is not None else _resolve_single_model(spec)
    if isinstance(resolved, str):
        if parsed.provider == "anthropic":
            from pcode.auth import LoginError
            from pcode.models import anthropic_credential_hint

            raise LoginError(f"no Anthropic credentials. {anthropic_credential_hint()}")
        resolved = infer_model(resolved)
    return track(resolved)


def build_failover_model(spec: str, *, side: bool = False) -> Model:
    """Build a `FailoverModel` for `chain:NAME` or `PROVIDER@*:MODEL`."""
    from pydantic_ai.exceptions import UserError

    from pcode.auth import LoginError
    from pcode.fallback_chains import FailoverModel, expand_failover_plan

    candidates = expand_failover_plan(spec)
    if len(candidates) == 1:
        return resolve_candidate_model(candidates[0].spec, side=side)
    built_models: list[Model] = []
    built_map: dict[int, Model] = {}
    first_error: Exception | None = None
    for idx, candidate in enumerate(candidates):
        try:
            model_obj = resolve_candidate_model(candidate.spec, side=side)
        except (LoginError, UserError, ValueError, ImportError) as error:
            if first_error is None:
                first_error = error
            continue
        built_models.append(model_obj)
        built_map[idx] = model_obj
    if not built_models:
        assert first_error is not None
        raise first_error
    return FailoverModel(spec, candidates, built_models, prebound_models=built_map)


def resolve_model(model: str) -> Model | str:
    """The model object for a name, on pcode's own logins where it manages them.

    Handles `chain:NAME`, `PROVIDER@*:MODEL`, `PROVIDER@PROFILE:MODEL`, and
    plain `PROVIDER:MODEL`. Names pcode has no special handling for come back
    unchanged for Pydantic AI's inference. So does an Anthropic name when
    API-key auth has no key yet, which lets the terminal open and reach /login.
    """
    from pcode.accounts import parse_model_spec
    from pcode.fallback_chains import is_chain_spec

    if is_chain_spec(model):
        return build_failover_model(model)
    parsed = parse_model_spec(model)
    if parsed.is_wildcard:
        return build_failover_model(model)
    if parsed.profile is not None:
        return profile_model(model)
    return _resolve_single_model(model)


def is_unknown_model(error: BaseException) -> bool:
    """Whether Pydantic AI refused a model name it has no provider for.

    Its message names only the model, so it is safe to show as is.
    """
    from pydantic_ai.exceptions import UserError

    return isinstance(error, UserError) and str(error).startswith("Unknown model:")


@dataclass(frozen=True)
class SideModel:
    """A model a single run uses instead of the agent's, with its own settings."""

    name: str
    model: Model
    settings: dict | None
    effort: str = ""


def side_model(name: str, effort: str = "", session=None) -> SideModel:
    """Resolve `name` now, failing with a clear message rather than on first request.

    A bare name (no `provider:`) is tried under the provider of `session`, the
    session's model as a name or model object, before the usual inference;
    when neither works, the error lists what that provider does offer. See
    `pcode.models.qualify_model`.

    The settings are the ones the model would get as the conversation's model:
    its defaults plus its own saved /effort, or `effort` when one was asked
    for. None of the conversation model's settings carry over, since they
    belong to another model or provider.
    """
    from pcode.models import has_provider, qualify_model
    from pcode.teams import refuse_team

    # Every single-model choice comes through here: /btw, `$MODEL`, workers,
    # subagent_models, a local advisor.
    refuse_team(name)
    name = qualify_model(name, session)
    try:
        return _side_model(name, effort)
    except ValueError as error:
        if has_provider(name):
            raise
        offered = _offered_under(session)
        if not offered:
            raise
        raise ValueError(f"{str(error).rstrip('.')}. {offered}") from error


def _offered_under(session) -> str:
    """What a bare name could have been under the session's provider, or ""."""
    from pcode.models import provider_models, session_provider

    provider = session_provider(session)
    if not provider:
        return ""
    names = provider_models(provider)
    if not names:
        return ""
    return f"Models under {provider}: {', '.join(names)} (or pass provider:model)."


def _side_model(name: str, effort: str) -> SideModel:
    from pydantic_ai.exceptions import UserError
    from pydantic_ai.models import infer_model

    from pcode.accounts import parse_model_spec
    from pcode.auth import LoginError
    from pcode.fallback_chains import is_chain_spec
    from pcode.preferences import effort_for

    if is_chain_spec(name) or parse_model_spec(name).is_wildcard:
        try:
            resolved = build_failover_model(name, side=True)
        except (LoginError, UserError, ValueError, ImportError) as error:
            raise ValueError(f"Cannot use {name}: {error}") from error
        return SideModel(name, resolved, None, effort=effort)
    if runs_own_loop(name):
        from pcode.antigravity import own_loop_model

        try:
            # Its own `agy` session, never the conversation's.
            resolved = own_loop_model(name, side=True)
        except ValueError as error:
            raise ValueError(f"Cannot use {name}: {error}") from error
        from pcode.openai_region import track

        return SideModel(
            name,
            track(resolved),
            with_effort(name, resolved, model_settings(name), effort or effort_for(name)),
        )
    try:
        resolved = resolve_model(name)
        if isinstance(resolved, str):
            if name.startswith("anthropic:"):
                from pcode.models import anthropic_credential_hint

                raise ValueError(f"no Anthropic credentials. {anthropic_credential_hint()}")
            resolved = infer_model(resolved)
    except (LoginError, UserError, ValueError, ImportError) as error:
        raise ValueError(f"Cannot use {name}: {error}") from error
    from pcode.openai_region import track

    return SideModel(
        name,
        track(resolved),
        with_effort(name, resolved, model_settings(name), effort or effort_for(name)),
    )


def worker_model(name: str, session=None) -> SideModel:
    """`side_model`, for a model that runs a worker; `session` as there.

    An `antigravity:` worker gets a fresh isolated `agy` session per worker in
    `WorkspaceSubAgentToolset._run_delegation` so concurrent workers never share
    one process or deadlock the parent's session.
    """
    from pcode.models import has_provider

    try:
        return side_model(name, session=session)
    except ValueError as error:
        # The tool schema only lists examples. Offer the requested provider's
        # full menu on a failed explicit choice, not on every model request.
        if has_provider(name) and (offered := _offered_under(name)):
            raise ValueError(f"{str(error).rstrip('.')}. {offered}") from error
        raise


def subagent_menu(names: Sequence[str]) -> tuple[dict[str, ModelOption], list[str]]:
    """The `delegate_task` model menu for `names`, and why any name was left out.

    Each option is resolved as /btw resolves another model: on pcode's own
    logins, with that model's defaults and saved /effort. Omitting `model` in a
    delegation still runs the sub-agent on the session's model.
    """
    menu: dict[str, ModelOption] = {}
    problems: list[str] = []
    for name in names:
        try:
            chosen = worker_model(name)
        except ValueError as error:
            problems.append(str(error))
            continue
        menu[name] = ModelOption(chosen.model, settings=chosen.settings)
    return menu, problems


def with_effort(name: str, model, settings: dict | None, effort: str | None) -> dict | None:
    """`settings` with `effort` applied for `name` the way /effort applies it.

    `settings` itself is never mutated: it may be captured by a run in flight.
    """
    from types import SimpleNamespace

    from pcode.preferences import apply_effort

    holder = SimpleNamespace(model=model, model_settings=settings)
    apply_effort(holder, name, effort)
    return holder.model_settings


def _create_conductor_worker(
    capabilities: Sequence,
    extensions: Sequence,
) -> Agent:
    return Agent(
        name="worker",
        retries=tool_retries(),
        description=(
            "Read-only triage worker for inspecting session hosts, saved transcripts, "
            "workspace/task state, repositories, and logs in parallel; it has no "
            "file-editing tools and must not mutate sessions or files"
        ),
        capabilities=[*capabilities, *extensions],
    )


def create_conductor_capabilities(
    workspace: Path,
    extensions: Sequence = (),
    *,
    delegation: bool = True,
) -> CombinedCapability:
    """Compose the global Conductor agent: session/workspace management, read-only
    fan-out workers, opt-in single-operation diagnosis sub-agent, and the
    file/search/shell tools for investigation.

    It gets no coding guidance or repository context. Its instructions, not its
    tools, keep code changes, builds and tests in project sessions; the bundled
    sandbox extension applies the session's usual write policy and permission
    prompt when the sandbox is on.
    """
    workspace = workspace.resolve()
    _ensure_bundled_rg()
    output_limits = create_tool_output_limits()
    file_tools, shell = file_and_shell_tools(workspace)
    capabilities: list = [
        # Ahead of the tools, so a call in a deleted workspace stops first.
        WorkspaceGuard(workspace),
        # The file tools read and write through `ctx.workspace`.
        LocalWorkspace(workspace, authority=workspace_authority(workspace)),
        file_tools,
        shell,
        *withheld_notice(),
        *tool_call_repairs(),
        ClaudeWorkspace(workspace),
        ProviderCacheSettings(),
        output_limits,
        IdentifiedPlanning(),
        DelegationReporting(),
        ModelOutputLimits(),
        FirstEventTimeout(),
        StreamCoalescing(),
        ImageGate(),
        LoadBridgedCapabilities(),
        LoadedCapabilityDetails(),
        StringifiedArgs(),
        *turn_limits(),
        SecretRedaction(),
    ]
    if strict_tools := create_strict_tools():
        capabilities.append(strict_tools)
    if cache_notices := _cache_notices():
        capabilities.append(cache_notices)

    worker_capabilities = _worker_capabilities(capabilities)
    if not delegation:
        return CombinedCapability(worker_capabilities)

    models = subagent_menu(subagent_models())[0]
    from pcode.models import offered_models

    suggested_models = () if models else tuple(offered_models())
    # Keep ToolOutputLimits and ChildChannel (`ask_parent`) on the read-only triage
    # worker rather than shared across all Conductor sub-agents so the single-purpose
    # `operation` sub-agent has no extra tools or follow-up conversation channel.
    worker = _create_conductor_worker(
        [*worker_capabilities, replace(output_limits), ChildChannel()],
        extensions,
    )
    from pcode.operation_agent import (
        _ConductorOperationDelegation,
        _create_conductor_operation_worker,
    )

    operation = (
        None if remote_profile.active() is not None else _create_conductor_operation_worker()
    )
    shared = _conductor_delegation(
        workspace,
        worker,
        cache_notices,
        operation=operation,
        models=models,
        suggested_models=suggested_models,
    )
    operation_gate = [_ConductorOperationDelegation()] if operation is not None else []
    return CombinedCapability([*capabilities, shared, *operation_gate, BackgroundDelegation()])


def _conductor_delegation(
    workspace: Path,
    worker: Agent,
    cache_notices,
    *,
    operation: Agent | None = None,
    models: dict[str, ModelOption],
    suggested_models: tuple[str, ...],
) -> WorkspaceSubAgents:
    """Shared-mode delegation for Conductor: read-only triage worker + opt-in operation worker."""
    agents = [SubAgent(worker, usage_limits=SUBAGENT_USAGE_LIMITS)]
    if operation is not None:
        agents.append(SubAgent(operation, usage_limits=SUBAGENT_USAGE_LIMITS))
    return WorkspaceSubAgents(
        workspace=workspace,
        worker_factory=None,
        nested=False,
        agents=agents,
        agent_folders=None,
        models=models,
        suggested_models=suggested_models,
        event_stream_handler=stream_child_activity,
        contain_errors=True,
        shared_capabilities=[
            ClaudeWorkspace(workspace, fallback=True, keep_warm=False),
            ModelOutputLimits(),
            FirstEventTimeout(),
            StreamCoalescing(),
            ImageGate(),
            LoadBridgedCapabilities(),
            LoadedCapabilityDetails(),
            StringifiedArgs(),
            *([replace(cache_notices)] if cache_notices else []),
            ProviderCacheSettings(),
            SecretRedaction(),
            *turn_limits(),
        ],
    )


def create_agent(
    model: str,
    workspace: Path,
    extensions: Sequence = (),
    subagents: Sequence = (),
    advisor: AdvisorChoice | None = None,
    *,
    conductor_mode: bool = False,
) -> Agent:
    """Build the terminal's agent; `extensions` and `subagents` come from `pcode.ext`.

    `advisor` is the session's /advisor choice, read at each turn.
    When `conductor_mode=True`, builds the global Conductor: file, search and
    shell tools for investigation, but no coding guidance, repository context,
    or MCP tools; its instructions delegate real coding work to project sessions.
    """
    resolved = resolve_model(model)
    extras = []
    if advisor is not None:
        from pcode.advisor import advisor_capability

        extras.append(advisor_capability(advisor))
    # Allow the terminal to open so /login is reachable without credentials.
    defer_model_check = model.startswith("anthropic:") and isinstance(resolved, str)
    if conductor_mode:
        from pcode.conductor_tools import CONDUCTOR_INSTRUCTIONS

        agent = Agent(
            resolved,
            defer_model_check=defer_model_check,
            model_settings=model_settings(model),
            name="pcode-conductor",
            retries=tool_retries(),
            instructions=CONDUCTOR_INSTRUCTIONS,
            capabilities=[
                create_conductor_capabilities(workspace, extensions),
                *extensions,
                *extras,
            ],
        )
    else:
        agent = Agent(
            resolved,
            defer_model_check=defer_model_check,
            model_settings=model_settings(model),
            name="pcode",
            retries=tool_retries(),
            instructions=AGENT_INSTRUCTIONS,
            capabilities=[create_coder(workspace, subagents, extensions), *extensions, *extras],
        )
    from pcode.google_cloud_login import mark_google_cloud_adc_stamp

    mark_google_cloud_adc_stamp(agent.model)
    return agent
