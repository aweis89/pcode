"""The enabled MCP servers as one agent run sees them.

The servers and their connections are the conversation's (`pcode.mcp_server`) and
outlive the run. What belongs to the run is which tools it was shown, and having
given up on a server: one that cannot be used costs its own calls, never the turn,
and is tried again by the next turn.
"""

from __future__ import annotations

from dataclasses import dataclass, field, replace
from typing import Any

from pydantic_ai.exceptions import ModelRetry, ToolFailed
from pydantic_ai.mcp import TOOL_SCHEMA_VALIDATOR
from pydantic_ai.toolsets import AbstractToolset, CombinedToolset, ToolsetTool

from pcode.mcp_errors import auth_failure
from pcode.mcp_proxy import (
    CachedTool,
    ServerCatalog,
    _looks_like_unknown_tool,
    build_proxy_toolset,
)
from pcode.mcp_server import McpServer


@dataclass(kw_only=True)
class ServerTool(ToolsetTool):
    item: CachedTool


@dataclass
class ServerTools(AbstractToolset):
    """One server in one run."""

    server: McpServer
    _gave_up: ModelRetry | ToolFailed | None = field(default=None, init=False, repr=False)
    _connects: int = field(default=0, init=False, repr=False)

    @property
    def id(self) -> str | None:
        return None

    @property
    def label(self) -> str:
        return f"MCP server '{self.server.name}'"

    def _give_up(self, error: Exception) -> ModelRetry | ToolFailed:
        """Leave this server alone for the rest of the turn; what its calls now raise.

        Only the user can fix a sign-in, so retrying must neither be suggested nor
        spend the retry budget that would end the turn.
        """
        message = self.server.failed(error)
        self._gave_up = (
            ModelRetry(message)
            if auth_failure(error) is None
            else ToolFailed(
                f"{message} Do not retry calls to this server; tell the user what it needs."
            )
        )
        return self.unavailable_error()

    def unavailable_error(self) -> ModelRetry | ToolFailed:
        """A fresh copy, so concurrent calls do not share a traceback."""
        gave_up = self._gave_up or ModelRetry(f"MCP server '{self.server.name}' is unavailable.")
        return type(gave_up)(gave_up.message)

    async def catalog(self, ctx, *, refresh: bool = False) -> ServerCatalog | None:
        """The server's tools, or `None` if it cannot be used this turn."""
        if self._gave_up is not None or self.server.closed:
            return None
        try:
            return await self.server.catalog(ctx, refresh=refresh)
        except Exception as error:
            if self.server.closed:
                return None
            self._give_up(error)
            return None

    async def get_tools(self, ctx) -> dict[str, Any]:
        catalog = await self.catalog(ctx)
        if catalog is None and isinstance(self._gave_up, ToolFailed):
            # Tools stay listed after a failed sign-in: calling one again then says
            # why it fails, where a missing tool would cost a retry.
            catalog = self.server.known_catalog()
        tools = {}
        for item in catalog.tools if catalog is not None else ():
            name = f"mcp_{self.server.name}_{item.name}"
            definition = item.to_tool_def(name=name, defer_loading=not self.server.direct)
            tools[name] = ServerTool(
                toolset=self,
                tool_def=definition,
                max_retries=ctx.max_retries,
                args_validator=TOOL_SCHEMA_VALIDATOR,
                item=item,
            )
        return tools

    async def call_tool(self, name, tool_args, ctx, tool) -> Any:
        return await self.call(tool.item, tool_args, replace(ctx, tool_name=tool.item.name))

    async def call(self, tool: CachedTool, args: dict[str, Any], ctx) -> Any:
        from pcode.mcp import MCPConnectError

        if self._gave_up is not None:
            raise self.unavailable_error()
        if not self._connects and self.server.connected:
            self._connects = 1  # By an earlier turn.
        # A subprocess that died is started again once per turn, not on every retry
        # of a call that keeps crashing it.
        if self.server.stdio and self._connects > 1 and not self.server.connected:
            raise self._give_up(ConnectionError("the server process exited"))
        try:
            self._connects += await self.server.connect()
        except ModelRetry:
            raise
        except Exception as error:
            raise self._give_up(error) from error
        try:
            return await self.server.call(tool, args, ctx)
        except ModelRetry as error:
            if _looks_like_unknown_tool(error):
                self.server.forget_catalog()
            raise
        except Exception as error:
            # The connection can be lost between connecting and calling, and opened again there.
            if auth_failure(error) is None and not isinstance(error, MCPConnectError):
                raise
            raise self._give_up(error) from error


@dataclass
class LiveServers(CombinedToolset):
    """The enabled servers as of each model request, not as of the turn's start.

    A run otherwise fixes its toolsets when it starts, so `/mcp enable` during a
    long turn would wait for the next one. Instead each step (a model request,
    or the tool calls answering one) compares the run's servers with
    `MCPState.enabled`. One instance per run (`for_run`), so concurrent runs (a
    side question, a worker) never share what they gave up on. (`visit_and_replace`
    would copy one without that state, but only durable execution calls it.)

    On providers without wire-level tool deferral (`claude:`, `google:`,
    `google-cloud:`, `antigravity:`, `openai-chat:`), deferred MCP servers are
    routed through two permanent proxy tools (`mcp_search`, `mcp_call`) instead
    of adding per-tool declarations, so `[tools]` stays byte-identical across
    discoveries and `/mcp enable`/`disable`.

    The `<mcp-servers>` notice reads `MCPState` itself a moment later, in
    `before_model_request`, so a change landing between the two can list a
    server one request before (or after) its tools. The next request agrees.
    """

    toolsets: list = field(default_factory=list)
    state: Any = None
    _views: dict[str, ServerTools] = field(default_factory=dict, init=False, repr=False)
    _proxy: Any = field(default=None, init=False, compare=False, repr=False)

    def __post_init__(self) -> None:
        self._proxy = build_proxy_toolset(self)

    async def for_run(self, ctx):
        return LiveServers(state=self.state)

    async def for_run_step(self, ctx):
        self._sync(ctx)
        return self

    # The connections are the conversation's: a run neither opens nor closes them.
    async def __aenter__(self):
        return self

    async def __aexit__(self, *args: Any) -> bool | None:
        return None

    def views(self) -> dict[str, ServerTools]:
        """This run's view of each server enabled now."""
        self._views = {
            name: view
            if (view := self._views.get(name)) is not None and view.server is server
            else ServerTools(server)
            for name, server in self.state.enabled.items()
        }
        return self._views

    def _sync(self, ctx) -> None:
        from pcode.mcp import _withholds_schemas

        views = list(self.views().values())
        if _withholds_schemas(ctx.model):
            self.toolsets = views
            return
        direct = [view for view in views if view.server.direct]
        if len(direct) < len(views):
            self.state.proxy_used = True
        capability = (getattr(ctx, "capabilities", None) or {}).get("mcp_servers")
        want_proxy = getattr(capability, "proxy", False) or self.state.proxy_used
        self.toolsets = ([self._proxy] if want_proxy else []) + direct
