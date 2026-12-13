"""Thin, reusable, server-agnostic MCP client with a sync-over-async bridge.

Option B (from mcp-client-plan.md §6): one persistent asyncio loop in a
daemon thread. Sync callers submit coroutines via
``asyncio.run_coroutine_threadsafe`` and block on the returned
``concurrent.futures.Future``. Stdlib only — no anyio.

Connections are lazily created on first use and cached in a pool keyed by
server name. The transport branch runs once per server, not per call.
"""

from __future__ import annotations

import asyncio
import atexit
import json
import os
import threading
from contextlib import AsyncExitStack
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any



# --------------------------------------------------------------------------- #
# Server spec
# --------------------------------------------------------------------------- #

@dataclass
class ServerSpec:
    """Launch parameters for one MCP server (one block in mcp_servers.json)."""

    name: str
    transport: str  # "stdio" | "streamable-http" | "sse"
    command: str
    args: list[str] = field(default_factory=list)
    env: dict[str, str] = field(default_factory=dict)
    tool_filter: list[str] | None = None
    description: str = ""


# --------------------------------------------------------------------------- #
# Config loading
# --------------------------------------------------------------------------- #

CONFIG_PATH = Path(__file__).resolve().parent / "mcp_servers.json"


def _expand_env(value: str) -> str:
    """Expand ``${VAR}`` references in a string from the process environment."""
    return os.path.expandvars(value)


def _load_dotenv() -> None:
    """Minimal .env loader — no external dependency.

    Reads KEY=VALUE lines from .env in the project root and sets them
    in os.environ (without overwriting existing vars).
    """
    env_path = Path(__file__).resolve().parent / ".env"
    if not env_path.exists():
        return
    for line in env_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        key = key.strip()
        value = value.strip().strip('"').strip("'")
        os.environ.setdefault(key, value)


def load_specs(config_path: Path = CONFIG_PATH) -> dict[str, ServerSpec]:
    """Load and parse all server specs from the JSON config file."""
    _load_dotenv()
    raw = json.loads(config_path.read_text(encoding="utf-8"))
    specs: dict[str, ServerSpec] = {}
    for name, block in raw.items():
        env = {
            k: _expand_env(v) if isinstance(v, str) else v
            for k, v in block.get("env", {}).items()
        }
        specs[name] = ServerSpec(
            name=name,
            transport=block.get("transport", "stdio"),
            command=block["command"],
            args=block.get("args", []),
            env=env,
            tool_filter=block.get("tool_filter"),
            description=block.get("description", ""),
        )
    return specs


# --------------------------------------------------------------------------- #
# Per-server client
# --------------------------------------------------------------------------- #

class MCPClient:
    """One subprocess + one session per MCP server.

    The connection is opened lazily on the first ``list_tools`` or
    ``call_tool`` call. All async work is submitted to the shared
    background event loop.
    """

    def __init__(self, spec: ServerSpec, loop: asyncio.AbstractEventLoop) -> None:
        self._spec = spec
        self._loop = loop
        self._session: Any = None
        self._stack: AsyncExitStack | None = None
        self._closed = False

    # -- connection lifecycle ------------------------------------------------ #

    def _ensure_connected(self) -> None:
        """Open the connection on the background loop (idempotent)."""
        if self._session is not None:
            return
        fut = asyncio.run_coroutine_threadsafe(self._connect(), self._loop)
        fut.result(timeout=30)

    async def _connect(self) -> None:
        from mcp import ClientSession

        spec = self._spec
        stack = AsyncExitStack()

        if spec.transport == "stdio":
            from mcp.client.stdio import StdioServerParameters, stdio_client

            # Merge spec env with parent env so PATH, HOME, etc. are preserved
            merged_env = {**os.environ, **spec.env} if spec.env else None
            params = StdioServerParameters(
                command=spec.command,
                args=spec.args,
                env=merged_env,
            )
            read, write = await stack.enter_async_context(stdio_client(params))
        elif spec.transport == "streamable-http":
            from mcp.client.streamable_http import streamablehttp_client

            read, write = await stack.enter_async_context(
                streamablehttp_client(spec.command)
            )
        elif spec.transport == "sse":
            from mcp.client.sse import sse_client

            read, write = await stack.enter_async_context(sse_client(spec.command))
        else:
            raise ValueError(f"unknown transport: {spec.transport!r}")

        session = await stack.enter_async_context(ClientSession(read, write))
        await session.initialize()

        self._stack = stack
        self._session = session

    def close(self) -> None:
        """Tear down the session and subprocess. Safe to call multiple times."""
        if self._closed:
            return
        self._closed = True
        if self._stack is not None:
            fut = asyncio.run_coroutine_threadsafe(self._stack.aclose(), self._loop)
            fut.result(timeout=10)
            self._stack = None
            self._session = None

    # -- public API ---------------------------------------------------------- #

    def list_tools(self) -> list[dict[str, Any]]:
        """Return discovered tool schemas from ``tools/list``.

        Each entry is a plain dict with ``name``, ``description``, and
        ``inputSchema`` keys (the harness TOOLS shape).
        """
        self._ensure_connected()
        fut = asyncio.run_coroutine_threadsafe(
            self._session.list_tools(), self._loop
        )
        result = fut.result(timeout=30)
        tools: list[dict[str, Any]] = []
        for tool in result.tools:
            entry: dict[str, Any] = {
                "name": tool.name,
                "description": tool.description or "",
            }
            if tool.input_schema is not None:
                entry["inputSchema"] = tool.input_schema
            tools.append(entry)
        return tools

    def call_tool(self, name: str, args: dict[str, Any]) -> str:
        """Call a tool by name and return the result as a string."""
        self._ensure_connected()
        fut = asyncio.run_coroutine_threadsafe(
            self._session.call_tool(name, args), self._loop
        )
        result = fut.result(timeout=30)
        # CallToolResult.content is a list of content items.
        # Extract text from text-type items; fall back to str() for others.
        parts: list[str] = []
        for item in result.content:
            if hasattr(item, "text"):
                parts.append(item.text)
            else:
                parts.append(str(item))
        return "\n".join(parts) if parts else ""


# --------------------------------------------------------------------------- #
# Connection pool (module-level singleton)
# --------------------------------------------------------------------------- #

class MCPClientPool:
    """Lazy pool of ``MCPClient`` instances, one per server in the config.

    The background event loop and daemon thread are started on the first
    ``get_client`` call. ``close_all`` (wired to ``atexit``) tears down
    every client and stops the loop.
    """

    def __init__(self, config_path: Path = CONFIG_PATH) -> None:
        self._specs = load_specs(config_path)
        self._clients: dict[str, MCPClient] = {}
        self._loop: asyncio.AbstractEventLoop | None = None
        self._thread: threading.Thread | None = None
        self._started = False

    def _ensure_loop(self) -> None:
        if self._started:
            return
        self._loop = asyncio.new_event_loop()
        self._thread = threading.Thread(
            target=self._loop.run_forever, daemon=True, name="mcp-loop"
        )
        self._thread.start()
        self._started = True

    def get_client(self, server_name: str) -> MCPClient:
        """Return the cached client for *server_name*, creating it on first use.

        The transport branch and subprocess spawn happen once (on the first
        ``list_tools`` / ``call_tool`` call), not here.
        """
        if server_name not in self._clients:
            if server_name not in self._specs:
                raise KeyError(f"unknown MCP server: {server_name!r}")
            self._ensure_loop()
            assert self._loop is not None
            self._clients[server_name] = MCPClient(self._specs[server_name], self._loop)
        return self._clients[server_name]

    def close_all(self) -> None:
        """Close every client and stop the background loop."""
        for client in self._clients.values():
            client.close()
        self._clients.clear()
        if self._loop is not None and self._thread is not None:
            self._loop.call_soon_threadsafe(self._loop.stop)
            self._thread.join(timeout=5)
            self._loop = None
            self._thread = None
            self._started = False


# Module-level singleton — the pool the adapter and CLI use.
_pool = MCPClientPool()
atexit.register(_pool.close_all)


def get_client(server_name: str) -> MCPClient:
    """Module-level convenience: get (or lazily create) a client by server name."""
    return _pool.get_client(server_name)
