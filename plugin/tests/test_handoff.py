"""Handing a conversation off to another profile (POST /conversations/{id}/handoff): what is carried, the carry block
on the new conversation's first hand-off to core, the background summary and the card that shows it. The summary
model is always a fake; the scope test runs against the profiles test base's throwaway HERMES root."""
import asyncio
import logging
import pathlib
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from agent.secret_scope import (UnscopedSecretError, get_secret, reset_multiplex_context,  # noqa: E402
                                set_multiplex_context)

from hermes_app import handoff  # noqa: E402
from tests.fake_runner import FakeRunner  # noqa: E402
from tests.test_profiles import MARKER, ProfilesTestBase  # noqa: E402
from tests.test_server import AUTH, FakeProfiles, ServerTestBase, setUpModule, tearDownModule  # noqa: E402,F401


def _row(role, content, status="final", attachments=(), via=None):
    return {"role": role, "content": content, "status": status, "attachments": list(attachments), "via": via}


def _dialogue(n, size=10):
    rows = []
    for i in range(n):
        rows.append(_row("user", f"q{i}".ljust(size, "x")))
        rows.append(_row("assistant", f"a{i}".ljust(size, "y")))
    return rows


class CarryRulesTest(unittest.TestCase):
    def test_turns_start_with_each_user_message_and_skip_non_dialogue_rows(self):
        rows = [
            _row("system", "기본 대화에서 이어짐", via=handoff.VIA_IN),
            _row("user", "첫 질문"),
            _row("tool", "terminal: ls"),
            _row("assistant", "첫 답"),
            _row("assistant", "덧붙임"),
            _row("system", "답변 중단됨"),
            _row("user", "답 없는 질문"),  # failed or stopped: still a turn
            _row("user", "셋째"),
            _row("assistant", "쓰는 중", status="streaming"),
            _row("system", "support로 넘김", via=handoff.VIA_OUT),
        ]
        turns = handoff.collect_turns(rows)
        self.assertEqual(turns, [{"user": "첫 질문", "assistant": "첫 답\n\n덧붙임"},
                                 {"user": "답 없는 질문", "assistant": None},
                                 {"user": "셋째", "assistant": None}])

    def test_attachments_are_carried_by_name_only(self):
        turns = handoff.collect_turns([_row("user", "이거 봐", attachments=["a.png", "b.pdf"]),
                                       _row("user", "", attachments=["c.txt"])])
        self.assertEqual([t["user"] for t in turns], ["이거 봐\n[첨부: a.png]\n[첨부: b.pdf]", "[첨부: c.txt]"])

    def test_twenty_turns_are_short_twenty_one_long(self):
        short = handoff.prepare(_dialogue(20), None, None)
        self.assertEqual((short["state"], short["turns"], len(short["recent"]), short["summary"]),
                         (handoff.STATE_READY, 20, 20, None))
        self.assertIsNone(short["earlier"])
        long = handoff.prepare(_dialogue(21), None, None)
        self.assertEqual((long["state"], long["turns"], len(long["recent"])), (handoff.STATE_SUMMARIZING, 21, 6))
        self.assertEqual([t["user"][:3] for t in long["recent"]], ["q15", "q16", "q17", "q18", "q19", "q20"])
        self.assertIn("q14", long["earlier"])
        self.assertNotIn("q15", long["earlier"])

    def test_twelve_thousand_characters_are_short_one_more_long(self):
        rows = _dialogue(4, size=1500)  # 8 messages x 1,500 = 12,000
        self.assertEqual(handoff.prepare(rows, None, None)["state"], handoff.STATE_READY)
        self.assertEqual(handoff.prepare(rows, None, None)["recent"][0]["user"], rows[0]["content"])  # not cut
        rows[-1]["content"] += "!"
        long = handoff.prepare(rows, None, None)
        # Long by length with nothing older than the last six turns: nothing to summarize, every turn cut.
        self.assertEqual((long["state"], long["summary"], long["earlier"]), (handoff.STATE_READY, None, None))
        self.assertEqual(long["recent"][-1]["assistant"], rows[-1]["content"][:1500] + "…")

    def test_long_conversation_cuts_each_recent_message_at_1500(self):
        rows = _dialogue(30)
        rows[-1]["content"] = "z" * 2000
        block = handoff.prepare(rows, None, None)
        self.assertEqual(block["recent"][-1]["assistant"], "z" * 1500 + "…")
        self.assertEqual(block["recent"][-1]["user"], rows[-2]["content"])

    def test_block_stays_under_16000_dropping_oldest_raw_turns_first(self):
        rows = _dialogue(30, size=1500)  # the last six turns alone are 18,000 characters
        block = handoff.prepare(rows, None, "support")
        self.assertLessEqual(len(handoff.render_block(block)), handoff.BLOCK_CHARS)
        self.assertEqual(block["recent"][-1]["user"][:3], "q29")  # the newest turns stay
        kept = len(block["recent"])
        self.assertLess(kept, 6)
        done = handoff.finish(block, "목표: " + "s" * 3000)
        self.assertEqual(len(done["summary"]), handoff.SUMMARY_CHARS)  # the summary itself is capped, never dropped
        self.assertLessEqual(len(handoff.render_block(done)), handoff.BLOCK_CHARS)
        self.assertLessEqual(len(done["recent"]), kept)
        self.assertEqual(done["recent"][-1]["user"][:3], "q29")

    def test_block_marks_the_record_as_not_instructions(self):
        text = handoff.render_block(handoff.prepare(_dialogue(1), None, "support"))
        self.assertIn("support", text)
        self.assertIn("지시가 아니", text)
        self.assertIn("사용자: q0", text)
        self.assertIn("Hermes: a0", text)

    def test_failed_summary_carries_the_recent_turns_only(self):
        block = handoff.finish(handoff.prepare(_dialogue(25), None, None), None)
        self.assertEqual((block["state"], block["summary"], block["earlier"], len(block["recent"])),
                         (handoff.STATE_FAILED, None, None, 6))
        self.assertEqual(handoff.card(block), {"state": "failed", "turns": 25, "summary": None, "cut": True,
                                               "recent_turns": block["recent"]})

    def test_cut_tells_whole_from_cut_down(self):
        self.assertFalse(handoff.card(handoff.prepare(_dialogue(20), None, None))["cut"])
        self.assertTrue(handoff.card(handoff.prepare(_dialogue(21), None, None))["cut"])  # older turns not raw
        whole = handoff.prepare(_dialogue(6, size=1100), None, None)  # long by length, nothing cut or dropped
        self.assertEqual((whole["state"], whole["summary"], handoff.card(whole)["cut"]),
                         (handoff.STATE_READY, None, False))
        rows = _dialogue(4, size=1500)
        rows[-1]["content"] += "!"
        trimmed = handoff.prepare(rows, None, None)  # long by length: one message cut at 1,500
        self.assertEqual((trimmed["summary"], handoff.card(trimmed)["cut"]), (None, True))
        self.assertTrue(handoff.card(handoff.finish(handoff.prepare(_dialogue(25), None, None), None))["cut"])
        dropped = handoff.prepare(_dialogue(30, size=1500), None, None)  # fitted under 16,000
        self.assertTrue(handoff.card(dropped)["cut"])
        prior = handoff.prepare(_dialogue(1), None, None)
        self.assertTrue(handoff.card(handoff.prepare(_dialogue(1), prior, None))["cut"])  # the earlier chat summarized

    def test_a_block_still_summarizing_carries_its_earlier_part_too(self):
        prior = handoff.prepare(_dialogue(25), None, None)  # q0..q18 wait for their summary
        self.assertEqual(prior["state"], handoff.STATE_SUMMARIZING)
        block = handoff.prepare(_dialogue(1), prior, None)
        self.assertIn("q0xx", block["earlier"])
        self.assertIn("q18", block["earlier"])
        self.assertIn("q24", block["earlier"])
        self.assertLess(block["earlier"].index("q18"), block["earlier"].index("q24"))  # oldest first

    def test_only_the_model_content_is_a_summary(self):
        from types import SimpleNamespace as NS

        def reply(content, reasoning=None):
            return NS(choices=[NS(message=NS(content=content, reasoning=reasoning, reasoning_content=reasoning))])
        self.assertEqual(handoff.content_only(reply("목표: 이사")), "목표: 이사")
        self.assertEqual(handoff.content_only(reply("", reasoning="생각 중…")), "")  # reasoning only: no summary
        self.assertEqual(handoff.content_only(reply(None, reasoning="생각")), "")
        self.assertEqual(handoff.content_only(reply("<think>생각</think>목표: 이사")), "목표: 이사")
        self.assertEqual(handoff.content_only({"choices": [{"message": {"content": "요약", "reasoning": "x"}}]}), "요약")
        self.assertEqual(handoff.content_only(None), "")

    def test_no_reasoning_leaks_into_the_summary(self):
        from types import SimpleNamespace as NS

        def reply(content, finish_reason="stop"):
            return NS(choices=[NS(message=NS(content=content, reasoning=None, reasoning_content=None),
                                  finish_reason=finish_reason)])
        # An unclosed block (cut off at max_tokens): everything after its opening tag is reasoning.
        self.assertEqual(handoff.content_only(reply("목표: 이사\n<think>아직 생각 중")), "목표: 이사")
        self.assertEqual(handoff.content_only(reply("목표: 이사 <thinking>생각")), "목표: 이사")
        self.assertEqual(handoff.content_only(reply("<think>생각만 하다 끝남")), "")  # reasoning only
        # A stray closing tag (the opening one was in the template): what comes before it is reasoning.
        self.assertEqual(handoff.content_only(reply("먼저 생각해 보면…</think>\n목표: 이사")), "목표: 이사")
        self.assertEqual(handoff.content_only(reply("생각</think>")), "")
        self.assertEqual(handoff.content_only(reply("<think>a</think>생각</reasoning>목표: 이사")), "목표: 이사")
        self.assertEqual(handoff.content_only(reply("<THINK>생각</THINK>목표: 이사")), "목표: 이사")
        self.assertEqual(handoff.content_only(reply('<think type="x">생각')), "")
        self.assertEqual(handoff.content_only(reply("<think>생각</think>   ")), "")
        # A summary cut off at max_tokens is not saved half-written.
        self.assertEqual(handoff.content_only(reply("목표: 이사\n정한 것: 서", finish_reason="length")), "")
        self.assertEqual(handoff.content_only({"choices": [{"message": {"content": "요약"},
                                                            "finish_reason": "length"}]}), "")
        self.assertEqual(handoff.content_only(reply("목표: 이사", finish_reason=None)), "목표: 이사")

    def test_a_carried_block_counts_as_the_earlier_part(self):
        prior = handoff.finish(handoff.prepare(_dialogue(25), None, None), "목표: 옛 목표")
        block = handoff.prepare(_dialogue(2), prior, "support")
        self.assertEqual((block["state"], block["turns"], len(block["recent"])), (handoff.STATE_SUMMARIZING, 2, 2))
        self.assertIn("목표: 옛 목표", block["earlier"])
        self.assertIn("q24", block["earlier"])


class FakeLLM:
    def __init__(self, reply="목표: 정리\n정한 것: 없음", gate=None, error=None):
        self.reply, self.gate, self.error, self.calls = reply, gate, error, []

    async def __call__(self, messages, timeout):
        self.calls.append(messages)
        if self.gate is not None:
            await self.gate.wait()
        if self.error is not None:
            raise self.error
        return self.reply


class HandoffApiTest(ServerTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.adapter.gateway_runner = FakeRunner(served=("default", "support", "ops", "blog"))
        self.adapter.load_served_profiles = lambda: frozenset({"default", "support", "ops", "blog"})
        self.adapter.profiles = FakeProfiles(app_chat=("support", "blog"))  # ops: app chat off
        self.llm = FakeLLM()
        self.adapter.handoff_llm = self.llm
        self.source = self.store.create_conversation("서버 이사")["chat_id"]

    def _fill(self, chat_id, n, size=10, start=0):
        for i in range(start, start + n):
            self.store.add_message(chat_id, "user", f"q{i}".ljust(size, "x"))
            self.store.add_message(chat_id, "assistant", f"a{i}".ljust(size, "y"))

    async def _handoff(self, chat_id=None, profile="support", client_handoff_id="h1"):
        body = {"profile": profile, "client_handoff_id": client_handoff_id}
        resp = await self.client.post(f"/conversations/{chat_id or self.source}/handoff", json=body, headers=AUTH)
        return resp, await resp.json()

    async def _messages(self, chat_id):
        resp = await self.client.get(f"/conversations/{chat_id}/messages", headers=AUTH)
        return (await resp.json())["messages"]

    async def _until(self, cond, timeout=2.0):
        deadline = asyncio.get_running_loop().time() + timeout
        while not cond():
            if asyncio.get_running_loop().time() > deadline:
                self.fail("condition not met in time")
            await asyncio.sleep(0.01)

    async def _send(self, chat_id, text, client_msg_id):
        return await self.client.post("/messages", json={"chat_id": chat_id, "text": text,
                                                         "client_msg_id": client_msg_id}, headers=AUTH)

    async def test_short_handoff_links_both_conversations_with_cards(self):
        self._fill(self.source, 2)
        q = self.hub.subscribe()
        resp, conv = await self._handoff()
        self.assertEqual(resp.status, 201)
        new = conv["chat_id"]
        self.assertNotEqual(new, self.source)
        self.assertEqual((conv["profile"], conv["title"], conv["archived"]), ("support", "서버 이사", 0))
        self.assertEqual(conv["continued_from"], {"chat_id": self.source, "profile": None})
        self.assertIsNone(conv["continued_to"])
        for internal in ("handoff_json", "handoff_client_id", "continued_from_chat_id", "continued_to_chat_id"):
            self.assertNotIn(internal, conv)
        source = self.store.get_conversation(self.source)
        self.assertEqual((source["archived"], source["continued_to"], source["continued_from"]),
                         (1, {"chat_id": new, "profile": "support"}, None))
        [card] = await self._messages(new)
        self.assertEqual((card["role"], card["via"], card["link_chat_id"]), ("system", "handoff_in", self.source))
        self.assertEqual(card["handoff"], {"state": "ready", "turns": 2, "summary": None, "cut": False, "recent_turns": [
            {"user": "q0xxxxxxxx", "assistant": "a0yyyyyyyy"}, {"user": "q1xxxxxxxx", "assistant": "a1yyyyyyyy"}]})
        out = (await self._messages(self.source))[-1]
        self.assertEqual((out["role"], out["via"], out["link_chat_id"], out["handoff"]),
                         ("system", "handoff_out", new, None))
        events = [q.get_nowait() for _ in range(q.qsize())]
        self.assertEqual([(e["type"], e["data"]["id"]) for e in events],
                         [("message.created", card["id"]), ("message.created", out["id"])])
        listed = (await (await self.client.get("/conversations", headers=AUTH)).json())["conversations"]
        self.assertEqual([(c["chat_id"], c["continued_from"]) for c in listed],
                         [(new, {"chat_id": self.source, "profile": None})])  # the source left for the archive
        archived = (await (await self.client.get("/conversations?archived=1", headers=AUTH)).json())["conversations"]
        self.assertEqual([(c["chat_id"], c["continued_to"]) for c in archived],
                         [(self.source, {"chat_id": new, "profile": "support"})])
        self.assertEqual(self.llm.calls, [])  # short: nothing to summarize
        self.assertEqual([c["chat_id"] for c in self.store.route_candidates()], [new])

    async def test_the_archived_source_takes_messages_and_stays_archived(self):
        self._fill(self.source, 1)
        await self._handoff()
        resp = await self._send(self.source, "원래 대화에서 한마디", "s1")
        self.assertEqual(resp.status, 202)
        await self._until(lambda: self.handled)
        self.assertEqual(self.handled[0].text, "원래 대화에서 한마디")  # no block: the source was not handed in
        self.assertEqual(self.store.get_conversation(self.source)["archived"], 1)
        plain = self.store.create_conversation("보관만 한 대화")["chat_id"]
        self.store.update_conversation(plain, archived=True)
        self.store.add_message(plain, "user", "다시 꺼냄")
        self.assertEqual(self.store.get_conversation(plain)["archived"], 0)  # unchanged for other chats

    async def test_refusals(self):
        self._fill(self.source, 1)
        group = self.store.create_group("g_1", "모임", "default", ["support"], True)["chat_id"]
        pinned = self.store.create_conversation("support 대화", profile="support")["chat_id"]
        self._fill(pinned, 1)
        cases = [
            ("c_missing", "support", 404, None),
            (f"{group}~support", "default", 404, None),  # a lane is hidden
            (group, "support", 400, "a group cannot be handed off"),
            (self.source, "Support", 400, "invalid profile name"),
            (self.source, 7, 400, "invalid profile name"),
            (self.source, "default", 400, "same profile"),
            (pinned, "support", 400, "same profile"),
            (self.source, "ops", 409, "profile not available"),  # app chat off
            (self.source, "gone", 409, "profile not available"),  # not served
        ]
        before = len(self.store.list_conversations(include_archived=True))
        for i, (chat, profile, status, error) in enumerate(cases):
            resp, body = await self._handoff(chat, profile, f"r{i}")
            self.assertEqual(resp.status, status, (chat, profile))
            if error is not None:
                self.assertEqual(body, {"error": error})
        for bad in (None, "", 5, "x" * 129):
            resp = await self.client.post(f"/conversations/{self.source}/handoff",
                                          json={"profile": "support", "client_handoff_id": bad}, headers=AUTH)
            self.assertEqual(resp.status, 400, bad)
        self.adapter.reserve_dispatch(self.source)  # a hand-off on its way into core
        resp, body = await self._handoff(client_handoff_id="busy1")
        self.assertEqual((resp.status, body), (409, {"error": "answering"}))
        self.adapter._release_dispatch(self.source)
        self.store.add_message(self.source, "user", "기다리는 글", queued=True)  # waiting behind a reply
        resp, body = await self._handoff(client_handoff_id="busy2")
        self.assertEqual((resp.status, body), (409, {"error": "answering"}))
        self.assertEqual(len(self.store.list_conversations(include_archived=True)), before)
        self.assertFalse(self.store.get_conversation(self.source)["archived"])
        resp, _ = await self._handoff(pinned, "default", "ok")  # a named profile back to the default
        self.assertEqual(resp.status, 201)

    async def test_same_client_handoff_id_returns_the_same_conversation(self):
        self._fill(self.source, 1)
        _, first = await self._handoff()
        resp, again = await self._handoff()
        self.assertEqual((resp.status, again["chat_id"]), (201, first["chat_id"]))
        self.assertEqual(len(self.store.list_conversations(include_archived=True)), 2)
        self.assertEqual([m["via"] for m in await self._messages(self.source)], [None, None, "handoff_out"])
        other = self.store.create_conversation("다른 대화")["chat_id"]
        self._fill(other, 1)
        resp, body = await self._handoff(other)  # the same id for another chat is a client bug, not a repeat
        self.assertEqual((resp.status, body), (400, {"error": "client_handoff_id already used"}))
        self.assertEqual(len(self.store.list_conversations(include_archived=True)), 3)
        self.assertFalse(self.store.get_conversation(other)["archived"])
        with self.assertRaises(ValueError):  # the store's own check, under its lock
            self.adapter.hand_off(self.store.get_conversation(other), "support", "h1", None)

    async def test_storing_is_one_transaction(self):
        self._fill(self.source, 1)
        real = self.store._db

        class FailOnArchive:
            def __getattr__(self, name):
                return getattr(real, name)

            def execute(self, sql, *args):
                if "continued_to_chat_id" in sql and sql.lstrip().startswith("UPDATE"):
                    raise RuntimeError("disk full")
                return real.execute(sql, *args)

        self.store._db = FailOnArchive()
        try:
            with self.assertLogs("aiohttp", "ERROR"):
                resp = await self.client.post(f"/conversations/{self.source}/handoff",
                                              json={"profile": "support", "client_handoff_id": "h1"}, headers=AUTH)
        finally:
            self.store._db = real
        self.assertEqual(resp.status, 500)
        self.assertEqual([c["chat_id"] for c in self.store.list_conversations(include_archived=True)], [self.source])
        self.assertEqual(len(await self._messages(self.source)), 2)
        source = self.store.get_conversation(self.source)
        self.assertEqual((source["archived"], source["continued_to"]), (0, None))
        resp, _ = await self._handoff()  # the same id works once the failure is gone
        self.assertEqual(resp.status, 201)

    async def test_long_conversation_is_summarized_after_the_response(self):
        self._fill(self.source, 25)
        self.llm.gate = asyncio.Event()
        q = self.hub.subscribe()
        resp, conv = await self._handoff()
        self.assertEqual(resp.status, 201)
        new = conv["chat_id"]
        [card] = await self._messages(new)
        self.assertEqual(card["handoff"]["state"], "summarizing")
        self.assertEqual((card["handoff"]["turns"], len(card["handoff"]["recent_turns"])), (25, 6))
        await self._until(lambda: self.llm.calls)
        prompt = "\n".join(m["content"] for m in self.llm.calls[0])
        self.assertIn("q18", prompt)  # the part before the last six turns
        self.assertNotIn("q19", prompt)
        self.llm.gate.set()
        await self._until(lambda: self.store.handoff_block(new)["state"] == "ready")
        [card] = await self._messages(new)
        self.assertEqual(card["handoff"]["summary"], "목표: 정리\n정한 것: 없음")
        updates = [e for e in (q.get_nowait() for _ in range(q.qsize())) if e["type"] == "message.updated"]
        self.assertEqual([(e["data"]["id"], e["data"]["handoff"]["state"]) for e in updates], [(card["id"], "ready")])

    async def test_summary_failure_or_timeout_carries_the_recent_turns_only(self):
        for name, llm, timeout in (("error", FakeLLM(error=RuntimeError("model down")), 5.0),
                                   ("timeout", FakeLLM(gate=asyncio.Event()), 0.05),
                                   ("empty", FakeLLM(reply="   "), 5.0)):
            with self.subTest(name):
                source = self.store.create_conversation(name)["chat_id"]
                self._fill(source, 25)
                self.adapter.handoff_llm, self.adapter.handoff_summary_timeout = llm, timeout
                _, conv = await self._handoff(source, client_handoff_id=name)
                await self._until(lambda: self.store.handoff_block(conv["chat_id"])["state"] != "summarizing")
                [card] = await self._messages(conv["chat_id"])
                self.assertEqual((card["handoff"]["state"], card["handoff"]["summary"],
                                  len(card["handoff"]["recent_turns"])), ("failed", None, 6))

    async def test_restart_fails_a_summary_left_waiting(self):
        self._fill(self.source, 25)
        self.llm.gate = asyncio.Event()
        _, conv = await self._handoff()
        await self.adapter.disconnect()  # the summary task goes with the gateway
        q = self.hub.subscribe()
        self.adapter._startup_sweeps()
        self.assertEqual(self.store.handoff_block(conv["chat_id"])["state"], "failed")
        [card] = await self._messages(conv["chat_id"])
        self.assertEqual(card["handoff"]["state"], "failed")
        updates = [e for e in (q.get_nowait() for _ in range(q.qsize())) if e["type"] == "message.updated"]
        self.assertIn(card["id"], [e["data"]["id"] for e in updates])

    async def test_first_send_waits_for_the_summary_then_carries_the_block(self):
        self._fill(self.source, 25)
        self.llm.gate = asyncio.Event()
        _, conv = await self._handoff()
        new = conv["chat_id"]
        resp = await self._send(new, "이어서 하자", "u1")
        self.assertEqual(resp.status, 202)
        await asyncio.sleep(0.1)
        self.assertEqual(self.handled, [])  # held until the summary is ready
        self.llm.gate.set()
        await self._until(lambda: self.handled)
        [event] = self.handled
        self.assertEqual(event.source.profile, "support")
        self.assertTrue(event.text.endswith("\n\n이어서 하자"))
        self.assertIn("목표: 정리", event.text)
        self.assertIn("q24", event.text)
        self.assertEqual(self.store.get_message_by_client_msg_id("u1")["content"], "이어서 하자")
        self.assertEqual([(r.name, r.profile) for r in self.adapter.gateway_runner.config.profile_routes],
                         [(f"hermes-app:{new}", "support")])

    async def test_stop_while_the_first_message_waits_for_the_summary(self):
        self._fill(self.source, 25)
        self.llm.gate = asyncio.Event()
        _, conv = await self._handoff()
        new = conv["chat_id"]
        q = self.hub.subscribe()
        await self._send(new, "이어서 하자", "u1")
        await self._until(lambda: new in self.adapter._held_for_summary)
        resp = await self.client.post(f"/conversations/{new}/stop", headers=AUTH)
        self.assertEqual(await resp.json(), {"stopped": True})  # at once, not after the summary's time limit
        msg = self.store.get_message_by_client_msg_id("u1")
        self.assertEqual(msg["dispatch_state"], "failed")
        await self._until(lambda: new not in self.adapter._held_for_summary)
        self.assertEqual(self.handled, [])  # never handed to core
        events = [e for e in (q.get_nowait() for _ in range(q.qsize())) if e["data"].get("chat_id") == new]
        self.assertIn(("message.updated", msg["id"], "failed"),
                      [(e["type"], e["data"]["id"], e["data"].get("dispatch_state")) for e in events])
        notices = [e["data"]["content"] for e in events
                   if e["type"] == "message.created" and e["data"]["role"] == "system"]
        self.assertEqual(notices, ["답변 중단됨"])
        self.assertFalse(self.store.handoff_block(new)["consumed"])
        self.llm.gate.set()
        await self._until(lambda: self.store.handoff_block(new)["state"] == "ready")
        await self._send(new, "이어서 하자", "u1")  # the re-send still carries the block
        await self._until(lambda: self.handled)
        self.assertIn("목표: 정리", self.handled[0].text)
        self.assertTrue(self.handled[0].text.endswith("\n\n이어서 하자"))

    async def test_a_waiting_block_without_its_task_goes_out_with_the_raw_turns(self):
        self._fill(self.source, 25)
        self.llm.gate = asyncio.Event()
        _, conv = await self._handoff()
        for task in list(self.adapter._handoff_tasks.values()):
            task.cancel()
        await self._until(lambda: not self.adapter._handoff_tasks)
        await self._send(conv["chat_id"], "계속", "u1")
        await self._until(lambda: self.handled)
        self.assertIn("q24", self.handled[0].text)
        self.assertEqual(self.store.handoff_block(conv["chat_id"])["state"], "failed")

    async def test_block_rides_only_the_first_successful_hand_off(self):
        self._fill(self.source, 2)
        _, conv = await self._handoff()
        new = conv["chat_id"]
        texts = []

        async def flaky(event):
            texts.append(event.text)
            if len(texts) == 1:
                raise RuntimeError("core down")

        self.adapter.handle_message = flaky
        with self.assertLogs("hermes_app.server", "ERROR"):
            await self._send(new, "첫 질문", "u1")
            await self._until(lambda: self.store.get_message_by_client_msg_id("u1")["dispatch_state"] == "failed")
        await self._send(new, "첫 질문", "u1")  # the re-send carries the block again
        await self._until(lambda: len(texts) == 2)
        await self._until(lambda: self.store.get_message_by_client_msg_id("u1")["dispatch_state"] == "delivered")
        await self._send(new, "둘째 질문", "u2")
        await self._until(lambda: len(texts) == 3)
        self.assertTrue(all("q1xxxxxxxx" in t for t in texts[:2]))
        self.assertTrue(texts[1].endswith("\n\n첫 질문"))
        self.assertEqual(texts[2], "둘째 질문")
        self.assertEqual(self.store.get_message_by_client_msg_id("u1")["content"], "첫 질문")
        self.assertTrue(self.store.handoff_block(new)["consumed"])

    async def test_handing_off_again_carries_the_earlier_block_and_links_the_latest(self):
        self._fill(self.source, 2)
        _, b = await self._handoff(profile="support", client_handoff_id="h1")
        middle = b["chat_id"]
        self.store.add_message(middle, "user", "중간 질문")
        self.store.add_message(middle, "assistant", "중간 답")
        _, c = await self._handoff(middle, "default", "h2")  # from the archive-free middle chat
        await self._until(lambda: self.store.handoff_block(c["chat_id"])["state"] == "ready")
        prompt = "\n".join(m["content"] for m in self.llm.calls[0])
        self.assertIn("q1xxxxxxxx", prompt)  # the block the middle chat was carried with
        self.assertEqual(c["continued_from"], {"chat_id": middle, "profile": "support"})
        self.assertEqual(self.store.get_conversation(middle)["continued_to"], {"chat_id": c["chat_id"], "profile": None})
        _, d = await self._handoff(middle, "blog", "h3")  # an archived chat can be handed off again
        self.assertEqual(self.store.get_conversation(middle)["continued_to"], {"chat_id": d["chat_id"], "profile": "blog"})
        self.assertEqual(self.store.get_conversation(self.source)["continued_to"]["chat_id"], middle)

    async def test_deleting_the_new_chat_frees_the_source(self):
        self._fill(self.source, 1)
        _, conv = await self._handoff()
        resp = await self.client.delete(f"/conversations/{conv['chat_id']}", headers=AUTH)
        self.assertEqual(resp.status, 200)
        with self.store._lock:
            raw = self.store._db.execute("SELECT continued_to_chat_id FROM conversations WHERE chat_id = ?",
                                         (self.source,)).fetchone()[0]
        self.assertIsNone(raw)
        self.store.add_message(self.source, "user", "다시")  # an ordinary archived chat again: sending brings it back
        self.assertEqual(self.store.get_conversation(self.source)["archived"], 0)

    async def test_startup_sweep_leaves_a_running_summary_alone(self):
        self._fill(self.source, 25)
        self.llm.gate = asyncio.Event()
        _, conv = await self._handoff()
        self.adapter._startup_sweeps()
        self.assertEqual(self.store.handoff_block(conv["chat_id"])["state"], "summarizing")
        self.llm.gate.set()
        await self._until(lambda: self.store.handoff_block(conv["chat_id"])["state"] == "ready")

    async def test_the_configured_time_limit_reaches_the_model_call(self):
        self._fill(self.source, 25)
        seen = []

        async def llm(messages, timeout):
            seen.append(timeout)
            return "요약"
        self.adapter.handoff_llm, self.adapter.handoff_summary_timeout = llm, 7.5
        _, conv = await self._handoff()
        await self._until(lambda: self.store.handoff_block(conv["chat_id"])["state"] == "ready")
        self.assertEqual(seen, [7.5])

    async def test_logs_carry_no_content(self):
        self.store.add_message(self.source, "user", "비밀계획 알파")
        self.store.add_message(self.source, "assistant", "비밀답변 베타")
        self._fill(self.source, 25)
        self.llm.reply = "비밀요약 감마"
        with self.assertLogs("hermes_app", logging.DEBUG) as logs:
            _, conv = await self._handoff()
            await self._until(lambda: self.store.handoff_block(conv["chat_id"])["state"] == "ready")
            await self._send(conv["chat_id"], "비밀질문 델타", "u1")
            await self._until(lambda: self.handled)
        text = "\n".join(logs.output)
        self.assertIn("turns=26", text)
        for secret in ("비밀계획", "비밀답변", "비밀요약", "비밀질문", "서버 이사", self.source):
            self.assertNotIn(secret, text)


class SummaryScopeTest(ProfilesTestBase):
    """The summary call binds the default profile's runtime scope (core raises UnscopedSecretError without one)."""

    async def test_summary_model_call_runs_in_the_default_scope(self):
        token = set_multiplex_context(True)  # this task only: get_secret fails closed with no scope bound
        self.addCleanup(reset_multiplex_context, token)
        seen = {}

        async def fake_call(**kwargs):
            seen["secret"] = get_secret("HERMES_APP_TOKEN")  # raises UnscopedSecretError outside the scope
            seen["kwargs"] = kwargs
            return {"choices": [{"message": {"content": "요약", "reasoning": "생각"}}]}
        with mock.patch("agent.auxiliary_client.async_call_llm", fake_call):
            self.assertEqual(await handoff.summary_complete([{"role": "user", "content": "x"}], 30.0), "요약")
        self.assertEqual(seen["secret"], MARKER)
        self.assertNotIn("task", seen["kwargs"])  # the default profile's main model, not the router task's
        self.assertEqual(seen["kwargs"]["timeout"], 30.0)
        self.assertEqual(seen["kwargs"]["max_tokens"], 2500)
        with self.assertRaises(UnscopedSecretError):
            get_secret("HERMES_APP_TOKEN")
        self.assertIs(self.adapter.handoff_llm, handoff.summary_complete)


if __name__ == "__main__":
    unittest.main()
