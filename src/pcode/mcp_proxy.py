"""Fixed-schema MCP proxy (`mcp_search`, `mcp_call`) and cached server tool catalogs.

Providers without wire-level tool deferral (`claude:`, `google:`, `google-cloud:`,
`antigravity:`, `openai-chat:`) bust their prompt cache — or force an ACP
`session/resume` on Antigravity — whenever top-level tool declarations change.
Routing deferred MCP servers through two permanent tools whose schemas never
change eliminates both cache busts and schema bloat:

- `mcp_search`: returns matching tool names, descriptions, and JSON input schemas
  in the tool result (appended to history, leaving the cached prefix untouched).
- `mcp_call`: validates arguments against the cached schema, lazily connects the
  target server for the current turn, and invokes the tool.

Server tool catalogs are cached in memory (per session) and on disk (per profile
and structural server config, never storing credentials), so enabled servers do
not need to spawn or handshake on turns that never use them.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import math
import os
import re
import tempfile
import time
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Annotated, Any
from urllib.parse import urlsplit, urlunsplit

from pydantic import Field
from pydantic_ai import RunContext
from pydantic_ai.exceptions import ModelRetry
from pydantic_ai.tools import ToolDefinition
from pydantic_ai.toolsets import FunctionToolset

if TYPE_CHECKING:
    from pcode.mcp import ServerConfig

logger = logging.getLogger(__name__)

CATALOG_VERSION = 1
CATALOG_TTL_SECONDS = 24 * 3600
DEFAULT_SEARCH_LIMIT = 10
MAX_SEARCH_LIMIT = 25

_CAMEL_BOUNDARY = re.compile(r"([a-z0-9])([A-Z])")
_TOKEN_RE = re.compile(r"[a-z0-9]+")


@dataclass(frozen=True)
class CachedTool:
    """One MCP tool's metadata and JSON schema, independent of a live connection."""

    name: str
    description: str | None
    input_schema: dict[str, Any]
    metadata: dict[str, Any] | None = None
    return_schema: dict[str, Any] | None = None

    def to_dict(self) -> dict[str, Any]:
        entry: dict[str, Any] = {
            "name": self.name,
            "input_schema": self.input_schema,
        }
        if self.description:
            entry["description"] = self.description
        if self.metadata:
            entry["metadata"] = _json_safe(self.metadata)
        if self.return_schema:
            entry["return_schema"] = self.return_schema
        return entry

    @classmethod
    def from_dict(cls, data: Any) -> CachedTool | None:
        if not isinstance(data, dict):
            return None
        name = data.get("name")
        schema = data.get("input_schema")
        if not isinstance(name, str) or not name or not isinstance(schema, dict):
            return None
        description = data.get("description")
        if description is not None and not isinstance(description, str):
            description = None
        metadata = data.get("metadata")
        if metadata is not None and not isinstance(metadata, dict):
            metadata = None
        return_schema = data.get("return_schema")
        if return_schema is not None and not isinstance(return_schema, dict):
            return_schema = None
        return cls(
            name=name,
            description=description,
            input_schema=schema,
            metadata=metadata,
            return_schema=return_schema,
        )

    def to_tool_def(
        self, *, name: str | None = None, defer_loading: bool = False
    ) -> ToolDefinition:
        return ToolDefinition(
            name=name or self.name,
            description=self.description,
            parameters_json_schema=self.input_schema,
            defer_loading=defer_loading,
            metadata=self.metadata,
            return_schema=self.return_schema,
        )


@dataclass(frozen=True)
class ServerCatalog:
    """Cached tool listing and server instructions for one MCP server."""

    tools: tuple[CachedTool, ...]
    instructions: str | None = None
    cached_at: float = 0.0
    from_cache: bool = False

    def by_name(self) -> dict[str, CachedTool]:
        return {tool.name: tool for tool in self.tools}

    def to_dict(self) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "version": CATALOG_VERSION,
            "cached_at": self.cached_at,
            "tools": [tool.to_dict() for tool in self.tools],
        }
        if self.instructions:
            payload["instructions"] = self.instructions
        return payload

    @classmethod
    def from_dict(cls, data: Any, *, ttl: float = CATALOG_TTL_SECONDS) -> ServerCatalog | None:
        if not isinstance(data, dict) or data.get("version") != CATALOG_VERSION:
            return None
        cached_at = data.get("cached_at")
        if (
            isinstance(cached_at, bool)
            or not isinstance(cached_at, (int, float))
            or not math.isfinite(cached_at)
        ):
            return None
        if ttl > 0 and (time.time() - float(cached_at)) > ttl:
            return None
        raw_tools = data.get("tools")
        if not isinstance(raw_tools, list):
            return None
        tools: list[CachedTool] = []
        for item in raw_tools:
            parsed = CachedTool.from_dict(item)
            if parsed is None:
                return None
            tools.append(parsed)
        instructions = data.get("instructions")
        if instructions is not None and not isinstance(instructions, str):
            instructions = None
        return cls(
            tools=tuple(tools),
            instructions=instructions,
            cached_at=float(cached_at),
            from_cache=True,
        )


def _json_safe(value: Any) -> Any:
    try:
        return json.loads(json.dumps(value, default=str))
    except TypeError, ValueError:
        return None


def catalog_dir() -> Path:
    """Directory holding cached MCP server tool catalogs beside the library log."""
    from pcode.library_log import library_log_path

    return library_log_path().with_name("mcp-catalog")


def _sanitized_url(url: str | None) -> str | None:
    """Strip userinfo, query, and fragment so URL tokens never enter cache keys."""
    if not url:
        return url
    parsed = urlsplit(url)
    host = parsed.hostname or ""
    if ":" in host:
        host = f"[{host}]"
    netloc = f"{host}:{parsed.port}" if parsed.port else host
    return urlunsplit((parsed.scheme, netloc, parsed.path, "", ""))


def catalog_key(
    server: str,
    config: ServerConfig,
    profile_id: str,
    *,
    raw_entry: Mapping[str, Any] | None = None,
) -> str:
    """Stable hash of structural server config + profile; never hashes secret values.

    When `raw_entry` (the unexpanded `mcp.json` dict) is provided, `url` and
    `args` come from the unexpanded templates so `${SECRET}` values never enter
    the hash. Otherwise URL userinfo/query/fragment are stripped as a fallback.
    """
    raw_args = raw_entry.get("args") if isinstance(raw_entry, Mapping) else None
    raw_url = raw_entry.get("url") if isinstance(raw_entry, Mapping) else None
    structural = {
        "v": CATALOG_VERSION,
        "server": server,
        "profile": profile_id.strip().upper(),
        "command": config.command,
        "args": raw_args
        if isinstance(raw_args, list)
        else (config.args if raw_entry is None else None),
        "cwd": config.cwd,
        "sandbox": config.sandbox,
        "url": raw_url if isinstance(raw_url, str) else _sanitized_url(config.url),
        "auth": config.auth,
        "client_id": config.client_id,
        "header_keys": sorted(config.headers) if config.headers else [],
        "env_keys": sorted(config.env) if config.env else [],
    }
    raw = json.dumps(structural, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()[:32]


def _catalog_path(
    server: str,
    config: ServerConfig,
    profile_id: str,
    *,
    raw_entry: Mapping[str, Any] | None = None,
) -> Path:
    return catalog_dir() / f"{catalog_key(server, config, profile_id, raw_entry=raw_entry)}.json"


def load_disk_catalog(
    server: str,
    config: ServerConfig,
    profile_id: str,
    *,
    raw_entry: Mapping[str, Any] | None = None,
) -> ServerCatalog | None:
    """Best-effort read of a cached server catalog; returns None on miss, expiry, or error."""
    path = _catalog_path(server, config, profile_id, raw_entry=raw_entry)
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    except OSError, ValueError:
        return None
    return ServerCatalog.from_dict(data)


def save_disk_catalog(
    server: str,
    config: ServerConfig,
    profile_id: str,
    catalog: ServerCatalog,
    *,
    raw_entry: Mapping[str, Any] | None = None,
) -> None:
    """Best-effort atomic 0o600 write of a server catalog."""
    path = _catalog_path(server, config, profile_id, raw_entry=raw_entry)
    try:
        payload = json.dumps(catalog.to_dict(), sort_keys=True, default=str)
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        try:
            os.chmod(path.parent, 0o700)
        except OSError:
            pass
        fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".mcp-cat-", suffix=".tmp")
        try:
            try:
                os.fchmod(fd, 0o600)
                handle = os.fdopen(fd, "w", encoding="utf-8")
            except BaseException:
                os.close(fd)
                raise
            with handle:
                handle.write(payload)
            os.replace(tmp, path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
    except OSError, TypeError, ValueError:
        logger.debug("Could not write MCP catalog cache for %r", server, exc_info=True)


def delete_disk_catalog(
    server: str,
    config: ServerConfig,
    profile_id: str,
    *,
    raw_entry: Mapping[str, Any] | None = None,
) -> None:
    """Remove a cached catalog from disk, ignoring missing files or I/O errors."""
    try:
        _catalog_path(server, config, profile_id, raw_entry=raw_entry).unlink(missing_ok=True)
    except OSError:
        pass


def catalog_from_tools(
    tools: Mapping[str, Any], *, instructions: str | None = None
) -> ServerCatalog:
    """Build a `ServerCatalog` from `raw_toolset.get_tools(ctx)` results."""
    items: list[CachedTool] = []
    for raw_name, tool in tools.items():
        td = tool.tool_def
        items.append(
            CachedTool(
                name=raw_name,
                description=td.description,
                input_schema=dict(td.parameters_json_schema),
                metadata=dict(td.metadata) if isinstance(td.metadata, dict) else None,
                return_schema=(
                    dict(td.return_schema) if isinstance(td.return_schema, dict) else None
                ),
            )
        )
    return ServerCatalog(
        tools=tuple(items),
        instructions=instructions
        if isinstance(instructions, str) and instructions.strip()
        else None,
        cached_at=time.time(),
        from_cache=False,
    )


def catalog_from_mcp_tools(
    mcp_tools: list[Any], *, instructions: str | None = None
) -> ServerCatalog:
    """Build a `ServerCatalog` directly from `MCPToolset.list_tools()` items."""
    items: list[CachedTool] = []
    for mcp_tool in mcp_tools:
        # Mirror MCPToolset's visibility filter: skip UI-only tools.
        meta = getattr(mcp_tool, "meta", None)
        ui = meta.get("ui") if isinstance(meta, dict) else None
        visibility = ui.get("visibility") if isinstance(ui, dict) else None
        if isinstance(visibility, (list, tuple)) and "model" not in visibility:
            continue
        input_schema = (
            getattr(mcp_tool, "inputSchema", None)
            or getattr(mcp_tool, "input_schema", None)
            or {"type": "object", "properties": {}}
        )
        if not isinstance(input_schema, dict):
            input_schema = {"type": "object", "properties": {}}
        output_schema = getattr(mcp_tool, "outputSchema", None) or getattr(
            mcp_tool, "output_schema", None
        )
        if not isinstance(output_schema, dict):
            output_schema = None
        annotations = getattr(mcp_tool, "annotations", None)
        annotations_dict = (
            annotations.model_dump(by_alias=True) if hasattr(annotations, "model_dump") else None
        )
        execution = getattr(mcp_tool, "execution", None)
        task_support = (
            getattr(execution, "task_support", None)
            or getattr(execution, "taskSupport", None)
            or (execution.get("taskSupport") if isinstance(execution, dict) else None)
        )
        items.append(
            CachedTool(
                name=mcp_tool.name,
                description=getattr(mcp_tool, "description", None),
                input_schema=dict(input_schema),
                metadata={
                    "meta": meta,
                    "annotations": annotations_dict,
                    "task": task_support == "required",
                },
                return_schema=dict(output_schema) if output_schema else None,
            )
        )
    return ServerCatalog(
        tools=tuple(items),
        instructions=instructions
        if isinstance(instructions, str) and instructions.strip()
        else None,
        cached_at=time.time(),
        from_cache=False,
    )


def _tokenize(text: str) -> list[str]:
    """Lowercase alphanumeric tokens, splitting camelCase so `listIssues` matches `issues`."""
    expanded = _CAMEL_BOUNDARY.sub(r"\1 \2", text)
    return _TOKEN_RE.findall(expanded.lower())


def _score_tool(query: str, query_tokens: set[str], server: str, tool: CachedTool) -> int:
    q = query.strip().lower()
    raw_name = tool.name.lower()
    server_lower = server.lower()
    if q in (raw_name, f"{server_lower}_{raw_name}", f"mcp_{server_lower}_{raw_name}"):
        return 100

    name_tokens = set(_tokenize(tool.name))
    server_tokens = set(_tokenize(server))
    prop_names = ""
    props = tool.input_schema.get("properties")
    if isinstance(props, dict):
        prop_names = " ".join(str(key) for key in props)
    desc_text = f"{tool.description or ''} {prop_names}"
    desc_tokens = set(_tokenize(desc_text))
    desc_lower = desc_text.lower()

    score = 0
    for token in query_tokens:
        if token in name_tokens:
            score += 6
        elif len(token) >= 2 and any(token in nt for nt in name_tokens):
            score += 3
        if token in server_tokens:
            score += 4
        elif len(token) >= 2 and token in server_lower:
            score += 2
        if token in desc_tokens:
            score += 2
        elif len(token) >= 3 and token in desc_lower:
            score += 1
    return score


def search_catalogs(
    catalogs: Mapping[str, ServerCatalog],
    *,
    query: str = "",
    limit: int = DEFAULT_SEARCH_LIMIT,
    unavailable: Mapping[str, str] | None = None,
) -> dict[str, Any]:
    """Search across `catalogs` and return matches with full JSON input schemas."""
    clamped = max(1, min(MAX_SEARCH_LIMIT, int(limit)))
    cleaned = query.strip()

    if not cleaned:
        ordered = [
            (server, tool)
            for server in sorted(catalogs)
            for tool in sorted(catalogs[server].tools, key=lambda t: t.name)
        ]
    else:
        tokens = set(_tokenize(cleaned))
        if not tokens:
            ordered = [
                (server, tool)
                for server in sorted(catalogs)
                for tool in sorted(catalogs[server].tools, key=lambda t: t.name)
            ]
        else:
            scored: list[tuple[int, str, str, CachedTool]] = []
            for server, catalog in catalogs.items():
                for tool in catalog.tools:
                    score = _score_tool(cleaned, tokens, server, tool)
                    if score > 0:
                        scored.append((score, server, tool.name, tool))
            scored.sort(key=lambda item: (-item[0], item[1], item[2]))
            ordered = [(server, tool) for _, server, _, tool in scored]

    shown = ordered[:clamped]
    result_tools: list[dict[str, Any]] = []
    matched_servers: set[str] = set()
    for server, tool in shown:
        matched_servers.add(server)
        entry: dict[str, Any] = {
            "server": server,
            "tool": tool.name,
            "input_schema": tool.input_schema,
        }
        if tool.description:
            entry["description"] = tool.description
        result_tools.append(entry)

    payload: dict[str, Any] = {
        "tools": result_tools,
        "shown": len(result_tools),
        "total_matches": len(ordered),
    }

    instructions = {
        server: catalogs[server].instructions
        for server in sorted(matched_servers)
        if catalogs[server].instructions
    }
    if instructions:
        payload["server_instructions"] = instructions
    if unavailable:
        payload["unavailable"] = dict(unavailable)

    if not result_tools:
        counts = ", ".join(f"{s} ({len(c.tools)} tools)" for s, c in sorted(catalogs.items()))
        if counts:
            payload["note"] = (
                f"No tools matched {cleaned!r}. Searched: {counts}. "
                "Call mcp_search with an empty query and a server name to browse all its tools."
            )
        elif unavailable:
            payload["note"] = "Could not connect to the requested MCP server(s)."
        else:
            payload["note"] = "No tools available."
    elif len(ordered) > clamped:
        payload["note"] = (
            f"Showing {clamped} of {len(ordered)} matching tools. "
            "Pass a more specific query or server name to narrow results."
        )
    return payload


def validate_arguments(schema: dict[str, Any], arguments: dict[str, Any]) -> str | None:
    """Validate `arguments` against `schema`. Returns an error string, or None if valid.

    Broken schemas published by third-party servers are skipped rather than
    blocking calls: only genuine argument mismatches are rejected.
    """
    try:
        import jsonschema
        from jsonschema.validators import validator_for
    except ImportError:
        return None

    try:
        validator_cls = validator_for(schema)
        validator = validator_cls(schema)
        errors = list(validator.iter_errors(arguments))
    except jsonschema.SchemaError:
        return None
    except Exception:
        return None
    if not errors:
        return None
    lines: list[str] = []
    for err in errors[:5]:
        path = ".".join(str(part) for part in err.absolute_path)
        prefix = f"{path}: " if path else ""
        lines.append(f"- {prefix}{err.message}")
    return "\n".join(lines)


def _looks_like_unknown_tool(error: BaseException) -> bool:
    text = str(error).lower()
    return "unknown tool" in text or "tool not found" in text or "no such tool" in text


def build_proxy_toolset(live: Any) -> FunctionToolset:
    """Build the permanent `mcp_search` + `mcp_call` toolset bound to one `LiveServers` run."""

    async def mcp_search(
        ctx: RunContext[Any],
        query: Annotated[
            str,
            Field(
                description=(
                    "Space-separated keywords to match against MCP tool names, descriptions, "
                    "and parameters. Leave empty to list tools for the target server(s)."
                )
            ),
        ] = "",
        server: Annotated[
            str,
            Field(
                description=(
                    "Optional enabled MCP server name from <mcp-servers> to search only that "
                    "server (faster when multiple servers are enabled)."
                )
            ),
        ] = "",
        limit: Annotated[
            int,
            Field(description="Maximum number of matching tools to return (1-25, default 10)."),
        ] = DEFAULT_SEARCH_LIMIT,
    ) -> dict[str, Any]:
        """Search enabled MCP servers for tools and return JSON input schemas for `mcp_call`."""
        await live._sync_entered()
        enabled = sorted(live.state.enabled)
        if not enabled:
            return {
                "tools": [],
                "shown": 0,
                "total_matches": 0,
                "note": (
                    "No MCP servers are enabled. "
                    "Ask the user to enable one with /mcp enable <name>."
                ),
            }
        server_filter = server.strip()
        if server_filter:
            if server_filter not in live.state.enabled:
                return {
                    "tools": [],
                    "shown": 0,
                    "total_matches": 0,
                    "note": (
                        f"MCP server {server_filter!r} is not enabled. "
                        f"Enabled servers: {', '.join(enabled)}."
                    ),
                }
            targets = [server_filter]
        else:
            targets = enabled

        async def fetch(name: str) -> tuple[str, ServerCatalog | None]:
            entry = live._entered.get(name)
            if entry is None:
                return name, None
            _, wrapper = entry
            return name, await wrapper.catalog(ctx)

        fetched = await asyncio.gather(*(fetch(name) for name in targets))
        catalogs: dict[str, ServerCatalog] = {}
        unavailable: dict[str, str] = {}
        for name, catalog in fetched:
            if catalog is not None:
                catalogs[name] = catalog
            elif name in live.state.unavailable:
                unavailable[name] = live.state.unavailable[name]
            else:
                unavailable[name] = f"MCP server '{name}' is unavailable."

        return search_catalogs(catalogs, query=query, limit=limit, unavailable=unavailable)

    async def mcp_call(
        ctx: RunContext[Any],
        server: Annotated[
            str,
            Field(description="Name of the enabled MCP server (from <mcp-servers> or mcp_search)."),
        ],
        tool: Annotated[
            str,
            Field(description="Exact tool name returned by mcp_search."),
        ],
        arguments: Annotated[
            dict[str, Any] | None,
            Field(
                description="Arguments object matching the tool's input_schema from mcp_search.",
            ),
        ] = None,
    ) -> Any:
        """Invoke a tool on an enabled MCP server after checking its schema via `mcp_search`."""
        await live._sync_entered()
        server_name = server.strip()
        if server_name not in live.state.enabled:
            enabled = sorted(live.state.enabled)
            if enabled:
                raise ModelRetry(
                    f"MCP server {server_name!r} is not enabled. "
                    f"Enabled servers: {', '.join(enabled)}."
                )
            raise ModelRetry(
                f"MCP server {server_name!r} is not enabled (no MCP servers are enabled)."
            )

        entry = live._entered.get(server_name)
        if entry is None:
            raise ModelRetry(f"MCP server {server_name!r} is not available.")
        _, wrapper = entry

        catalog = await wrapper.catalog(ctx, raise_on_auth_error=True)
        if catalog is None:
            reason = live.state.unavailable.get(
                server_name, f"MCP server '{server_name}' failed to connect."
            )
            raise ModelRetry(reason)

        raw_name = tool.strip()
        by_name = catalog.by_name()
        prefix = f"mcp_{server_name}_"
        if raw_name not in by_name and raw_name.startswith(prefix):
            stripped = raw_name.removeprefix(prefix)
            if stripped in by_name:
                raw_name = stripped

        # Stale disk cache recovery: refresh once if a tool isn't in a cached catalog.
        if raw_name not in by_name and catalog.from_cache:
            refreshed = await wrapper.catalog(ctx, refresh=True, raise_on_auth_error=True)
            if refreshed is None:
                reason = live.state.unavailable.get(
                    server_name, f"MCP server '{server_name}' failed to connect."
                )
                raise ModelRetry(reason)
            catalog = refreshed
            by_name = catalog.by_name()
            if raw_name not in by_name and raw_name.startswith(prefix):
                stripped = raw_name.removeprefix(prefix)
                if stripped in by_name:
                    raw_name = stripped

        cached_tool = by_name.get(raw_name)
        if cached_tool is None:
            raise ModelRetry(
                f"MCP server {server_name!r} has no tool named {tool!r}. "
                f"Call mcp_search(server={server_name!r}) to inspect its tools."
            )

        call_args = dict(arguments) if isinstance(arguments, dict) else {}
        if err := validate_arguments(cached_tool.input_schema, call_args):
            raise ModelRetry(
                f"Invalid arguments for {server_name}/{raw_name}:\n{err}\n"
                f"Expected input_schema: {json.dumps(cached_tool.input_schema)}"
            )

        try:
            return await wrapper.call_raw_tool(raw_name, call_args, ctx, cached_tool)
        except ModelRetry as error:
            if _looks_like_unknown_tool(error):
                live.state.invalidate_catalog(server_name)
            raise

    return FunctionToolset([mcp_search, mcp_call], id="mcp_proxy")
