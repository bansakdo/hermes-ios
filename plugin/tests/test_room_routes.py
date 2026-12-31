"""The rooms over HTTP: paths, status codes and shapes; and the adapter's wiring."""
import asyncio
import pathlib
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from hermes_app import room_gateway, room_relay  # noqa: E402
from hermes_app.room_gateway import RpcError  # noqa: E402
from hermes_app.room_relay import RoomRelay  # noqa: E402
from tests.fake_rooms import T0, FakeGateway, FakeHost, approval  # noqa: E402
from tests.test_server import AUTH, ServerTestBase, setUpModule, tearDownModule  # noqa: E402,F401

CARD_KEYS = {"card_id", "question", "state", "reason", "note", "lead_member_id", "members", "opinions",
             "opinion_count", "failed_count", "conclusion", "provisional", "answer", "ask", "approval", "uncertain", "replies",
             "pending", "actions", "continues_left"}
ROOM_KEYS = {"room_id", "name", "members", "lead_member_id", "conclusion_by", "can_edit", "created_at", "updated_at"}


class RoomRoutesTest(ServerTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.gateway = FakeGateway()
        self.log = self.gateway.add_room()
        self.adapter.rooms = RoomRelay(self.adapter.rooms.store, lambda: self.gateway, self.hub.publish,
                                       host_gateway=lambda: FakeHost(self.gateway),
                                       allowed=lambda: self.adapter.room_profiles, clock=lambda: T0)
        self.adapter.room_profiles = ["alpha", "beta"]
        self.session = None
        self.addAsyncCleanup(self.disconnect)

    async def connect(self):
        self.session = asyncio.create_task(self.adapter.rooms.session(self.gateway))
        await self.settle()
        self.assertTrue(self.adapter.rooms.available)

    async def disconnect(self):
        if self.session is not None:
            self.session.cancel()
            await asyncio.gather(self.session, return_exceptions=True)
            await self.adapter.rooms._disconnected(self.gateway, "offline")

    async def settle(self):
        for _ in range(120):
            await asyncio.sleep(0)

    async def ask(self, method, path, body=None, status=200):
        resp = await self.client.request(method, path, json=body, headers=AUTH)
        self.assertEqual(resp.status, status, await resp.text())
        return await resp.json() if resp.content_length else None

    async def test_every_route_needs_the_token(self):
        for prefix in ("", "/app"):
            for method, path in (("GET", "/rooms"), ("POST", "/rooms"), ("GET", "/rooms/r1"), ("DELETE", "/rooms/r1"),
                                 ("POST", "/rooms/r1/messages"), ("POST", "/rooms/r1/approve")):
                self.assertEqual((await self.client.request(method, prefix + path)).status, 401)

    async def test_before_any_connection(self):
        listed = await self.ask("GET", "/app/rooms")
        self.assertEqual(listed, {"available": False, "reason": "offline", "synced_at": None, "can_create": False,
                                  "seatable": ["alpha", "beta"], "max_members": 6, "rooms": []})
        await self.ask("GET", "/rooms/r1", status=404)
        await self.ask("POST", "/rooms", {"client_id": "x", "profiles": ["alpha", "beta"], "lead": "alpha"}, 503)

    async def test_list_and_detail_shapes(self):
        q = self.log.user("배포?")
        self.log.say(q, "beta", "좋습니다.")
        await self.connect()
        listed = await self.ask("GET", "/rooms")
        self.assertTrue(listed["available"])
        (summary,) = listed["rooms"]
        self.assertEqual(set(summary), ROOM_KEYS | {"status"})
        self.assertEqual(set(summary["status"]), {"state", "text", "member_id", "reason", "card_id"})
        detail = await self.ask("GET", "/rooms/r1")
        self.assertEqual(set(detail), {"room", "cards", "stale", "synced_at"})
        self.assertEqual((set(detail["room"]), set(detail["cards"][0])), (ROOM_KEYS, CARD_KEYS))
        self.assertEqual(set(detail["room"]["members"][0]),
                         {"member_id", "profile", "handle", "name", "is_lead", "remote"})
        self.assertEqual(set(detail["cards"][0]["members"][0]), {"member_id", "state", "line", "since", "failure"})
        self.assertEqual(set(detail["cards"][0]["opinions"][0]), {"seq", "member_id", "to", "text", "passed", "at"})

    async def test_rooms_created_changed_and_deleted(self):
        await self.connect()
        room = await self.ask("POST", "/rooms", {"client_id": "x", "profiles": ["alpha", "beta"], "lead": "beta",
                                                 "name": "새 방"}, 201)
        self.assertEqual((set(room), room["name"]), (ROOM_KEYS, "새 방"))
        path = f"/rooms/{room['room_id']}"
        self.assertEqual((await self.ask("PATCH", path, {"name": "바뀐 방"}))["name"], "바뀐 방")
        self.assertEqual(await self.ask("PATCH", path, {"lead_member_id": "m-gamma"}, 400),
                         {"error": "invalid lead_member_id"})
        await self.ask("DELETE", path, status=204)
        await self.ask("DELETE", path, status=404)
        self.gateway.capabilities["driver"] = False
        self.gateway.on_changed(None)
        await self.settle()
        self.assertEqual(await self.ask("POST", "/rooms", {"client_id": "y", "profiles": ["alpha", "beta"],
                                                           "lead": "beta"}, 403), {"error": "cannot create rooms"})

    async def test_messages(self):
        q = self.log.user()
        await self.connect()
        body = {"client_id": "c/1", "text": "답", "to": None, "card_id": "t1"}
        pending = await self.ask("POST", "/rooms/r1/messages", body, 202)
        self.assertEqual(pending, {"client_id": "c/1", "text": "답", "to": None, "state": "waiting_turn",
                                   "cancellable": True})
        self.assertEqual(await self.ask("POST", "/rooms/r1/messages", body, 202), pending)
        await self.ask("POST", "/rooms/r1/messages", {**body, "text": "딴 글"}, 409)
        await self.ask("DELETE", "/rooms/r1/messages/c%2F1", status=204)
        await self.ask("POST", "/rooms/r1/messages", {"client_id": "c2", "text": "질문", "card_id": None}, 202)
        await self.settle()
        await self.ask("DELETE", "/rooms/r1/messages/c2", status=409)
        self.assertEqual(q["seq"], 1)

    async def test_card_and_room_controls(self):
        self.log.discuss(("alpha", "a"), ("beta", "b"), status="bounded", reason="max_rounds")
        await self.connect()
        await self.ask("POST", "/rooms/r1/cards/t1/continue", status=202)
        self.assertEqual(await self.ask("POST", "/rooms/r1/cards/t1/continue", status=409), {"error": "not_paused"})
        await self.ask("POST", "/rooms/r1/cards/t1/conclude", status=409)
        await self.ask("POST", "/rooms/r1/stop", status=202)
        await self.ask("POST", "/rooms/r1/cards/t1/conclude", status=202)
        await self.ask("POST", "/rooms/r1/cards/t9/conclude", status=404)
        await self.ask("POST", "/rooms/r1/viewing", {"viewing": True}, 204)
        await self.ask("POST", "/rooms/r1/viewing", {}, 400)

    async def test_tasks_and_approvals(self):
        self.log.user()
        self.gateway.rooms["r1"]["status"] = {"pending_actions": [approval()], "stalled": "r1"}
        await self.connect()
        row = {"member_id": "m-beta", "execution_generation": 1}
        await self.ask("POST", "/rooms/r1/tasks/prepare:r1/retry", row, 202)
        await self.ask("POST", "/rooms/r1/tasks/prepare:r1/discard", row, 409)
        body = {**row, "task_id": "task1", "request_id": "r1", "choice": "deny"}
        await self.ask("POST", "/rooms/r1/approve", body)
        self.assertEqual(await self.ask("POST", "/rooms/r1/approve", body, 409), {"error": "no_longer_pending"})

    async def test_an_unexpected_failure_says_nothing_of_it(self):
        await self.connect()
        self.gateway.fail["groups.stop"] = [ValueError("wss://secret.example")]
        with self.assertLogs("hermes_app.room_routes", "ERROR") as logs:
            self.assertEqual(await self.ask("POST", "/rooms/r1/stop", status=500), {"error": "rooms unavailable"})
        self.assertNotIn("secret", "".join(logs.output))
        self.gateway.fail["groups.stop"] = [RpcError("permission_denied")]
        await self.ask("POST", "/rooms/r1/stop", status=403)


class AdapterWiringTest(ServerTestBase):
    async def test_connect_starts_the_relay_without_running_the_attach_command(self):
        runs = mock.AsyncMock(side_effect=AssertionError("ran"))
        secrets = {"HERMES_APP_TOKEN": "t", "HERMES_APP_PORT": "0", "HERMES_APP_ROOM_PROFILES": "beta, alpha,,beta"}
        with mock.patch("hermes_app.adapter.get_scoped_secret", side_effect=lambda n, d=None, **k: secrets.get(n, d)), \
                mock.patch.object(room_gateway, "run_attach", runs):
            self.assertTrue(await self.adapter.connect())
            self.assertEqual(self.adapter.rooms.seatable, ["beta", "alpha"])
            task = self.adapter.rooms._task
            self.assertFalse(task.done())
            self.assertTrue(await self.adapter.connect(is_reconnect=True))
            self.assertIs(self.adapter.rooms._task, task)  # a repeat connect keeps it
            await asyncio.sleep(0.05)
            await self.adapter.disconnect()
        self.assertTrue(task.cancelled())
        runs.assert_not_called()
        self.assertGreaterEqual(room_relay.START_DELAY_S, 1)

    async def test_the_secret_profile_is_never_seatable(self):
        self.adapter.secret_profile = "private"
        self.adapter.room_profiles = ["alpha", "private"]
        self.assertEqual(self.adapter.rooms.seatable, ["alpha"])

    async def test_display_names_come_from_the_profile_list(self):
        rows = {"profiles": [{"name": "alpha", "display_name": "알파"}, {"name": "beta", "display_name": None}]}
        self.adapter.profiles = mock.Mock(list=mock.AsyncMock(return_value=rows))
        self.assertEqual(await self.adapter.rooms._profile_names(), {"alpha": "알파"})


if __name__ == "__main__":
    unittest.main()
