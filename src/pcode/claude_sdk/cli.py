"""The `claude` CLI binary pcode runs, and the environment it runs with."""

import sys
from pathlib import Path

# The child inherits pcode's environment. An empty value is unset to the CLI
# (verified: requests then bill the subscription), so neither pcode's own
# Anthropic key, token or endpoint nor a cloud route exported for other Claude
# Code use can silently redirect or bill a `claude:` request.
LOGIN_ENV = {
    "ANTHROPIC_API_KEY": "",
    "ANTHROPIC_AUTH_TOKEN": "",
    "ANTHROPIC_BASE_URL": "",
    "CLAUDE_CODE_USE_BEDROCK": "",
    "CLAUDE_CODE_USE_VERTEX": "",
    "CLAUDE_CODE_USE_FOUNDRY": "",
    "CLAUDE_CODE_USE_GATEWAY": "",
    "CLAUDE_CODE_USE_MANTLE": "",
    "CLAUDE_CODE_USE_ANTHROPIC_AWS": "",
    "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD": "",
}
_RUNTIME_ENV = {
    # pcode owns retries (visible in the UI), compaction and tool deferral. A
    # transcript the CLI compacted itself would no longer match pcode's history.
    "CLAUDE_CODE_MAX_RETRIES": "0",
    "DISABLE_AUTO_COMPACT": "1",
    "DISABLE_COMPACT": "1",
    "ENABLE_TOOL_SEARCH": "false",
    # pcode already bounds tool output; never let the CLI truncate it again.
    "MAX_MCP_OUTPUT_TOKENS": "1000000",
    # A subscription login defaults to 1-hour cache writes (2x input, against
    # 1.25x). pcode's tool loops send requests well inside five minutes, so the
    # hour rarely pays off (dev/anthropic-providers.md). This variable wins
    # over ENABLE_PROMPT_CACHING_1H; only FORCE_PROMPT_CACHING_5M outranks it.
    "CLAUDE_CODE_PROMPT_CACHE_TTL": "5m",
    # A parked handler lasts as long as the tool runs, delegations included.
    "MCP_TOOL_TIMEOUT": str(7 * 24 * 3600 * 1000),
    # A resumed or forked transcript otherwise keeps the system prompt it was
    # first recorded with (its `prompt_snapshot`), ignoring the one pcode passes:
    # an /advisor, plan mode or extension change would never reach the model.
    # The CLI re-renders only when the prompt differs, so an unchanged fork stays warm.
    "CLAUDE_CODE_HOST_PROMPT_SUPERSEDES_RECORD": "1",
    "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
    "DISABLE_AUTOUPDATER": "1",
}


def auth_env(cli_auth: bool) -> dict[str, str]:
    """Overrides only. Let the CLI inherit secrets rather than copying them into options."""
    return {} if cli_auth else LOGIN_ENV


def cli_env(cli_auth: bool) -> dict[str, str]:
    return {**auth_env(cli_auth), **_RUNTIME_ENV}


def cli_path() -> str | None:
    """The CLI the SDK runs: its bundled binary, else `claude` on PATH."""
    import importlib.util
    import shutil

    name = "claude.exe" if sys.platform == "win32" else "claude"
    # Located, not imported: the SDK pulls in the whole MCP stack.
    spec = importlib.util.find_spec("claude_agent_sdk")
    if spec and spec.origin:
        bundled = Path(spec.origin).parent / "_bundled" / name
        if bundled.is_file():
            return str(bundled)
    return shutil.which("claude")
