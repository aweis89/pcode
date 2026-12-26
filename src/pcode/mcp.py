"""Explicit, conversation-scoped MCP activation; configuration alone does nothing."""

import asyncio
import functools
import json
import os
import re
from collections.abc import Awaitable, Callable
from pathlib import Path
from typing import Any, Literal
from urllib.parse import urlsplit

from pydantic import BaseModel, ConfigDict, ValidationError, model_validator

from pcode import op_refs
from pcode.mcp_errors import find_cause
from pcode.mcp_server import McpServer, build_server
from pcode.mcp_status import server_statuses
from pcode.preferences import preferences_path

_NAME = re.compile(r"[A-Za-z][A-Za-z0-9_-]{0,31}\Z")
_ENV = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}")

PROMPT_TIMEOUT = 120  # seconds for the user to answer a confirmation or approval


class MCPConnectError(RuntimeError):
    """An enabled server failed to connect: names it, with the HTTP status if any.

    The message holds only fixed text, the server name, and the config path,
    never anything the server sent, so it is safe to show as-is.
    """

    def __init__(self, server: str, message: str):
        super().__init__(message)
        self.server = server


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
    # Ask the user before each call, except to tools the server says only read.
    approve: bool = False
    # What the server is for, shown to the model beside its name in the list of
    # enabled servers. Only worth setting when the name does not already say it.
    description: str | None = None

    @model_validator(mode="after")
    def transport(self):
        if bool(self.command) == bool(self.url):
            raise ValueError("Specify exactly one of command or url.")
        if self.client_secret is not None and self.client_id is None:
            raise ValueError("client_secret needs client_id.")
        if op_refs.references(self.client_secret or ""):
            raise ValueError("op:// references work in env and headers only.")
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
            "direct: true, approve: true, description); op:// references work in env and "
            "headers only; other fields are not supported."
        ) from None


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


def _withholds_schemas(model: Any) -> bool:
    """Whether `model` can declare a tool and send its schema only once it is found.

    Where it can (Anthropic and OpenAI APIs, Codex), a reveal leaves the cached
    prefix alone, so deferred MCP servers use native `defer_loading`. Where it
    cannot (`claude:`, `google:`, `google-cloud:`, `antigravity:`, `openai-chat:`),
    deferred MCP servers are routed through the permanent `mcp_search` + `mcp_call`
    proxy tools so neither discovery nor `/mcp enable`/`disable` mutates `[tools]`.
    A fallback chain follows its first model, which serves most requests.
    dev/dependencies.md says why both routes exist ("Why MCP tools have two routes").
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


class MCPState:
    """One conversation's enabled servers and what is wrong with any server.

    Never persisted. A disabled server has no connection or prompt cost.
    """

    def __init__(self) -> None:
        self.enabled: dict[str, McpServer] = {}
        self.confirm: Callable[[str, str], Awaitable[str]] | None = None
        self._prompting = asyncio.Lock()
        self._reading = asyncio.Lock()
        # Captured at enable, like the server, so a later config edit changes
        # neither until the server is disabled and enabled again.
        self.descriptions: dict[str, str] = {}
        # What is wrong with each server, enabled or not.
        self.statuses = server_statuses()
        # Once proxy tools have been declared in this session, keep them declared
        # even after disabling the last server so `[tools]` never flaps.
        self.proxy_used: bool = False
        # Set by the runtime to surface a failure and save its frames.
        self.on_connect_failure: Callable[[str, BaseException], None] = lambda name, error: None
        self._closed = False
        self._stopping: list[McpServer] = []  # Closed, perhaps still disconnecting.

    @property
    def unavailable(self) -> dict[str, str]:
        """Enabled servers that failed when last used, and why. Retried each turn."""
        return {name: error for name in self.enabled if (error := self.statuses[name].error)}

    def close(self) -> None:
        """Disconnect every server, as when the session ends or is replaced.

        Final: a run that outlives the session (a background worker after
        `/new`) can no longer connect one here.
        """
        self._closed = True
        for server in self.enabled.values():
            self._stop(server)

    async def aclose(self) -> None:
        """`close`, then wait for the servers to stop."""
        self.close()
        for server in self._stopping:
            await server.stopped()

    def _stop(self, server: McpServer) -> None:
        self._stopping = [old for old in self._stopping if old.stopping]
        self._stopping.append(server)
        server.close()

    async def _ask(self, confirm: Callable, server: str, message: str) -> str:
        """One prompt at a time, of any server: a second would dismiss the first."""
        async with self._prompting:
            try:
                async with asyncio.timeout(PROMPT_TIMEOUT) as deadline:
                    answer = await confirm(server, message)
            except TimeoutError:
                return "timeout"
            # A UI may swallow the cancellation: its late answer doesn't count.
            if asyncio.current_task().cancelling():
                raise asyncio.CancelledError
            return "timeout" if deadline.expired() else answer

    async def enable(
        self, name: str, *, interactive: bool = True, workspace: Path | None = None
    ) -> None:
        if name in self.enabled:
            return
        servers = configured_servers()
        if name not in servers:
            raise ValueError(f"Unknown MCP server '{name}'. Use /mcp list.")
        server = build_server(name, servers[name], interactive=interactive, workspace=workspace)
        if self.confirm is not None:
            server.confirm_with(functools.partial(self._ask, self.confirm))
        server.reading = self._reading
        # Only OAuth needs an enable-time connection, which completes native auth
        # without a model call. Publish it only after a successful sign-in.
        if server.auth is not None:
            if challenge := self.statuses[name].challenge:
                server.auth.replay(challenge)
            try:
                await server.sign_in()
            except BaseException as error:
                await asyncio.shield(server.aclose())
                # FastMCP wraps connection failures; callers need the sign-in
                # verdict itself to tell "run /mcp enable" from a real failure.
                from pcode.mcp_oauth import SignInRequired

                if (sign_in := find_cause(error, SignInRequired)) is not None:
                    raise sign_in from error
                raise
        self.add(server)

    def add(self, server: McpServer) -> None:
        """Offer a server to every run from its next model request."""
        name = server.name
        self.statuses.pop(name, None)
        server.status = self.statuses[name]
        server.on_failure = lambda error: self.on_connect_failure(name, error)
        self.enabled[name] = server
        if server.config is not None and server.config.description:
            self.descriptions[name] = server.config.description
        if self._closed:
            self._stop(server)

    def _drop(self, name: str) -> None:
        self.descriptions.pop(name, None)
        self.statuses[name].clear()
        if (server := self.enabled.pop(name, None)) is not None:
            server.forget_catalog()
            self._stop(server)

    async def forget(self, name: str) -> None:
        """Drop stored OAuth credentials for a server, and the server if enabled."""
        self._drop(name)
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
        self._drop(name)

    def live(self):
        """The enabled servers as one toolset that follows `enabled` while a run is
        in progress, where one that cannot connect costs only its tools."""
        from pcode.mcp_live import LiveServers

        return LiveServers(state=self)

    def servers(self) -> dict[str, str | None]:
        """Enabled server names, sorted, with the descriptions configured for them."""
        return {name: self.descriptions.get(name) for name in sorted(self.enabled)}

    def unsandboxed_stdio_servers(self) -> list[str]:
        """Enabled stdio server names that run outside the OS sandbox."""
        return sorted(
            name
            for name, server in self.enabled.items()
            if server.stdio and not server.config.sandbox
        )

    def undefer(self) -> list[str]:
        """Send every enabled server's schemas up front, for the rest of the session.

        The recovery for a provider that rejects withheld schemas: the tools stay
        available (at their full prompt cost) instead of the session failing every
        request. Returns the servers that were still deferring.
        """
        deferred = [name for name, server in self.enabled.items() if not server.direct]
        for name in deferred:
            self.enabled[name].direct = True
        return deferred
