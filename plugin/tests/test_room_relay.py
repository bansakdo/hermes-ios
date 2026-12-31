"""The relay's rules against a pretend gateway: catching up, sending, conclusions, controls and notifications."""
import asyncio
import pathlib
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from gateway.hosted_room_discussion import validate_roster  # noqa: E402
from hermes_app import room_model, room_relay  # noqa: E402
from hermes_app.push import Notifier, PushService  # noqa: E402
from hermes_app.room_gateway import GatewayUnsupported, RpcError  # noqa: E402
from hermes_app.room_model import server_event_id  # noqa: E402
from hermes_app.room_relay import RECHECK_S, SETTLE_S, TICK_S, RoomError, RoomRelay, conclusion_event_id  # noqa: E402
from hermes_app.room_store import RoomStore  # noqa: E402
from hermes_app.store import Store  # noqa: E402
from tests.fake_rooms import MEMBERS, T0, FakeGateway, FakeHost, approval, late, lost, task  # noqa: E402

REFUSED = RpcError("room_disbanded", admitted=False)
UNCLEAR = RpcError("internal")
PHONE, TABLET = "a" * 64, "b" * 64


class RelayBase(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.base = Store(pathlib.Path(self._tmp.name) / "app.db")
        self.addCleanup(self.base.close)
        self.now = T0
        self.gateway = FakeGateway(lambda: self.now)
        self.log = self.gateway.add_room()
        self.allowed = ["alpha", "beta", "gamma"]
        self.published, self.pushes, self.slept = [], [], []
        self.push = PushService(object(), self.base, self._push)
        self.relay = self.make()
        self.addAsyncCleanup(self.disconnect)
        self.session = None

    async def _push(self, environment, token, payload):
        self.pushes.append((token, payload))
        return 200, None

    async def _sleep(self, seconds):
        self.slept.append(seconds)
        await asyncio.sleep(0)

    async def _names(self):
        return {"alpha": "알파", "beta": "베타", "gamma": "감마"}

    def make(self):
        """A relay on the same database, as after a restart."""
        notifier = Notifier(lambda: self.push, lambda: True)
        return RoomRelay(RoomStore(self.base), lambda: self.gateway, self.published.append,
                         host_gateway=lambda: FakeHost(self.gateway), allowed=lambda: self.allowed,
                         notify=notifier.room_event, profile_names=self._names, excluded=lambda: "private",
                         clock=lambda: self.now, sleep=self._sleep)

    async def connect(self):
        self.session = asyncio.create_task(self.relay.session(self.gateway))
        for _ in range(400):
            if self.relay.available or self.session.done():
                break
            await asyncio.sleep(0)
        if self.session.done():
            await self.session
        await self.settle()

    async def disconnect(self):
        if self.session is not None:
            self.session.cancel()
            await asyncio.gather(self.session, return_exceptions=True)
            self.session = None
            await self.relay._disconnected(self.gateway, "offline")

    async def restart(self):
        await self.disconnect()
        self.relay = self.make()
        await self.connect()

    async def settle(self):
        for _ in range(120):
            await asyncio.sleep(0)

    async def changed(self, ids=("r1",)):
        self.gateway.on_changed(None if ids is None else list(ids))
        await self.settle()

    async def later(self, seconds):
        """Time passes and the relay looks at the clock."""
        self.now += seconds
        self.relay._wake.set()
        await self.settle()

    def post(self, text="배포할까요?", client_id="c1", to=None, card=None):
        return self.relay.post_message("r1", {"client_id": client_id, "text": text, "to": to, "card_id": card})

    def cards(self):
        return self.relay.room_detail("r1")["cards"]

    def refused(self, status, error, call, *args):
        with self.assertRaises(RoomError) as caught:
            call(*args)
        self.assertEqual((caught.exception.status, caught.exception.error), (status, error))

    async def refused_async(self, status, error, call):
        with self.assertRaises(RoomError) as caught:
            await call
        self.assertEqual((caught.exception.status, caught.exception.error), (status, error))

    def conclusions(self):
        return [event_id for event_id, _ in self.gateway.sent() if event_id.startswith("conclude:")]


class CatchUpTest(RelayBase):
    async def test_every_page_is_read_and_the_state_too(self):
        for _ in range(5):
            self.log.user()
        self.gateway.add_room("r2")  # an empty log still gets its state
        self.gateway.page = 2
        await self.connect()
        self.assertEqual([p["since_seq"] for p in self.gateway.named("groups.log") if p["room_id"] == "r1"], [0, 2, 4])
        self.assertEqual(len(self.relay.store.events("r1")), 5)
        self.assertEqual(self.relay.store.get_room("r1")["cursor"], 5)
        self.assertEqual({p["room_id"] for p in self.gateway.named("groups.state")}, {"r1", "r2"})
        self.assertIsNotNone(self.relay.store.get_room("r2")["status"])
        self.assertEqual(self.published[-1]["type"], "rooms.status")

    async def test_a_break_between_pages_continues_from_the_committed_cursor(self):
        for _ in range(5):
            self.log.user()
        self.gateway.page = 2
        reads = []
        original = self.gateway._log

        def breaking(**params):
            reads.append(params["since_seq"])
            if len(reads) == 3:
                raise lost()
            return original(**params)

        self.gateway._log = breaking
        with self.assertRaises(Exception):
            await self.connect()
        self.assertEqual(self.relay.store.get_room("r1")["cursor"], 4)
        self.assertIsNone(self.relay.store.get_room("r1")["baseline_seq"])  # not a full read yet
        await self.restart()
        self.assertEqual(reads, [0, 2, 4, 4])
        self.assertEqual(self.relay.store.get_room("r1")["baseline_seq"], 5)

    async def test_events_written_between_log_and_state_are_read_at_once(self):
        original = self.gateway._state

        def racing(room_id):
            if len(self.log.events) < 1:
                self.log.user()
            return original(room_id)

        self.gateway._state = racing
        await self.connect()
        self.assertEqual(self.relay.store.get_room("r1")["cursor"], 1)

    async def test_changed_without_room_ids_reads_everything(self):
        await self.connect()
        self.log.user()
        self.gateway.add_room("r2")
        await self.changed(None)
        self.assertEqual(len(self.cards()), 1)
        self.assertEqual({r["room_id"] for r in self.relay.rooms_view()["rooms"]}, {"r1", "r2"})

    async def test_changed_with_an_unknown_room_adds_it(self):
        await self.connect()
        self.gateway.add_room("r2").user()
        await self.changed(["r2"])
        self.assertEqual(len(self.relay.room_detail("r2")["cards"]), 1)

    async def test_changed_reads_only_the_named_room(self):
        self.gateway.add_room("r2")
        await self.connect()
        self.gateway.calls.clear()
        self.log.user()
        await self.changed()
        self.assertEqual({p["room_id"] for m, p in self.gateway.calls if "room_id" in p}, {"r1"})

    async def test_a_deleted_room_goes(self):
        self.gateway.add_room("r2")
        await self.connect()
        del self.gateway.rooms["r2"]
        await self.changed(["r2"])
        self.assertIn({"type": "room.deleted", "data": {"room_id": "r2"}}, self.published)
        self.refused(404, "not found", self.relay.room_detail, "r2")

    async def test_a_shorter_log_is_read_again(self):
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        await self.connect()
        self.log.events[:] = []
        self.log.user("새 기록")
        await self.changed()
        self.assertEqual([c["question"]["text"] for c in self.cards()], ["새 기록"])

    async def test_rare_recheck_without_any_event(self):
        await self.connect()
        await self.later(SETTLE_S)
        self.log.user()
        await self.later(RECHECK_S - 1)
        self.assertEqual(self.cards(), [])
        await self.later(1)
        self.assertEqual(len(self.cards()), 1)

    async def test_a_change_the_gateway_did_not_report_right_after_connecting(self):
        await self.connect()
        self.log.user()  # core's watcher takes its first look now: no event
        await self.later(SETTLE_S)
        self.assertEqual(len(self.cards()), 1)

    async def test_a_driver_that_starts_later_is_noticed(self):
        self.gateway.capabilities["driver"] = False
        await self.connect()
        await self.later(SETTLE_S)
        self.assertFalse(self.relay.can_create)
        self.post()
        self.assertEqual((self.cards()[0]["pending"][0]["state"], self.cards()[0]["pending"][0]["cancellable"]),
                         ("waiting_connection", True))
        asked = len(self.gateway.named("groups.capabilities"))
        await self.changed()
        self.assertEqual(len(self.gateway.named("groups.capabilities")), asked)  # not at every event
        self.gateway.capabilities["driver"] = True
        await self.later(TICK_S)
        self.assertTrue(self.relay.can_create)
        self.assertTrue(self.published[-1]["data"].get("can_create") or
                        any(e["type"] == "rooms.status" and e["data"]["can_create"] for e in self.published))
        self.assertEqual(len(self.gateway.sent()), 1)

    async def test_a_member_without_an_id_goes_by_its_profile(self):
        self.gateway.rooms["r1"]["room"]["members"] = [{"profile": "alpha", "handle": "alpha"}, dict(MEMBERS[1])]
        q = self.log.user()
        await self.connect()
        room = self.relay.room_detail("r1")["room"]
        self.assertEqual(([m["member_id"] for m in room["members"]], room["lead_member_id"]),
                         (["alpha", "m-beta"], "alpha"))
        self.assertEqual([m["member_id"] for m in self.cards()[0]["members"]], ["alpha", "m-beta"])
        self.assertEqual(q["seq"], 1)

    async def test_a_room_that_cannot_be_shown_leaves_the_others_alone(self):
        self.gateway.add_room("r2").user()
        self.log.add("message.user", {"thread_id": "t1", "text": "a"})["seq"] = "비밀 글"  # nothing core would write
        with self.assertLogs("hermes_app", "WARNING") as logs:
            await self.connect()
        self.assertNotIn("비밀", "".join(logs.output))
        self.assertTrue(self.relay.available)
        self.assertIn("r2", [r["room_id"] for r in self.relay.rooms_view()["rooms"]])
        self.gateway.rooms["r2"]["log"].user("또", "t2")
        await self.changed(["r1", "r2"])
        self.assertEqual(len(self.relay.room_detail("r2")["cards"]), 2)
        self.assertFalse(self.session.done())

    async def test_an_endless_empty_log_is_that_rooms_trouble(self):
        self.gateway.add_room("r2").user()
        original = self.gateway._log
        self.gateway._log = lambda room_id, **p: (
            {"events": [], "has_more": True} if room_id == "r1" else original(room_id, **p))
        with self.assertLogs("hermes_app", "WARNING"):
            await self.connect()
        self.assertTrue(self.relay.available)
        self.assertEqual(len(self.relay.room_detail("r2")["cards"]), 1)

    async def test_a_broken_room_in_the_list_is_left_out(self):
        self.gateway.add_room("r2")
        await self.connect()
        self.base._db.execute("UPDATE rooms SET room_json = '[]' WHERE room_id = 'r1'")
        with self.assertLogs("hermes_app", "WARNING"):
            self.assertEqual([r["room_id"] for r in self.relay.rooms_view()["rooms"]], ["r2"])

    async def test_one_late_answer_keeps_the_connection(self):
        self.gateway.add_room("r2")
        await self.connect()
        self.gateway.fail["groups.log"] = [late()]
        self.log.user()
        self.gateway.rooms["r2"]["log"].user()
        await self.changed(["r1", "r2"])
        self.assertFalse(self.session.done())
        self.assertEqual(sum(len(self.relay.room_detail(r)["cards"]) for r in ("r1", "r2")), 1)
        await self.later(TICK_S)  # the one that was late is read again
        self.assertEqual(sum(len(self.relay.room_detail(r)["cards"]) for r in ("r1", "r2")), 2)
        for method in ("groups.capabilities", "groups.list"):
            self.gateway.fail[method] = [late()]
            await self.changed(None)
            self.assertFalse(self.session.done())
        self.gateway.add_room("r3")
        await self.later(TICK_S)
        self.assertEqual(len(self.relay.rooms_view()["rooms"]), 3)
        self.gateway.fail["groups.stop"] = [late()]
        await self.refused_async(503, "offline", self.relay.stop_room("r1"))
        self.assertTrue(self.relay.available)

    async def test_a_refused_read_is_tried_again_soon(self):
        await self.connect()
        await self.later(SETTLE_S)
        for method in ("groups.log", "groups.state"):
            self.gateway.fail[method] = [RpcError("storage_unavailable")] * 2
            before = len(self.cards())
            self.log.user(thread=f"t-{method}")
            await self.changed()
            self.gateway.fail[method] = []
            await self.later(TICK_S)
            self.assertEqual(len(self.cards()), before + 1, method)
        calls = len(self.gateway.named("groups.log"))
        await self.later(TICK_S)
        self.assertEqual(len(self.gateway.named("groups.log")), calls)  # read: no more tries

    async def test_synced_at_is_the_last_successful_read(self):
        await self.connect()
        self.assertEqual(self.relay.synced_at, room_model.iso(T0))
        self.gateway.fail["groups.log"] = [late()]
        self.now += 1
        await self.changed()
        self.assertTrue(self.relay.available)
        self.assertEqual(self.relay.synced_at, room_model.iso(T0))
        self.relay._digest_offline("r1")  # something local changed: nothing was read
        self.assertEqual(self.relay.synced_at, room_model.iso(T0))
        await self.changed()
        self.assertEqual(self.relay.synced_at, room_model.iso(T0 + 1))

    async def test_a_room_made_while_the_list_was_read_stays(self):
        await self.connect()
        original = self.gateway.call

        async def call(method, **params):
            result = await original(method, **params)
            if method == "groups.list":  # the answer is older than the room
                self.gateway.call = original
                await self.relay.create_room({"client_id": "n1", "profiles": ["alpha", "beta"], "lead": "beta"})
            return result

        self.gateway.call = call
        await self.changed(None)
        self.assertEqual([e for e in self.published if e["type"] == "room.deleted"], [])
        self.assertEqual(len(self.relay.rooms_view()["rooms"]), 2)
        self.assertEqual([m["is_lead"] for m in self.relay.rooms_view()["rooms"][0]["members"]].count(True), 1)

    async def test_offline_still_shows_the_copy(self):
        self.log.user()
        await self.connect()
        await self.disconnect()
        self.now += 999
        detail = self.relay.room_detail("r1")
        self.assertTrue(detail["stale"])
        self.assertEqual(len(detail["cards"]), 1)
        self.assertEqual((self.relay.rooms_view()["available"], self.relay.rooms_view()["reason"]), (False, "offline"))
        self.assertNotEqual(detail["synced_at"], None)

    async def test_run_reconnects_with_growing_delays_and_marks_unsupported(self):
        errors = [lost(), lost(), lost(), GatewayUnsupported("attach")]

        async def refuse(on_changed):
            if errors:
                raise errors.pop(0)
            await asyncio.Event().wait()

        self.gateway.open = refuse
        self.relay.start()
        self.relay.start()  # a repeat start keeps the one running
        await self.settle()
        self.assertEqual(self.slept, [2.0, 1.0, 2.0, 4.0, 300.0])
        self.assertEqual(self.relay.reason, "unsupported")
        await self.relay.stop()

    async def test_a_gateway_without_rooms_is_unsupported(self):
        self.gateway.fail["groups.capabilities"] = [RpcError("unknown_method", code=-32601)]
        with self.assertRaises(GatewayUnsupported):
            await self.connect()


class WorkTest(RelayBase):
    """How much is read and built again for one change."""

    async def test_a_change_reads_only_what_is_new(self):
        for i in range(20):
            self.log.discuss(("alpha", "a"), ("beta", "b"), thread=f"t{i}")
        await self.connect()
        q = self.log.user("새 질문", "tx")
        with mock.patch.object(RoomStore, "events", side_effect=AssertionError("read again")), \
                mock.patch.object(room_model, "_card", wraps=room_model._card) as built:
            await self.changed()
            self.log.say(q, "alpha", "하나")
            await self.changed()
            self.assertEqual(self.cards()[-1]["opinion_count"], 1)
        self.assertLessEqual(built.call_count, 4)

    async def test_the_same_cards_as_after_a_restart(self):
        await self.connect()
        self.gateway.page = 3
        q = self.log.user()
        for step in (lambda: self.log.say(q, "alpha", "@user 언제?"), lambda: self.log.defer(q, "beta"),
                     lambda: self.log.say(q, "gamma", "둘"), lambda: self.log.end(q, "bounded", "max_rounds"),
                     lambda: self.log.resume(q), lambda: self.log.say(q, "beta", "셋", 1), self.log.stop,
                     lambda: self.log.discuss(("beta", "b"), thread="t2")):
            step()
            await self.changed()
            shown = self.cards()
            self.relay._logs.clear()
            self.assertEqual(self.cards(), shown)

    async def test_only_so_many_events_are_kept_in_memory(self):
        for name in ("r2", "r3"):
            self.gateway.add_room(name)
        for found in self.gateway.rooms.values():
            for _ in range(10):
                found["log"].discuss(("beta", "b"))
        with mock.patch.object(room_relay, "EVENTS_KEPT", 90):
            await self.connect()
            self.assertEqual(len(self.relay.rooms_view()["rooms"]), 3)
            self.assertEqual(len(self.relay._logs), 2)

    async def test_a_new_roster_is_read_into_old_words(self):
        self.gateway.rooms["r1"]["room"]["members"] = [dict(m) for m in MEMBERS[:2]]
        q = self.log.user()
        self.log.say(q, "alpha", "@gamma 어때?")
        await self.connect()
        self.assertEqual(self.cards()[0]["opinions"][0]["to"], [])
        self.gateway.rooms["r1"]["room"]["members"] = [dict(m) for m in MEMBERS]
        await self.changed()
        self.assertEqual(self.cards()[0]["opinions"][0]["to"], ["m-gamma"])


class SendTest(RelayBase):
    async def test_a_question_starts_a_card(self):
        await self.connect()
        self.assertEqual(self.post()["state"], "sending")
        await self.settle()
        (card,) = self.cards()
        self.assertEqual((card["question"]["client_id"], card["pending"], card["state"]), ("c1", [], "collecting"))
        self.assertEqual(self.gateway.sent()[0][1], {"thread_id": card["card_id"], "text": "배포할까요?"})

    async def test_addressing_a_member(self):
        await self.connect()
        self.post("몇 시?", to="m-beta")
        await self.settle()
        self.assertEqual(self.gateway.sent()[0][1]["text"], "@beta 몇 시?")
        self.assertEqual(self.cards()[0]["question"]["text"], "몇 시?")
        self.refused(400, "invalid to", self.post, "x", "c2", "m-nobody")

    async def test_a_crash_after_saving_resends_the_same_id_and_payload(self):
        await self.connect()
        self.gateway.fail["groups.send"] = [lost()]
        self.post(to="m-beta")
        await self.settle()
        self.assertEqual(self.relay.store.get_outbox("r1", "c1")["state"], "sending")
        await self.restart()
        first, second = self.gateway.sent()
        self.assertEqual(first, second)
        self.assertEqual(len(self.log.events), 1)
        self.assertEqual(self.relay.store.get_outbox("r1", "c1")["state"], "sent")

    async def test_a_lost_answer_does_not_post_twice(self):
        await self.connect()
        self.gateway.lose["groups.send"] = [lost()]
        self.post()
        await self.settle()
        await self.restart()
        self.assertEqual([e["event_id"] for e in self.log.events],
                         [server_event_id(self.gateway.sent()[0][0])])
        self.assertEqual(len(self.gateway.sent()), 1)  # the log already showed it
        self.assertEqual(self.cards()[0]["pending"], [])

    async def test_an_unclear_refusal_is_tried_again_unchanged(self):
        await self.connect()
        self.gateway.fail["groups.send"] = [UNCLEAR, UNCLEAR]
        self.post()
        await self.settle()
        self.assertEqual(len({str(s) for s in self.gateway.sent()}), 1)
        self.assertEqual(len(self.gateway.sent()), 3)
        self.assertEqual(self.slept[-2:], [5.0, 10.0])
        self.assertEqual(len(self.log.events), 1)

    async def test_not_admitted_is_refused_and_not_resent(self):
        await self.connect()
        self.gateway.fail["groups.send"] = [REFUSED]
        self.post()
        self.post("덧붙임", "c2", card=self.cards()[0]["card_id"])
        await self.settle()
        self.assertEqual([p["state"] for p in self.cards()[0]["pending"]], ["refused", "refused"])
        self.assertEqual(len(self.gateway.sent()), 1)
        self.relay.cancel_message("r1", "c1")
        self.assertEqual(self.cards(), [])

    async def test_a_reply_waits_for_the_discussion_and_a_question_does_not(self):
        q = self.log.user()
        await self.connect()
        self.assertEqual(self.post("답", "c1", card="t1")["state"], "waiting_turn")
        self.post("새 질문", "c2")
        await self.settle()
        self.assertEqual([p["text"] for _, p in self.gateway.sent()], ["새 질문"])
        self.log.pass_(q, "alpha")
        self.log.end(q)
        await self.changed()
        self.assertEqual([p["text"] for _, p in self.gateway.sent()], ["새 질문", "답"])
        self.assertEqual(self.gateway.sent()[1][1]["thread_id"], "t1")

    async def test_repeating_a_message(self):
        await self.connect()
        first = self.post()
        await self.settle()
        self.assertEqual(self.post()["client_id"], first["client_id"])
        await self.settle()
        self.assertEqual(len(self.gateway.sent()), 1)
        self.refused(409, "client_id already used", self.post, "다른 글")
        self.refused(409, "client_id already used", self.post, "배포할까요?", "c1", "m-beta")

    async def test_waiting_for_the_connection_can_be_taken_back(self):
        await self.connect()
        await self.disconnect()
        self.assertEqual(self.post()["state"], "waiting_connection")
        self.relay.cancel_message("r1", "c1")
        self.relay.cancel_message("r1", "c1")
        self.assertEqual(self.cards(), [])
        self.refused(409, "cancelled", self.post)
        await self.connect()
        self.assertEqual(self.gateway.sent(), [])

    async def test_cancel_racing_with_sending(self):
        await self.connect()
        gate = asyncio.Event()
        original = self.gateway.call

        async def slow(method, **params):
            if method == "groups.send":
                await gate.wait()
            return await original(method, **params)

        self.gateway.call = slow
        self.post()
        self.relay.cancel_message("r1", "c1")  # before the sender ran: taken back
        self.post("둘", "c2")
        await self.settle()
        self.refused(409, "already sent", self.relay.cancel_message, "r1", "c2")  # claimed: too late
        gate.set()
        await self.settle()
        self.refused(409, "already sent", self.relay.cancel_message, "r1", "c2")
        self.assertEqual([p["text"] for _, p in self.gateway.sent()], ["둘"])
        self.refused(404, "not found", self.relay.cancel_message, "r1", "c9")

    async def test_without_a_driver_nothing_is_final(self):
        await self.connect()
        self.gateway.capabilities["driver"] = False
        self.post()
        await self.settle()
        self.assertEqual(len(self.gateway.sent()), 1)
        self.assertEqual(self.relay.store.get_outbox("r1", "c1")["state"], "queued")
        pending = self.cards()[0]["pending"][0]
        self.assertEqual((pending["state"], pending["cancellable"]), ("waiting_connection", True))
        await self.changed()
        await self.later(TICK_S)
        self.assertEqual(len(self.gateway.sent()), 1)  # not tried while there is none
        self.gateway.capabilities["driver"] = True
        await self.later(TICK_S)
        self.assertEqual(len(self.gateway.sent()), 2)
        self.assertEqual((self.cards()[0]["pending"], len(self.log.events)), ([], 1))

    async def test_a_message_that_may_be_stored_is_not_offered_back(self):
        await self.connect()
        self.gateway.fail["groups.send"] = [UNCLEAR]
        original = self.gateway._state

        def stops(room_id):
            self.gateway.capabilities["driver"] = False
            return original(room_id)

        self.gateway._state = stops
        self.post()
        await self.settle()
        self.assertEqual(self.relay.store.get_outbox("r1", "c1")["state"], "sending")
        self.refused(409, "already sent", self.relay.cancel_message, "r1", "c1")

    async def test_a_log_restored_to_an_earlier_point_settles_what_it_lost(self):
        await self.connect()
        self.post("남은 글", "c1")
        await self.settle()
        self.post("사라진 글", "c2")
        await self.settle()
        self.post("사라진 덧붙임", "c3", card=self.cards()[0]["card_id"])
        self.log.end(self.log.events[0])
        await self.changed()
        self.assertEqual(len(self.gateway.sent()), 3)
        del self.log.events[1:]
        await self.changed()
        kept, gone = self.cards()
        self.assertEqual((kept["question"]["client_id"], [p["state"] for p in kept["pending"]]), ("c1", ["refused"]))
        self.assertEqual((gone["question"]["text"], [p["state"] for p in gone["pending"]]), ("사라진 글", ["refused"]))
        self.assertEqual(len(self.gateway.sent()), 3)  # nothing goes out again
        self.log.end(self.log.events[0])
        await self.changed()
        self.post("다음", "c4", card=kept["card_id"])  # and nothing waits for it
        await self.settle()
        self.assertEqual(len(self.gateway.sent()), 4)

    async def test_a_lost_conclusion_request_keeps_its_place(self):
        await self.connect()
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        await self.changed()
        request = self.log.events[-1]
        self.log.say(request, "alpha", "진행")
        self.log.end(request)
        await self.changed()
        self.assertEqual(self.cards()[0]["state"], "conclusion")
        del self.log.events[9:]  # its end is gone, the request and the answer are not
        await self.changed()
        self.assertEqual((self.cards()[0]["conclusion"]["text"], self.cards()[0]["replies"]), ("진행", []))
        del self.log.events[6:]
        await self.changed()
        self.assertEqual((self.cards()[0]["reason"], len(self.conclusions())), ("not_called", 1))
        self.assertEqual(self.pushes, [])

    async def test_taking_back_before_the_first_full_read_decides_nothing(self):
        for i in range(5):
            self.log.discuss(("alpha", "a"), ("beta", "b"), thread=f"t{i}")
        self.gateway.fail["groups.log"] = [late()]
        with self.assertLogs("hermes_app", "WARNING"):
            await self.connect()
        self.gateway.fail["groups.log"] = [late()]
        self.post()
        self.relay.cancel_message("r1", "c1")
        await self.settle()
        self.assertIsNone(self.relay.store.get_room("r1")["baseline_seq"])
        await self.later(TICK_S)
        await self.later(TICK_S)
        self.assertEqual(self.relay.store.get_room("r1")["baseline_seq"], len(self.log.events))
        self.assertEqual((self.conclusions(), self.pushes), ([], []))

    async def test_checks(self):
        await self.connect()
        for body, status, error in (({"client_id": "", "text": "a"}, 400, "invalid client_id"),
                                    ({"client_id": "c", "text": " "}, 400, "text is required"),
                                    ({"client_id": "c", "text": "가" * 30000}, 400, "text is too long"),
                                    ({"client_id": "c", "text": "a", "card_id": "none"}, 404, "not found")):
            self.refused(status, error, self.relay.post_message, "r1", body)
        self.refused(404, "not found", self.relay.post_message, "r9", {"client_id": "c", "text": "a"})


class ConclusionTest(RelayBase):
    async def discuss(self, *opinions, **kwargs):
        q = self.log.discuss(*(opinions or (("alpha", "a"), ("beta", "b"))), **kwargs)
        await self.changed()
        return q

    async def test_two_opinions_ask_the_lead_once(self):
        await self.connect()
        q = await self.discuss()
        ((event_id, payload),) = self.gateway.sent()
        self.assertEqual(event_id, conclusion_event_id(q["event_id"]))
        self.assertEqual(payload["thread_id"], "t1")
        self.assertTrue(payload["text"].startswith("@alpha 지금까지 나온 의견으로 결론을 써 주세요."))
        self.assertEqual(self.cards()[0]["state"], "concluding")
        await self.changed()
        await self.restart()
        self.assertEqual(len(self.gateway.sent()), 1)

    async def test_no_second_request_for_a_conclusions_own_discussion(self):
        await self.connect()
        await self.discuss()
        request = self.log.events[-1]
        self.log.say(request, "alpha", "진행합니다.")
        self.log.say(request, "beta", "덧붙임", round_index=1)
        self.log.say(request, "gamma", "덧붙임", round_index=1)
        self.log.end(request)
        await self.changed()
        self.assertEqual(len(self.gateway.sent()), 1)
        self.assertEqual(self.cards()[0]["state"], "conclusion")

    async def test_one_opinion_a_pass_and_a_failure_ask_for_nothing(self):
        await self.connect()
        q = self.log.user()
        self.log.say(q, "alpha", "하나")
        self.log.pass_(q, "beta")
        self.log.fail(q, "gamma")
        self.log.end(q)
        await self.changed()
        self.assertEqual(self.gateway.sent(), [])

    async def test_bounded_asks_for_nothing_by_itself(self):
        await self.connect()
        await self.discuss(status="bounded", reason="max_rounds")
        self.assertEqual(self.gateway.sent(), [])
        self.relay.conclude("r1", "t1")
        await self.settle()
        self.assertEqual(len(self.conclusions()), 1)

    async def test_a_waiting_reply_goes_before_any_conclusion(self):
        await self.connect()
        q = self.log.user()
        await self.changed()
        self.post("하나 더", card="t1")
        self.log.say(q, "alpha")
        self.log.say(q, "beta")
        self.log.end(q)
        await self.changed()
        self.assertEqual([p["text"] for _, p in self.gateway.sent()], ["하나 더"])
        self.log.end(self.log.events[-1])
        await self.changed()  # its own discussion ended; both opinions are still without a conclusion
        self.assertEqual(len(self.conclusions()), 1)

    async def test_taking_the_reply_back_lets_the_conclusion_go(self):
        await self.connect()
        q = self.log.user()
        await self.changed()
        self.post("하나 더", card="t1")
        self.log.say(q, "alpha")
        self.log.say(q, "beta")
        self.gateway.capabilities["driver"] = False  # nothing goes out for now
        self.log.end(q)
        await self.changed()
        self.relay.cancel_message("r1", "c1")
        self.gateway.calls.clear()
        self.gateway.capabilities["driver"] = True
        await self.later(TICK_S)
        self.assertEqual([i for i, _ in self.gateway.sent()], [conclusion_event_id(q["event_id"])])

    async def test_a_deferred_answer_given_later_leads_to_one_conclusion(self):
        await self.connect()
        q = self.log.user()
        self.log.defer(q, "beta")
        self.log.say(q, "alpha", "하나")
        self.log.say(q, "gamma", "둘")
        self.log.end(q)
        row = task("deferred", task=f"{q['event_id']}:beta:0")
        self.gateway.rooms["r1"]["status"] = {"tasks": [row]}
        await self.changed()
        self.assertEqual((self.cards()[0]["reason"], self.conclusions()), ("deferred", []))
        item = self.cards()[0]["uncertain"][0]
        await self.relay.settle_task("r1", item["task_id"], "retry", item)
        self.assertEqual((self.cards()[0]["state"], self.conclusions()), ("collecting", []))
        self.gateway.rooms["r1"]["status"] = {}
        self.log.say(q, "beta", "셋")
        await self.changed()
        self.assertEqual(self.conclusions(), [conclusion_event_id(q["event_id"])])
        await self.changed()
        await self.restart()
        self.assertEqual(len(self.conclusions()), 1)

    async def test_a_refused_request_says_so_and_can_be_repeated(self):
        await self.connect()
        self.gateway.fail["groups.send"] = [REFUSED]
        await self.discuss()
        card = self.cards()[0]
        self.assertEqual((card["state"], card["reason"], card["actions"]["conclude"]),
                         ("no_conclusion", "conclude_failed", True))
        await self.changed()
        self.assertEqual(len(self.conclusions()), 1)
        self.relay.conclude("r1", "t1")
        await self.settle()
        self.assertEqual((len(self.conclusions()), self.cards()[0]["state"]), (2, "concluding"))

    async def test_a_new_opinion_after_a_refused_request_asks_once_more(self):
        await self.connect()
        q = self.log.user()
        self.log.defer(q, "beta")
        self.log.defer(q, "gamma")
        self.log.say(q, "alpha", "하나")
        said = self.log.say(q, "beta", "둘")
        self.log.end(q)
        await self.changed()
        self.assertEqual((said["kind"], self.cards()[0]["reason"], self.conclusions()),
                         ("message.member", "deferred", []))
        self.gateway.fail["groups.send"] = [REFUSED, REFUSED]
        self.relay.conclude("r1", "t1")
        await self.settle()
        ids = [conclusion_event_id(q["event_id"], 1)]
        self.assertEqual((self.cards()[0]["reason"], self.conclusions()), ("conclude_failed", ids))
        self.log.say(q, "gamma", "셋")  # leads to the automatic one, refused as well
        await self.changed()
        ids.append(conclusion_event_id(q["event_id"]))
        for again in (self.changed, self.restart, self.changed):
            self.assertEqual((self.cards()[0]["reason"], self.conclusions()), ("conclude_failed", ids))
            await again()
        self.log.say(q, "beta", "넷", 1)  # both ids are taken by now
        await self.changed()
        ids.append(conclusion_event_id(q["event_id"], 2))
        for again in (self.changed, self.restart, self.changed):
            self.assertEqual((self.cards()[0]["state"], self.conclusions()), ("concluding", ids))
            await again()

    async def test_an_automatic_request_survives_a_missing_driver(self):
        await self.connect()
        self.gateway.capabilities["driver"] = False
        q = await self.discuss()
        self.assertEqual(self.cards()[0]["state"], "concluding")
        self.gateway.capabilities["driver"] = True
        await self.later(TICK_S)
        self.assertEqual([e["event_id"] for e in self.log.events if e["kind"] == "message.user"],
                         [q["event_id"], server_event_id(conclusion_event_id(q["event_id"]))])

    async def test_a_failed_lead_is_asked_again_with_a_new_id(self):
        await self.connect()
        q = await self.discuss()
        request = self.log.events[-1]
        self.log.fail(request, "alpha")
        self.log.end(request)
        await self.changed()
        card = self.cards()[0]
        self.assertEqual((card["state"], card["reason"]), ("no_conclusion", "lead_failed"))
        self.assertEqual(len(self.conclusions()), 1)  # never again by itself
        self.relay.conclude("r1", "t1")
        self.refused(409, "cannot conclude now", self.relay.conclude, "r1", "t1")
        await self.settle()
        self.assertEqual(self.conclusions(), [conclusion_event_id(q["event_id"]), conclusion_event_id(q["event_id"], 1)])
        self.log.fail(self.log.events[-1], "alpha")
        self.log.end(self.log.events[-2])
        await self.changed()
        self.relay.conclude("r1", "t1")
        await self.settle()
        self.assertEqual(len(set(self.conclusions())), 3)

    async def test_the_lead_is_pinned_when_the_question_starts(self):
        await self.connect()
        q = self.log.user()
        await self.changed()
        await self.relay.update_room("r1", {"lead_member_id": "m-beta"})
        self.log.say(q, "alpha")
        self.log.say(q, "beta")
        self.log.end(q)
        await self.changed()
        self.assertTrue(self.gateway.sent()[0][1]["text"].startswith("@alpha "))
        self.log.user("다음", "t2")
        await self.changed()
        self.assertEqual([c["lead_member_id"] for c in self.cards()], ["m-alpha", "m-beta"])

    async def test_old_discussions_are_left_alone(self):
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        await self.connect()
        await self.changed()
        self.assertEqual(self.gateway.sent(), [])

    async def test_a_crash_before_the_request_went_out_resends_it(self):
        await self.connect()
        self.gateway.fail["groups.send"] = [lost()]
        await self.discuss()
        await self.restart()
        first, second = self.gateway.sent()
        self.assertEqual(first, second)
        self.assertEqual(len([e for e in self.log.events if e["kind"] == "message.user"]), 2)

    async def test_long_ids_stay_valid(self):
        self.assertLessEqual(len(conclusion_event_id("x" * 128)), 128)
        self.assertEqual(conclusion_event_id("x" * 128), conclusion_event_id("x" * 128))


class ControlTest(RelayBase):
    async def pause(self):
        await self.connect()
        q = self.log.discuss(("alpha", "a"), ("beta", "b"), status="bounded", reason="max_rounds")
        await self.changed()
        return q

    async def test_continue_that_settles_at_once(self):
        q = await self.pause()
        await self.relay.continue_card("r1", "t1")
        self.assertEqual(self.gateway.named("groups.continue"),
                         [{"room_id": "r1", "discussion_event_id": q["event_id"]}])
        self.assertEqual(self.cards()[0]["state"], "collecting")
        self.log.end(q)
        await self.changed()
        self.assertEqual(self.cards()[0]["note"], "no_more_opinions")
        self.assertEqual(self.conclusions(), [conclusion_event_id(q["event_id"])])

    async def test_continue_refusals(self):
        q = await self.pause()
        self.gateway.rooms["r1"]["status"] = dict(max_continues=1)
        self.log.resume(q)
        await self.changed()
        await self.refused_async(409, "not_paused", self.relay.continue_card("r1", "t1"))
        self.log.end(q, "bounded", "max_rounds")
        await self.changed()
        await self.refused_async(409, "used_up", self.relay.continue_card("r1", "t1"))
        self.assertEqual(self.gateway.named("groups.continue"), [])

    async def test_continue_refused_by_the_gateway_reads_why(self):
        await self.pause()
        self.log.stop()  # not told yet
        self.gateway.fail["groups.continue"] = [RpcError("invalid_params")]
        await self.refused_async(409, "superseded", self.relay.continue_card("r1", "t1"))

    async def test_stop_drops_a_waiting_request(self):
        await self.connect()
        self.gateway.capabilities["driver"] = False
        self.log.discuss(("alpha", "a"), ("beta", "b"))
        await self.changed()
        self.assertEqual(self.cards()[0]["state"], "concluding")
        self.gateway.capabilities["driver"] = True
        self.gateway.calls.clear()
        await self.relay.stop_room("r1")
        await self.later(TICK_S)
        self.assertEqual(self.conclusions(), [])
        self.assertEqual(len(self.gateway.named("groups.stop")), 1)

    async def test_approve_and_its_refusal(self):
        self.log.user()
        self.gateway.rooms["r1"]["status"] = dict(pending_actions=[approval()])
        await self.connect()
        shown = self.cards()[0]["approval"]
        self.assertEqual(shown["command"], "rm build")
        body = {k: shown[k] for k in ("member_id", "task_id", "execution_generation", "request_id")}
        await self.refused_async(400, "invalid choice", self.relay.approve("r1", {**body, "choice": "always"}))
        await self.relay.approve("r1", {**body, "choice": "once"})
        self.assertEqual(self.gateway.named("groups.approve"), [{"room_id": "r1", **body, "choice": "once"}])
        self.assertIsNone(self.cards()[0]["approval"])
        await self.refused_async(409, "no_longer_pending", self.relay.approve("r1", {**body, "choice": "deny"}))

    async def test_retry_and_discard(self):
        self.log.user()
        self.gateway.rooms["r1"]["status"] = dict(tasks=[task()])
        await self.connect()
        row = self.cards()[0]["uncertain"][0]
        self.assertEqual(row["actions"], ["discard"])
        await self.refused_async(409, "no_longer_pending", self.relay.settle_task("r1", "task1", "retry", row))
        await self.relay.settle_task("r1", row["task_id"], "discard", row)
        self.assertEqual(self.gateway.named("groups.discard"), [
            {"room_id": "r1", "member_id": "m-beta", "task_id": "task1", "execution_generation": 1}])
        self.assertEqual(self.cards()[0]["uncertain"], [])
        await self.refused_async(409, "no_longer_pending", self.relay.settle_task("r1", "task9", "discard", row))
        await self.refused_async(400, "invalid execution_generation",
                                 self.relay.settle_task("r1", "task1", "discard", {"member_id": "m-beta"}))

    async def test_every_offered_action_is_accepted(self):
        """Whatever a card offers, core takes: each kind of attempt, one button at a time."""
        self.log.user()
        for rows, wanted in (([task()], [("unknown", ["discard"])]), ([task(peer=True)], []),
                             ([task("deferred")], [("deferred", ["retry"])]),
                             ([task("deferred", peer=True)], [("deferred", ["retry", "discard"])])):
            for kind, actions in wanted or [(None, [])]:
                for action in actions or [None]:
                    self.gateway.rooms["r1"]["status"] = {"tasks": [dict(r) for r in rows]}
                    await self.restart()
                    items = self.cards()[0]["uncertain"]
                    self.assertEqual([(i["kind"], i["actions"]) for i in items], wanted)
                    if action:
                        await self.relay.settle_task("r1", items[0]["task_id"], action, items[0])
                        self.assertEqual(self.cards()[0]["uncertain"], [])
        self.gateway.rooms["r1"]["status"] = {"stalled": "r1"}
        await self.restart()
        (item,) = self.cards()[0]["uncertain"]
        self.assertEqual((item["kind"], item["actions"]), ("prepare", ["retry"]))
        await self.relay.settle_task("r1", item["task_id"], "retry", item)
        self.assertEqual(self.cards()[0]["uncertain"], [])

    async def test_offline_controls_are_503(self):
        await self.connect()
        await self.disconnect()
        for call in (self.relay.stop_room("r1"), self.relay.delete_room("r1"),
                     self.relay.create_room({"client_id": "x", "profiles": ["alpha", "beta"], "lead": "alpha"})):
            await self.refused_async(503, "offline", call)


class RoomsTest(RelayBase):
    BODY = {"client_id": "n1", "profiles": ["alpha", "beta"], "lead": "beta"}

    async def test_create(self):
        self.allowed.append("private")
        await self.connect()
        view = self.relay.rooms_view()
        self.assertEqual((view["can_create"], view["seatable"], view["max_members"]),
                         (True, ["alpha", "beta", "gamma"], 6))
        room = await self.relay.create_room(self.BODY)
        self.assertEqual((room["name"], room["lead_member_id"], room["can_edit"]), ("알파, 베타", "m-beta", True))
        (notes,) = self.gateway.named("groups.context")
        self.assertIn("@user ", notes["notes"])
        self.assertEqual((await self.relay.create_room(self.BODY))["room_id"], room["room_id"])
        self.assertEqual(len(self.gateway.rooms), 2)
        await self.refused_async(409, "client_id already used",
                                 self.relay.create_room({**self.BODY, "profiles": ["beta", "gamma"]}))

    async def test_create_again_after_a_lost_answer(self):
        await self.connect()
        self.gateway.lose["groups.create"] = [lost()]
        await self.refused_async(503, "offline", self.relay.create_room(self.BODY))
        room = await self.relay.create_room(self.BODY)
        self.assertEqual((room["lead_member_id"], len(self.gateway.rooms)), ("m-beta", 2))

    async def test_create_refusals(self):
        await self.connect()
        for over, error in (({"profiles": ["alpha"]}, "invalid number of members"),
                            ({"profiles": ["alpha", "alpha"]}, "invalid profiles"),
                            ({"profiles": ["alpha", "delta"]}, "profile not available: delta"),
                            ({"profiles": ["alpha", "private"]}, "profile not available: private"),
                            ({"lead": "gamma"}, "lead must be one of profiles"), ({"name": " "}, "invalid name")):
            await self.refused_async(400, error, self.relay.create_room({**self.BODY, **over}))
        self.gateway.capabilities["driver"] = False
        await self.changed(None)
        await self.refused_async(403, "cannot create rooms", self.relay.create_room(self.BODY))

    async def test_an_underscore_in_a_profile_name(self):
        """Core's own check of a roster takes the ids and handles we make from such a name."""
        self.allowed.append("work_bot")
        self.gateway.host_seatable.append("work_bot")
        await self.connect()
        room = await self.relay.create_room({**self.BODY, "profiles": ["beta", "work_bot"]})
        self.assertEqual(room["members"][1]["member_id"], "m-work_bot")
        validate_roster(self.gateway.named("groups.create")[0]["members"], local_profiles=["beta", "work_bot"])

    async def test_reserved_handles(self):
        self.allowed = ["alpha", "user"]
        await self.connect()
        await self.relay.create_room({"client_id": "n1", "profiles": ["alpha", "user"], "lead": "alpha"})
        self.assertEqual([m["handle"] for m in self.gateway.named("groups.create")[0]["members"]], ["alpha", "user-bot"])

    async def test_rename_lead_and_add(self):
        self.gateway.rooms["r1"]["room"]["members"] = [dict(m) for m in MEMBERS[:2]]
        await self.connect()
        room = await self.relay.update_room("r1", {"name": "새 이름", "lead_member_id": "m-beta",
                                                   "add_profiles": ["gamma"]})
        self.assertEqual((room["name"], room["lead_member_id"], len(room["members"])), ("새 이름", "m-beta", 3))
        self.assertEqual(self.gateway.named("groups.members.update")[0]["expected_revision"], 1)
        await self.refused_async(400, "already a member", self.relay.update_room("r1", {"add_profiles": ["gamma"]}))
        self.log.user()
        await self.changed()
        self.allowed.append("delta")
        await self.refused_async(409, "room is busy", self.relay.update_room("r1", {"add_profiles": ["delta"]}))

    async def test_a_room_of_another_gateway_cannot_be_edited(self):
        self.gateway.rooms["r1"]["room"]["authority_gateway_id"] = "elsewhere"
        await self.connect()
        self.assertFalse(self.relay.room_detail("r1")["room"]["can_edit"])
        await self.refused_async(403, "cannot edit this room", self.relay.update_room("r1", {"name": "x"}))
        await self.relay.update_room("r1", {"lead_member_id": "m-beta"})  # the lead is the app's own

    async def test_delete(self):
        await self.connect()
        self.gateway.fail["groups.disband"] = [RpcError("room_stop_pending")]
        await self.refused_async(409, "room_stop_pending", self.relay.delete_room("r1"))
        await self.relay.delete_room("r1")
        self.assertEqual([e for e in self.published if e["type"] == "room.deleted"],
                         [{"type": "room.deleted", "data": {"room_id": "r1"}}])

    async def test_updates_are_published_only_when_something_changed(self):
        await self.connect()
        self.published.clear()
        await self.changed()
        self.assertEqual(self.published, [])
        self.log.user()
        await self.changed()
        (event,) = self.published
        self.assertEqual((event["type"], event["data"]["room_id"], event["data"]["status"]["state"]),
                         ("room.updated", "r1", "collecting"))


class HostTest(RelayBase):
    """The connection that reaches every profile: only to seat members, once each, never kept."""
    BODY = RoomsTest.BODY

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.gateway.rooms["r1"]["room"]["members"] = [dict(m) for m in MEMBERS[:2]]
        await self.connect()

    def hosts(self):
        return [(h.state, h.methods) for h in self.gateway.hosts]

    async def test_an_empty_list_never_opens_one(self):
        self.allowed = []
        view = self.relay.rooms_view()
        self.assertEqual((view["can_create"], view["seatable"]), (False, []))
        await self.refused_async(403, "cannot create rooms", self.relay.create_room(self.BODY))
        await self.refused_async(400, "profile not available: gamma",
                                 self.relay.update_room("r1", {"add_profiles": ["gamma"]}))
        self.assertEqual(self.gateway.hosts, [])

    async def test_a_profile_outside_the_list_is_refused_before_opening_one(self):
        await self.refused_async(400, "profile not available: delta",
                                 self.relay.create_room({**self.BODY, "profiles": ["beta", "delta"]}))
        await self.refused_async(400, "profile not available: delta",
                                 self.relay.update_room("r1", {"add_profiles": ["delta"]}))
        self.assertEqual(self.gateway.hosts, [])

    async def test_everything_else_stays_on_the_plain_connection(self):
        self.relay.rooms_view()
        self.post()
        await self.settle()
        await self.relay.update_room("r1", {"name": "새 이름", "lead_member_id": "m-beta", "conclusion_by": "members"})
        await self.relay.stop_room("r1")
        await self.relay.delete_room("r1")
        self.assertEqual(self.gateway.hosts, [])

    async def test_closed_after_success(self):
        await self.relay.create_room(self.BODY)
        await self.relay.update_room("r1", {"add_profiles": ["gamma"]})
        self.assertEqual(self.hosts(), [
            ("closed", ["groups.capabilities", "groups.create", "groups.context"]),
            ("closed", ["groups.capabilities", "groups.members.update"])])

    async def test_closed_after_a_refusal(self):
        self.gateway.host_seatable = ["alpha"]
        await self.refused_async(400, "profile not available: beta", self.relay.create_room(self.BODY))
        await self.refused_async(400, "profile not available: gamma",
                                 self.relay.update_room("r1", {"add_profiles": ["gamma"]}))
        self.gateway.host_seatable = ["alpha", "beta"]
        self.gateway.fail["groups.create"] = [RpcError("permission_denied")]
        await self.refused_async(403, "cannot create rooms", self.relay.create_room(self.BODY))
        self.assertEqual([state for state, _ in self.hosts()], ["closed"] * 3)
        self.assertEqual(self.gateway.named("groups.members.update"), [])

    async def test_closed_after_an_exception(self):
        self.gateway.fail["host.open"] = [lost()]
        await self.refused_async(503, "offline", self.relay.create_room(self.BODY))
        self.gateway.fail["groups.create"] = [lost(), ValueError("x")]
        await self.refused_async(503, "offline", self.relay.create_room(self.BODY))
        with self.assertRaises(ValueError):
            await self.relay.create_room(self.BODY)
        self.assertEqual([state for state, _ in self.hosts()], ["closed"] * 3)

    async def test_closed_when_the_request_is_cancelled(self):
        self.gateway._create = lambda **params: task.cancel() or {"room": {}}
        self.gateway.lose["groups.create"] = [asyncio.CancelledError()]
        task = asyncio.create_task(self.relay.create_room(self.BODY))
        await asyncio.gather(task, return_exceptions=True)
        self.assertEqual([state for state, _ in self.hosts()], ["closed"])

    async def test_create_retries_make_one_room(self):
        self.gateway.lose["groups.create"] = [lost()]
        await self.refused_async(503, "offline", self.relay.create_room(self.BODY))
        self.gateway.fail["groups.context"] = [lost()]
        await self.refused_async(503, "offline", self.relay.create_room(self.BODY))
        room = await self.relay.create_room(self.BODY)
        again = await self.relay.create_room(self.BODY)
        self.assertEqual((again["room_id"], again["lead_member_id"]), (room["room_id"], "m-beta"))
        self.assertEqual(len(self.gateway.rooms), 2)
        self.assertEqual(len(self.gateway.hosts), 3)  # the finished request asks for no fourth


class MembersModeTest(RelayBase):
    """The members call their lead for the conclusion; the relay asks for nothing by itself."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.base.upsert_device(PHONE, "production", {})
        await self.connect()
        room = await self.relay.update_room("r1", {"conclusion_by": "members"})
        self.assertEqual(room["conclusion_by"], "members")

    async def test_provisional_gives_way_to_the_called_leads_last_answer(self):
        q = self.log.user()
        first = self.log.say(q, "alpha", "우선 찬성.")
        await self.changed()
        card = self.cards()[0]
        self.assertEqual((card["state"], card["provisional"]["seq"], card["conclusion"]),
                         ("collecting", first["seq"], None))
        self.log.say(q, "beta", "@alpha 결론 부탁")
        self.log.say(q, "alpha", "진행. @beta 확인", round_index=1)
        self.log.say(q, "beta", "@alpha 확인함", round_index=2)
        last = self.log.say(q, "alpha", "최종 진행. 반대 없음.", round_index=3)
        await self.changed()
        self.assertIsNotNone(self.cards()[0]["provisional"])  # still running: the lead may be called again
        self.assertEqual(self.pushes, [])
        self.log.end(q)
        await self.changed()
        card = self.cards()[0]
        self.assertEqual((card["state"], card["conclusion"]["seq"], card["provisional"]),
                         ("conclusion", last["seq"], None))
        self.assertNotIn(last["seq"], [o["seq"] for o in card["opinions"]])
        self.assertEqual([p["aps"]["alert"]["body"] for _, p in self.pushes], ["결론: 최종 진행."])
        self.assertEqual(self.gateway.sent(), [])

    async def test_not_called_asks_nothing_by_itself_but_can_be_asked(self):
        self.log.discuss(("alpha", "우선 찬성"), ("beta", "반대"))
        await self.changed()
        card = self.cards()[0]
        self.assertEqual((card["state"], card["reason"], card["actions"]["conclude"], self.gateway.sent()),
                         ("no_conclusion", "not_called", True, []))
        self.assertEqual(self.pushes[0][1]["aps"]["alert"]["body"], "결론 없음: 대장 호출 없음")
        self.relay.conclude("r1", "t1")
        await self.settle()
        self.assertEqual(len(self.conclusions()), 1)
        request = self.log.events[-1]
        self.log.say(request, "alpha", "보류.")
        self.log.end(request)
        await self.changed()
        card = self.cards()[0]
        self.assertEqual((card["state"], card["conclusion"]["text"], card["provisional"]), ("conclusion", "보류.", None))

    async def test_a_called_lead_that_fails(self):
        q = self.log.user()
        self.log.say(q, "alpha", "우선")
        self.log.say(q, "beta", "@alpha 결론")
        self.log.fail(q, "alpha", round_index=1)
        self.log.end(q)
        await self.changed()
        self.assertEqual(self.cards()[0]["reason"], "lead_failed")

    async def test_a_later_word_nobody_called_for_is_no_conclusion(self):
        q = self.log.discuss(("beta", "@alpha 먼저"), ("alpha", "첫 답"), status="bounded", reason="max_rounds")
        self.log.resume(q)
        self.log.say(q, "alpha", "덧붙임", round_index=3)
        self.log.end(q)
        await self.changed()
        self.assertEqual((self.cards()[0]["conclusion"], self.cards()[0]["reason"]), (None, "not_called"))

    async def test_one_opinion_is_an_answer(self):
        self.log.discuss(("beta", "세 시."), text="@beta 몇 시?")
        await self.changed()
        self.assertEqual(self.cards()[0]["state"], "answer")

    async def test_the_way_is_fixed_when_the_question_starts(self):
        q = self.log.user()
        await self.changed()
        await self.relay.update_room("r1", {"conclusion_by": "relay"})
        later = self.log.user(thread="t2")
        await self.changed()
        await self.relay.update_room("r1", {"conclusion_by": "members"})
        for question in (q, later):
            self.log.say(question, "alpha", "a")
            self.log.say(question, "beta", "b")
            self.log.end(question)
        await self.changed()
        await self.restart()
        self.assertEqual(self.conclusions(), [conclusion_event_id(later["event_id"])])
        first, second = self.cards()
        self.assertEqual((first["reason"], second["state"], second["provisional"]), ("not_called", "concluding", None))

    async def test_chosen_at_creation_and_checked(self):
        room = await self.relay.create_room({**RoomsTest.BODY, "conclusion_by": "members"})
        self.assertEqual(room["conclusion_by"], "members")
        await self.refused_async(400, "invalid conclusion_by",
                                 self.relay.create_room({**RoomsTest.BODY, "conclusion_by": "nobody"}))
        await self.refused_async(400, "invalid conclusion_by", self.relay.update_room("r1", {"conclusion_by": 1}))


class ForeignRoomTest(RelayBase):
    async def test_a_room_made_elsewhere_works_fully(self):
        """Made in another client: no lead, no notes, nothing of it saved here but what the gateway tells."""
        self.gateway.rooms.clear()
        members = [{"member_id": f"x{i}", "profile": n, "handle": n.title(), "target": {"kind": "local"}}
                   for i, n in enumerate(("beta", "alpha"))]
        self.log = self.gateway.add_room(members=members)
        old = self.log.user("예전 질문", "d1")
        self.log.end(old)
        await self.connect()
        room = self.relay.room_detail("r1")["room"]
        self.assertEqual((room["lead_member_id"], room["can_edit"], room["conclusion_by"], room["members"][0]["name"]),
                         ("x0", True, "relay", "Beta"))
        q = self.log.user("그쪽에서 쓴 글", "d2")
        await self.changed()
        for member in ("x0", "x1"):
            said = self.log.add("message.member", {**self.log._turn(q, "?", 0, text="의견"), "member_id": member})
            self.log.add("turn.settled", {**self.log._turn(q, "?", 0, passed=False, message_event_id=said["event_id"]),
                                          "member_id": member})
        self.log.end(q)
        await self.changed()
        (event_id, payload), = self.gateway.sent()
        self.assertEqual((event_id, payload["thread_id"]), (conclusion_event_id(q["event_id"]), "d2"))
        self.assertTrue(payload["text"].startswith("@Beta "))
        self.log.end(self.log.events[-1])
        await self.changed()
        self.post("앱에서 쓴 답", to="x1", card="d1")
        await self.settle()
        self.assertEqual(self.gateway.sent()[-1][1], {"thread_id": "d1", "text": "@Alpha 앱에서 쓴 답"})
        room = await self.relay.update_room("r1", {"name": "새 이름", "lead_member_id": "x1"})
        self.assertEqual((room["name"], room["lead_member_id"]), ("새 이름", "x1"))
        await self.relay.stop_room("r1")
        room = await self.relay.update_room("r1", {"add_profiles": ["gamma"]})
        self.assertEqual([m["member_id"] for m in room["members"]], ["x0", "x1", "m-gamma"])


class NoticeTest(RelayBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.base.upsert_device(PHONE, "production", {})

    async def answer(self, text="세 시입니다. 회의실 둘."):
        self.log.discuss(("beta", text), text="@beta 몇 시?", thread=f"t{len(self.log.events)}")
        await self.changed()

    async def test_the_first_look_at_a_room_announces_nothing(self):
        self.log.discuss(("beta", "@user 예산은?"))
        self.gateway.rooms["r1"]["status"] = dict(pending_actions=[approval()])
        await self.connect()
        await self.changed()
        self.assertEqual(self.pushes, [])

    async def test_an_answer_goes_once_and_not_again_after_a_restart(self):
        await self.connect()
        await self.answer()
        await self.changed()
        await self.restart()
        ((token, payload),) = self.pushes
        self.assertEqual((token, payload["aps"]["alert"]),
                         (PHONE, {"title": "점검방", "body": "베타 답변: 세 시입니다."}))
        self.assertEqual({k: v for k, v in payload.items() if k != "aps"},
                         {"kind": "room", "room_id": "r1", "card_id": "t0"})

    async def test_what_happened_while_away_is_announced_on_return(self):
        await self.connect()
        await self.disconnect()
        self.log.discuss(("beta", "세 시."), text="@beta 몇 시?")
        await self.connect()
        self.assertEqual(len(self.pushes), 1)

    async def test_a_cut_off_round_reaches_only_the_devices_left(self):
        self.base.upsert_device(TABLET, "production", {})
        await self.connect()

        async def hangs(environment, token, payload):  # the first device has it, then the process goes
            self.pushes.append((token, payload))
            await asyncio.Event().wait()

        self.push.sender = hangs
        await self.answer()
        self.assertEqual(len(self.pushes), 1)
        await self.relay.stop()
        self.push.sender = self._push
        await self.restart()
        await self.restart()
        self.assertEqual(sorted(token for token, _ in self.pushes), [PHONE, TABLET])

    async def test_conclusion_ask_approval_and_no_conclusion(self):
        await self.connect()
        q = self.log.discuss(("alpha", "a"), ("beta", "b"))
        await self.changed()
        self.assertEqual(self.pushes, [])  # the opinions alone are not announced
        request = self.log.events[-1]
        self.log.say(request, "alpha", "진행합니다. 이유는 둘.")
        self.log.end(request)
        await self.changed()
        q = self.log.user("다음", "t2")
        self.log.say(q, "beta", "@user 예산은?")
        await self.changed()
        self.gateway.rooms["r1"]["status"] = dict(pending_actions=[approval()])
        await self.changed()
        await self.changed()
        self.gateway.rooms["r1"]["status"] = dict()
        q = self.log.user("또", "t3")
        self.log.end(q, "bounded", "max_rounds")
        await self.changed()
        self.assertEqual([p["aps"]["alert"]["body"] for _, p in self.pushes],
                         ["결론: 진행합니다.", "베타 질문: 예산은?", "베타 실행 승인 대기", "결론 없음: 토론 한도 도달"])
        self.assertNotIn("rm build", str(self.pushes))

    async def test_held_and_refused_but_not_stopped(self):
        await self.connect()
        q = self.log.user()
        self.log.defer(q, "beta")
        self.log.say(q, "alpha", "하나")
        self.log.say(q, "gamma", "둘")
        self.log.end(q)
        await self.changed()
        self.gateway.fail["groups.send"] = [REFUSED]
        self.log.discuss(("alpha", "a"), ("beta", "b"), thread="t2")
        await self.changed()
        q = self.log.user("셋째", "t3")
        self.log.say(q, "alpha", "하나")
        self.log.stop()
        await self.changed()
        self.assertEqual([p["aps"]["alert"]["body"] for _, p in self.pushes],
                         ["결론 없음: 보류된 답 있음", "결론 없음: 결론 요청 실패"])

    async def test_another_approval_request_is_another_notice(self):
        self.log.user()
        await self.connect()
        for request in ("r1", "r2", "r2"):
            self.gateway.rooms["r1"]["status"] = dict(pending_actions=[approval(request=request)])
            await self.changed()
        self.assertEqual(len(self.pushes), 2)

    async def test_viewing_the_room_skips_it_for_a_minute(self):
        await self.connect()
        self.relay.set_viewing("r1", True)
        await self.answer()
        self.relay.set_viewing("r1", False)
        await self.changed()
        self.assertEqual(self.pushes, [])  # seen on screen: not sent later either
        self.relay.set_viewing("r1", True)
        self.now += 60
        await self.answer()
        self.assertEqual(len(self.pushes), 1)
        self.refused(400, "viewing must be a boolean", self.relay.set_viewing, "r1", "yes")

    async def conclude_first(self, thread):
        self.log.discuss(("alpha", "a"), ("beta", "b"), thread=thread)
        await self.changed()
        request = self.log.events[-1]
        self.log.say(request, "alpha", "예전 결론.")
        self.log.end(request)
        await self.changed()

    async def test_each_ending_after_a_conclusion_is_told_once(self):
        await self.connect()

        async def lead_fails(thread):
            self.log.discuss(("beta", "b"), ("gamma", "c"), thread=thread)
            await self.changed()
            self.log.fail(self.log.events[-1], "alpha")
            self.log.end(next(e for e in reversed(self.log.events) if e["kind"] == "message.user"))

        async def limit(thread):
            self.log.discuss(("beta", "b"), ("gamma", "c"), thread=thread, status="bounded", reason="max_rounds")

        async def stopped(thread):
            q = self.log.user(thread=thread)
            self.log.say(q, "beta")
            self.log.say(q, "gamma")
            self.log.stop()

        async def one(thread):
            self.log.discuss(("beta", "세 시."), text="@beta 몇 시?", thread=thread)

        async def none(thread):
            q = self.log.user("@beta 몇 시?", thread)
            self.log.fail(q, "beta")
            self.log.end(q)

        wanted = {lead_fails: ["결론 없음: 대장 응답 실패"], limit: ["결론 없음: 토론 한도 도달"], stopped: [],
                  one: ["베타 답변: 세 시."], none: ["결론 없음: 의견 없음"]}
        for i, (end, bodies) in enumerate(wanted.items()):
            await self.conclude_first(f"t{i}")
            self.pushes.clear()
            await end(f"t{i}")
            await self.changed()
            await self.restart()
            await self.changed()
            self.assertEqual([p["aps"]["alert"]["body"] for _, p in self.pushes], bodies, end.__name__)
            summary = self.relay.rooms_view()["rooms"][0]["status"]
            card = next(c for c in self.cards() if c["card_id"] == f"t{i}")
            self.assertEqual((summary["card_id"], summary["state"], summary["reason"]),
                             (f"t{i}", card["state"], card["reason"]))
            self.assertEqual(card["conclusion"]["text"], "예전 결론.")
        self.pushes.clear()
        self.relay.store.delete_room("r1")  # the same history, met for the first time
        await self.restart()
        await self.changed()
        self.assertEqual((self.pushes, len(self.cards())), ([], 5))

    async def test_a_push_on_its_way_while_the_log_is_restored(self):
        await self.connect()
        gate = asyncio.Event()

        async def slow(environment, token, payload):
            self.pushes.append((token, payload))
            await gate.wait()
            return 200, None

        self.push.sender = slow
        await self.answer("사라질 답.")
        self.assertEqual(len(self.pushes), 1)
        self.log.events[:] = []
        await self.changed()
        self.push.sender = self._push
        await self.answer("새 답.")
        gate.set()
        await self.settle()
        await self.restart()
        self.assertEqual([p["aps"]["alert"]["body"] for _, p in self.pushes], ["베타 답변: 사라질 답.", "베타 답변: 새 답."])

    async def test_a_restored_log_announces_only_what_is_new(self):
        await self.connect()
        self.log.discuss(("beta", "하나."), text="@beta 몇 시?")
        await self.changed()
        self.log.discuss(("beta", "사라질 답."), text="@beta 또?", thread="t2")
        await self.changed()
        self.assertEqual(len(self.pushes), 2)
        del self.log.events[4:]
        await self.changed()
        self.assertEqual(len(self.pushes), 2)  # the old answer is not news again
        await self.restart()
        self.log.discuss(("beta", "새 답."), text="@beta 다시?", thread="t3")  # the same numbers as the lost one
        await self.changed()
        await self.changed()
        self.assertEqual([p["aps"]["alert"]["body"] for _, p in self.pushes[2:]], ["베타 답변: 새 답."])

    async def test_preview_off_has_no_body(self):
        self.base.upsert_device(PHONE, "production", {"preview": False})
        await self.connect()
        await self.answer()
        self.assertEqual(self.pushes[0][1]["aps"]["alert"], {"title": "점검방"})

    async def test_a_quoted_or_coded_mention_asks_nobody(self):
        await self.connect()
        q = self.log.user()
        self.log.say(q, "beta", "> @user 예산은?\n`@user 언제?`")
        await self.changed()
        self.assertEqual((self.pushes, self.cards()[0]["ask"]), ([], None))


if __name__ == "__main__":
    unittest.main()
