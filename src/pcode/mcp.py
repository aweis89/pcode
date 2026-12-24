"""Explicit, conversation-scoped MCP activation; configuration alone does nothing."""

import asyncio
import contextlib
import functools
import json
import logging
import os
import re
import sys
from collections.abc import Awaitable, Callable
from contextlib import AsyncExitStack
from dataclasses import replace
from pathlib import Path
from typing import Any, Literal
from urllib.parse import urlsplit

from pydantic import BaseModel, ConfigDict, ValidationError, model_validator

from pcode.preferences import preferences_path

_NAME = re.compile(r"[A-Za-z][A-Za-z0-9_-]{0,31}\Z")
_ENV = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}")
# Packages whose exceptions mean the OAuth flow itself failed.
OAUTH_PACKAGES = ("mcp.client.auth", "fastmcp.client.auth", "pcode.mcp_oauth")
STDIO_INIT_TIMEOUT = 30.0  # seconds from launch until the server answers its handshake


class MCPConnectError(RuntimeError):
    """An enabled server failed to connect: names it, with the HTTP status if any.

    The message holds only fixed text, the server name, and the config path,
    never anything the server sent, so it is safe to show as-is.
    """

    def __init__(self, server: str, message: str):
        super().__init__(message)
        self.server = server


def mcp_transport(toolset: Any) -> Any:
    """The client transport of the MCPToolset inside our prefix/defer wrappers."""
    while (wrapped := getattr(toolset, "wrapped", None)) is not None:
        toolset = wrapped
    return getattr(getattr(toolset, "client", None), "transport", None)


def _without_deferred_loading(toolset: Any) -> Any | None:
    """Rebuild a toolset without its deferred-loading layer, or `None` if it has none.

    Only the wrappers are rebuilt: the `MCPToolset` itself (with its client, its
    OAuth object and whatever tokens it already holds) is the same instance, so
    dropping deferral costs neither a reconnection nor a second sign-in.
    """
    from pydantic_ai.toolsets.deferred_loading import DeferredLoadingToolset

    if isinstance(toolset, DeferredLoadingToolset):
        return toolset.wrapped
    wrapped = getattr(toolset, "wrapped", None)
    if wrapped is None:
        return None
    inner = _without_deferred_loading(wrapped)
    return None if inner is None else replace(toolset, wrapped=inner)


def _is_deferred(toolset: Any) -> bool:
    """Whether `toolset` has a `DeferredLoadingToolset` layer (i.e. not `direct: true`)."""
    from pydantic_ai.toolsets.deferred_loading import DeferredLoadingToolset

    current = toolset
    while current is not None:
        if isinstance(current, DeferredLoadingToolset):
            return True
        current = getattr(current, "wrapped", None)
    return False


def _mcp_toolset(toolset: Any) -> Any | None:
    """The inner `MCPToolset` (carrying `list_tools` and `tool_for_tool_def`), if any."""
    current = toolset
    while current is not None:
        if callable(getattr(current, "list_tools", None)) and callable(
            getattr(current, "tool_for_tool_def", None)
        ):
            return current
        current = getattr(current, "wrapped", None)
    return None


def _is_stdio(toolset: Any) -> bool:
    """Whether `toolset` is a configured stdio server (a subprocess the session holds)."""
    config = _server_config(toolset)
    return config is not None and bool(config.command)


def _stdio_dead(toolset: Any) -> bool:
    """Whether an entered stdio server's subprocess or client session has ended.

    Reads FastMCP's private state, as its own reconnect check does; anything
    missing reads as alive so an API change costs a reconnect path, not a server.
    """
    transport = mcp_transport(toolset)
    connect_task = getattr(transport, "_connect_task", False)
    if connect_task is None or (connect_task and connect_task.done()):
        return True
    is_dead = getattr(transport, "_is_session_dead", None)
    if callable(is_dead) and is_dead():
        return True
    client = getattr(_mcp_toolset(toolset), "client", None)
    session_task = getattr(getattr(client, "_session_state", None), "session_task", None)
    return session_task is not None and session_task.done()


def _no_run_context():
    """Clear Pydantic AI's ambient run context while a held server connects.

    The connection's background tasks snapshot the context they start in, so
    a connection outliving its turn would otherwise pin that run's agent and
    messages until the server stops.
    """
    try:
        from pydantic_ai._run_context import set_current_run_context
    except ImportError:
        return contextlib.nullcontext()
    return set_current_run_context(None)


def _forget_entering_task(toolset: Any) -> None:
    """Drop FastMCP's record of the task that entered a held server.

    FastMCP files each hold under the entering task until that task's own
    exit; a held server is exited by another task, so the finished run task
    (and the context it keeps) would stay referenced until the next connect.
    Exiting from another task without the record still releases the hold.
    The connect itself must stay in the caller's task: the turn's anyio cancel
    scope keeps cancelling it, whereas a single cancel of a separate task can be
    swallowed partway through FastMCP's connect.
    """
    client = getattr(_mcp_toolset(toolset), "client", None)
    holds = getattr(client, "_context_session_tasks", None)
    if isinstance(holds, dict):
        holds.pop(asyncio.current_task(), None)


async def _exit_quietly(name: str, toolset: Any) -> None:
    try:
        await toolset.__aexit__(None, None, None)
    except Exception:
        logging.getLogger(__name__).debug("MCP server %r failed to disconnect", name, exc_info=True)


def _is_mcp_server(toolset: Any) -> bool:
    """Whether `toolset` wraps a real `MCPToolset` (supports lazy connect and catalog cache)."""
    return _mcp_toolset(toolset) is not None


def _toolset_prefix(toolset: Any) -> str | None:
    """The `PrefixedToolset.prefix` in `toolset`'s wrapper chain, if any."""
    current = toolset
    while current is not None:
        prefix = getattr(current, "prefix", None)
        if isinstance(prefix, str) and prefix:
            return prefix
        current = getattr(current, "wrapped", None)
    return None


def _raw_toolset(toolset: Any) -> Any:
    """Unwrap outer `PrefixedToolset` and `DeferredLoadingToolset` layers, keeping `NamedServer`."""
    from pydantic_ai.toolsets.deferred_loading import DeferredLoadingToolset
    from pydantic_ai.toolsets.prefixed import PrefixedToolset

    current = toolset
    while isinstance(current, (PrefixedToolset, DeferredLoadingToolset)):
        current = current.wrapped
    return current


def has_proxied_servers(servers: dict[str, Any] | None = None) -> bool:
    """Whether `mcp.json` configures any server that is not `direct: true`."""
    if servers is None:
        try:
            servers = configured_servers()
        except ValueError:
            return False
    return any(isinstance(raw, dict) and raw.get("direct") is not True for raw in servers.values())


def config_path() -> Path:
    override = os.environ.get("PCODE_MCP_CONFIG", "").strip()
    return Path(override).expanduser() if override else preferences_path().with_name("mcp.json")


CREDENTIALS_ENV = "PCODE_MCP_CREDENTIALS_FILE"


def credentials_path() -> Path:
    """Saved OAuth sign-ins: the active profile's file, else the shared one.

    Profiles set `PCODE_MCP_CREDENTIALS_FILE`, so a work and a personal profile
    can each be signed in to the same server URL as a different account.
    """
    override = os.environ.get(CREDENTIALS_ENV, "").strip()
    if override:
        return Path(override).expanduser()
    return preferences_path().with_name("mcp-credentials.json")


def configured_servers() -> dict[str, Any]:
    """Read names without importing MCP, expanding secrets, or starting servers."""
    path = config_path()
    try:
        data = json.loads(path.read_text())
    except FileNotFoundError:
        if not os.environ.get("PCODE_MCP_CONFIG", "").strip():
            return {}
        raise ValueError(f"MCP configuration not found: {path}") from None
    except OSError, ValueError:
        raise ValueError(f"Cannot read MCP configuration: {path} (expected JSON)") from None
    return _servers(data)


def _servers(data: Any) -> dict[str, Any]:
    if not isinstance(data, dict) or not isinstance(data.get("mcpServers"), dict):
        raise ValueError("MCP configuration must contain an mcpServers object.")
    servers = data["mcpServers"]
    if any(not _NAME.fullmatch(name) for name in servers):
        raise ValueError(
            "MCP server names must start with a letter and contain only letters, digits, "
            "underscores or hyphens (up to 32 characters)."
        )
    return servers


def active_profile_id() -> str:
    from pcode.profiles import active_profile_id

    return active_profile_id()


def _is_default_profile(profile_id: str) -> bool:
    from pcode.profiles import DEFAULT_PROFILE_ID

    return profile_id.strip().upper() == DEFAULT_PROFILE_ID


def profile_defaults_path(profile_id: str) -> Path:
    from pcode.profiles import profile_dir

    return profile_dir(profile_id) / "mcp-defaults.json"


def profile_defaults(profile_id: str, *, strict: bool = False) -> dict[str, bool]:
    """A non-default profile's own on/off choices, overriding `"enabled"` in mcp.json.

    Server definitions are shared by every profile; which ones start on is not.
    The Default profile has no overrides: mcp.json's `"enabled"` is its choice.
    `strict` (for writers) raises on an unreadable file rather than dropping it.
    """
    if _is_default_profile(profile_id):
        return {}
    file = profile_defaults_path(profile_id)
    try:
        data = json.loads(file.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    except OSError, ValueError:
        if strict:
            raise ValueError(f"Cannot read {file}; fix or remove it first.") from None
        return {}
    servers = data.get("servers") if isinstance(data, dict) else None
    if not isinstance(servers, dict):
        if strict:
            raise ValueError(f"Unexpected contents in {file}; fix or remove it first.")
        return {}
    return {
        name: value
        for name, value in servers.items()
        if isinstance(name, str) and isinstance(value, bool)
    }


def default_state(
    raw: Any, name: str, overrides: dict[str, bool]
) -> tuple[bool, Literal["global", "profile"]]:
    """Whether a server starts on in a conversation, and who decided it."""
    if name in overrides:
        return overrides[name], "profile"
    return isinstance(raw, dict) and raw.get("enabled") is True, "global"


def default_servers(profile_id: str | None = None) -> list[str]:
    """Servers that start on for the profile, without validating or expanding the rest."""
    overrides = profile_defaults(profile_id or active_profile_id())
    return sorted(
        name for name, raw in configured_servers().items() if default_state(raw, name, overrides)[0]
    )


def save_profile_default(profile_id: str, name: str, enabled: bool | None) -> None:
    """Set a non-default profile's override for `name`; `None` inherits mcp.json again."""
    from filelock import FileLock

    from pcode.preferences import write_json
    from pcode.profiles import ensure_private_dir

    if name not in configured_servers():
        raise ValueError(f"Unknown MCP server '{name}'. Use /mcp list.")
    path = profile_defaults_path(profile_id)
    ensure_private_dir(path.parent)
    with FileLock(str(path) + ".lock", timeout=5):
        servers = profile_defaults(profile_id, strict=True)
        if enabled is None:
            servers.pop(name, None)
        else:
            servers[name] = enabled
        write_json(path, {"servers": dict(sorted(servers.items()))})


def save_default(name: str, enabled: bool, profile_id: str | None = None) -> Path:
    """Make `name` start on or off for the profile; returns the file that changed.

    For a non-default profile this is the profile's override. For Default it sets
    or clears the server's `"enabled": true` in mcp.json, leaving the rest of the
    file as is; off is the default, so turning one off drops the key.
    """
    profile_id = profile_id or active_profile_id()
    if not _is_default_profile(profile_id):
        save_profile_default(profile_id, name, enabled)
        return profile_defaults_path(profile_id)
    with _editing_config() as data:
        server = data["mcpServers"].get(name)
        if not isinstance(server, dict):
            raise ValueError(f"Unknown MCP server '{name}'. Use /mcp list.")
        if enabled:
            server["enabled"] = True
        else:
            server.pop("enabled", None)
    return config_path()


class _editing_config:
    """Read, change and rewrite mcp.json under its lock, through any symlink."""

    def __enter__(self) -> dict:
        from filelock import FileLock

        # Write through a symlink (a dotfile-managed config) rather than replacing it.
        self.path = config_path().resolve()
        self.lock = FileLock(str(self.path) + ".lock", timeout=5)
        self.lock.acquire()
        try:
            try:
                self.data = json.loads(self.path.read_text())
            except FileNotFoundError:
                self.data = {"mcpServers": {}}
            except OSError, ValueError:
                raise ValueError(
                    f"Cannot read MCP configuration: {self.path} (expected JSON)"
                ) from None
            _servers(self.data)
        except BaseException:
            self.lock.release()
            raise
        return self.data

    def __exit__(self, kind, error, traceback) -> None:
        from pcode.preferences import write_json

        try:
            if kind is None:
                self.path.parent.mkdir(parents=True, exist_ok=True)
                write_json(self.path, self.data)
        finally:
            self.lock.release()


def add_server(
    name: str,
    url: str,
    *,
    oauth: bool = False,
    client_id: str | None = None,
    client_secret_var: str | None = None,
    description: str | None = None,
) -> None:
    """Add a remote server to mcp.json, validated the way `/mcp enable` validates it.

    A client secret is never written: `client_secret_var` names an environment
    variable (a profile secret, say) that mcp.json refers to as `${VAR}`.
    """
    if not _NAME.fullmatch(name):
        raise ValueError(
            "MCP server names must start with a letter and contain only letters, digits, "
            "underscores or hyphens (up to 32 characters)."
        )
    entry: dict[str, Any] = {"url": url.strip()}
    if oauth:
        entry["auth"] = "oauth"
    if client_id:
        entry["client_id"] = client_id.strip()
    if client_secret_var:
        from pcode.profile_secrets import NAME as ENV_NAME

        if not ENV_NAME.fullmatch(client_secret_var):
            raise ValueError("The client secret variable must be an environment variable name.")
        entry["client_secret"] = f"${{{client_secret_var}}}"
    if description and description.strip():
        entry["description"] = " ".join(description.split())
    try:
        # Unexpanded: a `${VAR}` secret need not be set to add the server.
        ServerConfig.model_validate(entry)
    except ValidationError:
        raise ValueError(
            "Invalid MCP server: give an http(s) URL; a client ID needs OAuth, and a "
            "client secret needs a client ID."
        ) from None
    with _editing_config() as data:
        if name in data["mcpServers"]:
            raise ValueError(f"An MCP server named '{name}' already exists.")
        data["mcpServers"][name] = entry


def remove_server(name: str) -> None:
    with _editing_config() as data:
        if data["mcpServers"].pop(name, None) is None:
            raise ValueError(f"Unknown MCP server '{name}'.")


def _expand(value: Any) -> Any:
    if isinstance(value, str):

        def replace(match: re.Match) -> str:
            name, default = match.groups()
            if name in os.environ:
                return os.environ[name]
            if default is not None:
                return default
            raise ValueError(f"Missing MCP environment variable: {name}")

        return _ENV.sub(replace, value)
    if isinstance(value, list):
        return [_expand(item) for item in value]
    if isinstance(value, dict):
        return {key: _expand(item) for key, item in value.items()}
    return value


class ServerConfig(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)

    command: str | None = None
    args: list[str] | None = None
    env: dict[str, str] | None = None
    cwd: str | None = None
    url: str | None = None
    headers: dict[str, str] | None = None
    auth: Literal["oauth"] | None = None
    # A client created with the provider ahead of time, for services without
    # dynamic client registration (Google's MCP servers, for one).
    client_id: str | None = None
    client_secret: str | None = None
    # Enable at startup, /new, and resume instead of waiting for /mcp enable.
    enabled: bool = False
    # Unset means deferred (default): native tool search on providers with wire
    # deferral, or `mcp_search` + `mcp_call` proxy on providers without it.
    # `true` always sends top-level tools up front; `false` explicitly defers.
    direct: bool | None = None
    # Off by default: confining stdio MCP servers in the repo Seatbelt/bwrap
    # profile breaks many servers (databases, Playwright, notes). Set true to
    # launch this stdio subprocess through `sandbox.command_prefix()`.
    sandbox: bool = False
    # What the server is for, shown to the model beside its name in the list of
    # enabled servers. Only worth setting when the name does not already say it.
    description: str | None = None

    @model_validator(mode="after")
    def transport(self):
        if bool(self.command) == bool(self.url):
            raise ValueError("Specify exactly one of command or url.")
        if self.client_secret is not None and self.client_id is None:
            raise ValueError("client_secret needs client_id.")
        if self.client_id is not None and (self.auth != "oauth" or not self.client_id.strip()):
            raise ValueError('client_id needs auth: "oauth".')
        if self.command:
            if not self.command.strip() or any(
                item is not None
                for item in (self.headers, self.auth, self.client_id, self.client_secret)
            ):
                raise ValueError("Invalid stdio options.")
            return self
        if self.sandbox or any(
            item is not None for item in (self.command, self.args, self.env, self.cwd)
        ):
            raise ValueError("Invalid HTTP options.")
        parsed = urlsplit(self.url)
        if parsed.scheme not in {"http", "https"} or not parsed.hostname:
            raise ValueError("Expected an HTTP(S) URL.")
        if self.auth and any(key.lower() == "authorization" for key in self.headers or {}):
            raise ValueError("OAuth cannot be combined with an Authorization header.")
        return self


def _config(name: str, raw: Any) -> ServerConfig:
    try:
        return ServerConfig.model_validate(_expand(raw))
    except ValidationError:
        # Pydantic errors include input values: never print credentials from config.
        raise ValueError(
            f"Invalid MCP server '{name}'. Use command/args/env/cwd (optional sandbox: true) "
            "for stdio or url/headers "
            'for HTTP (optional auth: "oauth" with client_id/client_secret, enabled: true, '
            "direct: true, description); "
            "other fields are not supported."
        ) from None


def _connect_failure(
    server: str, config: ServerConfig, status: int | None, oauth_challenge: bool, error: Exception
) -> str:
    if status is None:
        return f"MCP server '{server}' failed to connect ({type(error).__name__})."
    from http import HTTPStatus

    try:
        reason = f" {HTTPStatus(status).phrase}"
    except ValueError:
        reason = ""
    # A config edit reaches a server only when it is enabled again.
    entry = f"its entry in {config_path()}"
    then = f", then run `/mcp disable {server}` and `/mcp enable {server}`"
    authorization = any(key.lower() == "authorization" for key in config.headers or {})
    if status in (401, 403):
        if config.auth == "oauth":
            hint = f"Sign in again: `/mcp logout {server}`, then `/mcp enable {server}`."
        elif oauth_challenge and not authorization:
            hint = f'It offers OAuth sign-in: add "auth": "oauth" to {entry}{then}.'
        elif config.headers:
            hint = f"Check the credentials in the headers of {entry}{then}."
        else:
            hint = f"It needs credentials: add an Authorization header to {entry}{then}."
    elif status == 404:
        hint = f"Check the url in {entry}{then}."
    elif status >= 500:
        hint = "The server itself failed; try again later."
    else:
        hint = ""
    return f"MCP server '{server}' failed to connect: HTTP {status}{reason}. {hint}".strip()


@functools.cache
def _recording_transport() -> type:
    """A streamable HTTP transport that keeps its endpoint's last HTTP error.

    The MCP SDK reduces any failed response but a 404 to a bare `MCPError`
    ("Server returned an error response"), dropping the status. FastMCP
    registers `_capture_session_id` as a response hook on every client it
    builds, whatever the factory, so extending it sees each response.
    """
    import httpx2
    from fastmcp.client.transports import StreamableHttpTransport

    class RecordingTransport(StreamableHttpTransport):
        failed_status: int | None = None
        oauth_challenge = False

        async def _capture_session_id(self, response: httpx2.Response) -> None:
            await super()._capture_session_id(response)
            request = response.request
            # The OAuth flow's discovery, registration, and token requests travel
            # the same client; only MCP messages to the endpoint itself count.
            if request.method != "POST" or request.url != httpx2.URL(self.url):
                return
            failed = response.status_code >= 400
            self.failed_status = response.status_code if failed else None
            challenge = response.headers.get("www-authenticate", "") if failed else ""
            self.oauth_challenge = "resource_metadata=" in challenge

    return RecordingTransport


@functools.cache
def _named_toolset() -> type:
    from dataclasses import dataclass

    from pydantic_ai.toolsets import WrapperToolset

    @dataclass
    class NamedServer(WrapperToolset):
        """Says which server failed to connect; the SDK's errors never do."""

        server: str = ""
        config: ServerConfig | None = None
        raw_entry: dict[str, Any] | None = None
        confirmation: Any = None

        async def __aenter__(self):
            transport = mcp_transport(self.wrapped)
            if hasattr(transport, "failed_status"):
                transport.failed_status = None
            if self.config is not None and self.config.command:
                transport.log_file = _prepare_log(stderr_log_path(self.server))
            try:
                return await super().__aenter__()
            except Exception as error:
                status = getattr(transport, "failed_status", None)
                # An OAuth failure has its own cause; the endpoint's 401 is just
                # the challenge that started the flow.
                if auth_failure(error) is not None:
                    status = None
                challenge = getattr(transport, "oauth_challenge", False)
                message = _connect_failure(self.server, self.config, status, challenge, error)
                log = getattr(transport, "log_file", None)
                if isinstance(log, Path) and log != Path(os.devnull):
                    message += f" Its output is in {log}."
                raise MCPConnectError(self.server, message) from error

        async def call_tool(self, name, tool_args, ctx, tool):
            from pydantic_ai.exceptions import ModelRetry

            auth = getattr(mcp_transport(self.wrapped), "auth", None)
            outcomes = None
            try:
                async with (
                    self.confirmation.calling() if self.confirmation else contextlib.nullcontext()
                ) as outcomes:
                    result = await super().call_tool(name, tool_args, ctx, tool)
            except ModelRetry as error:
                if outcomes:
                    # An isError response after elicitation isn't permission to retry.
                    result = {"error": error.message}
                else:
                    # Surface a failed sign-in rather than retrying a closed session.
                    # `IsolatedServer` turns it into this one call's failure.
                    failure = getattr(auth, "failure", None)
                    if failure is None or auth_failure(failure) is None:
                        raise
                    raise failure from error
            else:
                if not outcomes:
                    return result
                if not outcomes.blocked and not (isinstance(result, dict) and "error" in result):
                    return result
            # Some servers describe every cancellation as a user decline.
            return {
                "pcode_confirmation": outcomes,
                "instruction": "Do not retry this action.",
                "server_result": result,
            }

    return NamedServer


STDERR_LOG_MAX_BYTES = 1_000_000
"""Past this size a server's log is renamed to `<name>.log.1`, replacing the previous one."""


def stderr_log_path(name: str) -> Path:
    """Where a stdio server's stderr goes, beside the library log."""
    from pcode.library_log import library_log_path

    return library_log_path().with_name("mcp") / f"{name}.log"


def _prepare_log(path: Path) -> Path:
    """Bound the log and mark this connect in it; the file to hand FastMCP.

    Sessions share the file, so each attempt starts with a stamped line. When it
    cannot be written, stderr is discarded rather than failing the server.
    """
    from datetime import datetime

    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.exists() and path.stat().st_size > STDERR_LOG_MAX_BYTES:
            path.replace(path.with_name(f"{path.name}.1"))
        with path.open("a", encoding="utf-8") as log:
            log.write(f"--- {datetime.now().isoformat(timespec='seconds')} pid {os.getpid()}\n")
    except OSError:
        return Path(os.devnull)
    return path


def _server_config(toolset: Any) -> ServerConfig | None:
    """The validated `ServerConfig` inside our prefix/defer/NamedServer wrappers."""
    current = toolset
    while current is not None:
        config = getattr(current, "config", None)
        if isinstance(config, ServerConfig):
            return config
        current = getattr(current, "wrapped", None)
    return None


def _server_raw_entry(toolset: Any) -> dict[str, Any] | None:
    """The unexpanded `mcp.json` entry captured on `NamedServer`, if any."""
    current = toolset
    while current is not None:
        raw_entry = getattr(current, "raw_entry", None)
        if isinstance(raw_entry, dict):
            return raw_entry
        current = getattr(current, "wrapped", None)
    return None


def unsandboxed_stdio_servers(mcp_state: "MCPState | None" = None) -> list[str]:
    """Enabled stdio MCP server names that run outside the OS sandbox.

    When `mcp_state` is given, inspects the session's live enabled servers;
    otherwise falls back to `"enabled": true` stdio entries in `mcp.json`.
    """
    if mcp_state is not None:
        return mcp_state.unsandboxed_stdio_servers()
    try:
        servers = configured_servers()
        defaults = set(default_servers())
    except ValueError:
        return []
    return sorted(
        name
        for name, raw in servers.items()
        if isinstance(raw, dict)
        and name in defaults
        and isinstance(raw.get("command"), str)
        and raw.get("command").strip()
        and raw.get("sandbox") is not True
    )


def build_toolset(name: str, raw: Any, *, interactive: bool = True, workspace: Path | None = None):
    """Construct only the selected server. Connections are owned by each agent run.

    A non-interactive OAuth server may use stored tokens and refresh them, but
    fails with SignInRequired rather than opening a browser.
    """
    config = _config(name, raw)
    from fastmcp.client.transports import StdioTransport
    from pydantic_ai.mcp import MCPToolset

    command = config.command
    args = list(config.args or [])
    if config.command and config.sandbox:
        from pcode import sandbox

        if sandbox.backend() is None:
            raise ValueError(
                f"MCP server '{name}' has sandbox: true, but no OS sandbox is available "
                "(sandbox-exec on macOS, bwrap on Linux)."
            )
        target_workspace = (
            workspace
            if workspace is not None
            else (Path(config.cwd).expanduser() if config.cwd else Path.cwd())
        )
        policy = sandbox.current_policy(target_workspace)
        prefix = sandbox.command_prefix(policy)
        command = prefix[0]
        args = [*prefix[1:], config.command, *args]

    try:
        if config.command:
            transport = StdioTransport(
                command=command,
                args=args,
                env=config.env,
                cwd=config.cwd,
                # FastMCP otherwise keeps subprocesses alive after toolset exit.
                keep_alive=False,
                # The default is sys.stderr: the terminal the UI is drawing on.
                log_file=stderr_log_path(name),
            )
            # FastMCP's five-second handshake deadline counts the server's own
            # startup, which a `uvx`/`npx` launch beside other servers can exceed.
            toolset = MCPToolset(transport, id=name, init_timeout=STDIO_INIT_TIMEOUT)
        else:
            # FastMCP owns PKCE, browser sign-in, and refresh; pcode owns the socket
            # and the credential file (see mcp_oauth).
            from pcode.mcp_oauth import LoopbackOAuth

            auth = (
                LoopbackOAuth(
                    interactive=interactive,
                    client_id=config.client_id,
                    client_secret=config.client_secret,
                )
                if config.auth == "oauth"
                else None
            )
            from fastmcp.mcp_config import infer_transport_type_from_url

            if infer_transport_type_from_url(config.url) == "sse":
                server, http = config.url, {"headers": config.headers, "auth": auth}
            else:
                server = _recording_transport()(config.url, headers=config.headers, auth=auth)
                http = {}
            toolset = MCPToolset(
                server,
                id=name,
                **http,
                # The default five-second handshake deadline also covers OAuth.
                # Give interactive sign-in a bounded five-minute window instead.
                **({"init_timeout": 300} if auth is not None else {}),
            )
        toolset = _named_toolset()(
            toolset,
            server=name,
            config=config,
            raw_entry=dict(raw) if isinstance(raw, dict) else None,
        )
        # Deferred by default: providers with wire deferral use native tool
        # search, and providers without it route through `mcp_search` +
        # `mcp_call` so `[tools]` never changes. `direct: true` opts a server
        # into top-level tools everywhere.
        if config.direct is not True:
            toolset = toolset.defer_loading()
        return toolset.prefixed(f"mcp_{name}")
    except ValueError, TypeError:
        raise ValueError(
            f"Cannot configure MCP server '{name}'; check its transport options."
        ) from None


def _withholds_schemas(model: Any) -> bool:
    """Whether `model` can declare a tool and send its schema only once it is found.

    Where it can (Anthropic and OpenAI APIs, Codex), a reveal leaves the cached
    prefix alone, so deferred MCP servers use native `defer_loading`. Where it
    cannot (`claude:`, `google:`, `google-cloud:`, `antigravity:`, `openai-chat:`),
    deferred MCP servers are routed through the permanent `mcp_search` + `mcp_call`
    proxy tools so neither discovery nor `/mcp enable`/`disable` mutates `[tools]`.
    A fallback chain follows its first model, which serves most requests.
    """
    for _ in range(8):
        if (active := getattr(model, "active_model", None)) is not None and active is not model:
            model = active
        elif (models := getattr(model, "models", None)) and isinstance(models, (list, tuple)):
            model = models[0]
        elif (wrapped := getattr(model, "wrapped", None)) is not None:
            model = wrapped
        else:
            break
    try:
        return getattr(model, "tool_deferral_mode", None) is not None
    except Exception:
        return True  # Unknown: keep native deferral.


def deferred_schemas_rejected(error: BaseException) -> bool:
    """Whether the provider rejected this request's hidden tool schemas.

    Deferred loading is a request-shape choice, not history: a provider that
    will not pair withheld schemas with its tool search rejects every request
    the same way, so the session is stuck until the tools are sent in full.
    Narrow on purpose -- a 400 naming the search surface is the provider saying
    this pairing is impossible; any other 400 is a request pcode built wrong.
    """
    from pydantic_ai.exceptions import ModelHTTPError

    return (
        isinstance(error, ModelHTTPError)
        and error.status_code == 400
        and ("tool_search" in str(error.body) or "defer_loading" in str(error.body))
    )


def _from_packages(packages: tuple[str, ...]):
    def raised_there(error: BaseException) -> bool:
        module = type(error).__module__
        return any(module == pkg or module.startswith(f"{pkg}.") for pkg in packages)

    return raised_there


def find_cause(error: BaseException, kind) -> BaseException | None:
    """The first error in the chain that is a `kind`, or that `kind(error)` accepts."""
    matches = kind if not isinstance(kind, type) else lambda current: isinstance(current, kind)
    seen: set[int] = set()
    pending = [error]
    while pending:
        current = pending.pop()
        if current is None or id(current) in seen:
            continue
        seen.add(id(current))
        if matches(current):
            return current
        pending.extend([current.__cause__, current.__context__])
        pending.extend(getattr(current, "exceptions", ()))
    return None


def auth_failure(error: BaseException) -> BaseException | None:
    """The OAuth failure behind `error`, if that is what it was."""
    return find_cause(error, _from_packages(OAUTH_PACKAGES))


def registration_message(error: BaseException) -> str | None:
    """Only expose a status code, never the SDK's response text or wrapper."""
    if "mcp.client.auth.exceptions" not in sys.modules:
        return None  # Keep non-MCP errors from importing the SDK.
    from mcp.client.auth.exceptions import OAuthRegistrationError

    failure = find_cause(error, OAuthRegistrationError)
    if failure is None:
        return None
    match = re.match(r"Registration failed: ([45][0-9]{2})\b", str(failure))
    status = match[1] if match else None
    if status == "403":
        if getattr(failure, "is_figma", False):
            return (
                "Figma refused OAuth client registration (HTTP 403). Ask your Figma account "
                "team to approve Pcode for remote MCP access or use the desktop server "
                "(see docs: MCP > Figma)."
            )
        return (
            "OAuth client registration forbidden (HTTP 403). Check whether the service "
            "must approve Pcode or issue a pre-registered `client_id` before sign-in."
        )
    code = f" (HTTP {status})" if status else ""
    return (
        f"MCP OAuth client registration failed{code}. Check whether the service requires "
        "client approval or a pre-registered client. If issued, add `client_id` and "
        f"`client_secret` to its entry in {config_path()} (docs: MCP > Pre-registered clients), "
        "then `/mcp disable NAME` and `/mcp enable NAME`."
    )


def error_message(error: BaseException) -> str:
    """Show redacted MCP causes, not model/provider troubleshooting advice."""
    from pcode.diagnostics import error_details

    if message := registration_message(error):
        return message
    detail = error_details(error)
    messages = []
    while detail:
        message = " ".join(str(detail.get("message", "")).split())
        summary = detail["type"] + (f": {message}" if message else "")
        if summary not in messages:
            messages.append(summary)
        detail = detail.get("cause", detail.get("context", {}))
    return (
        "MCP connection or sign-in failed. "
        + " Caused by: ".join(messages)[:2000]
        + " Check the MCP server configuration, authentication, and connectivity."
    )


@functools.cache
def _isolated() -> type:
    """A per-server layer that isolates connection failures and connects lazily.

    pydantic-ai enters every run toolset in one exit stack, so one server whose
    handshake fails would otherwise fail the whole turn and take every other
    tool, built-in or MCP, down with it. The same holds for a connection that
    drops later: listing its tools, or closing it when the run ends, raises
    from inside the run, so both degrade the same way the handshake does.

    Real `MCPToolset` servers connect lazily: `get_tools()` and `catalog()`
    serve cached schemas without spawning or handshaking, and the underlying
    server is entered only on a catalog miss or on the first tool call in the
    turn. A failed OAuth sign-in, whether connecting or in a call, fails the call
    with `ToolFailed`: only the user can fix it, so retrying must neither be
    suggested nor spend the retry budget that would end the turn. An HTTP server
    is closed when the run exits; a stdio server is held by `MCPState` for the
    session, since spawning one costs seconds and memory.
    """
    import asyncio
    from dataclasses import dataclass, field

    from pydantic_ai.exceptions import ModelRetry, ToolFailed
    from pydantic_ai.toolsets import WrapperToolset

    from pcode.mcp_proxy import (
        CachedTool,
        ServerCatalog,
        _looks_like_unknown_tool,
        catalog_from_tools,
    )

    @dataclass
    class IsolatedServer(WrapperToolset):
        server: str = ""
        state: Any = None
        # Per instance: exit only what this instance entered, and retry once per turn.
        _entered: bool = field(default=False, init=False, compare=False, repr=False)
        _closed: bool = field(default=False, init=False, compare=False, repr=False)
        _failed_this_turn: bool = field(default=False, init=False, compare=False, repr=False)
        # What is wrong with the sign-in, once that is why it failed this turn.
        _auth_message: str = field(default="", init=False, compare=False, repr=False)
        _synced_live_catalog: bool = field(default=False, init=False, compare=False, repr=False)
        _reconnected_this_turn: bool = field(default=False, init=False, compare=False, repr=False)
        _enter_lock: asyncio.Lock = field(
            default_factory=asyncio.Lock, init=False, compare=False, repr=False
        )
        _catalog_lock: asyncio.Lock = field(
            default_factory=asyncio.Lock, init=False, compare=False, repr=False
        )
        _raw_tools_cache: dict[str, Any] | None = field(
            default=None, init=False, compare=False, repr=False
        )

        def _fail(self, error: Exception) -> None:
            """Give up on this server for the rest of the turn."""
            self._failed_this_turn = True
            if auth_failure(error) is not None:
                self._auth_message = self.state.auth_failed(self.server, error, self.wrapped)
            else:
                self.state.connect_failed(self.server, error)

        def unavailable_error(self) -> ModelRetry | ToolFailed:
            """What a call to this server raises while it is unavailable."""
            if self._auth_message:
                return ToolFailed(
                    f"{self._auth_message} Do not retry calls to this server; "
                    "tell the user what it needs."
                )
            return ModelRetry(
                self.state.unavailable.get(
                    self.server, f"MCP server '{self.server}' failed to connect."
                )
            )

        @contextlib.contextmanager
        def _failing_only_this_call(self):
            """A sign-in that fails during a call costs that call, not the turn.

            It also closes the MCP session, so the server is done for this turn.
            """
            try:
                yield
            except ModelRetry:
                raise
            except Exception as error:
                if auth_failure(error) is None:
                    raise
                self._fail(error)
                raise self.unavailable_error() from error

        async def ensure_connected(self, *, raise_on_error: bool = False) -> bool:
            async with self._enter_lock:
                if self._closed:
                    if raise_on_error:
                        raise ModelRetry(f"MCP server '{self.server}' is no longer enabled.")
                    return False
                if self._entered and not self._auth_message:
                    if not (self._session_held and _stdio_dead(self.wrapped)):
                        return True
                    self._entered = False
                    self._raw_tools_cache = None
                    # The subprocess died. Respawn it once per turn, not on every
                    # retry of a call that keeps crashing it.
                    if self._reconnected_this_turn:
                        self._fail(ConnectionError("the server process exited"))
                    self._reconnected_this_turn = True
                if self._failed_this_turn:
                    if raise_on_error:
                        raise self.unavailable_error()
                    return False
                try:
                    if not self._session_held:
                        await self.wrapped.__aenter__()
                    elif not await self.state.hold(self.server, self.wrapped):
                        self._closed = True  # Disabled while connecting.
                except Exception as error:  # CancelledError is not an Exception.
                    self._fail(error)
                    if raise_on_error:
                        raise self.unavailable_error() from error
                    return False
                if self._closed:
                    if raise_on_error:
                        raise ModelRetry(f"MCP server '{self.server}' is no longer enabled.")
                    return False
                self._entered = True
                self.state.unavailable.pop(self.server, None)
                return True

        @property
        def _session_held(self) -> bool:
            return isinstance(self.state, MCPState) and _is_stdio(self.wrapped)

        async def __aenter__(self):
            await self.ensure_connected()
            return self

        async def __aexit__(self, *args: Any) -> bool | None:
            async with self._enter_lock:
                self._closed = True
                if not self._entered:
                    return None
                self._entered = False
                self._raw_tools_cache = None
                if self._session_held:
                    return None  # The session's hold keeps it running.
                try:
                    return await self.wrapped.__aexit__(*args)
                except Exception:
                    # The turn is already over; a server that went away meanwhile
                    # must not replace its result (or its real error) with this one.
                    logging.getLogger(__name__).debug(
                        "MCP server %r failed to disconnect", self.server, exc_info=True
                    )
                    return None

        async def _server_instructions(self, ctx, target: Any) -> str | None:
            mcp_ts = _mcp_toolset(target)
            if mcp_ts is not None:
                try:
                    text = mcp_ts.instructions
                except AttributeError:
                    text = None
                return text if isinstance(text, str) and text.strip() else None
            try:
                raw_inst = await target.get_instructions(ctx)
            except Exception:
                return None
            text = getattr(raw_inst, "content", raw_inst)
            return text if isinstance(text, str) and text.strip() else None

        async def catalog(self, ctx, *, refresh: bool = False) -> ServerCatalog | None:
            async with self._catalog_lock:
                if self._failed_this_turn or self._closed:
                    return None
                if not refresh:
                    cached = self.state.get_cached_catalog(self.server, toolset=self.wrapped)
                    if cached is not None:
                        return cached
                if not await self.ensure_connected():
                    return None
                raw = _raw_toolset(self.wrapped)
                try:
                    tools = await raw.get_tools(ctx)
                except Exception as error:
                    self._fail(error)
                    return None
                instructions = await self._server_instructions(ctx, raw)
                self._raw_tools_cache = tools
                cat = catalog_from_tools(tools, instructions=instructions)
                self.state.store_catalog(self.server, cat, toolset=self.wrapped)
                self._synced_live_catalog = True
                return cat

        async def call_raw_tool(
            self, raw_name: str, tool_args: dict[str, Any], ctx, cached_tool: CachedTool
        ) -> Any:
            await self.ensure_connected(raise_on_error=True)
            raw = _raw_toolset(self.wrapped)
            mcp_ts = _mcp_toolset(raw)
            if mcp_ts is not None:
                td = cached_tool.to_tool_def(name=raw_name, defer_loading=False)
                target = mcp_ts.tool_for_tool_def(td, ctx=ctx)
                with self._failing_only_this_call():
                    return await raw.call_tool(raw_name, tool_args, ctx, target)
            if self._raw_tools_cache is None or raw_name not in self._raw_tools_cache:
                with self._failing_only_this_call():
                    self._raw_tools_cache = await raw.get_tools(ctx)
            target = self._raw_tools_cache.get(raw_name)
            if target is None:
                self.state.invalidate_catalog(self.server, toolset=self.wrapped)
                raise ModelRetry(
                    f"MCP server {self.server!r} has no tool named {raw_name!r}. "
                    f"Call mcp_search(server={self.server!r}) to inspect its tools."
                )
            with self._failing_only_this_call():
                return await raw.call_tool(raw_name, tool_args, ctx, target)

        async def get_tools(self, ctx):
            if self._closed or (self._failed_this_turn and not self._auth_message):
                return {}
            mcp_ts = _mcp_toolset(self.wrapped)
            # Tools stay listed after a failed sign-in: calling one again then says
            # why it fails, where a missing tool would cost a retry.
            if (not self._entered or self._auth_message) and mcp_ts is not None:
                cached = self.state.get_cached_catalog(self.server, toolset=self.wrapped)
                if cached is not None:
                    prefix = _toolset_prefix(self.wrapped)
                    deferred = _is_deferred(self.wrapped)
                    synthesized = {}
                    for item in cached.tools:
                        public_name = f"{prefix}_{item.name}" if prefix else item.name
                        td = item.to_tool_def(name=public_name, defer_loading=deferred)
                        t = mcp_ts.tool_for_tool_def(td, ctx=ctx)
                        synthesized[public_name] = replace(t, toolset=self.wrapped)
                    return synthesized
            if self._failed_this_turn or not (self._entered or await self.ensure_connected()):
                return {}
            try:
                tools = await self.wrapped.get_tools(ctx)
            except Exception as error:
                self._fail(error)
                return {}
            if mcp_ts is not None and not self._synced_live_catalog:
                prefix = _toolset_prefix(self.wrapped)
                strip = f"{prefix}_" if prefix else ""
                raw_tools = {
                    (name.removeprefix(strip) if strip and name.startswith(strip) else name): tool
                    for name, tool in tools.items()
                }
                instructions = await self._server_instructions(ctx, self.wrapped)
                self.state.store_catalog(
                    self.server,
                    catalog_from_tools(raw_tools, instructions=instructions),
                    toolset=self.wrapped,
                )
                self._synced_live_catalog = True
            return tools

        async def call_tool(self, name, tool_args, ctx, tool):
            await self.ensure_connected(raise_on_error=True)
            try:
                with self._failing_only_this_call():
                    return await self.wrapped.call_tool(name, tool_args, ctx, tool)
            except ModelRetry as error:
                if _looks_like_unknown_tool(error):
                    self.state.invalidate_catalog(self.server, toolset=self.wrapped)
                    self._synced_live_catalog = False
                raise

        async def get_instructions(self, ctx):
            if self._failed_this_turn or not self._entered:
                return None
            return await super().get_instructions(ctx)

    return IsolatedServer


@functools.cache
def _live() -> type:
    """The enabled servers as of each model request, not as of the turn's start.

    A run otherwise fixes its toolsets when it starts, so `/mcp enable` during a
    long turn would wait for the next one. Instead each step (a model request,
    or the tool calls answering one) compares the run's servers with
    `MCPState.enabled`: a server enabled meanwhile becomes available from the
    next request on, one disabled is disconnected, and the rest keep their
    connections. One instance per run (`for_run`), so concurrent runs (a side
    question, a worker) never share entered state. (`visit_and_replace` would
    copy one without that state, but only durable execution calls it.)

    On providers without wire-level tool deferral (`claude:`, `google:`,
    `google-cloud:`, `antigravity:`, `openai-chat:`), deferred MCP servers are
    routed through two permanent proxy tools (`mcp_search`, `mcp_call`) instead
    of adding per-tool declarations, so `[tools]` stays byte-identical across
    discoveries and `/mcp enable`/`disable`.

    The `<mcp-servers>` notice reads `MCPState` itself a moment later, in
    `before_model_request`, so a change landing between the two can list a
    server one request before (or after) its tools. The next request agrees.
    """
    import asyncio
    from dataclasses import dataclass, field

    from pydantic_ai.toolsets import CombinedToolset

    from pcode.mcp_proxy import build_proxy_toolset

    @dataclass
    class LiveServers(CombinedToolset):
        toolsets: list = field(default_factory=list)
        state: Any = None
        # name -> (the enabled toolset, the isolated wrapper around it)
        _entered: dict = field(default_factory=dict, init=False, compare=False, repr=False)
        _sync_lock: asyncio.Lock = field(
            default_factory=asyncio.Lock, init=False, compare=False, repr=False
        )
        _proxy: Any = field(default=None, init=False, compare=False, repr=False)

        def __post_init__(self) -> None:
            self._proxy = build_proxy_toolset(self)

        async def for_run(self, ctx):
            return LiveServers(state=self.state)

        async def for_run_step(self, ctx):
            await self._sync(ctx)
            return self

        async def __aenter__(self):
            # The run's exit stack only exits what entered successfully, so a
            # cancelled first sync must close the servers it already opened.
            try:
                await self._sync_entered()
            except BaseException:
                await self.__aexit__(*sys.exc_info())
                raise
            return self

        async def __aexit__(self, *args: Any) -> bool | None:
            entered, self._entered, self.toolsets = self._entered, {}, []
            # A stack, so one exit that is cancelled or fails still runs the rest.
            async with AsyncExitStack() as stack:
                for _, wrapper in entered.values():
                    stack.push_async_exit(wrapper)
            return None

        async def _sync_entered(self) -> None:
            async with self._sync_lock:
                wanted = dict(self.state.enabled)
                for name, (toolset, wrapper) in list(self._entered.items()):
                    # Identity, not name: undefer() swaps a server's toolset in place.
                    if wanted.get(name) is not toolset:
                        del self._entered[name]
                        await wrapper.__aexit__(None, None, None)
                isolated = _isolated()
                for name, toolset in wanted.items():
                    if name not in self._entered:
                        wrapper = isolated(toolset, server=name, state=self.state)
                        # Real MCP servers and deferred servers connect lazily on
                        # catalog miss or tool call; plain non-MCP direct toolsets
                        # (test fakes) enter eagerly as before.
                        if not _is_mcp_server(toolset) and not _is_deferred(toolset):
                            await wrapper.__aenter__()
                        self._entered[name] = (toolset, wrapper)

        async def _sync(self, ctx=None) -> None:
            await self._sync_entered()
            if ctx is not None and not _withholds_schemas(ctx.model):
                direct = [
                    wrapper
                    for toolset, wrapper in self._entered.values()
                    if not _is_deferred(toolset)
                ]
                cap = (getattr(ctx, "capabilities", None) or {}).get("mcp_servers")
                has_deferred = any(_is_deferred(ts) for ts, _ in self._entered.values())
                if has_deferred:
                    self.state.proxy_used = True
                want_proxy = (
                    bool(getattr(cap, "proxy", False))
                    or has_deferred
                    or bool(getattr(self.state, "proxy_used", False))
                )
                self.toolsets = ([self._proxy] if want_proxy else []) + direct
            else:
                self.toolsets = [wrapper for _, wrapper in self._entered.values()]

    return LiveServers


class MCPState:
    """Never persisted. Disabled servers have no toolsets, connections, or prompt cost."""

    def __init__(self) -> None:
        self.enabled: dict[str, Any] = {}
        self.confirm: Callable[[str, str], Awaitable[str]] | None = None
        # Captured at enable, like the toolset, so a later config edit changes
        # neither until the server is disabled and enabled again.
        self.descriptions: dict[str, str] = {}
        # Enabled servers whose latest connection attempt failed, with a message
        # safe to show (fixed text and an exception type, nothing the server
        # sent). Cleared by the next successful connection, retried on next turn.
        self.unavailable: dict[str, str] = {}
        # Servers whose saved sign-in no longer works, with the challenge (if any)
        # that showed it. Kept until the next successful enable, which answers that
        # challenge, so the user is told once rather than on every call.
        self.needs_sign_in: dict[str, str | None] = {}
        # In-memory tool catalogs for enabled servers; shared by parent, workers,
        # and /btw within the session so each server is listed at most once.
        self._catalogs: dict[str, Any] = {}
        # Once proxy tools have been declared in this session, keep them declared
        # even after disabling the last server so `[tools]` never flaps.
        self.proxy_used: bool = False
        # Set by the runtime to surface a failure and save its frames.
        self.on_connect_failure: Callable[[str, BaseException], None] = lambda name, error: None
        # Stdio servers this session has entered, by name: one subprocess for
        # every turn and concurrent run, until disabled or the session closes.
        self._held: dict[str, Any] = {}
        self._closed = False
        self._hold_locks: dict[str, asyncio.Lock] = {}
        self._releasing: set[asyncio.Task] = set()

    async def hold(self, name: str, toolset: Any) -> bool:
        """Connect a stdio server once for the session, reconnecting a dead one.

        False when the server was disabled (or replaced) while it connected.
        """
        lock = self._hold_locks.setdefault(name, asyncio.Lock())
        async with lock:
            server = _mcp_toolset(toolset)

            def current() -> bool:
                return not self._closed and _mcp_toolset(self.enabled.get(name)) is server

            # A run still holding a replaced wrapper must not touch the live server.
            if not current():
                return False
            if (held := self._held.get(name)) is not None:
                if _mcp_toolset(held) is server and not _stdio_dead(held):
                    return True
                del self._held[name]
                await self._stop(name, held)
            with _no_run_context():
                await toolset.__aenter__()
            _forget_entering_task(toolset)
            if not current():  # Disabled, or the session closed, while it connected.
                await self._stop(name, toolset)
                return False
            self._held[name] = toolset
            return True

    async def _stop(self, name: str, toolset: Any) -> None:
        """Exit `toolset`; a cancelled caller does not cut the exit short."""
        task = asyncio.ensure_future(_exit_quietly(name, toolset))
        self._releasing.add(task)
        task.add_done_callback(self._releasing.discard)
        await asyncio.shield(task)

    def _release(self, name: str) -> None:
        """Stop a held server in the background; callers here are synchronous."""
        if (held := self._held.pop(name, None)) is None:
            return
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            # No loop: it has closed, and its shutdown already stopped the server.
            return
        task = loop.create_task(_exit_quietly(name, held))
        self._releasing.add(task)
        task.add_done_callback(self._releasing.discard)

    def close(self) -> None:
        """Stop every held server, as when the session ends or is replaced.

        Final: a run that outlives the session (a background worker after
        `/new`) can no longer start one here.
        """
        self._closed = True
        for name in list(self._held):
            self._release(name)

    async def aclose(self) -> None:
        """`close`, then wait for the servers to stop."""
        self.close()
        await asyncio.gather(*self._releasing)

    def auth_failed(self, name: str, error: BaseException, toolset: Any) -> str:
        """Note `toolset`'s failed OAuth sign-in, telling the user once.

        Returns what is wrong with it.
        """
        from pcode.mcp_oauth import SignInRequired

        sign_in = find_cause(error, SignInRequired) is not None
        if sign_in:
            message = (
                f"MCP server '{name}' needs a browser sign-in (the saved one is missing, "
                f"expired or revoked): run `/mcp enable {name}`."
            )
        else:
            reason = registration_message(error) or (
                f"OAuth sign-in failed ({type(auth_failure(error)).__name__}). To start over, "
                f"run `/mcp logout {name}`, then `/mcp enable {name}`."
            )
            message = f"MCP server '{name}' is unavailable. {reason}"
        if _mcp_toolset(self.enabled.get(name)) is not _mcp_toolset(toolset):
            return message  # Disabled or signed in again since: not news.
        if sign_in:
            told = name in self.needs_sign_in
            auth = getattr(mcp_transport(toolset), "auth", None)
            self.needs_sign_in[name] = getattr(auth, "challenge", None)
        else:
            told = self.unavailable.get(name) == message
        self.unavailable[name] = message
        if not told:
            self.on_connect_failure(name, error)
        return message

    def connect_failed(self, name: str, error: BaseException) -> None:
        self.unavailable[name] = (
            f"MCP server '{name}' failed to connect ({type(error).__name__}); "
            "continuing without its tools this turn."
        )
        self.on_connect_failure(name, error)

    def get_cached_catalog(self, name: str, *, toolset: Any = None) -> Any | None:
        if name in self._catalogs:
            return self._catalogs[name]
        if toolset is None:
            toolset = self.enabled.get(name)
        config = _server_config(toolset)
        if config is None:
            return None
        from pcode.mcp_proxy import load_disk_catalog

        catalog = load_disk_catalog(
            name, config, active_profile_id(), raw_entry=_server_raw_entry(toolset)
        )
        if catalog is not None:
            self._catalogs[name] = catalog
        return catalog

    def store_catalog(self, name: str, catalog: Any, *, toolset: Any = None) -> None:
        self._catalogs[name] = catalog
        if toolset is None:
            toolset = self.enabled.get(name)
        config = _server_config(toolset)
        if config is not None:
            from pcode.mcp_proxy import save_disk_catalog

            save_disk_catalog(
                name, config, active_profile_id(), catalog, raw_entry=_server_raw_entry(toolset)
            )

    def invalidate_catalog(self, name: str, *, toolset: Any = None) -> None:
        self._catalogs.pop(name, None)
        if toolset is None:
            toolset = self.enabled.get(name)
        config = _server_config(toolset)
        if config is not None:
            from pcode.mcp_proxy import delete_disk_catalog

            delete_disk_catalog(
                name, config, active_profile_id(), raw_entry=_server_raw_entry(toolset)
            )

    async def _warm_catalog(self, name: str, toolset: Any) -> None:
        """Populate the catalog while an OAuth enable connection is already open."""
        mcp_ts = _mcp_toolset(toolset)
        if mcp_ts is None:
            return
        from pcode.mcp_proxy import catalog_from_mcp_tools

        try:
            mcp_tools = await mcp_ts.list_tools()
            instructions = getattr(mcp_ts, "instructions", None)
        except Exception as error:
            if auth_failure(error) is not None:
                raise
            return
        self.store_catalog(
            name,
            catalog_from_mcp_tools(
                mcp_tools, instructions=instructions if isinstance(instructions, str) else None
            ),
            toolset=toolset,
        )

    async def enable(
        self, name: str, *, interactive: bool = True, workspace: Path | None = None
    ) -> None:
        if name in self.enabled:
            return
        servers = configured_servers()
        if name not in servers:
            raise ValueError(f"Unknown MCP server '{name}'. Use /mcp list.")
        # Read before building, so a bad entry fails here, not after enabling.
        description = _config(name, servers[name]).description
        toolset = build_toolset(name, servers[name], interactive=interactive, workspace=workspace)
        # Direct, deferred and proxy calls all pass through NamedServer and
        # share this client. Install before its first capability handshake.
        if self.confirm is not None:
            from pcode.mcp_elicitation import Confirmation

            named = _raw_toolset(toolset)
            named.confirmation = Confirmation(name, self.confirm)
            named.wrapped.client.set_elicitation_callback(named.confirmation)
        # Only OAuth needs an enable-time connection. Entering the MCP toolset
        # initializes the server and completes native auth without a model call.
        # Publish it only after successful login AND connection cleanup, retaining
        # the same OAuth object (and its loaded tokens) for subsequent turns.
        if (auth := getattr(mcp_transport(toolset), "auth", None)) is not None:
            if challenge := self.needs_sign_in.get(name):
                auth.replay_challenge = challenge
            try:
                async with toolset:
                    await self._warm_catalog(name, toolset)
            except Exception as error:
                # FastMCP wraps connection failures; callers need the sign-in
                # verdict itself to tell "run /mcp enable" from a real failure.
                from pcode.mcp_oauth import SignInRequired

                if (sign_in := find_cause(error, SignInRequired)) is not None:
                    raise sign_in from error
                raise
        self.needs_sign_in.pop(name, None)
        self.enabled[name] = toolset
        if description:
            self.descriptions[name] = description

    async def forget(self, name: str) -> None:
        """Drop stored OAuth credentials for a server, and its toolset if enabled."""
        toolset = self.enabled.pop(name, None)
        self._release(name)
        self.descriptions.pop(name, None)
        self.unavailable.pop(name, None)
        self.invalidate_catalog(name, toolset=toolset)
        servers = configured_servers()
        if name not in servers:
            raise ValueError(f"Unknown MCP server '{name}'. Use /mcp list.")
        raw_entry = servers[name] if isinstance(servers[name], dict) else None
        config = _config(name, servers[name])
        from pcode.mcp_proxy import delete_disk_catalog

        delete_disk_catalog(name, config, active_profile_id(), raw_entry=raw_entry)
        if config.auth != "oauth":
            raise ValueError(f"MCP server '{name}' does not use OAuth.")
        from fastmcp.client.auth.oauth import TokenStorageAdapter

        from pcode.mcp_oauth import CredentialStore

        await TokenStorageAdapter(CredentialStore(), config.url.rstrip("/")).clear()

    def disable(self, name: str) -> None:
        # No config read: disabling must work even if the config was removed or broken.
        if name not in self.enabled:
            raise ValueError(f"MCP server '{name}' is not enabled.")
        toolset = self.enabled.pop(name)
        self._release(name)
        self.descriptions.pop(name, None)
        self.unavailable.pop(name, None)
        self.invalidate_catalog(name, toolset=toolset)

    def live(self):
        """The enabled servers as one toolset that follows `enabled` while a run is
        in progress, each isolated so one that cannot connect costs only its tools."""
        return _live()(state=self)

    def servers(self) -> dict[str, str | None]:
        """Enabled server names, sorted, with the descriptions configured for them."""
        return {name: self.descriptions.get(name) for name in sorted(self.enabled)}

    def unsandboxed_stdio_servers(self) -> list[str]:
        """Enabled stdio server names that run outside the OS sandbox."""
        names: list[str] = []
        for name, toolset in self.enabled.items():
            config = _server_config(toolset)
            if config is not None and config.command and not config.sandbox:
                names.append(name)
        return sorted(names)

    def undefer(self) -> list[str]:
        """Send every enabled server's schemas up front, for the rest of the session.

        The recovery for a provider that rejects withheld schemas: the tools stay
        available (at their full prompt cost) instead of the session failing every
        request. Returns the servers that were still deferring.
        """
        undeferred = []
        for name, toolset in list(self.enabled.items()):
            if (direct := _without_deferred_loading(toolset)) is not None:
                self.enabled[name] = direct
                undeferred.append(name)
        return undeferred
