"""MCP servers made of ordinary toolsets, for tests about something else."""

from pcode.mcp_server import McpServer


def direct_server(name, toolset):
    """As `"direct": true` would have it: its tools listed as `mcp_<name>_<tool>`."""
    server = McpServer(name, toolset)
    server.direct = True
    return server
