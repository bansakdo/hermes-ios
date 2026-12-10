import pathlib
import sqlite3
import sys
import tempfile
import unittest
from datetime import datetime, timedelta

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from hermes_app.store import Store, public_prompt  # noqa: E402


class StoreTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.store = Store(pathlib.Path(self._tmp.name) / "app.db")

    def test_create_and_list_conversation(self):
        a = self.store.create_conversation()
        b = self.store.create_conversation("둘째")
        self.assertTrue(a["chat_id"].startswith("c_"))
        self.assertEqual(a["archived"], 0)
        self.assertIsNone(a["summary"])
        self.assertEqual(
            [c["chat_id"] for c in self.store.list_conversations()],
            [b["chat_id"], a["chat_id"]],
        )

    def test_tool_field_round_trips_and_migrates_old_databases(self):
        chat = self.store.create_conversation("x")["chat_id"]
        plain = self.store.add_message(chat, "assistant", "hi")
        self.assertIsNone(plain["tool"])
        row = self.store.add_message(chat, "tool", "terminal ls", tool={"call_id": "c1", "status": "running"})
        self.assertEqual(row["tool"], {"call_id": "c1", "status": "running"})
        done = self.store.update_message_tool(row["id"], {"call_id": "c1", "status": "ok"}, "terminal ls")
        self.assertEqual(done["tool"]["status"], "ok")
        self.assertIsNone(self.store.update_message_tool("m_missing", {}))
        path = pathlib.Path(self._tmp.name) / "old.db"
        db = sqlite3.connect(str(path))
        db.execute("CREATE TABLE messages (id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, role TEXT NOT NULL,"
                   " content TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'final', created_at TEXT NOT NULL,"
                   " updated_at TEXT NOT NULL, platform_message_id TEXT, client_msg_id TEXT UNIQUE)")
        db.commit()
        db.close()
        old = Store(path)
        self.addCleanup(old.close)
        self.assertIn("tool", {r["name"] for r in old._db.execute("PRAGMA table_info(messages)")})

    def test_via_round_trips_and_migrates_old_databases(self):
        chat = self.store.create_conversation("x")["chat_id"]
        self.assertIsNone(self.store.add_message(chat, "user", "typed")["via"])
        self.assertEqual(self.store.add_message(chat, "user", "spoken", via="voice")["via"], "voice")
        path = pathlib.Path(self._tmp.name) / "old.db"
        db = sqlite3.connect(str(path))
        db.execute("CREATE TABLE messages (id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, role TEXT NOT NULL,"
                   " content TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'final', created_at TEXT NOT NULL,"
                   " updated_at TEXT NOT NULL, platform_message_id TEXT, client_msg_id TEXT UNIQUE)")
        db.commit()
        db.close()
        old = Store(path)
        self.addCleanup(old.close)
        self.assertIn("via", {r["name"] for r in old._db.execute("PRAGMA table_info(messages)")})

    def test_settings_persist_in_store(self):
        chat = self.store.create_conversation("x")
        self.assertEqual((chat["model"], chat["reasoning"]), (None, None))
        conv = self.store.set_settings(
            chat["chat_id"], model={"provider": "openai-codex", "id": "gpt-6.1-sol"}, reasoning="high")
        self.assertEqual(conv["model"], {"provider": "openai-codex", "id": "gpt-6.1-sol"})
        self.assertEqual(conv["reasoning"], "high")
        self.assertNotIn("model_provider", conv)
        self.store.close()
        again = Store(pathlib.Path(self._tmp.name) / "app.db")
        self.addCleanup(again.close)
        listed = again.list_conversations()[0]
        self.assertEqual((listed["model"]["id"], listed["reasoning"]), ("gpt-6.1-sol", "high"))
        reset = again.set_settings(chat["chat_id"], model=None, reasoning=None)
        self.assertEqual((reset["model"], reset["reasoning"]), (None, None))

    def test_settings_columns_added_to_old_database(self):
        import sqlite3
        path = pathlib.Path(self._tmp.name) / "old.db"
        db = sqlite3.connect(str(path))
        db.execute("CREATE TABLE conversations (chat_id TEXT PRIMARY KEY, title TEXT, summary TEXT,"
                   " created_at TEXT NOT NULL, last_active_at TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0)")
        db.execute("INSERT INTO conversations VALUES ('c_1', 't', NULL, 'now', 'now', 0)")
        db.commit()
        db.close()
        old = Store(path)
        self.addCleanup(old.close)
        self.assertEqual(old.get_conversation("c_1")["model"], None)
        self.assertEqual(old.set_settings("c_1", model=None, reasoning="low")["reasoning"], "low")

    def _chat(self, title, *msgs):
        cid = self.store.create_conversation(title)["chat_id"]
        for role, text in msgs:
            self.store.add_message(cid, role, text)
        return cid

    def test_search_matches_title_and_message_case_insensitive(self):
        a = self._chat("nginx 점검")
        b = self._chat("기타", ("user", "점검"), ("assistant", "이건 nginx 기본 HTML 입니다"))
        self._chat("무관", ("user", "hello"))
        r = self.store.search("NGINX")
        self.assertEqual([c["chat_id"] for c in r["conversations"]], [a])
        self.assertEqual([m["chat_id"] for m in r["messages"]], [b])
        self.assertEqual(r["messages"][0]["title"], "기타")
        self.assertIs(r["messages"][0]["archived"], False)

    def test_search_korean_substring(self):
        cid = self._chat("서버", ("assistant", "주 1회 재기동 시각을 정합니다"))
        self.assertEqual([m["chat_id"] for m in self.store.search("재기동")["messages"]], [cid])

    def test_search_escapes_like_wildcards(self):
        pct = self._chat("t", ("user", "할인 50% 쿠폰"))
        self._chat("t2", ("user", "할인 500원"))
        under = self._chat("t3", ("user", "a_b 변수"))
        self._chat("t4", ("user", "axb 변수"))
        bs = self._chat("t5", ("user", "경로 C:\\dir"))
        self.assertEqual([m["chat_id"] for m in self.store.search("50%")["messages"]], [pct])
        self.assertEqual([m["chat_id"] for m in self.store.search("a_b")["messages"]], [under])
        self.assertEqual([m["chat_id"] for m in self.store.search("\\")["messages"]], [bs])
        self.assertEqual(self.store.search("'\"")["messages"], [])

    def test_search_skips_streaming_and_tool_rows(self):
        cid = self._chat("t")
        self.store.add_message(cid, "assistant", "needle 스트리밍", status="streaming", platform_message_id="p1")
        self.store.add_message(cid, "tool", "needle 도구")
        self.store.add_message(cid, "system", "needle 시스템")
        self.assertEqual(self.store.search("needle")["messages"], [])

    def test_search_includes_archived_flag(self):
        cid = self._chat("보관됨 needle", ("user", "needle 본문"))
        self.store.update_conversation(cid, archived=True)
        r = self.store.search("needle")
        self.assertEqual(r["conversations"][0]["archived"], 1)
        self.assertIs(r["messages"][0]["archived"], True)

    def test_search_message_hits_carry_the_conversation_profile(self):
        pinned = self.store.create_conversation(profile="ops")["chat_id"]
        self.store.add_message(pinned, "user", "needle 프로필")
        default = self._chat("t", ("user", "needle 기본"))
        hits = {m["chat_id"]: m["profile"] for m in self.store.search("needle")["messages"]}
        self.assertEqual(hits, {pinned: "ops", default: None})

    def test_search_snippet_window(self):
        body = "".join(chr(ord("a") + i % 26) for i in range(200))
        body = body[:119] + "ZZZ" + body[122:]  # match starts at index 119 (120th char)
        cid = self._chat("t", ("user", body))
        snip = self.store.search("zzz")["messages"][0]["snippet"]
        self.assertEqual(snip, "…" + body[89:119] + "ZZZ" + body[122:182] + "…")
        cid2 = self._chat("t", ("user", "줄1\n줄2 needle\r\n줄3"))
        snip = self.store.search("needle")["messages"][0]["snippet"]
        self.assertEqual(snip, "줄1 줄2 needle  줄3")

    def test_search_newest_first_and_limit(self):
        a = self._chat("t", ("user", "needle 1"))
        b = self._chat("t", ("user", "needle 2"))
        r = self.store.search("needle")
        self.assertEqual([m["chat_id"] for m in r["messages"]], [b, a])
        self.assertEqual(len(self.store.search("needle", limit=1)["messages"]), 1)

    def _answering(self, chat_id):
        return {c["chat_id"]: c["answering"] for c in self.store.list_conversations()}[chat_id]

    def test_answering_streaming_assistant_true(self):
        cid = self.store.create_conversation()["chat_id"]
        self.assertFalse(self._answering(cid))
        self.store.add_message(cid, "user", "q")
        self.store.add_message(cid, "assistant", "부분", status="streaming", platform_message_id="p1")
        self.assertTrue(self._answering(cid))

    def test_answering_final_assistant_false(self):
        cid = self.store.create_conversation()["chat_id"]
        u = self.store.add_message(cid, "user", "q")
        self.store.set_dispatch_state(u["id"], "delivered")
        self.store.add_message(cid, "assistant", "답", status="streaming", platform_message_id="p1")
        self.store.update_message_by_platform_id("p1", "답 전체", "final")
        self.assertFalse(self._answering(cid))

    def test_answering_pending_and_delivered_user_true(self):
        cid = self.store.create_conversation()["chat_id"]
        u = self.store.add_message(cid, "user", "q")
        self.assertTrue(self._answering(cid))  # pending
        self.store.set_dispatch_state(u["id"], "delivered")
        self.assertTrue(self._answering(cid))

    def test_answering_failed_dispatch_false(self):
        cid = self.store.create_conversation()["chat_id"]
        u = self.store.add_message(cid, "user", "q")
        self.store.set_dispatch_state(u["id"], "failed")
        self.assertFalse(self._answering(cid))

    def test_answering_stale_streaming_row_false(self):
        cid = self.store.create_conversation()["chat_id"]
        a = self.store.add_message(cid, "assistant", "부분", status="streaming", platform_message_id="p1")
        self.assertTrue(self._answering(cid))
        self.store._db.execute("UPDATE messages SET updated_at = '2000-01-01T00:00:00.000000+09:00' WHERE id = ?",
                               (a["id"],))
        self.store._db.commit()
        self.assertFalse(self._answering(cid))

    def test_answering_ends_with_stop_line_before_any_reply(self):
        cid = self.store.create_conversation()["chat_id"]
        u = self.store.add_message(cid, "user", "q")
        self.store.set_dispatch_state(u["id"], "delivered")
        self.assertTrue(self._answering(cid))
        self.store.add_message(cid, "system", "답변 중단됨")  # stopped before any assistant text
        self.assertFalse(self._answering(cid))
        # a message queued before the stop and handed off after it starts a new turn
        q = self.store.add_message(cid, "user", "다음", queued=True)
        self.store.add_message(cid, "system", "답변 중단됨")
        self.assertTrue(self.store.claim_queued(q["id"]))
        self.assertTrue(self._answering(cid))
        # another system line is not a stop
        self.store.add_message(cid, "system", "다른 안내")
        self.assertTrue(self._answering(cid))

    def test_claim_queued_restamps_created_at_to_handoff(self):
        cid = self.store.create_conversation()["chat_id"]
        u = self.store.add_message(cid, "user", "첫 질문")
        q = self.store.add_message(cid, "user", "다음 질문", queued=True)
        t = self.store.add_message(cid, "tool", "terminal ls")
        a = self.store.add_message(cid, "assistant", "첫 답")
        self.assertTrue(self.store.claim_queued(q["id"]))
        claimed = self.store.get_message(q["id"])
        self.assertEqual(claimed["created_at"], claimed["updated_at"])
        self.assertGreater(claimed["created_at"], a["created_at"])
        # the handed-off message now sorts after the replies to the turn it waited behind
        self.assertEqual([m["id"] for m in self.store.list_messages(cid)], [u["id"], t["id"], a["id"], q["id"]])
        # a second claim does nothing (and does not restamp)
        self.assertFalse(self.store.claim_queued(q["id"]))
        self.assertEqual(self.store.get_message(q["id"])["created_at"], claimed["created_at"])

    def test_answering_ignores_tool_rows_and_stale_user_message(self):
        cid = self.store.create_conversation()["chat_id"]
        u = self.store.add_message(cid, "user", "q")
        self.store.add_message(cid, "tool", "ls")
        self.assertTrue(self._answering(cid))
        self.store._db.execute("UPDATE messages SET created_at = '2000-01-01T00:00:00.000000+09:00' WHERE id = ?",
                               (u["id"],))
        self.store._db.commit()
        self.assertFalse(self._answering(cid))

    def test_first_user_message_sets_title(self):
        c = self.store.create_conversation()
        text = "NAS 연결이 끊기는 원인을 확인해 줘. 로그도 같이 봐 줘"
        self.store.add_message(c["chat_id"], "user", text)
        self.assertEqual(self.store.get_conversation(c["chat_id"])["title"], text[:40])

    def test_client_msg_id_dedup(self):
        c = self.store.create_conversation()
        m1 = self.store.add_message(c["chat_id"], "user", "hi", client_msg_id="x1")
        m2 = self.store.add_message(c["chat_id"], "user", "hi", client_msg_id="x1")
        self.assertEqual(m1["id"], m2["id"])
        self.assertTrue(m1["id"].startswith("m_"))
        self.assertEqual(len(self.store.list_messages(c["chat_id"])), 1)

    def test_update_by_platform_id_streaming_to_final(self):
        c = self.store.create_conversation()
        m = self.store.add_message(
            c["chat_id"], "assistant", "부분", status="streaming", platform_message_id="p1"
        )
        u = self.store.update_message_by_platform_id("p1", "전체 답변", "final")
        self.assertEqual(u["status"], "final")
        self.assertEqual(u["content"], "전체 답변")
        self.assertGreater(u["updated_at"], m["updated_at"])
        self.assertIsNone(self.store.update_message_by_platform_id("nope", "x", "final"))

    def test_list_messages_since(self):
        c = self.store.create_conversation()
        cid = c["chat_id"]
        m1 = self.store.add_message(cid, "user", "1")
        m2 = self.store.add_message(cid, "assistant", "2", status="streaming", platform_message_id="p2")
        m3 = self.store.add_message(cid, "user", "3")
        self.assertEqual(
            [m["id"] for m in self.store.list_messages(cid, since=m2["updated_at"])], [m3["id"]]
        )
        self.store.update_message_by_platform_id("p2", "2!", "final")
        got = self.store.list_messages(cid, since=m2["updated_at"])
        self.assertEqual([m["id"] for m in got], [m3["id"], m2["id"]])  # updated_at order
        self.assertEqual(len(self.store.list_messages(cid)), 3)
        self.assertEqual([m["id"] for m in self.store.list_messages(cid, before=m3["created_at"])],
                         [m1["id"], m2["id"]])

    def test_list_messages_since_paginates_by_updated_at(self):
        c = self.store.create_conversation()
        cid = c["chat_id"]
        first = self.store.add_message(cid, "assistant", "0", status="streaming", platform_message_id="p0")
        others = [self.store.add_message(cid, "user", str(i)) for i in range(1, 7)]
        self.store.update_message_by_platform_id("p0", "0!", "final")  # newest updated_at
        expected = [m["id"] for m in others] + [first["id"]]  # updated_at order
        seen, cursor = [], ""
        while True:
            page = self.store.list_messages(cid, since=cursor, limit=3)
            seen += [m["id"] for m in page]
            if len(page) < 3:
                break
            cursor = page[-1]["updated_at"]
        self.assertEqual(seen, expected)  # exact order: no misses, no duplicates

    def test_last_message_preview_skips_tool_system_and_streaming(self):
        chat = self.store.create_conversation()["chat_id"]
        self.store.add_message(chat, "user", "질문")
        answer = self.store.add_message(chat, "assistant", "답")
        self.store.add_message(chat, "tool", "🔧 ls")
        self.store.add_message(chat, "system", "⚠️ fallback")
        self.store.add_message(chat, "assistant", "쓰는 중", status="streaming")
        conv = self.store.list_conversations()[0]
        self.assertEqual(conv["last_message"], "답")
        self.assertEqual(conv["last_message_at"], answer["created_at"])

    def test_finalize_streaming_sweeps_stale_rows(self):
        chat = self.store.create_conversation()["chat_id"]
        s = self.store.add_message(chat, "assistant", "부분", status="streaming", platform_message_id="p1")
        done = self.store.add_message(chat, "assistant", "끝", platform_message_id="p2")
        swept = self.store.finalize_streaming()
        self.assertEqual([m["id"] for m in swept], [s["id"]])
        rows = {m["id"]: m for m in self.store.list_messages(chat)}
        self.assertEqual(rows[s["id"]]["status"], "final")
        self.assertGreater(rows[s["id"]]["updated_at"], s["updated_at"])
        self.assertEqual(rows[done["id"]]["updated_at"], done["updated_at"])
        self.assertEqual(self.store.finalize_streaming(), [])

    def test_fail_stuck_dispatches(self):
        chat = self.store.create_conversation()["chat_id"]
        stuck = self.store.add_message(chat, "user", "멈춤", client_msg_id="k1")
        done = self.store.add_message(chat, "user", "전달됨", client_msg_id="k2")
        self.store.set_dispatch_state(done["id"], "delivered")
        reply = self.store.add_message(chat, "assistant", "답")
        swept = self.store.fail_stuck_dispatches()
        self.assertEqual([m["id"] for m in swept], [stuck["id"]])
        self.assertEqual(swept[0]["dispatch_state"], "failed")
        self.assertGreater(swept[0]["updated_at"], stuck["updated_at"])
        rows = {m["id"]: m for m in self.store.list_messages(chat)}
        self.assertEqual(rows[done["id"]]["dispatch_state"], "delivered")
        self.assertEqual(rows[done["id"]]["updated_at"], self.store.get_message(done["id"])["updated_at"])
        self.assertIsNone(rows[reply["id"]]["dispatch_state"])
        self.assertEqual(self.store.fail_stuck_dispatches(), [])

    def test_add_message_touch_false_keeps_last_active(self):
        chat = self.store.create_conversation()["chat_id"]
        before = self.store.get_conversation(chat)["last_active_at"]
        self.store.add_message(chat, "system", "조용히", touch=False)
        self.assertEqual(self.store.get_conversation(chat)["last_active_at"], before)
        self.store.add_message(chat, "system", "시끄럽게")
        self.assertGreater(self.store.get_conversation(chat)["last_active_at"], before)

    def test_failed_dispatch_can_be_claimed_once(self):
        chat = self.store.create_conversation()["chat_id"]
        m = self.store.add_message(chat, "user", "hi", client_msg_id="k")
        self.assertEqual(m["dispatch_state"], "pending")
        self.assertFalse(self.store.claim_failed_dispatch(m["id"]))  # pending/in-flight: not re-dispatchable
        self.assertEqual(self.store.set_dispatch_state(m["id"], "failed")["dispatch_state"], "failed")
        self.assertTrue(self.store.claim_failed_dispatch(m["id"]))
        self.assertFalse(self.store.claim_failed_dispatch(m["id"]))
        self.store.set_dispatch_state(m["id"], "delivered")
        self.assertFalse(self.store.claim_failed_dispatch(m["id"]))

    def test_claim_failed_dispatch_restamps_created_at(self):
        chat = self.store.create_conversation()["chat_id"]
        m = self.store.add_message(chat, "user", "다시", client_msg_id="k")
        self.store.set_dispatch_state(m["id"], "failed")
        a = self.store.add_message(chat, "assistant", "먼저 온 답")
        self.assertTrue(self.store.claim_failed_dispatch(m["id"]))
        claimed = self.store.get_message(m["id"])
        self.assertEqual(claimed["created_at"], claimed["updated_at"])
        self.assertGreater(claimed["created_at"], a["created_at"])
        self.assertEqual([x["id"] for x in self.store.list_messages(chat)], [a["id"], m["id"]])

    def test_archived_hidden(self):
        a = self.store.create_conversation("a")
        self.store.create_conversation("b")
        self.assertEqual(self.store.update_conversation(a["chat_id"], archived=1)["archived"], 1)
        self.assertEqual(len(self.store.list_conversations()), 1)
        self.assertEqual(len(self.store.list_conversations(include_archived=True)), 2)

    def test_pinned_conversations_come_first(self):
        a, b, c, d = (self.store.create_conversation(t)["chat_id"] for t in "abcd")
        self.store.update_conversation(b, pinned=True)
        self.store.update_conversation(c, pinned=True)  # pinned later: ahead of b
        got = self.store.list_conversations()
        self.assertEqual([x["chat_id"] for x in got], [c, b, d, a])
        self.assertEqual([x["pinned"] for x in got], [True, True, False, False])
        self.store.update_conversation(b, pinned=False)
        self.assertEqual([x["chat_id"] for x in self.store.list_conversations()], [c, d, b, a])

    def test_archiving_unpins(self):
        a = self.store.create_conversation("a")["chat_id"]
        self.assertTrue(self.store.update_conversation(a, pinned=True)["pinned"])
        conv = self.store.update_conversation(a, archived=True)
        self.assertEqual((conv["archived"], conv["pinned"]), (1, False))
        self.assertFalse(self.store.update_conversation(a, pinned=True)["pinned"])  # archived: not pinnable

    def test_archived_only_lists_archived(self):
        a = self.store.create_conversation("a")["chat_id"]
        self.store.create_conversation("b")
        self.store.update_conversation(a, archived=True)
        self.assertEqual([x["chat_id"] for x in self.store.list_conversations(archived_only=True)], [a])

    def test_archived_count(self):
        a = self.store.create_conversation("a")["chat_id"]
        self.store.create_conversation("b")
        self.assertEqual(self.store.archived_count(), 0)
        self.store.update_conversation(a, archived=True)
        self.assertEqual(self.store.archived_count(), 1)

    def test_user_message_unarchives(self):
        a = self.store.create_conversation("a")["chat_id"]
        self.store.update_conversation(a, archived=True)
        self.store.add_message(a, "assistant", "hi")
        self.assertEqual(self.store.get_conversation(a)["archived"], 1)
        self.store.add_message(a, "user", "back")
        self.assertEqual(self.store.get_conversation(a)["archived"], 0)

    def test_delete_conversation_removes_messages_and_prompts(self):
        a = self.store.create_conversation("a")["chat_id"]
        other = self.store.create_conversation("o")["chat_id"]
        self.store.add_message(a, "user", "q")
        self.store.add_message(other, "user", "keep")
        prompt = self.store.add_prompt("approval", a, {"command": "rm"})
        item = self.store.add_inbox_item("approval", "t", "b", chat_id=a, prompt_id=prompt["id"])
        self.assertTrue(self.store.delete_conversation(a))
        self.assertIsNone(self.store.get_conversation(a))
        self.assertEqual(self.store.list_messages(a), [])
        self.assertIsNone(self.store.get_prompt(prompt["id"]))
        self.assertIsNone(self.store.get_inbox_item(item["id"])["chat_id"])
        self.assertEqual(len(self.store.list_messages(other)), 1)

    def test_delete_unknown_returns_false(self):
        self.assertFalse(self.store.delete_conversation("c_missing"))

    def test_delete_conversation_with_foreign_keys_enforced(self):
        # Children go first, so the delete also holds when SQLite enforces messages -> conversations.
        a = self.store.create_conversation("a")["chat_id"]
        self.store.add_message(a, "user", "q")
        self.store._db.execute("PRAGMA foreign_keys = ON")
        self.assertTrue(self.store.delete_conversation(a))
        self.assertIsNone(self.store.get_conversation(a))
        self.assertEqual(self.store.list_messages(a), [])

    def test_add_message_refuses_unknown_conversation(self):
        self.assertIsNone(self.store.add_message("c_missing", "assistant", "orphan"))
        a = self.store.create_conversation("a")["chat_id"]
        self.store.delete_conversation(a)
        self.assertIsNone(self.store.add_message(a, "user", "late", client_msg_id="cm1"))
        self.assertIsNone(self.store.get_message_by_client_msg_id("cm1"))
        count = self.store._db.execute("SELECT COUNT(*) AS n FROM messages").fetchone()["n"]
        self.assertEqual(count, 0)

    def test_open_prompts_lists_only_open_of_that_chat(self):
        a = self.store.create_conversation("a")["chat_id"]
        other = self.store.create_conversation("o")["chat_id"]
        p1 = self.store.add_prompt("approval", a, {})
        p2 = self.store.add_prompt("clarify", a, {})
        self.store.add_prompt("approval", other, {})
        self.store.close_prompt(p1["id"], "answered", "once")
        self.assertEqual([p["id"] for p in self.store.open_prompts(a)], [p2["id"]])

    def test_pinned_at_migration(self):
        import sqlite3
        path = pathlib.Path(self._tmp.name) / "old.db"
        db = sqlite3.connect(path)
        db.executescript(
            "CREATE TABLE conversations (chat_id TEXT PRIMARY KEY, title TEXT, summary TEXT,"
            " created_at TEXT NOT NULL, last_active_at TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0);"
            "INSERT INTO conversations VALUES ('c1', 't', NULL, 'x', 'x', 0);")
        db.commit()
        db.close()
        store = Store(path)
        self.addCleanup(store.close)
        self.assertFalse(store.get_conversation("c1")["pinned"])

    def _titled(self, title):
        return self.store.create_conversation(title)["chat_id"]

    def _backdate(self, chat_id, days):
        old = (datetime.now().astimezone() - timedelta(days=days)).isoformat(timespec="microseconds")
        self.store._db.execute("UPDATE conversations SET last_active_at = ? WHERE chat_id = ?", (old, chat_id))
        self.store._db.commit()

    def test_route_candidates_filters_and_orders(self):
        recent = self._titled("최근")
        old = self._titled("오래됨")
        self._backdate(old, 35)
        archived = self._titled("보관")
        self.store.update_conversation(archived, archived=1)
        self.store.create_conversation()  # no title: empty conversation
        got = self.store.route_candidates()
        self.assertEqual([c["chat_id"] for c in got], [recent])
        self.assertEqual(set(got[0]), {"chat_id", "title", "summary", "last_active_at", "profile"})

    def test_route_candidates_limit(self):
        ids = [self._titled(f"t{i}") for i in range(25)]
        got = self.store.route_candidates()
        self.assertEqual(len(got), 20)
        self.assertEqual(got[0]["chat_id"], ids[-1])

    def test_messages_since_summary_counts_final_dialogue_only(self):
        chat = self._titled("t")
        add = self.store.add_message
        add(chat, "user", "u1")
        add(chat, "user", "u2")
        add(chat, "assistant", "a1")
        add(chat, "assistant", "a2")
        add(chat, "assistant", "partial", status="streaming")
        add(chat, "tool", "tool out")
        self.assertEqual(self.store.messages_since_summary(chat), 4)
        self.assertEqual(self.store.set_summary(chat, "요약")["summary"], "요약")
        self.assertEqual(self.store.messages_since_summary(chat), 0)
        add(chat, "user", "u3")
        self.assertEqual(self.store.messages_since_summary(chat), 1)

    def test_recent_dialogue_tail_ascending(self):
        chat = self._titled("t")
        for i in range(15):
            self.store.add_message(chat, "user" if i % 2 == 0 else "assistant", f"m{i}")
        self.store.add_message(chat, "tool", "tool out")
        self.store.add_message(chat, "assistant", "partial", status="streaming")
        got = self.store.recent_dialogue(chat, limit=12)
        self.assertEqual([m["content"] for m in got], [f"m{i}" for i in range(3, 15)])
        self.assertEqual(set(got[0]), {"role", "content"})

    def test_summarized_at_migration(self):
        path = pathlib.Path(self._tmp.name) / "old.db"
        db = sqlite3.connect(str(path))
        db.executescript(
            "CREATE TABLE conversations (chat_id TEXT PRIMARY KEY, title TEXT, summary TEXT,"
            " created_at TEXT NOT NULL, last_active_at TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0);"
            "INSERT INTO conversations VALUES ('c_old', 't', NULL, 'x', 'x', 0);")
        db.commit()
        db.close()
        store = Store(path)
        self.addCleanup(store.close)
        self.assertEqual(store.set_summary("c_old", "s")["summary"], "s")
        self.assertIsNotNone(store.get_conversation("c_old")["summarized_at"])

    def test_route_candidate_stored_on_message(self):
        c = self.store.create_conversation()["chat_id"]
        routed = self.store.add_message(c, "user", "a", client_msg_id="k1",
                                        route_candidate={"chat_id": "c_x", "title": "t", "confidence": 0.9})
        plain = self.store.add_message(c, "user", "b", client_msg_id="k2")
        self.assertEqual(self.store.route_candidate(routed), {"chat_id": "c_x", "title": "t", "confidence": 0.9})
        self.assertIsNone(self.store.route_candidate(plain))

    def test_route_candidate_migration(self):
        path = pathlib.Path(self._tmp.name) / "old_msgs.db"
        db = sqlite3.connect(str(path))
        db.executescript(
            "CREATE TABLE conversations (chat_id TEXT PRIMARY KEY, title TEXT, summary TEXT,"
            " created_at TEXT NOT NULL, last_active_at TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0,"
            " summarized_at TEXT);"
            "CREATE TABLE messages (id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, role TEXT NOT NULL,"
            " content TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'final', created_at TEXT NOT NULL,"
            " updated_at TEXT NOT NULL, platform_message_id TEXT, client_msg_id TEXT UNIQUE, dispatch_state TEXT);"
            "INSERT INTO conversations VALUES ('c_old', 't', NULL, 'x', 'x', 0, NULL);"
            "INSERT INTO messages VALUES ('m_old', 'c_old', 'user', 'hi', 'final', 'x', 'x', NULL, 'k_old', NULL);")
        db.commit()
        db.close()
        store = Store(path)
        self.addCleanup(store.close)
        old = store.get_message("m_old")
        self.assertIsNone(store.route_candidate(old))
        new = store.add_message("c_old", "user", "again", client_msg_id="k_new",
                                route_candidate={"chat_id": "c_old", "title": "t", "confidence": 0.8})
        self.assertEqual(store.route_candidate(store.get_message(new["id"]))["chat_id"], "c_old")
        # profile_route (M13) is added by the same migration pass: old rows read None, new ones round-trip.
        self.assertIsNone(old["profile_route"])
        auto = store.add_message("c_old", "user", "p", client_msg_id="k_p", profile_route="auto")
        self.assertEqual(store.get_message_by_client_msg_id("k_p")["profile_route"], "auto")
        self.assertIsNone(new["profile_route"])
        self.assertEqual(auto["profile_route"], "auto")

    def test_inbox_add_list_unread(self):
        a = self.store.add_inbox_item("job", "A", "a")
        b = self.store.add_inbox_item("job", "B", "b", source_job="j1")
        c = self.store.add_inbox_item("job", "C", "c", chat_id="c_x")
        self.store.mark_inbox_read(b["id"])
        self.assertEqual(self.store.unread_count(), 2)
        unread = self.store.list_inbox(unread_only=True)
        self.assertEqual([i["id"] for i in unread], [c["id"], a["id"]])
        self.assertIsNone(unread[0]["prompt"])
        self.assertEqual(len(self.store.list_inbox()), 3)
        self.assertIsNotNone(self.store.get_inbox_item(b["id"])["read_at"])
        self.assertIsNone(self.store.mark_inbox_read("nope"))

    def test_inbox_read_unread_and_delete(self):
        a = self.store.add_inbox_item("cron", "A", "a")
        b = self.store.add_inbox_item("cron", "B", "b")
        self.store.mark_inbox_read(a["id"])
        first = self.store.get_inbox_item(a["id"])["read_at"]
        known, changed, unknown, read_at = self.store.set_inbox_read([b["id"], "i_nope", a["id"]], True)
        self.assertEqual((known, changed, unknown), ([b["id"], a["id"]], [b["id"]], ["i_nope"]))
        self.assertEqual(self.store.get_inbox_item(b["id"])["read_at"], read_at)
        self.assertEqual(self.store.get_inbox_item(a["id"])["read_at"], first)  # an earlier read time is kept
        self.assertEqual(self.store.unread_count(), 0)
        known, changed, unknown, read_at = self.store.set_inbox_read([a["id"]], False)
        self.assertEqual((known, changed, unknown, read_at), ([a["id"]], [a["id"]], [], None))
        self.assertEqual(self.store.set_inbox_read([a["id"]], False)[1], [])  # already unread: no change
        self.assertIsNone(self.store.mark_inbox_unread(b["id"])["read_at"])
        self.assertEqual(self.store.unread_count(), 2)
        self.assertIsNone(self.store.mark_inbox_unread("i_nope"))
        self.assertEqual(self.store.delete_inbox_items([a["id"], "i_nope"]), ([a["id"]], [], ["i_nope"]))
        self.assertIsNone(self.store.get_inbox_item(a["id"]))
        self.assertEqual(self.store.unread_count(), 1)

    def test_inbox_delete_keeps_open_prompt_cards_and_references(self):
        chat = self.store.create_conversation("c")["chat_id"]
        open_p = self.store.add_prompt("approval", chat, {"command": "rm"})
        done_p = self.store.add_prompt("clarify", chat, {"question": "q"})
        card = self.store.add_message(chat, "system", "card", prompt_id=done_p["id"])
        self.store.close_prompt(done_p["id"], "answered", "yes")
        waiting = self.store.add_inbox_item("approval", "승인", "b", chat_id=chat, prompt_id=open_p["id"])
        answered = self.store.add_inbox_item("clarify", "질문", "q", chat_id=chat, prompt_id=done_p["id"])
        deleted, skipped, unknown = self.store.delete_inbox_items([waiting["id"], answered["id"]])
        self.assertEqual((deleted, skipped, unknown), ([answered["id"]], [waiting["id"]], []))
        self.assertIsNotNone(self.store.get_inbox_item(waiting["id"]))
        # Only the inbox row goes: the conversation, its card message and the prompt stay.
        self.assertIsNotNone(self.store.get_conversation(chat))
        self.assertIsNotNone(self.store.get_message(card["id"]))
        self.assertEqual(self.store.get_prompt(done_p["id"])["state"], "answered")
        # Once answered, the waiting card can be deleted too; closing a prompt with no inbox row is harmless.
        self.store.close_prompt(open_p["id"], "answered", "once")
        self.assertEqual(self.store.delete_inbox_items([waiting["id"]])[0], [waiting["id"]])
        self.assertIsNone(self.store.close_prompt(open_p["id"], "answered", "x"))
        self.assertTrue(self.store.delete_conversation(chat))

    def test_open_prompt_items_survive_limit(self):
        p = self.store.add_prompt("approval", "c_x", {"command": "rm"})
        item = self.store.add_inbox_item("approval", "승인", "b", prompt_id=p["id"])
        for i in range(105):
            self.store.add_inbox_item("job", f"n{i}", "x")
        items = self.store.list_inbox(limit=100)
        self.assertEqual(len(items), 101)
        found = [i for i in items if i["id"] == item["id"]]
        self.assertEqual(len(found), 1)
        self.assertEqual(found[0]["prompt"]["state"], "open")
        stamps = [i["created_at"] for i in items]
        self.assertEqual(stamps, sorted(stamps, reverse=True))

    def test_close_prompt_once(self):
        p = self.store.add_prompt("clarify", "c_x", {"question": "q"})
        item = self.store.add_inbox_item("clarify", "t", "b", prompt_id=p["id"])
        closed = self.store.close_prompt(p["id"], "answered", "once")
        self.assertEqual(closed["state"], "answered")
        self.assertEqual(closed["answer"], "once")
        self.assertIsNotNone(closed["resolved_at"])
        self.assertIsNotNone(self.store.get_inbox_item(item["id"])["resolved_at"])
        self.assertIsNone(self.store.close_prompt(p["id"], "answered", "twice"))
        self.assertEqual(self.store.get_prompt(p["id"])["answer"], "once")
        self.assertIsNone(self.store.close_prompt("nope", "answered"))

    def test_expire_open_prompts(self):
        a = self.store.add_prompt("approval", "c_x", {"command": "rm"})
        b = self.store.add_prompt("clarify", "c_x", {"question": "q"})
        done = self.store.add_prompt("clarify", "c_x", {"question": "q2"})
        self.store.close_prompt(done["id"], "answered", "예")
        item = self.store.add_inbox_item("approval", "t", "b", prompt_id=a["id"])
        expired = self.store.expire_open_prompts()
        self.assertEqual(sorted(p["id"] for p in expired), sorted([a["id"], b["id"]]))
        self.assertTrue(all(p["state"] == "expired" and p["resolved_at"] and p["answer"] is None for p in expired))
        self.assertEqual(self.store.get_prompt(done["id"])["state"], "answered")
        self.assertEqual(self.store.get_prompt(a["id"])["state"], "expired")
        self.assertIsNotNone(self.store.get_inbox_item(item["id"])["resolved_at"])
        self.assertEqual(self.store.expire_open_prompts(), [])

    def test_prompt_lookup_by_message_and_clarify(self):
        p = self.store.add_prompt("clarify", "c_x", {"question": "q"}, session_key="s1",
                                  clarify_id="cl1", message_id="m1")
        self.assertEqual(self.store.get_prompt_by_message_id("m1")["id"], p["id"])
        self.assertEqual(self.store.get_prompt_by_clarify_id("cl1")["id"], p["id"])
        self.assertEqual(self.store.get_prompt(p["id"])["session_key"], "s1")
        self.assertIsNone(self.store.get_prompt_by_message_id("zz"))
        self.assertIsNone(self.store.get_prompt_by_clarify_id("zz"))

    def test_pending_context_pops_once(self):
        c = self.store.create_conversation()["chat_id"]
        self.assertIsNone(self.store.pop_pending_context(c))
        self.store.set_pending_context(c, "맥락")
        self.assertEqual(self.store.pop_pending_context(c), "맥락")
        self.assertIsNone(self.store.pop_pending_context(c))

    def test_public_prompt_hides_internal_keys(self):
        p = self.store.add_prompt("approval", "c_x", {"command": "ls", "한글": "값"},
                                  session_key="s", clarify_id="cl", message_id="m")
        pub = public_prompt(self.store.get_prompt(p["id"]))
        self.assertEqual(set(pub), {"id", "kind", "chat_id", "state", "answer", "created_at",
                                    "resolved_at", "payload"})
        self.assertEqual(pub["payload"], {"command": "ls", "한글": "값"})
        self.assertNotIn("payload_json", self.store.get_prompt(p["id"]))

    def test_add_message_prompt_id(self):
        c = self.store.create_conversation()["chat_id"]
        m = self.store.add_message(c, "assistant", "승인 필요", prompt_id="p_1")
        self.assertEqual(self.store.get_message(m["id"])["prompt_id"], "p_1")
        self.assertIsNone(self.store.add_message(c, "user", "x")["prompt_id"])

    def test_m3_migration(self):
        path = pathlib.Path(self._tmp.name) / "m2.db"
        db = sqlite3.connect(str(path))
        db.executescript(
            "CREATE TABLE conversations (chat_id TEXT PRIMARY KEY, title TEXT, summary TEXT,"
            " created_at TEXT NOT NULL, last_active_at TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0,"
            " summarized_at TEXT);"
            "CREATE TABLE messages (id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, role TEXT NOT NULL,"
            " content TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'final', created_at TEXT NOT NULL,"
            " updated_at TEXT NOT NULL, platform_message_id TEXT, client_msg_id TEXT UNIQUE,"
            " dispatch_state TEXT, route_candidate TEXT);"
            "INSERT INTO conversations VALUES ('c_old', 't', NULL, 'x', 'x', 0, NULL);"
            "INSERT INTO messages VALUES ('m_old', 'c_old', 'user', 'hi', 'final', 'x', 'x', NULL, 'k_old', NULL, NULL);")
        db.commit()
        db.close()
        store = Store(path)
        self.addCleanup(store.close)
        self.assertIsNone(store.get_message("m_old")["prompt_id"])
        store.set_pending_context("c_old", "ctx")
        self.assertEqual(store.pop_pending_context("c_old"), "ctx")
        p = store.add_prompt("approval", "c_old", {"a": 1})
        store.add_inbox_item("approval", "t", "b", prompt_id=p["id"])
        m = store.add_message("c_old", "assistant", "x", prompt_id=p["id"])
        self.assertEqual(m["prompt_id"], p["id"])
        self.assertEqual(store.list_inbox()[0]["prompt"]["state"], "open")
        self.assertEqual(store.close_prompt(p["id"], "denied")["state"], "denied")

    def _att(self, name="a.txt"):
        return self.store.add_attachment("file", name, "text/plain", 3, f"/cache/{name}")

    def test_attachments_link_once_all_or_nothing(self):
        chat = self.store.create_conversation()["chat_id"]
        a, b = self._att("a.txt"), self._att("b.txt")
        self.assertIsNone(a["message_id"])
        m1 = self.store.add_message(chat, "user", "one", attachment_ids=[a["id"]])
        self.assertEqual([x["id"] for x in m1["attachments"]], [a["id"]])
        self.assertNotIn("path", m1["attachments"][0])
        self.assertEqual(self.store.attachments_for(m1["id"])[0]["path"], "/cache/a.txt")
        with self.assertRaises(ValueError):  # a is used, so nothing is stored or linked
            self.store.add_message(chat, "user", "two", attachment_ids=[b["id"], a["id"]])
        self.assertEqual(len(self.store.list_messages(chat)), 1)
        self.assertIsNone(self.store.get_attachment(b["id"])["message_id"])
        # Repeated ids and more than MAX_ATTACHMENTS are refused the same way; b stays usable until it is linked.
        for ids in ([b["id"], b["id"]], [self._att()["id"] for _ in range(11)]):
            with self.assertRaises(ValueError):
                self.store.add_message(chat, "user", "two", attachment_ids=ids)
        m2 = self.store.add_message(chat, "user", "two", attachment_ids=[b["id"]])
        self.assertEqual([x["id"] for x in m2["attachments"]], [b["id"]])
        with self.assertRaises(ValueError):
            self.store.add_message(chat, "user", "three", attachment_ids=[b["id"]])
        self.assertEqual(len(self.store.list_messages(chat)), 2)

    def test_retried_client_msg_id_does_not_relink(self):
        chat = self.store.create_conversation()["chat_id"]
        a, b = self._att("a.txt"), self._att("b.txt")
        m = self.store.add_message(chat, "user", "x", client_msg_id="k", attachment_ids=[a["id"]])
        again = self.store.add_message(chat, "user", "x", client_msg_id="k", attachment_ids=[b["id"]])
        self.assertEqual(again["id"], m["id"])
        self.assertIsNone(self.store.get_attachment(b["id"])["message_id"])

    def test_attachment_copy_is_private_and_removed_with_its_row(self):
        chat = self.store.create_conversation()["chat_id"]
        a = self.store.add_attachment("file", "a.txt", "text/plain", 3, "/cache/a.txt", data=b"abc")
        path = self.store.attachment_file(a["id"])
        self.assertEqual(path.parent, pathlib.Path(self._tmp.name) / "attachments")
        self.assertEqual(path.read_bytes(), b"abc")
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
        q = self.store.add_message(chat, "user", "q", queued=True, attachment_ids=[a["id"]])
        self.assertTrue(self.store.cancel_queued(q["id"]))
        self.assertFalse(path.exists())
        b = self.store.add_attachment("file", "b.txt", "text/plain", 3, "/cache/b.txt", data=b"bcd")
        self.store.add_message(chat, "user", "x", attachment_ids=[b["id"]])
        self.assertTrue(self.store.delete_conversation(chat))
        self.assertFalse(self.store.attachment_file(b["id"]).exists())

    def test_purge_orphans_removes_copies_and_strays(self):
        import os
        old = self.store.add_attachment("file", "o.txt", "text/plain", 1, "/cache/o.txt", data=b"o")
        fresh = self.store.add_attachment("file", "f.txt", "text/plain", 1, "/cache/f.txt", data=b"f")
        stray = self.store.attachments_dir / "a_stray"
        stray.write_bytes(b"s")
        long_ago = datetime.now().astimezone() - timedelta(hours=30)
        os.utime(stray, (long_ago.timestamp(), long_ago.timestamp()))
        self.store._db.execute("UPDATE attachments SET created_at = ? WHERE id = ?",
                               (long_ago.isoformat(timespec="microseconds"), old["id"]))
        self.store._db.commit()
        self.assertEqual(self.store.purge_orphan_attachments(older_than_hours=24), 1)
        self.assertFalse(self.store.attachment_file(old["id"]).exists())
        self.assertFalse(stray.exists())
        self.assertTrue(self.store.attachment_file(fresh["id"]).exists())

    def test_move_attachments_titles_untitled_target_and_drops_queued_source(self):
        chat = self.store.create_conversation()["chat_id"]
        a = self._att("보고서.pdf")
        q = self.store.add_message(chat, "user", "", queued=True, attachment_ids=[a["id"]])
        target_chat = self.store.create_conversation()["chat_id"]
        t = self.store.add_message(target_chat, "user", "")
        self.assertIsNone(self.store.get_conversation(target_chat)["title"])
        self.assertTrue(self.store.move_attachments(q["id"], t["id"], drop_queued_source=True))
        self.assertIsNone(self.store.get_message(q["id"]))
        self.assertEqual(self.store.get_attachment(a["id"])["message_id"], t["id"])  # the moved row stays
        self.assertEqual(self.store.get_conversation(target_chat)["title"], "보고서.pdf")
        # a source already handed off is left alone
        d = self.store.add_message(chat, "user", "보냄")
        self.assertFalse(self.store.move_attachments(d["id"], t["id"], drop_queued_source=True))
        self.assertIsNotNone(self.store.get_message(d["id"]))

    def test_retry_claim_can_queue(self):
        chat = self.store.create_conversation()["chat_id"]
        m = self.store.add_message(chat, "user", "x")
        self.store.set_dispatch_state(m["id"], "failed")
        self.assertTrue(self.store.claim_failed_dispatch(m["id"], queued=True))
        self.assertEqual(self.store.get_message(m["id"])["dispatch_state"], "queued")
        self.assertFalse(self.store.claim_failed_dispatch(m["id"]))

    def test_purge_orphans(self):
        chat = self.store.create_conversation()["chat_id"]
        old, fresh, linked = self._att("old"), self._att("fresh"), self._att("linked")
        self.store.add_message(chat, "user", "x", attachment_ids=[linked["id"]])
        long_ago = (datetime.now().astimezone() - timedelta(hours=30)).isoformat(timespec="microseconds")
        self.store._db.execute("UPDATE attachments SET created_at = ? WHERE id IN (?, ?)",
                               (long_ago, old["id"], linked["id"]))
        self.store._db.commit()
        self.assertEqual(self.store.purge_orphan_attachments(older_than_hours=24), 1)
        self.assertIsNone(self.store.get_attachment(old["id"]))
        self.assertIsNotNone(self.store.get_attachment(fresh["id"]))
        self.assertIsNotNone(self.store.get_attachment(linked["id"]))  # old but sent: kept

    def test_delete_conversation_and_cancel_queued_remove_attachment_rows(self):
        chat = self.store.create_conversation()["chat_id"]
        a, b = self._att("a"), self._att("b")
        q = self.store.add_message(chat, "user", "q", queued=True, attachment_ids=[a["id"]])
        self.assertTrue(self.store.cancel_queued(q["id"]))
        self.assertIsNone(self.store.get_attachment(a["id"]))
        self.store.add_message(chat, "user", "x", attachment_ids=[b["id"]])
        self.assertTrue(self.store.delete_conversation(chat))
        self.assertIsNone(self.store.get_attachment(b["id"]))

    def test_attachment_table_migrates_into_existing_db(self):
        path = pathlib.Path(self._tmp.name) / "old.db"
        db = sqlite3.connect(str(path))
        db.executescript("CREATE TABLE conversations (chat_id TEXT PRIMARY KEY, title TEXT, summary TEXT,"
                         " created_at TEXT NOT NULL, last_active_at TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0);")
        db.commit()
        db.close()
        store = Store(path)
        self.addCleanup(store.close)
        self.assertEqual(store.add_attachment("file", "a", "text/plain", 1, "/p")["kind"], "file")


    def test_conversation_profile_round_trips_and_migrates(self):
        plain = self.store.create_conversation("기본")
        pinned = self.store.create_conversation("support 대화", profile="support")
        self.assertIsNone(plain["profile"])
        self.assertEqual(pinned["profile"], "support")
        listed = {c["chat_id"]: c["profile"] for c in self.store.list_conversations()}
        self.assertEqual(listed, {plain["chat_id"]: None, pinned["chat_id"]: "support"})
        found = self.store.search("support")["conversations"]  # title hits
        self.assertEqual([(c["chat_id"], c["profile"]) for c in found], [(pinned["chat_id"], "support")])
        path = pathlib.Path(self._tmp.name) / "old.db"
        db = sqlite3.connect(str(path))
        db.executescript(
            "CREATE TABLE conversations (chat_id TEXT PRIMARY KEY, title TEXT, summary TEXT,"
            " created_at TEXT NOT NULL, last_active_at TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0);"
            "INSERT INTO conversations VALUES ('c1', 't', NULL, 'x', 'x', 0);")
        db.commit()
        db.close()
        store = Store(path)
        self.addCleanup(store.close)
        self.assertIsNone(store.get_conversation("c1")["profile"])  # existing rows stay on the default profile

    def test_dispatch_error_set_on_failure_and_cleared_on_resend(self):
        chat = self.store.create_conversation("x")["chat_id"]
        msg = self.store.add_message(chat, "user", "hi", client_msg_id="k1")
        self.assertIsNone(msg["dispatch_error"])
        failed = self.store.set_dispatch_state(msg["id"], "failed", "profile_unavailable")
        self.assertEqual((failed["dispatch_state"], failed["dispatch_error"]), ("failed", "profile_unavailable"))
        self.assertTrue(self.store.claim_failed_dispatch(msg["id"]))
        self.assertIsNone(self.store.get_message(msg["id"])["dispatch_error"])
        self.store.set_dispatch_state(msg["id"], "failed", "profile_unavailable")
        self.assertIsNone(self.store.set_dispatch_state(msg["id"], "delivered")["dispatch_error"])


class GroupStoreTest(unittest.TestCase):
    MEMBERS = ["work-dev", "work-ops"]

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.store = Store(pathlib.Path(self._tmp.name) / "app.db")
        self.addCleanup(self.store.close)

    def _group(self):
        return self.store.create_group("g1", "점검", "default", self.MEMBERS, True)

    def test_migrates_new_and_old_databases(self):
        def cols(s, t):
            return {r["name"] for r in s._db.execute(f"PRAGMA table_info({t})")}
        self.assertTrue({"kind", "parent_chat_id"} <= cols(self.store, "conversations"))
        self.assertIn("author_profile", cols(self.store, "messages"))
        self.assertIn("request_state", cols(self.store, "groups"))
        path = pathlib.Path(self._tmp.name) / "old.db"
        db = sqlite3.connect(str(path))
        db.execute("CREATE TABLE conversations (chat_id TEXT PRIMARY KEY, title TEXT, summary TEXT,"
                   " created_at TEXT NOT NULL, last_active_at TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0)")
        db.execute("CREATE TABLE messages (id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, role TEXT NOT NULL,"
                   " content TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'final', created_at TEXT NOT NULL,"
                   " updated_at TEXT NOT NULL, platform_message_id TEXT, client_msg_id TEXT UNIQUE)")
        db.execute("INSERT INTO conversations VALUES ('c_old', 't', NULL, '2026-01-01', '2026-01-01', 0)")
        db.commit()
        db.close()
        old = Store(path)
        self.addCleanup(old.close)
        self.assertTrue({"kind", "parent_chat_id"} <= cols(old, "conversations"))
        self.assertIn("author_profile", cols(old, "messages"))
        self.assertIn("groups", {r["name"] for r in old._db.execute("SELECT name FROM sqlite_master")})
        conv = old.list_conversations()[0]
        self.assertIsNone(conv["kind"])
        self.assertNotIn("group", conv)
        self.assertIsNone(old.add_message("c_old", "assistant", "hi")["author_profile"])

    def test_create_group_makes_group_and_lanes(self):
        g = self._group()
        self.assertEqual((g["chat_id"], g["kind"], g["title"]), ("g1", "group", "점검"))
        self.assertEqual(g["group"], {"facilitator": "default", "members": self.MEMBERS, "plan_confirm": True,
                                      "request_state": "idle"})
        lanes = {"default": "g1~default", "work-dev": "g1~work-dev", "work-ops": "g1~work-ops"}
        self.assertEqual(self.store.lane_chat_ids("g1"), lanes)
        n = self.store._db.execute("SELECT COUNT(*) AS n FROM conversations").fetchone()["n"]
        self.assertEqual(n, 4)
        lane = self.store.get_conversation("g1~work-dev")
        self.assertEqual((lane["kind"], lane["parent_chat_id"], lane["profile"]), ("lane", "g1", "work-dev"))
        self.assertIsNone(self.store.get_conversation("g1~default")["profile"])
        self.assertEqual(self.store.group_of_lane("g1~work-ops"), ("g1", "work-ops"))
        self.assertEqual(self.store.group_of_lane("g1~default"), ("g1", "default"))
        self.assertIsNone(self.store.group_of_lane("g1"))
        self.assertIsNone(self.store.group_of_lane("nope"))

    def test_create_group_is_atomic(self):
        self._group()
        with self.assertRaises(Exception):
            self.store.create_group("g1", "again", "default", self.MEMBERS, False)
        self.assertEqual(self.store._db.execute("SELECT COUNT(*) AS n FROM conversations").fetchone()["n"], 4)
        self.assertEqual(self.store.get_group("g1")["plan_confirm"], 1)

    def test_get_update_group_and_request(self):
        self.assertIsNone(self.store.get_group("g1"))
        self._group()
        g = self.store.get_group("g1")
        self.assertEqual((g["facilitator"], g["members"], g["plan_confirm"], g["request_state"], g["member_turns"]),
                         ("default", self.MEMBERS, 1, "idle", 0))
        g = self.store.update_group("g1", plan_confirm=0, member_turns=3, plan_json='{"a":1}')
        self.assertEqual((g["plan_confirm"], g["member_turns"], g["plan_json"]), (0, 3, '{"a":1}'))
        self.store.set_request("g1", request_id="r1", request_state="running", facilitator_turns=2)
        g = self.store.get_group("g1")
        self.assertEqual((g["request_id"], g["request_state"], g["facilitator_turns"]), ("r1", "running", 2))
        self.assertEqual(self.store.get_conversation("g1")["group"]["request_state"], "running")
        with self.assertRaises(ValueError):
            self.store.update_group("g1", bogus=1)
        with self.assertRaises(ValueError):
            self.store.set_request("g1", request_state="weird")

    def test_pinned_profiles_include_named_lanes(self):
        self._group()
        pinned = self.store.pinned_profiles()
        self.assertEqual({k: v for k, v in pinned.items() if k.startswith("g1")},
                         {"g1~work-dev": "work-dev", "g1~work-ops": "work-ops"})

    def test_update_unknown_group_raises_key_error(self):
        with self.assertRaises(KeyError):
            self.store.update_group("nope", plan_confirm=0)
        with self.assertRaises(KeyError):
            self.store.set_request("nope", request_state="running")
        with self.assertRaises(KeyError):
            self.store.update_group("nope")

    def test_group_get_conversation_holds_lock(self):
        self._group()
        held = []
        orig = self.store._db

        class Probe:
            def __getattr__(_, n):
                held.append(self.store._lock._is_owned())
                return getattr(orig, n)
        self.store._db = Probe()
        try:
            self.store.get_conversation("g1")
        finally:
            self.store._db = orig
        self.assertTrue(held and all(held))

    def test_members_json_updates(self):
        self._group()
        self.store.update_group("g1", members=["work-dev"])
        self.assertEqual(self.store.get_group("g1")["members"], ["work-dev"])

    def test_lanes_hidden_from_lists_search_and_router(self):
        self._group()
        self.store.add_message("g1", "assistant", "공개 점검 결과", author_profile="work-dev")
        self.store.add_message("g1~work-dev", "assistant", "비공개 레인 점검")
        self.store.create_conversation("점검 일반")
        listed = {c["chat_id"] for c in self.store.list_conversations(include_archived=True)}
        self.assertIn("g1", listed)
        self.assertFalse([c for c in listed if "~" in c])
        found = self.store.search("점검")
        self.assertEqual({m["chat_id"] for m in found["messages"]}, {"g1"})
        self.assertFalse([c for c in found["conversations"] if c["kind"] == "lane"])
        self.assertEqual(self.store.search("비공개")["messages"], [])
        self.assertFalse([c for c in self.store.route_candidates() if "~" in c["chat_id"]])

    def test_author_profile_round_trips(self):
        chat = self.store.create_conversation("x")["chat_id"]
        self.assertIsNone(self.store.add_message(chat, "assistant", "a")["author_profile"])
        m = self.store.add_message(chat, "assistant", "b", author_profile="work-dev")
        self.assertEqual(m["author_profile"], "work-dev")
        self.assertEqual(self.store.list_messages(chat)[-1]["author_profile"], "work-dev")

    def test_delete_group_removes_lanes_and_messages(self):
        self._group()
        self.store.add_message("g1", "assistant", "x", author_profile="default")
        self.store.add_message("g1~default", "user", "y")
        self.store.add_message("g1~work-ops", "assistant", "z")
        keep = self.store.create_conversation("남김")["chat_id"]
        self.store.add_message(keep, "user", "k")
        self.assertTrue(self.store.delete_conversation("g1"))
        q = self.store._db.execute
        self.assertEqual(q("SELECT COUNT(*) AS n FROM conversations WHERE chat_id LIKE 'g1%'").fetchone()["n"], 0)
        self.assertEqual(q("SELECT COUNT(*) AS n FROM messages WHERE chat_id LIKE 'g1%'").fetchone()["n"], 0)
        self.assertEqual(q("SELECT COUNT(*) AS n FROM groups").fetchone()["n"], 0)
        self.assertEqual(len(self.store.list_messages(keep)), 1)
        self.assertEqual(self.store.lane_chat_ids("g1"), {})


if __name__ == "__main__":
    unittest.main()
