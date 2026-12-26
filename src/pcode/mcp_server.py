"""One enabled MCP server: its connection, tool catalog, sign-in and status.

An `McpServer` lives from the enable that built it until it is disabled, signed
out of, or the conversation ends, and is never reused after that. Every turn, side
question and worker shares it, so a server is connected, listed and signed in to
once. It connects when first needed and stays connected; only an idle HTTP
connection is dropped, to be opened again by the next call.

What a single run makes of it (its tool names, giving up on it for the rest of
the turn) is `pcode.mcp_live`'s.
"""

from __future__ import annotations

import asyncio
import contextlib
import functools
import logging
import os
from collections.abc import Awaitable, Callable
from pathlib import Path
from typing import TYPE_CHECKING, Any

from pcode import op_refs
from pcode.mcp_errors import auth_failure, find_cause, registration_message
from pcode.mcp_status import ServerStatus

if TYPE_CHECKING:
    from pcode.mcp import ServerConfig
    from pcode.mcp_proxy import CachedTool, ServerCatalog

logger = logging.getLogger(__name__)

STDIO_INIT_TIMEOUT = 30.0  # seconds from launch until the server answers its handshake
SIGN_IN_TIMEOUT = 300.0  # the handshake covers a browser sign-in
HTTP_IDLE_SECONDS = 300.0  # then an unused HTTP connection is dropped
FORGOTTEN_WAIT_SECONDS = 10.0  # for other requests to leave a forgotten session
STDERR_LOG_MAX_BYTES = 1_000_000
"""Past this size a server's log is renamed to `<name>.log.1`, replacing the previous one."""


class McpServer:
    def __init__(
        self,
        name: str,
        toolset: Any,
        *,
        config: ServerConfig | None = None,
        raw_entry: dict[str, Any] | None = None,
    ) -> None:
        self.name = name
        self.toolset = toolset  # An `MCPToolset`, used by nothing but this object.
        self.config = config
        self.raw_entry = raw_entry  # Before `${VAR}` expansion: safe to key a cache by.
        # Every schema up front, rather than found by a search. See `MCPState.undefer`.
        self.direct = config is not None and config.direct is True
        self.stdio = config is not None and bool(config.command)
        self.status = ServerStatus()
        self.on_failure: Callable[[BaseException], None] = lambda error: None
        self._confirmation: Any = None
        self._ask: Callable[[str, str], Awaitable[str]] | None = None
        self._secrets: dict[str, str] = {}  # What its `op://` references hold.
        self.reading = asyncio.Lock()  # Shared: one 1Password prompt at a time.
        self._read: asyncio.Task | None = None  # Under way now.
        self._unread: tuple[int, str] = (0, "")  # How many failed, and the last one's error.
        self._catalog: ServerCatalog | None = None
        self._listed = False  # Whether `_catalog` came from this connection.
        self._lock = asyncio.Lock()  # Held to connect and to disconnect.
        self._open = False
        self._suspect = False  # An HTTP request got no proper answer.
        self._active = 0  # Requests in flight.
        self._unused = asyncio.Event()  # No requests in flight.
        self._unused.set()
        self._unreachable = ""  # `status.error`, when any answer proves it out of date.
        self._idle: asyncio.TimerHandle | None = None
        self._stopping: set[asyncio.Task] = set()
        self.closed = False

    # What it is

    @property
    def transport(self) -> Any:
        return getattr(getattr(self.toolset, "client", None), "transport", None)

    @property
    def auth(self) -> Any:
        """The `LoopbackOAuth` signing in to it, if it uses OAuth."""
        return getattr(self.transport, "auth", None)

    def confirm_with(self, ask: Callable[[str, str], Awaitable[str]]) -> None:
        """Offer confirmation prompts. Before the first handshake, which advertises them."""
        from pcode.mcp_elicitation import Confirmation

        self._ask = ask
        self._confirmation = Confirmation(self.name, ask)
        self.toolset.client.set_elicitation_callback(self._confirmation)

    # Its connection

    @property
    def connected(self) -> bool:
        return self._open and not self._lost()

    def _lost(self) -> bool:
        """Whether the connection has ended, or should be replaced now nobody uses it.

        Reads FastMCP's private state, as its own reconnect check does; anything
        missing reads as alive, so an API change costs a reconnect, not a server.
        """
        connect_task = getattr(self.transport, "_connect_task", False)
        if connect_task is None or (connect_task and connect_task.done()):
            return True
        is_dead = getattr(self.transport, "_is_session_dead", None)
        if callable(is_dead) and is_dead():
            return True
        session = getattr(getattr(self.toolset, "client", None), "_session_state", None)
        session_task = getattr(session, "session_task", None)
        if session_task is not None and session_task.done():
            return True
        return self._suspect and not self._active

    async def connect(self) -> bool:
        """Open the connection, or replace a lost one. False if it was open already."""
        failed_reads, _ = self._unread
        async with self._lock:
            self._refuse_if_closed()
            if self._unread[0] != failed_reads:
                # While this waited. Don't have the user dismiss 1Password once per call.
                from pcode.mcp import MCPConnectError

                raise MCPConnectError(self.name, self._unread[1])
            if self._open:
                if not self._lost():
                    return False
                await self._disconnect()
            await self._handshake()
            if self.closed:  # While it connected.
                await self._disconnect()
            self._refuse_if_closed()
            self.status.error = ""
            return True

    def _refuse_if_closed(self) -> None:
        if self.closed:
            from pydantic_ai.exceptions import ModelRetry

            raise ModelRetry(f"MCP server '{self.name}' is no longer enabled.")

    async def _handshake(self) -> None:
        from pcode.mcp import MCPConnectError

        transport = self.transport
        if hasattr(transport, "failed_status"):
            transport.failed_status = None
        if self.stdio:
            transport.log_file = _prepare_log(stderr_log_path(self.name))
        await self._fill_references()
        try:
            # In the caller's task: the turn's anyio cancel scope keeps cancelling it,
            # whereas a single cancel of a separate task can be swallowed partway
            # through FastMCP's connect.
            with _no_run_context():
                await self.toolset.__aenter__()
        except Exception as error:
            self._secrets = {}  # One may have been changed since: read them again.
            status = getattr(transport, "failed_status", None)
            # An OAuth failure has its own cause; the endpoint's 401 is just
            # the challenge that started the flow.
            if auth_failure(error) is not None:
                status = None
            challenge = getattr(transport, "oauth_challenge", False)
            message = _connect_failure(self.name, self.config, status, challenge, error)
            log = getattr(transport, "log_file", None)
            if isinstance(log, Path) and log != Path(os.devnull):
                message += f" Its output is in {log}."
            raise MCPConnectError(self.name, message) from error
        self._forget_entering_task()
        self._open = True
        self._suspect = self._listed = False

    async def _fill_references(self) -> None:
        """Give the transport the values of the `op://` references in its config.

        Kept until a connection fails, so a reconnect does not have the user
        unlock 1Password again.
        """
        from pcode.mcp import MCPConnectError

        if self.config is None:
            return
        field = "env" if self.stdio else "headers"
        values = getattr(self.config, field) or {}
        wanted = dict.fromkeys(ref for text in values.values() for ref in op_refs.references(text))
        if not wanted:
            return
        try:
            async with self.reading:  # In turn, so that one unlock serves them all.
                # A request being refused meanwhile starts a new dict, so hold on to this one.
                secrets = self._secrets
                for reference in wanted:
                    if reference not in secrets:
                        secrets[reference] = await self._read_reference(reference)
            if not self.stdio:  # A header cannot end in a space or line break.
                secrets = {reference: value.strip() for reference, value in secrets.items()}
            filled = op_refs.fill(values, secrets)
            if not self.stdio:
                if not all(value.isascii() and value.isprintable() for value in filled.values()):
                    raise op_refs.SecretReferenceError(
                        "a 1Password value in its headers has a line break or another "
                        "character that a header cannot hold."
                    )
        except op_refs.SecretReferenceError as error:
            self._secrets = {}
            message = f"MCP server '{self.name}': {error}"
            self._unread = (self._unread[0] + 1, message)
            raise MCPConnectError(self.name, message) from error
        setattr(self.transport, field, filled)

    async def _read_reference(self, reference: str) -> str:
        """Its value. `close` cuts this short, and nothing is launched after it."""
        self._refuse_if_closed()
        self._read = asyncio.ensure_future(op_refs.read(reference))
        try:
            value = await self._read
        except asyncio.CancelledError:
            if not asyncio.current_task().cancelling():
                self._refuse_if_closed()
            raise
        finally:
            self._read = None
        self._refuse_if_closed()
        return value

    def _forget_entering_task(self) -> None:
        """Drop FastMCP's record of the task that connected.

        FastMCP files each hold under the entering task until that task's own
        exit; ours exits in another one, so the finished run task (and the context
        it keeps) would stay referenced until the next connect. Exiting from
        another task without the record still releases the hold.
        """
        holds = getattr(getattr(self.toolset, "client", None), "_context_session_tasks", None)
        if isinstance(holds, dict):
            holds.pop(asyncio.current_task(), None)

    async def _disconnect(self) -> None:
        """Under `_lock`. A cancelled caller does not cut the exit short."""
        self._open = False
        await asyncio.shield(self._background(self._exit()))

    async def _exit(self) -> None:
        try:
            await self.toolset.__aexit__(None, None, None)
        except Exception:  # Gone already: whoever was using it has been told.
            logger.debug("MCP server %r failed to disconnect", self.name, exc_info=True)

    def _background(self, work: Any) -> asyncio.Task:
        task = asyncio.ensure_future(work)
        self._stopping.add(task)
        task.add_done_callback(self._stopping.discard)
        return task

    async def _disconnect_unused(self) -> None:
        async with self._lock:
            if self._open and (self.closed or not self._active):
                await self._disconnect()

    def close(self) -> None:
        """Refuse any further use and disconnect in the background, for good."""
        self.closed = True
        if self._read is not None:
            self._read.cancel()
        if self._idle is not None:
            self._idle.cancel()
        # Without a loop, its shutdown has already ended the connection. One still
        # being made sees `closed` itself.
        with contextlib.suppress(RuntimeError):
            asyncio.get_running_loop()
            self._background(self._disconnect_unused())

    async def aclose(self) -> None:
        self.close()
        await self.stopped()

    @property
    def stopping(self) -> bool:
        return bool(self._stopping)

    async def stopped(self) -> None:
        while self._stopping:
            await asyncio.wait(set(self._stopping))

    @contextlib.asynccontextmanager
    async def _connection(self):
        """The open connection, kept open while in use; whether this opened it."""
        opened = await self.connect()
        self._active += 1
        self._unused.clear()
        if self._idle is not None:
            self._idle.cancel()
        try:
            yield opened
        finally:
            self._active -= 1
            if not self._active:
                self._unused.set()
            if not self.stdio and not self._active and not self.closed:
                self._idle = asyncio.get_running_loop().call_later(
                    HTTP_IDLE_SECONDS, lambda: self._background(self._disconnect_unused())
                )

    def _refused(self) -> bool:
        """Whether the endpoint's last answer was that the credentials won't do."""
        return getattr(self.transport, "failed_status", None) in (401, 403)

    async def _request(self, send: Callable[[], Awaitable[Any]]) -> Any:
        """`send` over a live connection.

        An HTTP server forgets sessions (it restarted, or tired of an old one) and
        says so instead of acting, so that alone is sent again. Anything else may
        have taken effect, and is the model's to judge; the next request reconnects.
        """
        for retried in (False, True):
            async with self._connection() as opened:
                try:
                    result = await send()
                except Exception as error:
                    forgotten = _session_forgotten(error)
                    if forgotten or _unanswered(error):
                        self._suspect = not self.stdio
                    if self._secrets and self._refused():
                        # A key changed in 1Password: reconnect with the new one.
                        self._secrets = {}
                        self._suspect = True
                    if retried or opened or not forgotten:
                        raise
                else:
                    if self._unreachable and self.status.error == self._unreachable:
                        self.status.error = ""
                    self._unreachable = ""
                    return result
            # The session is replaced once nobody uses it; parallel requests are
            # being told the same.
            with contextlib.suppress(TimeoutError):
                async with asyncio.timeout(FORGOTTEN_WAIT_SECONDS):
                    await self._unused.wait()

    async def sign_in(self) -> None:
        """Connect, signing in if need be. Only a failed sign-in counts against it.

        Listing its tools too: some servers check a token no sooner.
        """
        await self.connect()
        try:
            await self._request(self.toolset.list_tools)
        except Exception as error:
            if auth_failure(error) is not None:
                raise

    # Its tools

    def known_catalog(self) -> ServerCatalog | None:
        """Its tools as last listed, in this conversation or an earlier one."""
        if self._catalog is None and self.config is not None:
            from pcode.mcp import active_profile_id
            from pcode.mcp_proxy import load_disk_catalog

            self._catalog = load_disk_catalog(
                self.name, self.config, active_profile_id(), raw_entry=self.raw_entry
            )
        return self._catalog

    async def catalog(self, ctx: Any, *, refresh: bool = False) -> ServerCatalog:
        """Its tools: from the server when connected (or `refresh`), else as last listed."""
        if not refresh and not self.connected and (known := self.known_catalog()) is not None:
            return known
        from pcode.mcp_proxy import catalog_from_tools

        # `MCPToolset` caches the list until the server says that it changed,
        # which not every server does.
        if refresh:
            self._forget_listing()
        tools = await self._request(lambda: self.toolset.get_tools(ctx))
        catalog = catalog_from_tools(tools, instructions=self._instructions())
        if not self._listed or self._catalog is None or not self._catalog.same_as(catalog):
            self._catalog = catalog
            self._listed = True
            # Once closed, a sign-out may have deleted the saved one for good.
            if self.config is not None and not self.closed:
                from pcode.mcp import active_profile_id
                from pcode.mcp_proxy import save_disk_catalog

                save_disk_catalog(
                    self.name, self.config, active_profile_id(), catalog, raw_entry=self.raw_entry
                )
        return self._catalog

    def _instructions(self) -> str | None:
        try:
            return self.toolset.instructions
        except AttributeError:
            return None

    def _forget_listing(self) -> None:
        """Have the next listing ask the server. FastMCP's own cache, as above."""
        if getattr(self.toolset, "_cached_tools", None) is not None:
            self.toolset._cached_tools = None

    def forget_catalog(self) -> None:
        self._catalog = None
        self._listed = False
        self._forget_listing()
        if self.config is not None:
            from pcode.mcp import active_profile_id
            from pcode.mcp_proxy import delete_disk_catalog

            delete_disk_catalog(
                self.name, self.config, active_profile_id(), raw_entry=self.raw_entry
            )

    async def call(self, tool: CachedTool, args: dict[str, Any], ctx: Any) -> Any:
        """Call one tool. A failed sign-in raises as itself, not as a closed connection."""
        from pydantic_ai.exceptions import ModelRetry

        from pcode.mcp import MCPConnectError

        if self.config is not None and self.config.approve:
            from pcode.mcp_approval import approve

            # A saved listing may be older than the tool's right to skip the prompt.
            if not self._listed or not self.connected:
                tool = (await self.catalog(ctx, refresh=True)).by_name().get(tool.name, tool)
            await approve(self.name, tool, args, self._ask)

        async def send() -> Any:
            target = await self.toolset.get_tool_for_tool_def(tool.to_tool_def(), ctx)
            return await self.toolset.call_tool(tool.name, args, ctx, target)

        outcomes = None
        referenced = bool(self._secrets)
        try:
            async with (
                self._confirmation.calling() if self._confirmation else contextlib.nullcontext()
            ) as outcomes:
                result = await self._request(send)
        except Exception as error:
            if outcomes:
                # An isError response after elicitation isn't permission to retry.
                result = {"error": getattr(error, "message", type(error).__name__)}
            else:
                failure = getattr(self.auth, "failure", None)
                if failure is not None and auth_failure(failure) is not None:
                    raise failure from error
                if referenced and self._refused() and not isinstance(error, MCPConnectError):
                    raise ModelRetry(
                        f"MCP server '{self.name}' refused its credentials, so the call was not "
                        "made. The next call reads them from 1Password again: try once more, and "
                        "if it is refused again, tell the user."
                    ) from error
                if auth_failure(error) is None and (reason := _unanswered(error)):
                    raise ModelRetry(
                        f"MCP server '{self.name}' gave no proper answer to the call ({reason}), "
                        "which may or may not have taken effect. Check before repeating it."
                    ) from error
                raise
        else:
            if not self.closed:  # Else it says nothing about the server that replaced it.
                self.status.signed_in()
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

    # What is wrong with it

    def failed(self, error: BaseException) -> str:
        """Record why it cannot be used and tell the user; the message for the model.

        Once `closed` it is not what the user has enabled, so neither is done.
        """
        from pcode.mcp_oauth import SignInRequired

        told = False
        sign_in = False
        if auth_failure(error) is None:
            message = (
                f"MCP server '{self.name}' failed to connect ({type(error).__name__}); "
                "continuing without its tools this turn."
            )
        elif sign_in := find_cause(error, SignInRequired) is not None:
            message = (
                f"MCP server '{self.name}' needs a browser sign-in (the saved one is missing, "
                f"expired or revoked): run `/mcp enable {self.name}`."
            )
            told = self.status.needs_sign_in
        else:
            reason = registration_message(error) or (
                f"OAuth sign-in failed ({type(auth_failure(error)).__name__}). To start over, "
                f"run `/mcp logout {self.name}`, then `/mcp enable {self.name}`."
            )
            message = f"MCP server '{self.name}' is unavailable. {reason}"
            told = self.status.error == message
        if self.closed:
            return message
        self.status.error = message
        self._unreachable = "" if auth_failure(error) else message
        if sign_in:
            self.status.needs_sign_in = True
            self.status.challenge = getattr(self.auth, "challenge", None)
        if not told:
            self.on_failure(error)
        return message


def _no_run_context():
    """Clear Pydantic AI's ambient run context while a server connects.

    The connection's background tasks snapshot the context they start in, so
    a connection outliving its turn would otherwise pin that run's agent and
    messages until the server stops.
    """
    try:
        from pydantic_ai._run_context import set_current_run_context
    except ImportError:
        return contextlib.nullcontext()
    return set_current_run_context(None)


def _protocol_error(error: BaseException) -> Any:
    """The MCP error that answered the request, unless the tool itself reported one."""
    from mcp.shared.exceptions import MCPError

    if type(error).__module__.startswith("pcode"):
        return None  # Connecting failed, so there was no request.
    # `MCPToolset` raises both as `ModelRetry`, but only the former has a cause.
    return find_cause(error.__cause__ or error, MCPError)


def _session_forgotten(error: BaseException) -> bool:
    """Whether the MCP SDK read a 404 for its session: refused before it was acted on."""
    failure = _protocol_error(error)
    return failure is not None and failure.message == "Session terminated"


def _unanswered(error: BaseException) -> str:
    """Why a request got no answer from the server, so its fate is unknown; else ""."""
    from mcp_types import REQUEST_TIMEOUT

    failure = _protocol_error(error)
    if failure is None:
        # FastMCP raises what ended its session task as it was.
        ours = type(error).__module__.startswith(("pydantic_ai", "pcode"))
        return "" if ours else type(error).__name__
    # The MCP SDK's own words for a lost connection and an HTTP error with no MCP
    # answer in it. Any other error is the server's answer.
    if failure.code == REQUEST_TIMEOUT:
        return "it timed out"
    if failure.message in ("Connection closed", "Server returned an error response"):
        return failure.message
    return ""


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


def _connect_failure(
    server: str,
    config: ServerConfig | None,
    status: int | None,
    oauth_challenge: bool,
    error: Exception,
) -> str:
    if status is None or config is None:
        return f"MCP server '{server}' failed to connect ({type(error).__name__})."
    from http import HTTPStatus

    from pcode.mcp import config_path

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
    from mcp_types import METHOD_NOT_FOUND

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
            if response.status_code == 404 and "mcp-session-id" in request.headers:
                # The spec's answer for a session it forgot. The SDK only reads it as
                # one without an MCP error in the body, which its own server sends.
                if str(METHOD_NOT_FOUND).encode() not in await response.aread():
                    response.headers["content-type"] = "text/plain"

    return RecordingTransport


def build_server(
    name: str, raw: Any, *, interactive: bool = True, workspace: Path | None = None
) -> McpServer:
    """Construct a server from its `mcp.json` entry. Nothing connects yet.

    A non-interactive OAuth server may use stored tokens and refresh them, but
    fails with SignInRequired rather than opening a browser.
    """
    from pcode.mcp import _config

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
                client, http = config.url, {"headers": config.headers, "auth": auth}
            else:
                client = _recording_transport()(config.url, headers=config.headers, auth=auth)
                http = {}
            toolset = MCPToolset(
                client,
                id=name,
                **http,
                # The default five-second handshake deadline also covers OAuth.
                **({"init_timeout": SIGN_IN_TIMEOUT} if auth is not None else {}),
            )
    except ValueError, TypeError:
        raise ValueError(
            f"Cannot configure MCP server '{name}'; check its transport options."
        ) from None
    return McpServer(
        name, toolset, config=config, raw_entry=dict(raw) if isinstance(raw, dict) else None
    )
