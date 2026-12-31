"""Every private Pydantic AI, Harness and Anthropic SDK name pcode imports, in one place.

A release that moves or drops one fails here first, by name, rather than as
scattered behavior failures. Upgrading: fix what fails here, then run the suite.

The second half guards the quieter trap. A pcode subclass overriding an
upstream underscore method keeps working until a release removes or renames
that method; the override is then never called and nothing fails. So every
underscore method on a module-level subclass must override something, or be
listed below as pcode's own helper.

Not covered here: private attributes read off upstream objects (pinned beside
their use, as in `test_background_delegation.py`) and the classes `browser.py`
builds inside a function.
"""

import ast
import importlib
import inspect
import pkgutil
from pathlib import Path

import pytest

import pcode

UPSTREAM = ("pydantic_ai", "pydantic_ai_harness", "anthropic")

PRIVATE_IMPORTS = {
    ("anthropic._models", "construct_type"),
    ("pydantic_ai._agent_graph", "get_captured_run_messages"),
    ("pydantic_ai._run_context", "dispatch_event_stream"),
    ("pydantic_ai._run_context", "set_current_run_context"),
    ("pydantic_ai._utils", "PeekableAsyncStream"),
    ("pydantic_ai._utils", "aclose_all"),
    ("pydantic_ai.capabilities.combined", "_ctx_for_active_cap"),
    ("pydantic_ai.toolsets._deferred_capability_loader", "owned_toolsets"),
    (
        "pydantic_ai.toolsets._deferred_capability_loader",
        "resolve_loaded_capability_instructions",
    ),
    ("pydantic_ai_harness._background_completion", "make_background_result"),
    ("pydantic_ai_harness.background_tools._capability", "_Completion"),
    ("pydantic_ai_harness.background_tools._capability", "_format_background_failure"),
    ("pydantic_ai_harness.background_tools._capability", "_format_background_result"),
    ("pydantic_ai_harness.background_tools._capability", "_position_in_response"),
    ("pydantic_ai_harness.compaction._shared", "find_token_cutoff"),
    ("pydantic_ai_harness.compaction._shared", "safe_cutoff_from"),
    ("pydantic_ai_harness.file_system._content", "apply_replacements"),
    ("pydantic_ai_harness.playwright._toolset", "_without_credentials"),
    ("pydantic_ai_harness.repo_context._capability", "_UNLOADED_NOTE"),
    ("pydantic_ai_harness._workspace", "workspace_path"),
    ("pydantic_ai_harness.repo_context._capability", "_render_instruction_sections"),
    ("pydantic_ai_harness.repo_context._capability", "_render_loaded_items"),
    ("pydantic_ai_harness.repo_context._capability", "_resolve_symlink_roots"),
    ("pydantic_ai_harness.repo_context._inventory", "scan_assets"),
    ("pydantic_ai_harness.repo_context._loader", "ContextFile"),
    ("pydantic_ai_harness.repo_context._loader", "context_file_label"),
    ("pydantic_ai_harness.repo_context._loader", "LoadedContextFile"),
    ("pydantic_ai_harness.repo_context._loader", "discover_autoload_files"),
    ("pydantic_ai_harness.repo_context._loader", "find_root"),
    ("pydantic_ai_harness.shell._policy", "recoverable"),
    ("pydantic_ai_harness.sub_agents._toolset", "_Ended"),
    ("pydantic_ai_harness.sub_agents._toolset", "at_max_depth"),
}

# Underscore methods pcode adds on its subclasses of upstream classes; anything
# else with a leading underscore there must override an upstream method.
OWN_HELPERS = {
    "pcode.teams.NestedPolicyGuard": {
        "_child_guard",
        "_run_slots",
        "_slots",
        "_spent",
        "_sync_nested",
    },
    "pcode.teams.TeamCapability": {"_fallback_slots", "_policy", "_slots"},
    "pcode.agent.SandboxFileGuard": {"_active_workspace"},
    "pcode.mcp_live.LiveServers": {"_proxy", "_sync"},
    "pcode.mcp_live.ServerTools": {"_connects", "_gave_up", "_give_up"},
    "pcode.antigravity.AcpModel": {
        "_apply_effort",
        "_arm_expiry",
        "_arm_main_expiry",
        "_check_idle",
        "_compact",
        "_detach_idle",
        "_detach_session",
        "_drain_wake",
        "_drop",
        "_flush_idle",
        "_flush_wake_as_notes",
        "_history_matches_session",
        "_idle_update",
        "_prepare",
        "_ready",
        "_retire_idle",
        "_settle",
        "_show",
        "_still_needed",
        "_sync_thought_config",
        "_tell_trimmed",
        "_title_update",
        "_usage_update",
    },
    "pcode.antigravity.AcpStream": {
        "_awaits_report",
        "_background_running",
        "_cancel",
        "_events",
        "_finish",
        "_flush_all_steers",
        "_flush_pending_banner",
        "_has_blocking_tools",
        "_has_outliving_tools",
        "_has_running_tools",
        "_map",
        "_mark_active_tools_backgrounded",
        "_run_commits",
        "_send_prompt",
        "_should_hold",
        "_stage_pending_steers",
        "_steer",
        "_steer_blocks",
        "_tool",
        "_vendor",
    },
    "pcode.background_delegation.BackgroundDelegation": {
        "_arrived",
        "_deliver",
        "_drain_while_waiting",
        "_ending",
        "_interleave_buffered",
        "_live",
        "_node",
        "_outcomes",
        "_run_with_children",
        "_send",
        "_task_group",
        "_wait_step",
    },
    "pcode.antigravity_tools.LoadBridgedCapabilities": {"_load"},
    "pcode.claude_sdk.model.ClaudeModel": {"_lineage"},
    "pcode.compaction._Metered": {"_bill"},
    "pcode.fallback_chains.FailoverModel": {
        "_candidate_entries",
        "_match_candidate",
        "_notify_selected",
        "_unique_inner_models",
    },
    "pcode.filesystem.DisplayFileSystemToolset": {
        "_display_path",
        "_emit_change",
        "_recorded",
        "_take",
    },
    "pcode.images._ResendWithoutImages": {"_keys", "_report", "_send"},
    "pcode.isolated_delegation.WorkspaceSubAgentToolset": {
        "_add_model",
        "_answer_worker",
        "_continue_on",
        "_delegate",
        "_isolated",
        "_message_worker",
        "_stop_worker",
    },
    "pcode.llm_proxy.ChatGPTProvider": {"_new_http_client", "_create_http_client"},
    "pcode.pcode_docs.PcodeDocs": {"_index"},
    "pcode.repo_context.AutomaticRepoContext": {
        "_inventory_context",
        "_load_inventory",
        "_on_search",
        "_remember_labels",
    },
    "pcode.shell_tools.JobShellToolset": {
        "_compile",
        "_directory",
        "_emit_finished",
        "_handle",
        "_has_bot",
        "_loaded",
        "_permitted",
        "_require",
        "_result",
        "_running",
        "_wait",
        "_wait_seconds",
        "_with_bot",
    },
    "pcode.workspace.WorkspaceGuard": {"_recover", "_recovery", "_tell"},
    "pcode.workspace_filesystem.WorkspaceFileSystem": {"_toolset_type"},
}
# Python's and Pydantic AI's own bookkeeping, not methods anyone overrides.
IGNORED = {"_abc_impl", "_is_protocol", "_registered_kind"}


def _private_imports() -> set[tuple[str, str]]:
    """(module, name) for each import in src/pcode of a private upstream module or name."""
    found = set()
    for path in Path(pcode.__file__).parent.rglob("*.py"):
        for node in ast.walk(ast.parse(path.read_text())):
            if not isinstance(node, ast.ImportFrom) or not node.module:
                continue
            if node.module.split(".")[0] not in UPSTREAM:
                continue
            private_module = any(part.startswith("_") for part in node.module.split("."))
            for alias in node.names:
                if private_module or alias.name.startswith("_"):
                    found.add((node.module, alias.name))
    return found


def test_the_private_import_list_is_complete():
    assert _private_imports() == PRIVATE_IMPORTS


@pytest.mark.parametrize("module, name", sorted(PRIVATE_IMPORTS))
def test_each_private_name_still_exists(module, name):
    assert hasattr(importlib.import_module(module), name)


def _upstream_subclasses():
    for info in pkgutil.walk_packages(pcode.__path__, "pcode."):
        module = importlib.import_module(info.name)
        for name, cls in vars(module).items():
            if not inspect.isclass(cls) or cls.__module__ != module.__name__:
                continue
            if any(base.__module__.split(".")[0] in UPSTREAM for base in cls.__mro__[1:]):
                yield f"{cls.__module__}.{name}", cls


def test_every_private_method_overrides_upstream_or_is_a_listed_helper():
    own = {}
    for qualname, cls in _upstream_subclasses():
        added = {
            attr
            for attr in vars(cls)
            if attr.startswith("_")
            and not attr.startswith("__")
            and attr not in IGNORED
            and not any(hasattr(base, attr) for base in cls.__mro__[1:])
        }
        if added:
            own[qualname] = added
    assert own == OWN_HELPERS
