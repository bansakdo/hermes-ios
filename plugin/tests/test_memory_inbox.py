"""Pending Hermes memory writes as inbox approval cards, against throwaway profile homes (ProfilesTestBase)."""
import asyncio
import json
import pathlib
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from tools import write_approval  # noqa: E402

from hermes_app.profiles import _home_scope  # noqa: E402
from tests.test_memory import _read_mem, _set_cfg, _write_mem  # noqa: E402
from tests.test_profiles import AUTH, ProfilesTestBase, setUpModule, tearDownModule  # noqa: E402,F401


def _stage(profile_dir, payload, origin="foreground"):
    with _home_scope(profile_dir):
        return write_approval.stage_write(write_approval.MEMORY, payload, summary="test", origin=origin)["id"]


def _discard(profile_dir, pending_id):
    with _home_scope(profile_dir):
        write_approval.discard_pending(write_approval.MEMORY, pending_id)


def _pending_ids(profile_dir):
    with _home_scope(profile_dir):
        return [r["id"] for r in write_approval.list_pending(write_approval.MEMORY)]


class MemoryInboxBase(ProfilesTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        _write_mem(self.alpha, "USER.md", [])  # the fixture's placeholder entry would hide what an approval wrote
        self.inbox = self.adapter.memory_inbox
        self.events = self.adapter.hub.subscribe()

    def _prompt(self):
        items = [i for i in self.store.list_inbox() if i["kind"] == "memory"]
        self.assertEqual(len(items), 1)
        return self.store.get_prompt(items[0]["prompt"]["id"])

    def _payload(self):
        return self._prompt()["payload"]

    def _lines(self):
        return self._payload()["lines"]

    def _drain(self):
        out = []
        while not self.events.empty():
            out.append(self.events.get_nowait())
        return out


class MemoryInboxSyncTest(MemoryInboxBase):
    def test_sync_creates_one_card_per_record_and_is_idempotent(self):
        _write_mem(self.default, "USER.md", ["옛 항목"])
        _stage(self.default, {"action": "batch", "target": "user", "operations": [
            {"action": "remove", "old_text": "옛 항목", "matched_entry": "옛 항목"}, {"action": "add", "content": "새 항목"}]},
            origin="background_review")
        self.assertEqual(self.inbox.sync(), 1)
        self.assertEqual(self.inbox.sync(), 0)
        item = self.store.list_inbox()[0]
        self.assertEqual(item["kind"], "memory")
        self.assertEqual(item["title"], "기억 정리 요청 · 기본")
        self.assertEqual(item["body"], "나에 대한 정보: 추가 1 · 삭제 1")
        self.assertEqual(item["prompt"]["payload"]["lines"],
                         [{"op": "remove", "text": "옛 항목"}, {"op": "add", "text": "새 항목"}])

    def test_card_payload_shape_title_and_events(self):
        pid = _stage(self.alpha, {"action": "add", "target": "memory", "content": "메모 하나"})
        self.assertEqual(self.inbox.sync(), 1)
        prompt = self._prompt()
        self.assertEqual((prompt["kind"], prompt["chat_id"], prompt["session_key"]), ("memory", "", f"memory:alpha:{pid}"))
        payload = prompt["payload"]
        self.assertEqual({k: payload[k] for k in ("profile", "profile_name", "target", "origin", "stale", "error")},
                         {"profile": "alpha", "profile_name": "알파", "target": "memory", "origin": "foreground",
                          "stale": False, "error": None})
        self.assertTrue(payload["staged_at"].startswith("20"))
        item = self.store.list_inbox()[0]
        self.assertEqual((item["title"], item["body"]), ("기억 저장 요청 · 알파", "메모: 추가 1"))
        self.assertEqual([e["type"] for e in self._drain()], ["prompt.created", "inbox.created"])

    def test_patch_line_shows_computed_after(self):
        _write_mem(self.default, "USER.md", ["차는 녹차 선호"])
        _stage(self.default, {"action": "patch", "target": "user", "old_text": "녹차", "content": "홍차",
                              "matched_entry": "차는 녹차 선호"})
        self.inbox.sync()
        self.assertEqual(self._lines(), [{"op": "replace", "before": "차는 녹차 선호", "after": "차는 홍차 선호"}])
        self.assertEqual(self.store.list_inbox()[0]["body"], "나에 대한 정보: 수정 1")

    def test_patch_that_cannot_be_computed_shows_new_span(self):
        _write_mem(self.default, "USER.md", ["차는 녹차 선호"])
        _stage(self.default, {"action": "patch", "target": "user", "old_text": "없는 부분", "content": "새 부분",
                              "matched_entry": "차는 녹차 선호"})
        self.inbox.sync()
        self.assertEqual(self._lines(), [{"op": "replace", "before": "차는 녹차 선호", "after": "새 부분"}])

    def test_unpinned_destructive_record_is_stale(self):
        _stage(self.default, {"action": "remove", "target": "user", "old_text": "x"})
        self.inbox.sync()
        self.assertTrue(self._payload()["stale"])

    def test_restart_does_not_expire_memory_cards(self):
        _stage(self.default, {"action": "add", "target": "user", "content": "a"})
        self.inbox.sync()
        self.store.expire_open_prompts()
        self.assertEqual(self._prompt()["state"], "open")
        self.assertEqual(self.inbox.sync(), 0)

    def test_record_removed_elsewhere_closes_card(self):
        pid = _stage(self.default, {"action": "add", "target": "user", "content": "a"})
        self.inbox.sync()
        self._drain()
        _discard(self.default, pid)
        self.inbox.sync()
        self.assertEqual(self._prompt()["state"], "closed")
        self.assertEqual([e["type"] for e in self._drain()], ["prompt.resolved"])

    def test_one_profile_failing_does_not_close_its_cards_or_stop_others(self):
        _stage(self.alpha, {"action": "add", "target": "user", "content": "a"})
        self.inbox.sync()
        _stage(self.default, {"action": "add", "target": "user", "content": "b"})
        real = write_approval.list_pending

        def flaky(subsystem):
            from hermes_constants import get_hermes_home
            if get_hermes_home().resolve() == self.alpha.resolve():
                raise RuntimeError("boom")
            return real(subsystem)

        with mock.patch("tools.write_approval.list_pending", flaky), \
                self.assertLogs("hermes_app.memory_inbox", "WARNING") as logs:
            self.assertEqual(self.inbox.sync(), 1)
        self.assertEqual(len(logs.output), 1)
        self.assertNotIn("boom", logs.output[0])
        states = {self.store.get_prompt(i["prompt"]["id"])["payload"]["profile"]: i["prompt"]["state"]
                  for i in self.store.list_inbox()}
        self.assertEqual(states, {"alpha": "open", "default": "open"})


def _remove(entry, target="user"):
    return {"action": "remove", "target": target, "old_text": entry, "matched_entry": entry}


class MemoryInboxSupersededTest(MemoryInboxBase):
    """A record whose pinned entry is no longer in its target store can never apply: it is cleared, not shown."""

    def _memory_items(self):
        return [i for i in self.store.list_inbox() if i["kind"] == "memory"]

    def _by_key(self, pending_id, profile="alpha"):
        return self.store.get_prompt_by_session_key(f"memory:{profile}:{pending_id}")

    def test_new_superseded_record_makes_no_card_and_is_discarded(self):
        _write_mem(self.alpha, "USER.md", ["남은 항목"])
        _stage(self.alpha, {"action": "batch", "target": "user", "operations": [
            {"action": "remove", "old_text": "없는", "matched_entry": "없는 항목"}, {"action": "add", "content": "새 항목"}]})
        with self.assertLogs("hermes_app.memory_inbox", "INFO") as logs:
            self.assertEqual(self.inbox.sync(), 0)
        self.assertEqual(self._memory_items(), [])
        self.assertEqual(_pending_ids(self.alpha), [])
        self.assertEqual(_read_mem(self.alpha, "USER.md"), ["남은 항목"])
        self.assertEqual(self._drain(), [])
        self.assertFalse(any("없는" in line or str(self.alpha) in line for line in logs.output))

    def test_present_pinned_pure_add_and_unpinned_records_keep_cards(self):
        _write_mem(self.alpha, "USER.md", ["있는 항목"])
        pinned = _stage(self.alpha, _remove("있는 항목"))
        add = _stage(self.alpha, {"action": "add", "target": "user", "content": "추가"})
        unpinned = _stage(self.alpha, {"action": "remove", "target": "user", "old_text": "없는 항목"})
        self.assertEqual(self.inbox.sync(), 3)
        self.assertEqual({pid: self._by_key(pid)["payload"]["stale"] for pid in (pinned, add, unpinned)},
                         {pinned: False, add: False, unpinned: True})
        self.assertEqual(sorted(_pending_ids(self.alpha)), sorted([pinned, add, unpinned]))

    def test_open_card_superseded_later_closes_as_handled_and_read(self):
        _write_mem(self.alpha, "USER.md", ["옛 항목"])
        pid = _stage(self.alpha, _remove("옛 항목"))
        self.inbox.sync()
        self._drain()
        _write_mem(self.alpha, "USER.md", ["다른 항목"])
        self.inbox.sync()
        prompt = self._by_key(pid)
        self.assertEqual((prompt["state"], prompt["answer"]), ("closed", None))
        item = self._memory_items()[0]
        self.assertIsNotNone(item["read_at"])
        self.assertEqual(self.store.unread_count(), 0)
        self.assertEqual(_pending_ids(self.alpha), [])
        events = self._drain()
        self.assertEqual([e["type"] for e in events], ["prompt.resolved", "inbox.read"])
        self.assertEqual(events[1]["data"], {"ids": [item["id"]], "read_at": item["read_at"], "unread": 0})
        self.inbox.sync()  # nothing left to do
        self.assertEqual(self._drain(), [])

    async def test_approve_clears_other_cards_on_the_removed_entry(self):
        _write_mem(self.alpha, "USER.md", ["X 항목", "Y 항목"])
        a = _stage(self.alpha, _remove("X 항목"))
        b = _stage(self.alpha, {"action": "batch", "target": "user", "operations": [
            {"action": "remove", "old_text": "X", "matched_entry": "X 항목"}, {"action": "add", "content": "Z 항목"}]})
        c = _stage(self.alpha, _remove("Y 항목"))
        self.assertEqual(self.inbox.sync(), 3)
        status, _ = await self.inbox.answer(self._by_key(a)["id"], "approve")
        self.assertEqual(status, "ok")
        self.assertEqual((self._by_key(b)["state"], self._by_key(c)["state"]), ("closed", "open"))
        self.assertEqual(_pending_ids(self.alpha), [c])
        self.assertEqual(_read_mem(self.alpha, "USER.md"), ["Y 항목"])
        unread = {i["prompt"]["id"]: i["read_at"] is None for i in self._memory_items()}
        self.assertEqual(unread[self._by_key(b)["id"]], False)
        self.assertEqual(unread[self._by_key(c)["id"]], True)

    def test_claimed_or_undiscardable_card_stays_open(self):
        _write_mem(self.alpha, "USER.md", ["옛 항목"])
        pid = _stage(self.alpha, _remove("옛 항목"))
        self.inbox.sync()
        prompt_id = self._by_key(pid)["id"]
        _write_mem(self.alpha, "USER.md", [])
        self.inbox._answering.add(prompt_id)  # an approve/reject in flight owns the record
        self.inbox.sync()
        self.assertEqual(self._by_key(pid)["state"], "open")
        self.assertEqual(_pending_ids(self.alpha), [pid])
        self.inbox._answering.discard(prompt_id)
        with mock.patch("tools.write_approval.discard_pending", return_value=False):
            self.inbox.sync()
        self.assertEqual(self._by_key(pid)["state"], "open")
        self.assertEqual(_pending_ids(self.alpha), [pid])
        self.assertIsNone(self._memory_items()[0]["read_at"])

    def test_target_store_decides(self):
        _write_mem(self.alpha, "USER.md", ["사용자 항목"])
        _write_mem(self.alpha, "MEMORY.md", ["메모 항목"])
        gone = _stage(self.alpha, _remove("사용자 항목", target="memory"))  # only in USER.md
        kept = _stage(self.alpha, _remove("메모 항목", target="memory"))
        self.assertEqual(self.inbox.sync(), 1)
        self.assertIsNone(self._by_key(gone))
        self.assertEqual(self._by_key(kept)["state"], "open")
        self.assertEqual(_pending_ids(self.alpha), [kept])

    async def test_batch_two_patches_on_one_entry_is_kept_and_applies(self):
        _write_mem(self.alpha, "USER.md", ["tea: likes green tea"])
        pid = _stage(self.alpha, {"action": "batch", "target": "user", "operations": [  # core pins on its working copy
            {"action": "patch", "old_text": "green", "content": "black", "matched_entry": "tea: likes green tea"},
            {"action": "patch", "old_text": "likes", "content": "loves", "matched_entry": "tea: likes black tea"}]})
        self.assertEqual(self.inbox.sync(), 1)
        self.assertEqual(_pending_ids(self.alpha), [pid])
        status, _ = await self.inbox.answer(self._by_key(pid)["id"], "approve")
        self.assertEqual(status, "ok")
        self.assertEqual(_read_mem(self.alpha, "USER.md"), ["tea: loves black tea"])

    def test_batch_op_pinned_to_text_an_earlier_op_produced_is_kept(self):
        _write_mem(self.alpha, "USER.md", ["A 항목", "B 항목"])
        replaced = _stage(self.alpha, {"action": "batch", "target": "user", "operations": [
            {"action": "replace", "old_text": "A", "content": "A2 항목", "matched_entry": "A 항목"},
            {"action": "patch", "old_text": "A2", "content": "A3", "matched_entry": "A2 항목"}]})
        added = _stage(self.alpha, {"action": "batch", "target": "user", "operations": [
            {"action": "add", "content": "C 항목"},
            {"action": "remove", "old_text": "C", "matched_entry": "C 항목"}]})
        self.assertEqual(self.inbox.sync(), 2)
        self.assertEqual(sorted(_pending_ids(self.alpha)), sorted([replaced, added]))

    def test_batch_with_a_later_pinned_entry_gone_is_cleared(self):
        _write_mem(self.alpha, "USER.md", ["있는 항목", "다른 항목"])
        _stage(self.alpha, {"action": "batch", "target": "user", "operations": [
            {"action": "add", "content": "새 항목"},
            {"action": "remove", "old_text": "사라진", "matched_entry": "사라진 항목"},
            {"action": "remove", "old_text": "있는", "matched_entry": "있는 항목"}]})
        self.assertEqual(self.inbox.sync(), 0)
        self.assertEqual(_pending_ids(self.alpha), [])

    def test_batch_failing_for_another_reason_is_kept(self):
        _write_mem(self.alpha, "USER.md", ["있는 항목"])
        pid = _stage(self.alpha, {"action": "batch", "target": "user", "operations": [
            {"action": "add", "content": ""},  # missing content fails first: not a changed entry
            {"action": "remove", "old_text": "사라진", "matched_entry": "사라진 항목"}]})
        self.assertEqual(self.inbox.sync(), 1)
        self.assertEqual(_pending_ids(self.alpha), [pid])

    def test_missing_store_counts_as_no_entries_and_creates_nothing(self):
        memories = self.beta / "memories"
        self.assertFalse(memories.exists())
        _stage(self.beta, _remove("옛 항목"))
        self.assertEqual(self.inbox.sync(), 0)
        self.assertEqual(_pending_ids(self.beta), [])
        self.assertFalse(memories.exists())

    def test_hosted_agent_clears_nothing(self):
        pid = _stage(self.alpha, _remove("옛 항목"))
        with mock.patch("tools.hosted_tool_policy.host_feature_enabled", return_value=False):
            self.assertEqual(self.inbox.sync(), 1)
        self.assertEqual(self._by_key(pid)["state"], "open")
        self.assertEqual(_pending_ids(self.alpha), [pid])

    def test_unreadable_record_payload_skips_only_that_record(self):
        _write_mem(self.alpha, "USER.md", ["있는 항목"])
        bad = _stage(self.alpha, {"action": "batch", "target": "user", "operations": [_remove("사라진 항목")]})
        gone = _stage(self.alpha, _remove("사라진 항목"))
        real = __import__("hermes_app.memory_inbox", fromlist=["_pinned"])._pinned

        def flaky(record):
            if record.get("id") == bad:
                raise RuntimeError("boom")
            return real(record)

        with mock.patch("hermes_app.memory_inbox._pinned", flaky), \
                self.assertLogs("hermes_app.memory_inbox", "INFO") as logs:
            self.inbox.sync()
        self.assertEqual(_pending_ids(self.alpha), [bad])  # the other record of the profile is still judged
        self.assertTrue(any("record" in line for line in logs.output if "WARNING" in line))
        self.assertFalse(any("boom" in line or "unreadable for a profile" in line for line in logs.output))

    async def test_approve_rechecks_only_its_profile(self):
        _write_mem(self.alpha, "USER.md", ["X 항목"])
        a = _stage(self.alpha, _remove("X 항목"))
        self.assertEqual(self.inbox.sync(), 1)
        _stage(self.default, {"action": "add", "target": "user", "content": "다른 프로필"})
        status, _ = await self.inbox.answer(self._by_key(a)["id"], "approve")
        self.assertEqual(status, "ok")
        self.assertEqual(len(self._memory_items()), 1)  # the other profile waits for the next full sync
        self.assertEqual(self.inbox.sync(), 1)

    def test_unreadable_store_clears_nothing(self):
        path = self.alpha / "memories" / "USER.md"
        path.write_bytes(b"\xff\xfe broken")
        pid = _stage(self.alpha, _remove("옛 항목"))
        self.assertEqual(self.inbox.sync(), 1)
        self.assertEqual(self._by_key(pid)["state"], "open")
        self.assertEqual(_pending_ids(self.alpha), [pid])


class MemoryInboxAnswerTest(MemoryInboxBase):
    async def test_approve_applies_once_and_discards(self):
        _stage(self.alpha, {"action": "add", "target": "user", "content": "승인된 항목"})
        self.inbox.sync()
        p = self._prompt()
        status, prompt = await self.inbox.answer(p["id"], "approve")
        self.assertEqual((status, prompt["state"], prompt["answer"]), ("ok", "answered", "approve"))
        self.assertEqual(_read_mem(self.alpha, "USER.md"), ["승인된 항목"])
        self.assertEqual(_pending_ids(self.alpha), [])
        self.assertEqual((await self.inbox.answer(p["id"], "approve"))[0], "closed")
        self.assertEqual(_read_mem(self.alpha, "USER.md"), ["승인된 항목"])

    async def test_concurrent_approvals_apply_once(self):
        _stage(self.alpha, {"action": "add", "target": "memory", "content": "한 번만"})
        self.inbox.sync()
        pid = self._prompt()["id"]
        results = await asyncio.gather(self.inbox.answer(pid, "approve"), self.inbox.answer(pid, "approve"))
        self.assertEqual(sorted(s for s, _ in results), ["closed", "ok"])
        self.assertEqual(_read_mem(self.alpha, "MEMORY.md")[-1], "한 번만")

    async def test_approve_after_terminal_handled_closes_without_apply(self):
        pid = _stage(self.alpha, {"action": "add", "target": "user", "content": "x"})
        self.inbox.sync()
        _discard(self.alpha, pid)
        status, prompt = await self.inbox.answer(self._prompt()["id"], "approve")
        self.assertEqual((status, prompt["state"]), ("closed", "closed"))
        self.assertEqual(_read_mem(self.alpha, "USER.md"), [])

    async def test_stale_entry_fails_and_stays_open(self):
        _write_mem(self.alpha, "USER.md", ["원래 항목"])
        _stage(self.alpha, {"action": "remove", "target": "user", "old_text": "원래", "matched_entry": "원래 항목"})
        self.inbox.sync()
        _write_mem(self.alpha, "USER.md", ["바뀐 항목"])  # changed before the next sync could clear the card
        status, prompt = await self.inbox.answer(self._prompt()["id"], "approve")
        self.assertEqual((status, prompt["state"], prompt["payload"]["error"]), ("failed", "open", "changed"))
        self.assertEqual(self._payload()["error"], "changed")
        self.assertEqual(len(_pending_ids(self.alpha)), 1)
        _write_mem(self.alpha, "USER.md", ["원래 항목"])  # the reviewed entry is back: the retry applies
        status, prompt = await self.inbox.answer(prompt["id"], "approve")
        self.assertEqual((status, prompt["state"], prompt["payload"]["error"]), ("ok", "answered", None))
        self.assertEqual(_read_mem(self.alpha, "USER.md"), [])

    async def test_disabled_target_fails_with_disabled_and_stays_open(self):
        _stage(self.alpha, {"action": "add", "target": "user", "content": "x"})
        self.inbox.sync()
        _set_cfg(self.alpha, {"memory": {"user_profile_enabled": False}})
        status, prompt = await self.inbox.answer(self._prompt()["id"], "approve")
        self.assertEqual((status, prompt["state"], prompt["payload"]["error"]), ("failed", "open", "disabled"))
        self.assertEqual(len(_pending_ids(self.alpha)), 1)

    async def test_reject_discards(self):
        _stage(self.alpha, {"action": "add", "target": "user", "content": "x"})
        self.inbox.sync()
        status, prompt = await self.inbox.answer(self._prompt()["id"], "reject")
        self.assertEqual((status, prompt["state"], prompt["answer"]), ("ok", "answered", "reject"))
        self.assertEqual(_pending_ids(self.alpha), [])
        self.assertEqual(_read_mem(self.alpha, "USER.md"), [])

    async def test_reject_after_file_gone_still_answers(self):
        pid = _stage(self.alpha, {"action": "add", "target": "user", "content": "x"})
        self.inbox.sync()
        _discard(self.alpha, pid)
        status, prompt = await self.inbox.answer(self._prompt()["id"], "reject")
        self.assertEqual((status, prompt["state"], prompt["answer"]), ("ok", "answered", "reject"))

    async def test_bad_choice_is_invalid(self):
        _stage(self.alpha, {"action": "add", "target": "user", "content": "x"})
        self.inbox.sync()
        self.assertEqual((await self.inbox.answer(self._prompt()["id"], "maybe"))[0], "invalid")

    async def test_http_answer_and_inbox_sync(self):
        _stage(self.alpha, {"action": "add", "target": "user", "content": "x"})
        items = (await (await self.client.get("/app/inbox", headers=AUTH)).json())["items"]
        self.assertEqual([i["kind"] for i in items], ["memory"])
        pid = items[0]["prompt"]["id"]
        answer = f"/app/prompts/{pid}/answer"
        self.assertEqual((await self.client.post(answer, headers=AUTH, json={"choice": "maybe"})).status, 400)
        self.assertEqual((await self.client.post(answer, headers=AUTH, json={"text": "approve"})).status, 400)
        _set_cfg(self.alpha, {"memory": {"user_char_limit": 0}})
        r = await self.client.post(answer, headers=AUTH, json={"choice": "approve"})
        body = await r.json()
        self.assertEqual((r.status, body["error"], body["prompt"]["state"]), (422, "over_limit", "open"))
        r = await self.client.post(answer, headers=AUTH, json={"choice": "reject"})
        self.assertEqual((r.status, (await r.json())["state"]), (200, "answered"))

    async def test_inbox_lists_when_sync_fails(self):
        with mock.patch.object(self.inbox, "sync", side_effect=RuntimeError("boom")), \
                self.assertLogs("hermes_app.server", "WARNING") as logs:
            resp = await self.client.get("/app/inbox", headers=AUTH)
        self.assertEqual((resp.status, (await resp.json())["items"]), (200, []))
        self.assertTrue(logs.output)
        self.assertFalse(any("boom" in line for line in logs.output))

    async def test_inbox_skips_sync_when_memory_unsupported(self):
        _stage(self.alpha, {"action": "add", "target": "user", "content": "x"})
        with mock.patch("hermes_app.memory.memory_supported", return_value=False):
            items = (await (await self.client.get("/app/inbox", headers=AUTH)).json())["items"]
        self.assertEqual(items, [])


class MemoryInboxRobustnessTest(MemoryInboxBase):
    def _pending_file(self, profile_dir, pending_id):
        return profile_dir / "pending" / "memory" / f"{pending_id}.json"

    async def test_unreadable_record_fails_and_keeps_card_and_file(self):
        pid = _stage(self.alpha, {"action": "add", "target": "user", "content": "x"})
        self.inbox.sync()
        path = self._pending_file(self.alpha, pid)
        path.write_text("not json{", encoding="utf-8")
        status, prompt = await self.inbox.answer(self._prompt()["id"], "approve")
        self.assertEqual((status, prompt["state"], prompt["payload"]["error"]), ("failed", "open", "failed"))
        self.assertEqual(path.read_text(encoding="utf-8"), "not json{")
        self.assertEqual(_read_mem(self.alpha, "USER.md"), [])
        self.inbox.sync()  # core list_pending skips the unreadable file: the card must not close as handled
        self.assertEqual(self._prompt()["state"], "open")

    async def test_discard_failure_keeps_card_open(self):
        for choice in ("approve", "reject"):
            pid = _stage(self.alpha, {"action": "add", "target": "memory", "content": f"남는 {choice}"})
            self.inbox.sync()
            prompt_id = self.store.get_prompt_by_session_key(f"memory:alpha:{pid}")["id"]
            with mock.patch("tools.write_approval.discard_pending", return_value=False):
                status, prompt = await self.inbox.answer(prompt_id, choice)
            self.assertEqual((status, prompt["state"], prompt["payload"]["error"]), ("failed", "open", "failed"), choice)
            self.assertTrue(self._pending_file(self.alpha, pid).exists(), choice)

    def test_record_with_bad_id_makes_no_card(self):
        folder = self.alpha / "pending" / "memory"
        folder.mkdir(parents=True)
        bait = self.alpha / "pending" / "x.json"
        bait.write_text("{}", encoding="utf-8")
        record = {"subsystem": "memory", "origin": "foreground", "created_at": 1.0,
                  "payload": {"action": "add", "target": "user", "content": "x"}}
        for name, bad in (("a.json", "../x"), ("b.json", "ab:cd:ef"), ("c.json", "ABCDEF12")):
            (folder / name).write_text(json.dumps({**record, "id": bad}), encoding="utf-8")
        with self.assertLogs("hermes_app.memory_inbox", "WARNING") as logs:
            self.assertEqual(self.inbox.sync(), 0)
        self.assertEqual(len(logs.output), 3)
        self.assertFalse(any("../x" in line or "ab:cd" in line or str(self.alpha) in line for line in logs.output))
        self.assertEqual([i for i in self.store.list_inbox() if i["kind"] == "memory"], [])
        self.assertTrue(bait.exists())
        self.assertEqual(sorted(p.name for p in folder.iterdir()), ["a.json", "b.json", "c.json"])


class MemorySyncLoopTest(MemoryInboxBase):
    async def test_loop_syncs_and_survives_errors_until_cancelled(self):
        calls = []

        def fake_sync(profile=None):
            calls.append(1)
            if len(calls) == 1:
                raise RuntimeError("boom")
            return 0

        self.inbox.sync = fake_sync
        with mock.patch("hermes_app.adapter.MEMORY_SYNC_S", 0.01), self.assertLogs("hermes_app.adapter", "WARNING") as logs:
            self.adapter._start_memory_sync()
            for _ in range(200):
                if len(calls) >= 2:
                    break
                await asyncio.sleep(0.01)
            task = self.adapter._memory_sync_task
            await self.adapter.disconnect()
        self.assertGreaterEqual(len(calls), 2)
        with self.assertRaises(asyncio.CancelledError):
            await task
        self.assertIsNone(self.adapter._memory_sync_task)
        self.assertTrue(any("RuntimeError" in line and "boom" not in line for line in logs.output))


if __name__ == "__main__":
    unittest.main()


class ProfileLabelTest(unittest.TestCase):
    def test_default_without_display_name_is_gibon(self):
        from hermes_app.memory_inbox import profile_label
        self.assertEqual(profile_label("default", None), "기본")
        self.assertEqual(profile_label("default", "  "), "기본")
        self.assertEqual(profile_label("default", "집"), "집")
        self.assertEqual(profile_label("support", ""), "support")
