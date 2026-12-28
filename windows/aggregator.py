"""Single-endpoint MCP aggregator for Desktop Commander + Cua Driver.

Runs as a stdio MCP server (hosted by mcp-proxy at /servers/all/mcp) and
proxies list_tools / call_tool over localhost StreamableHTTP to the existing
named endpoints served by mcp-proxy:
  - http://127.0.0.1:8080/servers/commander/mcp
  - http://127.0.0.1:8080/servers/desktop/mcp

Because it connects lazily over HTTP instead of spawning duplicate stdio
subprocesses, only one cua-driver and one desktop-commander instance run,
existing /servers/commander/mcp and /servers/desktop/mcp routes keep working,
and startup never blocks mcp-proxy.

Also appends result.structuredContent as JSON TextContent so clients that only
read content[] still receive structured fields (target_id, tab_id, etc.).
"""

from __future__ import annotations

import asyncio
import base64
import json
import sys
from contextlib import AsyncExitStack
from typing import Any

import mcp.types as types
from mcp.client.session import ClientSession
from mcp.client.streamable_http import streamablehttp_client
from mcp.server.lowlevel import Server
from mcp.server.stdio import stdio_server

UPSTREAMS: list[tuple[str, str]] = [
    ("commander", "http://127.0.0.1:8080/servers/commander/mcp"),
    ("desktop", "http://127.0.0.1:8080/servers/desktop/mcp"),
]

# Keep /servers/all/mcp under Gemini's per-server tool count/payload limit
# (63 tools / ~232 KB passed; 88 tools / ~287 KB was rejected).
DESKTOP_SKIP_TOOLS: set[str] = {
    # Deprecated / legacy / installer / updater
    "get_accessibility_tree",
    "replay_trajectory",
    "install_ffmpeg",
    "install_extension",
    "check_for_update",
    "page",
    # Agent cursor cosmetics
    "set_agent_cursor_motion",
    "set_agent_cursor_theme",
    "set_agent_cursor_badge",
    "set_agent_cursor_enabled",
    "get_agent_cursor_state",
    # Recording & low-level diagnostics
    "start_recording",
    "stop_recording",
    "get_recording_state",
    "debug_window_info",
    "check_permissions",
    # Session / rare helpers
    "start_session",
    "end_session",
    "get_session",
    "list_sessions",
    "get_guide",
    "browser_motion_policy",
    "parse_visual_regions",
    "verify_state",
    "zoom",
    # Avoid colliding with commander's get_config
    "get_config",
}

MAX_DESC_CHARS = 450


def _compact_description(desc: str | None) -> str | None:
    if not desc or len(desc) <= MAX_DESC_CHARS:
        return desc
    head = desc[:MAX_DESC_CHARS].rsplit("\n", 1)[0].strip()
    if len(head) < 120:
        head = desc[:MAX_DESC_CHARS].strip()
    return head + " ..."


# Matches MCPControl's three-node bridge emblem (see make-icon.ps1).
_ICON_SVG = (
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">'
    '<defs><linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">'
    '<stop offset="0%" stop-color="#1c2330"/>'
    '<stop offset="100%" stop-color="#10141d"/>'
    '</linearGradient></defs>'
    '<rect x="4" y="4" width="56" height="56" rx="14" fill="url(#bg)" '    'stroke="#34d399" stroke-opacity="0.65" stroke-width="2.2"/>'
    '<g stroke="#38bdf8" stroke-opacity="0.88" stroke-width="3.8" '    'stroke-linecap="round">'
    '<line x1="32" y1="16.6" x2="17.9" y2="43.5"/>'
    '<line x1="32" y1="16.6" x2="46.1" y2="43.5"/>'
    '<line x1="17.9" y1="43.5" x2="46.1" y2="43.5"/>'
    '</g>'
    '<circle cx="32" cy="16.6" r="6.1" fill="#34d399"/>'
    '<circle cx="17.9" cy="43.5" r="6.1" fill="#38bdf8"/>'
    '<circle cx="46.1" cy="43.5" r="6.1" fill="#e0f2fe"/>'
    '<circle cx="32" cy="33.3" r="2.9" fill="#34d399" fill-opacity="0.94"/>'
    '</svg>'
)
_SERVER_ICON = types.Icon(
    src="data:image/svg+xml;base64," + base64.b64encode(_ICON_SVG.encode("utf-8")).decode("ascii"),
    mimeType="image/svg+xml",
    sizes=["any"],
)

server = Server(
    "windows-mcp-all",
    icons=[_SERVER_ICON],
)

_lock = asyncio.Lock()
_tool_routes: dict[str, tuple[str, str]] = {}
_cached_tools: list[types.Tool] | None = None


async def _list_upstream_tools(url: str) -> list[types.Tool]:
    async with AsyncExitStack() as stack:
        read, write, _ = await stack.enter_async_context(streamablehttp_client(url))
        session = await stack.enter_async_context(ClientSession(read, write))
        await session.initialize()
        res = await session.list_tools()
        return list(res.tools)


async def _ensure_tools(force: bool = False) -> list[types.Tool]:
    global _cached_tools, _tool_routes
    async with _lock:
        if _cached_tools is not None and not force:
            return _cached_tools

        tools: list[types.Tool] = []
        routes: dict[str, tuple[str, str]] = {}
        seen: set[str] = set()

        for prefix, url in UPSTREAMS:
            try:
                upstream_tools = await _list_upstream_tools(url)
            except Exception as exc:
                print(
                    f"[aggregator] failed to list tools from {prefix} ({url}): {exc}",
                    file=sys.stderr,
                    flush=True,
                )
                continue

            for t in upstream_tools:
                if prefix == "desktop" and t.name in DESKTOP_SKIP_TOOLS:
                    continue
                exposed = t.name
                if exposed in seen:
                    exposed = f"{prefix}__{t.name}"
                seen.add(exposed)
                routes[exposed] = (url, t.name)
                updates: dict[str, Any] = {}
                if exposed != t.name:
                    updates["name"] = exposed
                short_desc = _compact_description(t.description)
                if short_desc != t.description:
                    updates["description"] = short_desc
                tools.append(t.model_copy(update=updates) if updates else t)

        if tools:
            _cached_tools = tools
            _tool_routes = routes
        return tools


@server.list_tools()
async def handle_list_tools() -> list[types.Tool]:
    return await _ensure_tools(force=False)


def _has_structured_payload(
    content: list[types.ContentBlock], structured: Any
) -> bool:
    for c in content:
        if not isinstance(c, types.TextContent):
            continue
        txt = c.text.strip()
        if not txt or txt[0] not in "{[":
            continue
        try:
            if json.loads(txt) == structured:
                return True
        except Exception:
            continue
    return False


def _merge_structured_content(result: types.CallToolResult) -> list[types.ContentBlock]:
    content: list[types.ContentBlock] = list(result.content or [])
    if result.structuredContent is not None and not _has_structured_payload(
        content, result.structuredContent
    ):
        try:
            payload = json.dumps(result.structuredContent, ensure_ascii=False, indent=2)
            content.append(types.TextContent(type="text", text=payload))
        except Exception:
            pass
    return content


@server.call_tool()
async def handle_call_tool(
    name: str, arguments: dict[str, Any] | None
) -> types.CallToolResult:
    if name not in _tool_routes:
        await _ensure_tools(force=True)

    route = _tool_routes.get(name)
    if route is None:
        return types.CallToolResult(
            isError=True,
            content=[types.TextContent(type="text", text=f"Unknown tool: {name}")],
        )

    url, real_name = route
    try:
        async with AsyncExitStack() as stack:
            read, write, _ = await stack.enter_async_context(streamablehttp_client(url))
            session = await stack.enter_async_context(ClientSession(read, write))
            await session.initialize()
            res = await session.call_tool(real_name, arguments or {})
            # Preserve structuredContent: clients validate it against the tool's
            # outputSchema. Keep a text copy for clients that only read content[].
            return types.CallToolResult(
                content=_merge_structured_content(res),
                structuredContent=res.structuredContent,
                isError=res.isError,
            )
    except Exception as exc:
        return types.CallToolResult(
            isError=True,
            content=[types.TextContent(type="text", text=f"Upstream call failed ({real_name}): {exc}")],
        )


async def main() -> None:
    async with stdio_server() as (read_stream, write_stream):
        await server.run(
            read_stream,
            write_stream,
            server.create_initialization_options(),
        )


if __name__ == "__main__":
    asyncio.run(main())
