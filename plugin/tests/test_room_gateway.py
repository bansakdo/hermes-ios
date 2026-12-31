"""The connection itself, against a local WebSocket server standing in for Hermes' gateway."""
import asyncio
import json
import pathlib
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from aiohttp import web  # noqa: E402
from aiohttp.test_utils import TestServer  # noqa: E402

from hermes_app import room_gateway  # noqa: E402
from hermes_app.room_gateway import (GatewayOffline, GatewayTimeout, GatewayUnsupported, HostGateway,  # noqa: E402
                                     RoomGateway, RpcError, parse_attach, parse_ticket)
from hermes_app.room_relay import RoomError, RoomRelay  # noqa: E402
from hermes_app.room_store import RoomStore  # noqa: E402
from hermes_app.store import Store  # noqa: E402
from tests import RUN_ATTACH, RUN_TICKETS  # noqa: E402

TICKET, HOST_TICKET = "ticket-very-secret", "host-ticket-very-secret"


class ParseTest(unittest.TestCase):
    def test_answers(self):
        out = json.dumps({"url": "ws://x/ws", "protocols": ["a", "b"]}).encode()
        self.assertEqual(parse_attach(0, b"warning\n" + out), ("ws://x/ws", ["a", "b"], None))
        with self.assertRaises(GatewayUnsupported):
            parse_attach(2, b"usage")
        for code, text in ((1, out), (0, b""), (0, b"{}"), (0, b"{broken " + TICKET.encode())):
            with self.assertRaises(GatewayOffline) as caught:
                parse_attach(code, text)
            self.assertNotIn(TICKET, str(caught.exception))

    def test_ticket_replies(self):
        hello = b'{"type":"hello","protocol":1}\n'
        self.assertEqual(parse_ticket(hello + b'{"id":1,"ok":true,"ticket":"T"}\n'), "T")
        for out in (b"", hello, b'{"id":1,"ok":false,"error":{"code":"x"}}', b'{"id":2,"ok":true,"ticket":"T"}'):
            with self.assertRaises(GatewayOffline):
                parse_ticket(out)

    def test_rpc_errors(self):
        error = RpcError.of({"code": 4112, "message": "no", "data": {"reason": "gone", "admitted": False}})
        self.assertEqual((error.reason, error.code, error.admitted), ("gone", 4112, False))
        self.assertIsNone(RpcError.of({"code": 1, "message": "no"}).admitted)


class AttachCommandTest(unittest.IsolatedAsyncioTestCase):
    async def test_the_command_runs_without_the_gateways_own_marker(self):
        script = "import os, sys; print('{\"marker\": %d}' % ('_HERMES_GATEWAY' in os.environ)); sys.exit(3)"
        with mock.patch.object(room_gateway, "_command", lambda args: [sys.executable, "-I", "-c", script]), \
                mock.patch.dict("os.environ", {"_HERMES_GATEWAY": "1"}):
            self.assertEqual(await RUN_ATTACH(), (3, b'{"marker": 0}\n'))

    async def test_the_ticket_request_goes_in_on_stdin(self):
        asked = []

        def command(args):
            asked.append(args)
            return [sys.executable, "-I", "-c", "import sys; print(sys.stdin.read(), end='')"]

        with mock.patch.object(room_gateway, "_command", command):
            self.assertEqual(await RUN_TICKETS(), (0, b'{"id":1,"purpose":"interactive"}\n'))
        self.assertEqual(asked, [("gateway", "tickets", "--serve")])

    def test_only_the_plain_attach_is_asked_for(self):
        with mock.patch("hermes_cli.chat_launch.hermes_command", lambda args: ["/x/hermes", *args]):
            self.assertEqual(room_gateway._command(room_gateway.ATTACH_ARGS), ["/x/hermes", "gateway", "attach", "--json"])

    def test_a_core_without_the_launcher_function_uses_the_path(self):
        with mock.patch.dict("sys.modules", {"hermes_cli.chat_launch": None}):
            with mock.patch("shutil.which", return_value="/y/hermes"):
                self.assertEqual(room_gateway._command(room_gateway.ATTACH_ARGS), ["/y/hermes", "gateway", "attach", "--json"])
            with mock.patch("shutil.which", return_value=None), self.assertRaises(GatewayUnsupported):
                room_gateway._command(room_gateway.ATTACH_ARGS)


class ConnectionBase(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.ready, self.received, self.sockets = True, [], []
        app = web.Application()
        app.router.add_get("/ws", self.serve)
        self.server = TestServer(app)
        await self.server.start_server()
        self.addAsyncCleanup(self.server.close)
        self.out = json.dumps({"url": str(self.server.make_url("/ws")), "protocols": ["hermes", TICKET],
                               "ticket": TICKET}).encode()
        patcher = mock.patch.object(room_gateway, "run_attach", self.attach)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.changes = []
        self.gateway = RoomGateway()
        self.addAsyncCleanup(self.gateway.close)

    async def attach(self):
        return 0, self.out

    async def serve(self, request):
        ws = web.WebSocketResponse(protocols=("hermes",))
        await ws.prepare(request)
        self.sockets.append((ws, request.headers["Sec-WebSocket-Protocol"]))
        if self.ready:
            await self.event(ws, "gateway.ready")
        async for message in ws:
            frame = json.loads(message.data)
            self.received.append(frame)
            if frame["method"] == "groups.capabilities":
                await ws.send_json({"jsonrpc": "2.0", "id": frame["id"], "result": {
                    "seatable_profiles": ["alpha", "beta"]}})
            elif frame["method"] == "groups.create":
                room = {k: frame["params"][k] for k in ("room_id", "name", "members")}
                await ws.send_json({"jsonrpc": "2.0", "id": frame["id"], "result": {"room": room}})
            elif frame["method"] in ("echo", "groups.context"):
                await ws.send_json({"jsonrpc": "2.0", "id": frame["id"], "result": frame["params"]})
            elif frame["method"] == "refuse":
                await ws.send_json({"jsonrpc": "2.0", "id": frame["id"], "error": {
                    "code": 4112, "message": "no", "data": {"reason": "gone", "admitted": False}}})
            elif frame["method"] == "drop":
                await ws.close()
        return ws

    async def event(self, ws, kind, payload=None):
        await ws.send_json({"jsonrpc": "2.0", "method": "event", "params": {"type": kind, "payload": payload or {}}})


class ConnectionTest(ConnectionBase):
    async def test_calls_answers_and_changes(self):
        await self.gateway.open(self.changes.append)
        self.assertIn(TICKET, self.sockets[0][1])
        first, second = await asyncio.gather(self.gateway.call("echo", a=1), self.gateway.call("echo", a=2))
        self.assertEqual((first, second), ({"a": 1}, {"a": 2}))
        self.assertEqual({f["jsonrpc"] for f in self.received}, {"2.0"})
        with self.assertRaises(RpcError) as caught:
            await self.gateway.call("refuse")
        self.assertIs(caught.exception.admitted, False)
        await self.event(self.sockets[0][0], "groups.changed", {"room_ids": ["r1"]})
        await self.event(self.sockets[0][0], "groups.changed")
        await self.gateway.call("echo")
        self.assertEqual(self.changes, [["r1"], None])

    async def test_a_drop_ends_calls_in_flight(self):
        await self.gateway.open(self.changes.append)
        with self.assertRaises(GatewayOffline):
            await self.gateway.call("drop")
        await asyncio.wait_for(self.gateway.wait_closed(), 5)
        with self.assertRaises(GatewayOffline):
            await self.gateway.call("echo")

    async def test_failures_carry_no_address_or_ticket(self):
        self.out = json.dumps({"url": "ws://127.0.0.1:1/ws?ticket=" + TICKET, "protocols": [TICKET]}).encode()
        with self.assertNoLogs("hermes_app"), self.assertRaises(GatewayOffline) as caught:
            await self.gateway.open(self.changes.append)
        self.assertNotIn(TICKET, repr(caught.exception) + str(caught.exception))
        self.assertIsNone(caught.exception.__context__)

    async def test_a_late_answer_is_not_a_lost_connection(self):
        await self.gateway.open(self.changes.append)
        with mock.patch.object(room_gateway, "CALL_TIMEOUT_S", 0.05), self.assertRaises(GatewayTimeout) as caught:
            await self.gateway.call("silent")
        self.assertNotIsInstance(caught.exception, GatewayOffline)
        self.assertEqual(await self.gateway.call("echo", a=1), {"a": 1})

    async def test_three_late_answers_in_a_row_end_the_connection(self):
        await self.gateway.open(self.changes.append)
        with mock.patch.object(room_gateway, "CALL_TIMEOUT_S", 0.05):
            for _ in range(2):
                for _ in range(2):
                    with self.assertRaises(GatewayTimeout):
                        await self.gateway.call("silent")
                room_gateway.CALL_TIMEOUT_S = 5
                await self.gateway.call("echo")  # an answer starts the count again
                room_gateway.CALL_TIMEOUT_S = 0.05
            for expected in (GatewayTimeout, GatewayTimeout, GatewayOffline):
                with self.assertRaises(expected):
                    await self.gateway.call("silent")
        await asyncio.wait_for(self.gateway.wait_closed(), 1)  # whoever made the call, the session ends

    async def test_a_send_that_hangs_is_late_too(self):
        await self.gateway.open(self.changes.append)

        async def hangs(text):
            await asyncio.Event().wait()

        with mock.patch.object(room_gateway, "CALL_TIMEOUT_S", 0.05), \
                mock.patch.object(self.gateway._ws, "send_str", hangs), self.assertRaises(GatewayTimeout):
            await asyncio.wait_for(self.gateway.call("echo"), 2)

    async def test_pings_only_leave_this_machine(self):
        """A stalled event loop here answers no ping in time: on loopback a closed socket says enough."""
        beats = []

        class Session:
            async def ws_connect(self, url, **options):
                beats.append(options["heartbeat"])
                raise ConnectionError

            async def close(self):
                pass

        with mock.patch.object(room_gateway.aiohttp, "ClientSession", Session):
            for url in ("ws://127.0.0.1:1/ws", "ws://localhost.:1/ws", "ws://[::1]:1/ws", "wss://rooms.example/ws"):
                self.out = json.dumps({"url": url, "protocols": []}).encode()
                with self.assertRaises(GatewayOffline):
                    await RoomGateway().open(self.changes.append)
        self.assertEqual(beats, [None, None, None, room_gateway.HEARTBEAT_S])

    async def test_no_ready_event_is_offline(self):
        self.ready = False
        with mock.patch.object(room_gateway, "READY_TIMEOUT_S", 0.05), self.assertRaises(GatewayOffline):
            await self.gateway.open(self.changes.append)


class HostConnectionTest(ConnectionBase):
    """The host-wide connection asks for its own ticket, once per open."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.minted = 0
        patcher = mock.patch.object(room_gateway, "run_tickets", self.tickets)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.reply = json.dumps({"id": 1, "ok": True, "ticket": HOST_TICKET}).encode()
        self.host = HostGateway()
        self.addAsyncCleanup(self.host.close)

    async def tickets(self):
        self.minted += 1
        return 0, self.reply

    async def test_the_new_ticket_takes_the_old_ones_place(self):
        await self.host.open(self.changes.append)
        self.assertEqual([p.strip() for p in self.sockets[0][1].split(",")], ["hermes", HOST_TICKET])
        self.assertEqual((await self.host.call("groups.context", a=1)), {"a": 1})

    async def test_any_other_method_is_refused_unsent(self):
        await self.host.open(self.changes.append)
        for method in ("groups.send", "groups.log", "groups.state", "groups.stop", "groups.approve", "groups.disband",
                       "groups.rename", "groups.list", "echo"):
            with self.assertRaises(ValueError):
                await self.host.call(method)
        self.assertEqual(self.received, [])

    async def test_without_its_own_ticket_it_does_not_connect(self):
        self.reply = b'{"id":1,"ok":false,"error":{"code":"ticket_unavailable"}}'
        with self.assertRaises(GatewayOffline):
            await self.host.open(self.changes.append)
        self.out = json.dumps({"url": str(self.server.make_url("/ws")), "protocols": ["hermes"]}).encode()
        with self.assertRaises(GatewayOffline):
            await self.host.open(self.changes.append)
        self.assertEqual((self.sockets, self.minted), ([], 1))

    async def test_no_ticket_or_address_reaches_the_logs_or_the_database(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "app.db"
            base = Store(path)
            relay = RoomRelay(RoomStore(base), RoomGateway, lambda event: None, host_gateway=HostGateway,
                              allowed=lambda: ["alpha", "beta"])
            relay._gateway, relay.available, relay._capabilities = self.gateway, True, {"driver": True}
            body = {"client_id": "n1", "profiles": ["alpha", "beta"], "lead": "alpha"}
            with self.assertLogs(level="DEBUG") as logs:
                room = await relay.create_room(body)
                self.out = self.out.replace(b"/ws", b"/nowhere")
                with self.assertRaises(RoomError) as caught:
                    await relay.create_room({**body, "client_id": "n2"})
            self.assertEqual((room["lead_member_id"], caught.exception.status, self.minted), ("m-alpha", 503, 2))
            for ws, _ in self.sockets:
                self.assertTrue(ws.closed)
            base.close()
            stored = b"".join(p.read_bytes() for p in path.parent.iterdir())
            ours = "".join(r.getMessage() for r in logs.records if r.name.startswith("hermes_app"))
            self.assertNotIn(str(self.server.port), ours)  # asyncio's debug mode and the test server name it themselves
            for secret in (TICKET, HOST_TICKET, str(self.server.make_url("/ws"))):
                self.assertNotIn(secret, "\n".join(logs.output) + caught.exception.error)
                self.assertNotIn(secret.encode(), stored)


if __name__ == "__main__":
    unittest.main()
