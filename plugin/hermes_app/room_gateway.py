"""The connection to Hermes' own gateway: one WebSocket, JSON-RPC both ways.

``hermes gateway attach --json`` prints the address and a single-use ticket bound to one profile. ``HostGateway`` swaps
that ticket for one that reaches every profile; it exists only to seat members and refuses any other call. Addresses and
tickets are credentials: they live only in the locals of ``open``, and no log line or exception here carries more than an
exception's type name."""
import asyncio
import ipaddress
import json
import logging
import os
import shutil
from typing import Callable
from urllib.parse import urlsplit

import aiohttp

logger = logging.getLogger(__name__)

ATTACH_ARGS = ("gateway", "attach", "--json")
TICKETS_ARGS = ("gateway", "tickets", "--serve")
TICKET_REQUEST = b'{"id":1,"purpose":"interactive"}\n'
HOST_METHODS = frozenset({"groups.capabilities", "groups.create", "groups.context", "groups.members.update"})
ATTACH_TIMEOUT_S = 60.0
READY_TIMEOUT_S = 15.0
CALL_TIMEOUT_S = 60.0
MAX_LATE = 3  # calls in a row without an answer: core answers one at a time per connection, so a stuck one blocks all
HEARTBEAT_S = 20.0
_USAGE_EXIT = 2  # argparse: this Hermes has no such command


class GatewayError(Exception):
    pass


class GatewayOffline(GatewayError):
    """No connection, or it went away: whether a call in flight took effect is unknown."""


class GatewayTimeout(GatewayError):
    """One call got no answer in time, on a connection that is still there: whether it took effect is unknown."""


class GatewayUnsupported(GatewayError):
    """This Hermes cannot be attached to, or has no hosted rooms."""


class RpcError(GatewayError):
    """The gateway answered with a refusal. ``admitted`` is False only when it says nothing was stored."""

    def __init__(self, reason: str, *, code: int | None = None, admitted: bool | None = None):
        super().__init__(reason)
        self.reason, self.code, self.admitted = reason, code, admitted

    @classmethod
    def of(cls, error: dict) -> "RpcError":
        data = error.get("data") if isinstance(error.get("data"), dict) else {}
        return cls(str(data.get("reason") or error.get("message") or "error"), code=error.get("code"),
                   admitted=data.get("admitted"))


def _command(args: tuple[str, ...]) -> list[str]:
    """This very install's launcher, as core names it for plugins (a bare ``python -m hermes_cli.main`` depends on the
    environment this process was started with); ``hermes`` on PATH for a core without that function."""
    try:
        from hermes_cli.chat_launch import hermes_command
    except ImportError:
        found = shutil.which("hermes")
    else:
        return hermes_command(args)
    if found is None:
        raise GatewayUnsupported("hermes not found")
    return [found, *args]


async def _run(args: tuple[str, ...], data: bytes | None = None) -> tuple[int, bytes]:
    """(exit code, stdout) of one Hermes command, fed ``data`` on stdin."""
    env = {k: v for k, v in os.environ.items() if k != "_HERMES_GATEWAY"}  # this process's own gateway marker
    proc = await asyncio.create_subprocess_exec(
        *_command(args), env=env, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
        stdin=asyncio.subprocess.DEVNULL if data is None else asyncio.subprocess.PIPE)
    try:
        out, _ = await asyncio.wait_for(proc.communicate(data), ATTACH_TIMEOUT_S)
    except BaseException:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()
        raise
    return proc.returncode or 0, out


async def run_attach() -> tuple[int, bytes]:
    return await _run(ATTACH_ARGS)


async def run_tickets() -> tuple[int, bytes]:
    """Ask for one host-wide ticket; the command ends when its stdin does."""
    return await _run(TICKETS_ARGS, TICKET_REQUEST)


def parse_attach(code: int, out: bytes) -> tuple[str, list[str], str | None]:
    """(address, WebSocket protocols, the ticket inside them) from the command's one JSON object."""
    text = out.decode("utf-8", "replace")
    try:
        found = json.loads(text[text.index("{"):])
    except ValueError:
        found = None
    if code == 0 and isinstance(found, dict) and isinstance(found.get("url"), str):
        return found["url"], [str(p) for p in found.get("protocols") or []], found.get("ticket")
    if code == _USAGE_EXIT:
        raise GatewayUnsupported("attach not available")
    raise GatewayOffline(f"attach exit {code}")


def parse_ticket(out: bytes) -> str:
    """The ticket from the reply line with our request's id."""
    for line in out.decode("utf-8", "replace").splitlines():
        try:
            reply = json.loads(line)
        except ValueError:
            continue
        if isinstance(reply, dict) and reply.get("id") == 1 and reply.get("ok") is True and reply.get("ticket"):
            return str(reply["ticket"])
    raise GatewayOffline("no ticket")


def heartbeat(url: str) -> float | None:
    """No pings on loopback, as core's own clients do: a busy loop here can starve the answers of a healthy socket,
    and a peer that goes away closes it."""
    host = (urlsplit(url).hostname or "").removesuffix(".")
    try:
        local = host == "localhost" or ipaddress.ip_address(host).is_loopback
    except ValueError:
        local = False
    return None if local else HEARTBEAT_S


class RoomGateway:
    """One connection. ``open`` once, then ``call``; ``on_changed(room_ids or None)`` runs for every
    ``groups.changed`` (None: any room may have moved)."""

    def __init__(self):
        self._session: aiohttp.ClientSession | None = None
        self._ws: aiohttp.ClientWebSocketResponse | None = None
        self._reader: asyncio.Task | None = None
        self._calls: dict[int, asyncio.Future] = {}
        self._next_id = 0
        self._late = 0
        self._ready = asyncio.Event()
        self._closed = asyncio.Event()
        self._on_changed: Callable[[list[str] | None], None] = lambda ids: None

    async def _address(self) -> tuple[str, list[str]]:
        url, protocols, _ = parse_attach(*await run_attach())
        return url, protocols

    async def open(self, on_changed: Callable[[list[str] | None], None]) -> None:
        self._on_changed = on_changed
        try:
            url, protocols = await self._address()
            self._session = aiohttp.ClientSession()
            self._ws = await self._session.ws_connect(url, protocols=protocols, max_msg_size=0,
                                                        heartbeat=heartbeat(url))
            self._reader = asyncio.create_task(self._read())
            await asyncio.wait_for(self._ready.wait(), READY_TIMEOUT_S)
        except GatewayError:
            await self.close()
            raise
        except Exception as exc:  # aiohttp's messages carry the address: keep the type only
            failure = GatewayOffline(type(exc).__name__)
        else:
            if not self._closed.is_set():
                return
            failure = GatewayOffline("closed")
        await self.close()
        raise failure  # outside the handler: nothing of the original travels along as context

    async def _read(self) -> None:
        try:
            async for message in self._ws:
                if message.type is aiohttp.WSMsgType.TEXT:
                    self._handle(json.loads(message.data))
        except Exception as exc:
            logger.warning("hermes-app: room connection lost (%s)", type(exc).__name__)
        finally:
            self._closed.set()
            self._ready.set()
            for future in self._calls.values():
                if not future.done():
                    future.set_exception(GatewayOffline("closed"))
            self._calls.clear()

    def _handle(self, frame: dict) -> None:
        if "method" not in frame:
            future = self._calls.pop(frame.get("id"), None)
            if future is not None and not future.done():
                if frame.get("error"):
                    future.set_exception(RpcError.of(frame["error"]))
                else:
                    future.set_result(frame.get("result") or {})
            return
        params = frame.get("params") if isinstance(frame.get("params"), dict) else {}
        if params.get("type") == "gateway.ready":
            self._ready.set()
        elif params.get("type") == "groups.changed":
            self._on_changed((params.get("payload") or {}).get("room_ids"))

    async def call(self, method: str, **params) -> dict:
        if self._ws is None or self._closed.is_set():
            raise GatewayOffline("closed")
        self._next_id += 1
        rid = self._next_id
        future = self._calls[rid] = asyncio.get_running_loop().create_future()
        try:
            async with asyncio.timeout(CALL_TIMEOUT_S):
                await self._ws.send_str(json.dumps({"jsonrpc": "2.0", "id": rid, "method": method, "params": params}))
                result = await future
            self._late = 0
            return result
        except RpcError:  # a refusal is an answer
            self._late = 0
            raise
        except asyncio.TimeoutError:
            self._late += 1
            if self._late < MAX_LATE:
                raise GatewayTimeout(method) from None
            self._closed.set()  # whoever called: the session waits for this and connects again
            raise GatewayOffline("no answers") from None
        except (ConnectionError, RuntimeError, aiohttp.ClientError) as exc:
            raise GatewayOffline(type(exc).__name__) from None
        finally:
            self._calls.pop(rid, None)

    async def wait_closed(self) -> None:
        await self._closed.wait()

    async def close(self) -> None:
        self._closed.set()
        if self._ws is not None:
            await self._ws.close()
        if self._reader is not None:
            self._reader.cancel()
            await asyncio.gather(self._reader, return_exceptions=True)
        if self._session is not None:
            await self._session.close()


class HostGateway(RoomGateway):
    """A connection that reaches every profile, for seating members only: open, use once, close."""

    async def _address(self) -> tuple[str, list[str]]:
        url, protocols, bound = parse_attach(*await run_attach())
        if not bound or not (bound in url or any(bound in p for p in protocols)):
            raise GatewayOffline("no ticket to replace")  # never go on with the plain one
        _, out = await run_tickets()
        ticket = parse_ticket(out)
        return url.replace(bound, ticket), [p.replace(bound, ticket) for p in protocols]

    async def call(self, method: str, **params) -> dict:
        if method not in HOST_METHODS:
            raise ValueError("not a host method")
        return await super().call(method, **params)
