import asyncio
import logging
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from gateway.config import PlatformConfig  # noqa: E402
from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402
from gateway.platforms.base import ExecApprovalPrompt, ProcessingOutcome  # noqa: E402

from hermes_app.adapter import HermesAppAdapter, _is_tool_progress  # noqa: E402
from hermes_app.group_runner import (LIMIT_TEXT, MAX_MEMBER_TURNS, STOPPED_TEXT)  # noqa: E402
from hermes_app.hub import Hub  # noqa: E402
from hermes_app.store import DISPATCH_QUEUED, Store  # noqa: E402
from tests.fake_runner import FakeRunner  # noqa: E402
from tests.test_server import AUTH, ServerTestBase  # noqa: E402

GID = "c_group1"
CORE_LIMIT = "Hermes is at the active session limit (4/4). Try again when another session finishes."


def setUpModule():
    platform_registry.register(PlatformEntry(
        name="hermes-app", label="Hermes App", adapter_factory=HermesAppAdapter,
        check_fn=lambda: True, source="builtin"))
    _is_tool_progress("warm up")


def tearDownModule():
    platform_registry.unregister("hermes-app")


def _summary(name, display, enabled=True, parked=False):
    return {"name": name, "display_name": display, "description": f"{display} 설명", "is_default": name == "default",
            "standalone": False, "parked": parked, "app_chat": {"enabled": enabled, "auto_route": False}}


class FakeProfiles:
    """Only ``list()``; never a real HERMES home."""

    def __init__(self):
        self.rows = {"default": _summary("default", "기본"), "ana": _summary("ana", "에이나"),
                     "bo": _summary("bo", "보")}

    async def list(self):
        return {"profiles": list(self.rows.values())}


def _drain(q):
    out = []
    while not q.empty():
        out.append(q.get_nowait())
    return out


def _lane(profile, gid=GID):
    return f"{gid}~{profile}"


class GroupRunnerBase(unittest.IsolatedAsyncioTestCase):
    """A group (facilitator ``default``, members ``ana`` and ``bo``) behind a fake multiplexing runner; core's
    handle_message is a recorder, and turn ends are core's on_processing_complete hook."""

    served = frozenset({"default", "ana", "bo"})

    async def asyncSetUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.store = Store(pathlib.Path(self._tmp.name) / "app.db")
        self.addCleanup(self.store.close)
        self.hub = Hub()
        self.adapter = HermesAppAdapter(PlatformConfig(enabled=True, extra={}), store=self.store, hub=self.hub)
        self.handled = []

        async def fake_handle_message(event):  # like core: the turn's processing starts at once
            self.handled.append(event)
            await self.adapter.on_processing_start(event)

        self.adapter.handle_message = fake_handle_message
        self.adapter.QUEUE_POLL_FAST = 0.01
        self.adapter.gateway_runner = FakeRunner(served=tuple(sorted(self.served)))
        self.adapter.load_served_profiles = lambda: self.served
        self.adapter.profiles = FakeProfiles()
        self.store.create_group(GID, "점검 팀", "default", ["ana", "bo"], plan_confirm=False)
        await self.adapter.sync_group_routes()
        self.runner = self.adapter.group_runner
        self.runner.wake_delay = 0  # wake-ups at once unless a test checks the debounce
        self.q = self.hub.subscribe()

    def hold(self, profile):
        """Core holds the lane's session (a turn is running there)."""
        self.adapter._active_sessions[self.adapter._source_session_key(self.adapter._source_for(_lane(profile)))] = \
            asyncio.Event()

    def release(self, profile):
        self.adapter._active_sessions.pop(
            self.adapter._source_session_key(self.adapter._source_for(_lane(profile))), None)

    async def until(self, check, timeout=2.0):
        loop = asyncio.get_running_loop()
        end = loop.time() + timeout
        while not check() and loop.time() < end:
            await asyncio.sleep(0.01)
        return check()

    async def settle(self):
        for _ in range(5):
            await self.runner.wait_tasks()
            await asyncio.sleep(0)

    def turns(self, profile):
        return [e for e in self.handled if e.source.chat_id == _lane(profile) and e.text != "/stop"]

    def group(self):
        return self.store.get_group(GID)

    def rows(self, role=None):
        return [m for m in self.store.list_messages(GID, limit=200) if role is None or m["role"] == role]

    async def say(self, text, cid=None):
        msg = await self.runner.user_message(GID, text, cid)
        await self.settle()
        return msg

    async def end(self, profile, answer=None):
        """Finish the lane's latest handed-off turn: optional reply, then core's turn-finished hook."""
        event = self.turns(profile)[-1]
        if answer is not None:
            await self.adapter.send(_lane(profile), answer)
        await self.adapter.on_processing_complete(event, ProcessingOutcome.SUCCESS)
        await self.settle()


class RequestFlowTest(GroupRunnerBase):
    async def test_message_opens_facilitator_turn_with_intro(self):
        msg = await self.say("어제 배포 누락 원인 찾아 줘", "k1")
        self.assertEqual((msg["role"], msg["author_profile"], msg["chat_id"]), ("user", None, GID))
        self.assertEqual(msg["dispatch_state"], "delivered")
        (turn,) = self.turns("default")
        self.assertIn("어제 배포 누락 원인 찾아 줘", turn.text)
        self.assertIn("group_ask", turn.text)  # group introduction on the first turn
        self.assertIn("에이나", turn.text)
        self.assertEqual((turn.source.chat_id, turn.source.profile), (_lane("default"), None))
        g = self.group()
        self.assertEqual((g["request_state"], g["facilitator_turns"], g["member_turns"]), ("running", 1, 0))
        self.assertTrue(g["request_id"])
        self.assertEqual(self.turns("ana") + self.turns("bo"), [])
        # a repeat client_msg_id stores and hands off nothing
        await self.say("어제 배포 누락 원인 찾아 줘", "k1")
        self.assertEqual(len(self.turns("default")), 1)
        self.assertEqual(len(self.rows("user")), 1)

    async def test_facilitator_output_is_mirrored_with_author(self):
        await self.say("점검해 줘")
        _drain(self.q)
        lane = _lane("default")
        sent = await self.adapter.send(lane, "ops에게 로그 확인", metadata={"streaming": True})
        await self.adapter.edit_message(lane, sent.message_id, "ops에게 로그 확인을 맡길게", finalize=True)
        (row,) = self.rows("assistant")
        self.assertEqual((row["author_profile"], row["content"], row["status"]),
                         ("default", "ops에게 로그 확인을 맡길게", "final"))
        events = _drain(self.q)
        self.assertEqual([(e["type"], e["data"]["chat_id"]) for e in events],
                         [("message.created", GID), ("message.updated", GID)])
        self.assertEqual(events[0]["data"]["id"], events[1]["data"]["id"])  # the streaming edit edits the same row

    async def test_lane_tool_cards_and_typing_reach_the_group(self):
        await self.say("점검해 줘")
        await self.end("default")  # no other lane turn open: the group's typing stops with ana's
        _drain(self.q)
        lane = _lane("ana")
        self.adapter._turn_open.add(lane)
        await self.adapter.send_typing(lane)
        record = {"call_id": "t1", "name": "terminal", "summary": "terminal ls", "status": "running"}
        self.adapter._tool_started(lane, record)
        self.adapter._tool_finished(lane, {**record, "status": "ok"})
        self.adapter._turn_open.discard(lane)
        await self.adapter.stop_typing(lane)
        (tool,) = self.rows("tool")
        self.assertEqual((tool["author_profile"], tool["tool"]["status"]), ("ana", "ok"))
        self.assertEqual([(e["type"], e["data"]["chat_id"]) for e in _drain(self.q)],
                         [("typing", GID), ("message.created", GID), ("message.updated", GID),
                          ("typing.stopped", GID)])

    async def test_ask_member_answer_wakes_facilitator(self):
        await self.say("배포 누락 원인 찾아 줘")
        self.assertEqual(await self.runner.ask(GID, "ana", "09시 로그 봐줘"), {"ok": True, "status": "requested"})
        await self.settle()
        (ask,) = self.turns("ana")
        self.assertIn("09시 로그 봐줘", ask.text)
        self.assertIn("배포 누락 원인 찾아 줘", ask.text)  # the group request's original text
        self.assertEqual(ask.source.profile, "ana")
        await self.end("default", "ana에게 물어볼게")
        self.assertEqual(len(self.turns("default")), 1)  # the member is still answering
        self.assertEqual(self.group()["request_state"], "running")
        await self.end("ana", "09:31 요청 3건 응답 없음")
        self.assertEqual([(m["author_profile"], m["content"]) for m in self.rows("assistant")],
                         [("default", "ana에게 물어볼게"), ("ana", "09:31 요청 3건 응답 없음")])
        wake = self.turns("default")[-1]
        self.assertEqual(wake.text, "에이나의 답:\n09:31 요청 3건 응답 없음")
        g = self.group()
        self.assertEqual((g["member_turns"], g["facilitator_turns"]), (1, 2))

    async def test_two_members_finishing_during_facilitator_turn_wake_once(self):
        """Review Focus 2: no answer lost, one wake-up after the facilitator's turn."""
        await self.say("의견 모아 줘")
        await self.runner.ask(GID, "ana", "의견?")
        await self.runner.ask(GID, "bo", "의견?")
        await self.settle()
        await self.end("ana", "A안")
        await self.end("bo", "B안")
        self.assertEqual(len(self.turns("default")), 1)  # the facilitator's turn is still running
        await self.end("default")
        self.assertEqual(len(self.turns("default")), 2)
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\nA안\n\n보의 답:\nB안")
        await self.end("default", "둘 다 좋아요")
        self.assertEqual(self.group()["request_state"], "idle")

    async def test_facilitator_ending_without_tools_ends_request(self):
        """Review Focus 1: a facilitator that only talks still ends the request."""
        await self.say("안녕")
        _drain(self.q)
        await self.end("default", "안녕하세요")
        self.assertEqual(self.group()["request_state"], "idle")
        self.assertIn({"type": "group.updated", "data": {"chat_id": GID, "request_state": "idle"}}, _drain(self.q))
        await self.say("하나 더")  # the next message is a new request with fresh counts
        g = self.group()
        self.assertEqual((g["request_state"], g["facilitator_turns"]), ("running", 1))

    async def test_new_message_while_running_joins_the_request(self):
        await self.say("작업 A")
        rid = self.group()["request_id"]
        await self.runner.ask(GID, "ana", "확인")
        await self.say("참고로 B도 봐 줘")
        g = self.group()
        self.assertEqual((g["request_id"], g["member_turns"]), (rid, 1))
        self.assertEqual(len(self.turns("default")), 1)  # delivered after the running facilitator turn
        await self.end("default")
        self.assertEqual(self.turns("default")[-1].text, "참고로 B도 봐 줘")
        self.assertEqual(self.group()["facilitator_turns"], 2)

    async def test_mention_goes_to_that_member_only(self):
        await self.say("@ana 로그 봐줘")
        (turn,) = self.turns("ana")
        self.assertIn("로그 봐줘", turn.text)
        self.assertNotIn("@ana", turn.text)
        self.assertEqual(self.turns("default") + self.turns("bo"), [])
        self.assertEqual(self.group()["request_state"], "idle")
        await self.end("ana", "로그 이상 없음")
        self.assertEqual([(m["author_profile"], m["content"]) for m in self.rows("assistant")],
                         [("ana", "로그 이상 없음")])
        self.assertEqual(self.turns("default"), [])  # the facilitator is not woken
        await self.say("@에이나 다시")  # the display name works too
        self.assertEqual(len(self.turns("ana")), 2)

    async def test_mention_rules_match_the_app(self):
        # Same rules as the app's GroupPresentation.mention: profile or display name, any case, followed by
        # whitespace, `,` `:` `，` or the end; the longest name wins.
        self.runner._summaries = {"ana": {"display_name": "Ana"}, "anabel": {"display_name": "에이나 벨"},
                                  "bo": {"display_name": "보"}}
        g = {"members": ["ana", "anabel", "bo"]}
        cases = {
            "@ana 로그 봐줘": ("ana", "로그 봐줘"),
            "@ANA 로그": ("ana", "로그"),
            "@Ana, 로그": ("ana", "로그"),
            "@ana: 로그": ("ana", "로그"),
            "@ana，로그": ("ana", "로그"),
            "@ana": ("ana", ""),
            "@anabel 확인": ("anabel", "확인"),
            "@AnaBel: 확인": ("anabel", "확인"),
            "@에이나 벨 확인": ("anabel", "확인"),
            "@보,다시": ("bo", "다시"),
            "  @bo 다시": ("bo", "다시"),
        }
        for text, want in cases.items():
            self.assertEqual(self.runner._mention(text, g), want, text)
        for text in ("@anab 확인", "@anax", "ana 확인", "@ 확인", "@보다 확인", "@ana.확인"):
            self.assertIsNone(self.runner._mention(text, g), text)

    async def test_member_turn_limit(self):
        await self.say("많이 물어봐")
        for i in range(MAX_MEMBER_TURNS):
            self.assertEqual(await self.runner.ask(GID, "ana" if i % 2 else "bo", f"q{i}"),
                             {"ok": True, "status": "requested"})
        inputs = [m for p in ("ana", "bo") for m in self.store.list_messages(_lane(p)) if m["role"] == "user"]
        self.assertEqual(len(inputs), MAX_MEMBER_TURNS)  # one lane turn at a time: the rest wait in the lane queue
        self.assertEqual(await self.runner.ask(GID, "ana", "q13"), {"error": "limit"})
        await self.settle()
        self.assertEqual([self.store.next_queued(_lane(p)) for p in ("ana", "bo")], [None, None])
        self.assertEqual(self.rows("system")[-1]["content"], LIMIT_TEXT)
        self.assertEqual(self.group()["request_state"], "idle")
        await self.end("ana", "늦은 답")
        await self.end("default")
        self.assertEqual(len(self.turns("default")), 1)  # an ended request wakes nobody

    async def test_facilitator_turn_limit(self):
        await self.say("계속")
        self.store.set_request(GID, facilitator_turns=16)
        await self.runner.ask(GID, "ana", "확인")
        await self.settle()
        await self.end("default")
        await self.end("ana", "답")
        self.assertEqual(len(self.turns("default")), 1)
        self.assertEqual(self.rows("system")[-1]["content"], LIMIT_TEXT)
        self.assertEqual(self.group()["request_state"], "idle")

    async def test_execute_runs_lanes_together_and_wakes_once(self):
        await self.say("고쳐 줘")
        await self.runner.execute(GID, [{"member": "ana", "task": "수정·테스트"}, {"member": "bo", "task": "배포 감시"}])
        await self.settle()
        self.assertEqual(self.group()["request_state"], "executing")
        self.assertIn("수정·테스트", self.turns("ana")[0].text)
        self.assertIn("배포 감시", self.turns("bo")[0].text)
        await self.end("default")
        await self.end("ana", "수정 완료")
        self.assertEqual(len(self.turns("default")), 1)  # bo is still executing
        await self.end("bo", "감시 이상 없음")
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\n수정 완료\n\n보의 답:\n감시 이상 없음")
        self.assertEqual(self.group()["member_turns"], 2)

    async def test_finish_posts_summary_and_ends_request(self):
        await self.say("정리해 줘")
        await self.runner.finish(GID, "정리 완료: 이상 없음")
        last = self.rows()[-1]
        self.assertEqual((last["role"], last["author_profile"], last["content"]),
                         ("assistant", "default", "정리 완료: 이상 없음"))
        self.assertEqual(self.group()["request_state"], "idle")
        await self.end("default", "끝")
        self.assertEqual(len(self.turns("default")), 1)

    async def test_approval_card_in_a_lane_posts_wait_line(self):
        await self.say("배포해 줘")
        _drain(self.q)
        prompt = ExecApprovalPrompt(chat_id=_lane("ana"), command="rm -rf build", description="위험",
                                    text="승인 필요", session_key="sk", actions=[("허용", "once", "")],
                                    smart_denied=False)
        await self.adapter._send_exec_approval_prompt(prompt)
        line = self.rows("system")[-1]
        card = self.store.open_prompts(_lane("ana"))[0]
        self.assertEqual((line["content"], line["prompt_id"], line["author_profile"]),
                         ("에이나 승인 대기", card["id"], "ana"))
        types = [(e["type"], e["data"].get("chat_id")) for e in _drain(self.q)]
        self.assertIn(("message.created", GID), types)
        self.assertIn(("prompt.created", _lane("ana")), types)  # the card itself still reaches the inbox
        self.assertNotIn(("message.created", _lane("ana")), types)
        # The inbox item opens the group (its lanes are hidden); the prompt keeps the lane for answering.
        (item,) = [i for i in self.store.list_inbox() if i["prompt_id"] == card["id"]]
        self.assertEqual(item["chat_id"], GID)
        self.assertEqual(self.store.get_prompt(card["id"])["chat_id"], _lane("ana"))
        self.assertIn(("inbox.created", GID), types)

    async def test_clarify_card_in_a_lane_points_the_inbox_at_the_group(self):
        await self.say("물어보고 해 줘")
        await self.adapter.send_clarify(_lane("bo"), "어느 쪽?", ["A", "B"], "cl1", "sk")
        card = self.store.open_prompts(_lane("bo"))[0]
        (item,) = [i for i in self.store.list_inbox() if i["prompt_id"] == card["id"]]
        self.assertEqual((item["kind"], item["chat_id"]), ("clarify", GID))
        self.assertEqual((card["chat_id"], card["session_key"], card["clarify_id"]), (_lane("bo"), "sk", "cl1"))


class StopAndDeleteTest(GroupRunnerBase):
    async def test_stop_stops_every_lane(self):
        await self.say("길게 해 줘")
        await self.runner.ask(GID, "ana", "확인")
        await self.settle()
        for p in ("default", "ana", "bo"):
            key = self.adapter._source_session_key(self.adapter._source_for(_lane(p)))
            self.adapter._active_sessions[key] = asyncio.Event()
        plan = self.store.add_prompt("group_plan", GID, {"assignments": []}, session_key=None)
        self.store.set_request(GID, plan_json='{"a": 1}')
        self.assertTrue(await self.adapter.stop(GID))  # the conversation's stop delegates to the runner
        self.assertEqual(self.store.get_prompt(plan["id"])["state"], "closed")
        self.assertIsNone(self.group()["plan_json"])
        stops = [(e.source.chat_id, e.text) for e in self.handled if e.text == "/stop"]
        self.assertEqual(sorted(stops), sorted((_lane(p), "/stop") for p in ("default", "ana", "bo")))
        self.assertEqual(self.rows("system")[-1]["content"], STOPPED_TEXT)
        self.assertEqual(self.group()["request_state"], "idle")
        self.adapter._active_sessions.clear()
        await self.end("ana", "늦은 답")
        await self.end("default")
        self.assertEqual(len(self.turns("default")), 1)  # nothing woken after a stop

    async def test_stop_with_nothing_running(self):
        self.assertFalse(await self.adapter.stop(GID))
        self.assertEqual(self.rows(), [])

    async def test_late_lane_output_during_delete_is_dropped(self):
        """Review Focus 3: lanes stopped, routes gone, later lane output dropped without an exception."""
        await self.say("해 줘")
        lane = _lane("ana")
        await self.runner.ask(GID, "ana", "확인")
        await self.settle()
        sent = await self.adapter.send(lane, "진행 중", metadata={"streaming": True})
        self.assertEqual(len(self.rows("assistant")), 1)
        key = self.adapter._source_session_key(self.adapter._source_for(lane))
        self.adapter._active_sessions[key] = asyncio.Event()  # ana's turn is still running
        real_delete = self.store.delete_conversation

        def deleting(chat_id):
            # output arriving after the lanes were stopped, before the rows go
            self.adapter._store_outbound(lane, "assistant", "삭제 중 도착", {})
            self.adapter._tool_started(lane, {"call_id": "t8", "name": "terminal", "summary": "x", "status": "running"})
            return real_delete(chat_id)

        self.store.delete_conversation = deleting
        self.adapter._turn_open.add(lane)
        before = [r.chat_id for r in self.adapter.gateway_runner.config.profile_routes]
        self.assertEqual(sorted(c for c in before if c.startswith(GID)), [_lane("ana"), _lane("bo")])
        _drain(self.q)
        self.assertTrue(await self.adapter.delete_conversation(GID))
        self.assertIn((lane, "/stop"), [(e.source.chat_id, e.text) for e in self.handled])
        self.assertIsNone(self.store.get_conversation(GID))
        self.adapter._active_sessions.clear()
        await self.adapter.send(lane, "삭제 뒤 도착")
        await self.adapter.edit_message(lane, sent.message_id, "삭제 뒤 편집", finalize=True)
        self.adapter._tool_started(lane, {"call_id": "t9", "name": "terminal", "summary": "x", "status": "running"})
        await self.adapter.send_typing(lane)
        await self.adapter.stop_typing(lane)
        await self.adapter.on_processing_complete(self.turns("ana")[-1], ProcessingOutcome.SUCCESS)
        await self.settle()
        events = _drain(self.q)
        self.assertFalse([e for e in events if e["type"].startswith(("message.", "typing"))], events)
        routes = [r.chat_id for r in self.adapter.gateway_runner.config.profile_routes]
        self.assertFalse([c for c in routes if c.startswith(GID)])
        self.assertEqual(self.runner._closing, set())


class RestartTest(GroupRunnerBase):
    async def test_reconnect_interrupts_running_keeps_awaiting_plan(self):
        """Review Focus 5."""
        self.store.create_group("c_plan", "계획 팀", "default", ["ana"], plan_confirm=True)
        self.store.set_request(GID, request_id="r1", request_state="running", member_turns=3)
        self.store.set_request("c_plan", request_id="r2", request_state="awaiting_plan", plan_json='{"x": 1}')
        queued = self.store.add_message(_lane("ana"), "user", "대기 중인 레인 턴", queued=True)
        self.adapter._startup_sweeps()
        self.assertEqual(self.group()["request_state"], "idle")
        self.assertEqual(self.rows("system")[-1]["content"], STOPPED_TEXT)
        plan = self.store.get_group("c_plan")
        self.assertEqual((plan["request_state"], plan["request_id"], plan["plan_json"]),
                         ("awaiting_plan", "r2", '{"x": 1}'))
        self.assertEqual(self.store.list_messages("c_plan"), [])
        self.assertIsNone(self.store.get_message(queued["id"]))  # a cut-off request's lane turn never runs
        self.assertEqual(self.store.chats_with_queued(), [])
        # the kept plan can still be executed after the restart
        await self.runner.execute("c_plan", [{"member": "ana", "task": "실행"}])
        await self.settle()
        self.assertEqual(len([e for e in self.handled if e.source.chat_id == "c_plan~ana"]), 1)


class FailureTest(GroupRunnerBase):
    async def test_rejected_lane_turn_posts_failure_and_wakes(self):
        """Review Focus 4: core's concurrent-session refusal."""
        await self.say("확인해 줘")
        await self.runner.ask(GID, "ana", "확인")
        await self.settle()
        await self.end("default")
        await self.end("ana", CORE_LIMIT)
        contents = [m["content"] for m in self.rows()]
        self.assertNotIn(CORE_LIMIT, contents)  # core's refusal is not shown as the member's answer
        self.assertEqual(self.rows("system")[-1]["content"], "에이나: 실행 실패 · 동시 실행 한도")
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\n실행 실패 · 동시 실행 한도")

    async def test_requeued_lane_event_does_not_settle_early(self):
        """Core re-queues a lane event (its pending slot) and fires on_processing_complete for it before the real
        run: that is not the turn's end."""
        await self.say("확인해 줘")
        await self.runner.ask(GID, "ana", "확인")
        await self.settle()
        await self.end("default")
        event = self.turns("ana")[-1]
        key = self.adapter._source_session_key(event.source)
        self.adapter._pending_messages[key] = event  # core put it back for a later run
        await self.adapter.on_processing_complete(event, ProcessingOutcome.SUCCESS)
        await self.settle()
        self.assertEqual(len(self.turns("default")), 1)  # no "(답 없음)" wake-up
        self.assertNotIn("에이나의 답:\n(답 없음)", [m["content"] for m in self.store.list_messages(_lane("default"))])
        self.adapter._pending_messages.pop(key)  # the real run
        await self.end("ana", "확인 완료")
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\n확인 완료")

    async def test_member_who_lost_app_chat_fails_visibly(self):
        """Review Focus 4: eligibility lost after the group was made."""
        self.adapter.profiles.rows["ana"]["app_chat"]["enabled"] = False
        await self.say("확인해 줘")
        await self.runner.ask(GID, "ana", "확인")
        await self.settle()
        self.assertEqual(self.turns("ana"), [])
        self.assertEqual(self.rows("system")[-1]["content"], "에이나: 실행 실패 · 프로필 사용 불가")
        await self.end("default")
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\n실행 실패 · 프로필 사용 불가")

    async def test_unserved_member_fails_visibly(self):
        """Review Focus 4: eligible but not served by the host (no route): core is never handed the turn."""
        self.served = frozenset({"default", "ana"})
        self.adapter._served_cache = None
        await self.say("확인해 줘")
        await self.runner.ask(GID, "bo", "확인")
        await self.settle()
        self.assertEqual(self.turns("bo"), [])
        self.assertEqual(self.rows("system")[-1]["content"], "보: 실행 실패 · 프로필 사용 불가")
        await self.end("default")
        self.assertEqual(self.turns("default")[-1].text, "보의 답:\n실행 실패 · 프로필 사용 불가")

    async def test_handoff_error_posts_failure(self):
        await self.say("확인해 줘")

        async def boom(event):
            raise RuntimeError("core down")

        self.adapter.handle_message = boom
        await self.runner.ask(GID, "ana", "확인")
        await self.settle()
        self.assertEqual(self.rows("system")[-1]["content"], "에이나: 실행 실패 · Hermes 전달 실패")

    async def test_logs_carry_no_content(self):
        records = []

        class Keep(logging.Handler):
            def emit(self, record):
                records.append(record.getMessage())

        handler = Keep(level=logging.DEBUG)
        log = logging.getLogger("hermes_app")
        old = log.level
        log.addHandler(handler)
        log.setLevel(logging.DEBUG)
        self.addCleanup(log.removeHandler, handler)
        self.addCleanup(log.setLevel, old)
        await self.say("비밀-요청-본문")
        self.adapter.profiles.rows["bo"]["parked"] = True

        async def boom(event):
            raise RuntimeError("비밀-예외-본문")

        await self.runner.ask(GID, "bo", "비밀-질문")
        self.adapter.handle_message = boom
        await self.runner.ask(GID, "ana", "비밀-질문2")
        await self.settle()
        self.assertTrue(records)
        self.assertFalse([r for r in records if "비밀" in r or "/" in r], records)


class Gate(FakeProfiles):
    """A profile list that waits until opened (the eligibility read runs while a stop or delete happens)."""

    def __init__(self):
        super().__init__()
        self.gate = None

    async def list(self):
        if self.gate is not None:
            await self.gate.wait()
        return await super().list()


class FixRoundTest(GroupRunnerBase):
    async def test_stop_during_ask_eligibility_opens_no_turn(self):
        self.adapter.profiles = Gate()
        await self.say("작업")
        self.adapter.profiles.gate = asyncio.Event()
        ask = asyncio.ensure_future(self.runner.ask(GID, "ana", "확인"))
        await asyncio.sleep(0)
        await self.runner.stop(GID)
        self.adapter.profiles.gate.set()
        self.assertEqual(await ask, {"error": "no request"})
        await self.settle()
        self.assertEqual(self.turns("ana"), [])
        self.assertEqual([m for m in self.store.list_messages(_lane("ana"))], [])
        self.assertEqual(self.rows("system")[-1]["content"], STOPPED_TEXT)
        self.assertEqual(self.group()["request_state"], "idle")

    async def test_delete_during_execute_eligibility_opens_no_turn(self):
        self.adapter.profiles = Gate()
        await self.say("작업")
        self.adapter.profiles.gate = asyncio.Event()
        execute = asyncio.ensure_future(self.runner.execute(GID, [{"member": "ana", "task": "x"}]))
        await asyncio.sleep(0)
        real_close = self.runner.close

        async def close(chat_id):  # the eligibility read finishes while the group is being deleted
            await real_close(chat_id)
            self.adapter.profiles.gate.set()
            await asyncio.sleep(0)
            await asyncio.sleep(0)
            await self.runner.wait_tasks()

        self.runner.close = close
        self.assertTrue(await self.adapter.delete_conversation(GID))
        await execute
        await self.settle()
        self.assertEqual(self.turns("ana"), [])
        self.assertIsNone(self.store.get_conversation(GID))

    async def test_limit_drops_queued_lane_turns(self):
        await self.say("작업")
        self.store.set_request(GID, member_turns=MAX_MEMBER_TURNS - 2)
        self.hold("ana")  # ana is busy: both asks wait in her lane queue
        await self.runner.ask(GID, "ana", "하나")
        await self.runner.ask(GID, "ana", "둘")
        self.assertEqual(len([m for m in self.store.list_messages(_lane("ana"))
                              if m["dispatch_state"] == DISPATCH_QUEUED]), 2)
        self.assertEqual(await self.runner.ask(GID, "bo", "셋"), {"error": "limit"})
        self.assertIsNone(self.store.next_queued(_lane("ana")))
        self.release("ana")
        await asyncio.sleep(0.1)
        await self.settle()
        self.assertEqual(self.turns("ana"), [])
        self.assertEqual(self.rows()[-1]["content"], LIMIT_TEXT)  # nothing posted after the limit line

    async def test_turn_core_never_starts_fails_visibly(self):
        """A hand-off core took but never ran (no processing start, no pending slot)."""
        self.adapter.QUEUE_START_TIMEOUT = 0.05
        await self.say("작업")

        async def dropping(event):
            self.handled.append(event)

        self.adapter.handle_message = dropping
        key = self.adapter._source_session_key(self.adapter._source_for(_lane("ana")))
        self.adapter._pending_messages[key] = object()  # core still holds it in its pending slot
        await self.runner.ask(GID, "ana", "확인")
        await self.settle()
        await asyncio.sleep(0.15)
        self.assertNotIn("에이나: 실행 실패 · Hermes 전달 실패", [m["content"] for m in self.rows("system")])
        del self.adapter._pending_messages[key]
        self.assertTrue(await self.until(
            lambda: self.rows("system") and self.rows("system")[-1]["content"] == "에이나: 실행 실패 · Hermes 전달 실패"))
        await self.end("default")
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\n실행 실패 · Hermes 전달 실패")

    async def test_failed_facilitator_turn_waits_for_pending_members(self):
        await self.say("의견 모아 줘")
        await self.runner.ask(GID, "ana", "의견?")
        await self.runner.ask(GID, "bo", "의견?")
        await self.settle()
        await self.end("default")
        await self.end("ana", "A안")
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\nA안")
        await self.end("default", CORE_LIMIT)  # core refused the facilitator's wake-up turn
        self.assertEqual(self.rows("system")[-1]["content"], "기본: 실행 실패 · 동시 실행 한도")
        self.assertEqual(self.group()["request_state"], "running")  # bo is still answering
        await self.end("bo", "B안")
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\nA안\n\n보의 답:\nB안")

    async def test_failed_facilitator_turn_with_nothing_pending_ends_request(self):
        await self.say("안녕")
        await self.end("default", CORE_LIMIT)
        self.assertEqual(self.group()["request_state"], "idle")

    async def test_owner_message_batched_with_answers_is_labelled(self):
        await self.say("작업 A")
        await self.runner.ask(GID, "ana", "확인")
        await self.settle()
        await self.end("ana", "확인함")
        await self.say("B도 봐 줘")
        await self.end("default")
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\n확인함\n\n[내 메시지]\nB도 봐 줘")

    async def test_wake_through_the_lane_queue(self):
        """The facilitator's session is still held when its turn ends: the wake-up waits in the lane queue and goes
        once, with both answers, after core lets go."""
        self.adapter.QUEUE_START_TIMEOUT = 0.05
        await self.say("의견 모아 줘")
        await self.runner.ask(GID, "ana", "의견?")
        await self.runner.ask(GID, "bo", "의견?")
        await self.settle()
        await self.end("ana", "A안")
        await self.end("bo", "B안")
        self.hold("default")
        await self.end("default")
        queued = self.store.next_queued(_lane("default"))
        self.assertEqual(queued["content"], "에이나의 답:\nA안\n\n보의 답:\nB안")
        self.assertEqual(len(self.turns("default")), 1)
        self.release("default")
        self.adapter.kick_queue(_lane("default"))
        self.assertTrue(await self.until(lambda: len(self.turns("default")) == 2))
        await asyncio.sleep(0.1)
        self.assertEqual(len(self.turns("default")), 2)
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\nA안\n\n보의 답:\nB안")

    async def test_near_simultaneous_answers_merge_while_facilitator_idle(self):
        self.runner.wake_delay = 0.05
        await self.say("의견 모아 줘")
        await self.runner.ask(GID, "ana", "의견?")
        await self.runner.ask(GID, "bo", "의견?")
        await self.settle()
        await self.end("default")
        await self.end("ana", "A안")
        await self.end("bo", "B안")
        self.assertEqual(len(self.turns("default")), 1)  # still inside the debounce window
        self.assertTrue(await self.until(lambda: len(self.turns("default")) == 2))
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\nA안\n\n보의 답:\nB안")
        await asyncio.sleep(0.1)
        self.assertEqual(len(self.turns("default")), 2)


class GroupServerTest(ServerTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.adapter.gateway_runner = FakeRunner(served=("ana", "bo", "default"))
        self.adapter.load_served_profiles = lambda: frozenset({"default", "ana", "bo"})
        self.adapter.profiles = FakeProfiles()
        self.store.create_group(GID, "점검 팀", "default", ["ana", "bo"], plan_confirm=False)

    async def test_post_message_to_a_group_goes_to_the_runner(self):
        resp = await self.client.post("/messages", json={"chat_id": GID, "text": "점검해 줘", "client_msg_id": "g1"},
                                      headers=AUTH)
        self.assertEqual(resp.status, 202)
        body = await resp.json()
        self.assertEqual((body["chat_id"], body["message"]["content"], body["routed"]), (GID, "점검해 줘", "existing"))
        await self.adapter.group_runner.wait_tasks()
        self.assertEqual([e.source.chat_id for e in self.handled], [_lane("default")])
        again = await self.client.post("/messages", json={"chat_id": GID, "text": "점검해 줘", "client_msg_id": "g1"},
                                       headers=AUTH)
        self.assertEqual(again.status, 202)
        await self.adapter.group_runner.wait_tasks()
        self.assertEqual(len(self.handled), 1)

    async def test_lanes_are_not_postable_and_groups_take_no_attachments(self):
        resp = await self.client.post("/messages", json={"chat_id": _lane("ana"), "text": "x"}, headers=AUTH)
        self.assertEqual(resp.status, 404)
        resp = await self.client.post("/messages", json={"chat_id": GID, "text": "x", "via": "voice"}, headers=AUTH)
        self.assertEqual(resp.status, 400)
        self.assertEqual(self.handled, [])

    async def test_stop_endpoint_stops_the_group(self):
        await self.client.post("/messages", json={"chat_id": GID, "text": "점검해 줘"}, headers=AUTH)
        await self.adapter.group_runner.wait_tasks()
        resp = await self.client.post(f"/conversations/{GID}/stop", headers=AUTH)
        self.assertEqual(await resp.json(), {"stopped": True})
        self.assertEqual(self.store.get_group(GID)["request_state"], "idle")

    async def test_groups_are_not_topic_route_candidates(self):
        self.assertNotIn(GID, [c["chat_id"] for c in self.store.route_candidates()])


if __name__ == "__main__":
    unittest.main()
