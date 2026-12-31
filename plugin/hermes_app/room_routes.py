"""HTTP routes of the hosted rooms. Registered by ``server.build_app`` with its prefix pairs."""
import logging

from aiohttp import web

from .room_gateway import GatewayError
from .room_relay import RoomError, RoomRelay

logger = logging.getLogger(__name__)


def _server_module():
    from . import server  # late import: server imports this module for ROUTES
    return server


def _rooms(request: web.Request) -> RoomRelay:
    return _server_module()._adapter_of(request).rooms


async def _body(request: web.Request) -> dict:
    return await _server_module()._json_body(request)


def _route(handler):
    """``handler`` with the relay's refusals as JSON errors."""
    async def wrapped(request: web.Request) -> web.Response:
        try:
            return await handler(request, _rooms(request), request.match_info.get("room_id"))
        except RoomError as exc:
            return web.json_response({"error": exc.error}, status=exc.status)
        except GatewayError:
            return web.json_response({"error": "offline"}, status=503)
        except web.HTTPException:
            raise
        except Exception as exc:
            logger.error("hermes-app: room request failed (%s)", type(exc).__name__)  # type only: no room text
            return web.json_response({"error": "rooms unavailable"}, status=500)
    return wrapped


def _accepted() -> web.Response:
    return web.json_response({"ok": True}, status=202)


@_route
async def list_rooms(request, rooms, room_id):
    return web.json_response(rooms.rooms_view())


@_route
async def get_room(request, rooms, room_id):
    return web.json_response(rooms.room_detail(room_id))


@_route
async def create_room(request, rooms, room_id):
    return web.json_response(await rooms.create_room(await _body(request)), status=201)


@_route
async def patch_room(request, rooms, room_id):
    return web.json_response(await rooms.update_room(room_id, await _body(request)))


@_route
async def delete_room(request, rooms, room_id):
    await rooms.delete_room(room_id)
    return web.Response(status=204)


@_route
async def post_message(request, rooms, room_id):
    return web.json_response(rooms.post_message(room_id, await _body(request)), status=202)


@_route
async def delete_message(request, rooms, room_id):
    rooms.cancel_message(room_id, request.match_info["client_id"])
    return web.Response(status=204)


@_route
async def conclude(request, rooms, room_id):
    rooms.conclude(room_id, request.match_info["card_id"])
    return _accepted()


@_route
async def continue_card(request, rooms, room_id):
    await rooms.continue_card(room_id, request.match_info["card_id"])
    return _accepted()


@_route
async def stop_room(request, rooms, room_id):
    await rooms.stop_room(room_id)
    return _accepted()


@_route
async def retry_task(request, rooms, room_id):
    await rooms.settle_task(room_id, request.match_info["task_id"], "retry", await _body(request))
    return _accepted()


@_route
async def discard_task(request, rooms, room_id):
    await rooms.settle_task(room_id, request.match_info["task_id"], "discard", await _body(request))
    return _accepted()


@_route
async def approve(request, rooms, room_id):
    await rooms.approve(room_id, await _body(request))
    return web.json_response({"ok": True})


@_route
async def viewing(request, rooms, room_id):
    rooms.set_viewing(room_id, (await _body(request)).get("viewing"))
    return web.Response(status=204)


ROUTES = [
    ("GET", "/rooms", list_rooms),
    ("POST", "/rooms", create_room),
    ("GET", "/rooms/{room_id}", get_room),
    ("PATCH", "/rooms/{room_id}", patch_room),
    ("DELETE", "/rooms/{room_id}", delete_room),
    ("POST", "/rooms/{room_id}/messages", post_message),
    ("DELETE", "/rooms/{room_id}/messages/{client_id}", delete_message),
    ("POST", "/rooms/{room_id}/cards/{card_id}/conclude", conclude),
    ("POST", "/rooms/{room_id}/cards/{card_id}/continue", continue_card),
    ("POST", "/rooms/{room_id}/stop", stop_room),
    ("POST", "/rooms/{room_id}/tasks/{task_id}/retry", retry_task),
    ("POST", "/rooms/{room_id}/tasks/{task_id}/discard", discard_task),
    ("POST", "/rooms/{room_id}/approve", approve),
    ("POST", "/rooms/{room_id}/viewing", viewing),
]
