"""HTTP routes for tool connections (MCP servers and plugins). Registered by ``server.build_app`` with its prefix pairs."""
import logging

from aiohttp import web

from .profiles import ProfileError
from .tool_mcp import McpService, ToolError
from .tool_plugins import PluginsService

logger = logging.getLogger(__name__)

_TOOLS_MCP = web.AppKey("tools_mcp", McpService)
_TOOLS_PLUGINS = web.AppKey("tools_plugins", PluginsService)


def _server_module():
    from . import server  # late import: server imports this module for ROUTES
    return server


async def _attempt(call):
    """``(result, None)`` or ``(None, error response)``."""
    try:
        return await call, None
    except (ToolError, ProfileError) as exc:
        return None, web.json_response({"error": exc.error, **exc.extra}, status=exc.status)
    except Exception as exc:
        logger.error("hermes-app: tools call failed (%s)", type(exc).__name__)  # type only: no messages, no paths
        return None, web.json_response({"error": "tools unavailable"}, status=500)


async def _tools_call(call, status: int = 200) -> web.Response:
    result, failure = await _attempt(call)
    return failure if failure is not None else web.json_response(result, status=status)


def _mcp(request: web.Request) -> McpService:
    return request.app[_TOOLS_MCP]


def _target(request: web.Request) -> tuple[str, str]:
    return request.match_info["name"], request.match_info["server"]


def _log_event(request: web.Request, title: str, lines: list[str]) -> None:
    _server_module()._adapter_of(request).log_tool_event(title, "\n".join(lines))


async def list_mcp(request: web.Request) -> web.Response:
    return await _tools_call(_mcp(request).list(request.match_info["name"]))


async def create_mcp(request: web.Request) -> web.Response:
    body = await _server_module()._json_body(request)
    name = request.match_info["name"]
    result, failure = await _attempt(_mcp(request).create(name, body))
    if failure is not None:
        return failure
    added = result.pop("stdio_added", None)  # never in the response
    if added:
        env_keys = ", ".join(added["env_keys"]) or "없음"
        _log_event(request, f"명령형 MCP 추가: {body['name']}", [  # the service validated the name
            f"프로필: {name}",
            f"명령: {added['command_line']}",
            f"환경 변수: {env_keys}",
            "상태: 꺼짐 · " + ("시험 통과" if added["test_ok"] else "시험 실패"),
        ])
    return web.json_response(result, status=201)


async def get_mcp(request: web.Request) -> web.Response:
    return await _tools_call(_mcp(request).detail(*_target(request)))


async def delete_mcp(request: web.Request) -> web.Response:
    return await _tools_call(_mcp(request).delete(*_target(request)))


async def put_mcp_enabled(request: web.Request) -> web.Response:
    body = await _server_module()._json_body(request)
    name, server = _target(request)
    result, failure = await _attempt(_mcp(request).set_enabled(name, server, body.get("enabled")))
    if failure is not None:
        return failure
    turned_on = result.pop("stdio_enabled", None)  # never in the response; only an off -> on change
    if turned_on:
        _log_event(request, f"명령형 MCP 켜짐: {server}", [
            f"프로필: {name}",
            f"명령: {turned_on['command_line']}",
            f"환경 변수: {', '.join(turned_on['env_keys']) or '없음'}",
            "상태: 켜짐",
        ])
    return web.json_response(result)


async def put_mcp_tools(request: web.Request) -> web.Response:
    body = await _server_module()._json_body(request)
    return await _tools_call(_mcp(request).set_tools(*_target(request), body))


async def test_mcp(request: web.Request) -> web.Response:
    return await _tools_call(_mcp(request).test(*_target(request)))


def _plugins(request: web.Request) -> PluginsService:
    return request.app[_TOOLS_PLUGINS]


async def list_plugins(request: web.Request) -> web.Response:
    return await _tools_call(_plugins(request).list(request.match_info["name"]))


async def plugin_catalog(request: web.Request) -> web.Response:
    raw = request.query.get("limit", "50")
    limit = int(raw) if raw.isascii() and raw.isdigit() and len(raw) <= 4 else None
    if limit is None:
        return web.json_response({"error": "invalid", "field": "limit"}, status=400)
    return await _tools_call(_plugins(request).catalog(request.match_info["name"], request.query.get("q", ""), limit))


async def install_plugin(request: web.Request) -> web.Response:
    body = await _server_module()._json_body(request)
    return await _tools_call(_plugins(request).install(request.match_info["name"], body), status=201)


async def put_plugin_enabled(request: web.Request) -> web.Response:
    body = await _server_module()._json_body(request)
    return await _tools_call(_plugins(request).set_enabled(request.match_info["name"], body))


async def put_plugin_env(request: web.Request) -> web.Response:
    body = await _server_module()._json_body(request)
    return await _tools_call(_plugins(request).save_env(request.match_info["name"], body))


async def remove_plugin(request: web.Request) -> web.Response:
    body = await _server_module()._json_body(request)
    return await _tools_call(_plugins(request).remove(request.match_info["name"], body))


ROUTES = [
    ("GET", "/profiles/{name}/mcp", list_mcp),
    ("POST", "/profiles/{name}/mcp", create_mcp),
    ("GET", "/profiles/{name}/mcp/{server}", get_mcp),
    ("DELETE", "/profiles/{name}/mcp/{server}", delete_mcp),
    ("PUT", "/profiles/{name}/mcp/{server}/enabled", put_mcp_enabled),
    ("PUT", "/profiles/{name}/mcp/{server}/tools", put_mcp_tools),
    ("POST", "/profiles/{name}/mcp/{server}/test", test_mcp),
    ("GET", "/profiles/{name}/plugins", list_plugins),
    ("GET", "/profiles/{name}/plugins/catalog", plugin_catalog),
    ("POST", "/profiles/{name}/plugins/install", install_plugin),
    ("PUT", "/profiles/{name}/plugins/enabled", put_plugin_enabled),
    ("PUT", "/profiles/{name}/plugins/env", put_plugin_env),
    ("POST", "/profiles/{name}/plugins/remove", remove_plugin),
]
