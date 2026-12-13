"""Generic, config-driven MCP adapter.

One module serves every server in mcp_servers.json. No server-specific logic.
The adapter bridges the MCP tool shape to the harness plugin contract:
  - discover_all() → for each server: list_tools() + tool_filter → harness TOOLS shape
  - Each server gets its own dispatch closure that knows which server to call.

Adding a new MCP server = a new block in mcp_servers.json. No new code, no
registry changes.
"""

from __future__ import annotations

import json
from typing import Any

from mcp_client import get_client, load_specs


def _map_tools(raw_tools: list[dict[str, Any]], tool_filter: list[str] | None) -> list[dict[str, Any]]:
    """Filter and map raw MCP tools to the harness TOOLS shape."""
    if tool_filter is not None:
        raw_tools = [t for t in raw_tools if t["name"] in tool_filter]

    tools: list[dict[str, Any]] = []
    for tool in raw_tools:
        tools.append({
            "type": "function",
            "function": {
                "name": tool["name"],
                "description": tool.get("description", ""),
                "parameters": tool.get(
                    "inputSchema", {"type": "object", "properties": {}}
                ),
            },
        })
    return tools


def _make_dispatch(server_name: str):
    """Return a dispatch closure bound to a specific MCP server."""

    def dispatch(tool_name: str, arguments_json: str | dict[str, Any]) -> str:
        if isinstance(arguments_json, str):
            try:
                args: dict[str, Any] = json.loads(arguments_json) if arguments_json else {}
            except json.JSONDecodeError as exc:
                return f"error: invalid JSON arguments: {exc}"
        else:
            args = arguments_json

        client = get_client(server_name)
        return client.call_tool(tool_name, args)

    return dispatch


def discover_all() -> list[dict[str, Any]]:
    """Discover all MCP servers and return one toolset dict per server.

    Each returned dict has:
      - id:       server name (used as app_id)
      - name:     human-readable name (server name, title-cased)
      - purpose:  description from mcp_servers.json
      - tools:    list of harness TOOLS entries
      - dispatch: closure that routes calls to the correct server
    """
    specs = load_specs()
    toolsets: list[dict[str, Any]] = []

    for server_name, spec in specs.items():
        client = get_client(server_name)
        raw_tools = client.list_tools()
        tools = _map_tools(raw_tools, spec.tool_filter)

        toolsets.append({
            "id": server_name,
            "name": server_name.replace("_", " ").title(),
            "purpose": spec.description,
            "tools": tools,
            "dispatch": _make_dispatch(server_name),
        })

    return toolsets
