import asyncio
import pathlib
import sqlite3
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from gateway.config import PlatformConfig  # noqa: E402
from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402

from gateway.platforms.base import EphemeralReply, ExecApprovalPrompt  # noqa: E402
from hermes_app.adapter import (FOLLOWUP_PREFIX, INBOX_CHAT, TOOL_MARK, HermesAppAdapter,  # noqa: E402
                                _is_tool_progress)
from gateway.platforms.event import MessageEvent  # noqa: E402
from hermes_app.hub import Hub  # noqa: E402
from hermes_app.store import DISPATCH_QUEUED, Store, public_prompt  # noqa: E402
from tests.fake_runner import FakeRunner, core_run_stub  # noqa: E402


def setUpModule():
    # Platform("hermes-app") only resolves for a registered platform; Task 4's register() does this
    # in production, so the tests register a stand-in entry.
    platform_registry.register(PlatformEntry(
        name="hermes-app", label="Hermes App", adapter_factory=HermesAppAdapter,
        check_fn=lambda: True, source="builtin"))
    # Warm Hermes' tool registry / locale (loaded on first progress-line check) outside the event loop.
    _is_tool_progress("warm up")


def tearDownModule():
    platform_registry.unregister("hermes-app")


async def _submit(adapter: HermesAppAdapter, chat_id: str, text: str, client_msg_id: str | None,
                  via: str | None = None) -> dict | None:
    """Store the owner's message, publish it, and hand it to Hermes once per client_msg_id (POST /messages in one
    awaited call: the server dispatches after its 202 instead)."""
    msg, is_new = adapter.store_user_message(chat_id, text, client_msg_id, via=via)
    if is_new:
        if msg["dispatch_state"] == DISPATCH_QUEUED:
            adapter.kick_queue(chat_id)
        else:
            await adapter.dispatch_user_message(msg)
    return msg


def _drain(q: asyncio.Queue) -> list[dict]:
    events = []
    while not q.empty():
        events.append(q.get_nowait())
    return events


class AdapterTestBase(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.store = Store(pathlib.Path(self._tmp.name) / "app.db")
        self.addCleanup(self.store.close)
        self.hub = Hub()
        self.adapter = HermesAppAdapter(PlatformConfig(enabled=True, extra={}), store=self.store, hub=self.hub)
        self.adapter.TITLE_CHECK_DELAYS = ()  # no core state.db reads unless a test sets its own (TitleWatchTest)
        self.handled = []

        async def fake_handle_message(event):
            self.handled.append(event)

        self.adapter.handle_message = fake_handle_message
        self.chat = self.store.create_conversation("테스트")["chat_id"]
        self.q = self.hub.subscribe()


class AdapterTest(AdapterTestBase):
    async def test_output_for_deleted_chat_is_dropped(self):
        sent = await self.adapter.send(self.chat, "시작", metadata={"expect_edits": True})
        self.assertTrue(sent.success)
        _drain(self.q)
        self.assertTrue(self.store.delete_conversation(self.chat))
        edit = await self.adapter.edit_message(self.chat, sent.message_id, "계속", finalize=False)
        again = await self.adapter.send(self.chat, "더")
        card = await self.adapter.send_clarify(self.chat, "?", None, "clar1", "sess")
        self.assertFalse(edit.success or again.success or card.success)
        self.assertEqual(self.store.list_messages(self.chat), [])
        self.assertIsNone(self.store.get_conversation(self.chat))
        self.assertEqual(_drain(self.q), [])

    async def test_send_stores_assistant_and_publishes(self):
        result = await self.adapter.send(self.chat, "안녕")
        self.assertTrue(result.success)
        msgs = self.store.list_messages(self.chat)
        self.assertEqual(len(msgs), 1)
        self.assertEqual(msgs[0]["role"], "assistant")
        self.assertEqual(msgs[0]["status"], "final")
        self.assertEqual(msgs[0]["platform_message_id"], result.message_id)
        events = _drain(self.q)
        self.assertEqual([e["type"] for e in events], ["message.created"])
        self.assertEqual(events[0]["data"]["id"], msgs[0]["id"])

    async def test_tool_mark_stored_as_tool_role(self):
        await self.adapter.send(self.chat, TOOL_MARK + "🔧 terminal: ls")
        msg = self.store.list_messages(self.chat)[0]
        self.assertEqual(msg["role"], "tool")
        self.assertEqual(msg["content"], "🔧 terminal: ls")
        self.assertNotIn(TOOL_MARK, msg["content"])

    async def test_edit_streaming_then_finalize(self):
        sent = await self.adapter.send(self.chat, "부분", metadata={"streaming": True})
        self.assertEqual(self.store.list_messages(self.chat)[0]["status"], "streaming")
        r1 = await self.adapter.edit_message(self.chat, sent.message_id, "부분 더")
        self.assertTrue(r1.success)
        self.assertEqual(self.store.list_messages(self.chat)[0]["status"], "streaming")
        r2 = await self.adapter.edit_message(self.chat, sent.message_id, "부분 더 끝", finalize=True)
        self.assertTrue(r2.success)
        msg = self.store.list_messages(self.chat)[0]
        self.assertEqual(msg["status"], "final")
        self.assertEqual(msg["content"], "부분 더 끝")
        types = [e["type"] for e in _drain(self.q)]
        self.assertEqual(types.count("message.updated"), 2)

    def test_requires_edit_finalize(self):
        self.assertIs(HermesAppAdapter.REQUIRES_EDIT_FINALIZE, True)

    async def test_finalize_with_unchanged_content_marks_final(self):
        sent = await self.adapter.send(self.chat, "전체 답", metadata={"expect_edits": True})
        _drain(self.q)
        result = await self.adapter.edit_message(self.chat, sent.message_id, "전체 답", finalize=True)
        self.assertTrue(result.success)
        msg = self.store.list_messages(self.chat)[0]
        self.assertEqual(msg["status"], "final")
        self.assertEqual(msg["content"], "전체 답")
        events = _drain(self.q)
        self.assertEqual([e["type"] for e in events], ["message.updated"])
        self.assertEqual(events[0]["data"]["status"], "final")

    async def test_send_expect_edits_metadata_is_streaming(self):
        # The gateway stream consumer marks an in-progress first send with expect_edits.
        await self.adapter.send(self.chat, "부분", metadata={"expect_edits": True})
        self.assertEqual(self.store.list_messages(self.chat)[0]["status"], "streaming")

    async def test_send_unknown_chat_fails(self):
        result = await self.adapter.send("c_nope", "x")
        self.assertFalse(result.success)
        self.assertEqual(result.error, "unknown chat")
        missing = await self.adapter.edit_message(self.chat, "m_nope", "x")
        self.assertFalse(missing.success)

    async def test_submit_user_message_dedup_calls_hermes_once(self):
        m1 = await _submit(self.adapter, self.chat, "hi", "cm1")
        m2 = await _submit(self.adapter, self.chat, "hi", "cm1")
        self.assertEqual(m1["id"], m2["id"])
        self.assertEqual(len(self.handled), 1)
        self.assertEqual(len(self.store.list_messages(self.chat)), 1)

    async def test_submit_builds_owner_dm_source(self):
        msg = await _submit(self.adapter, self.chat, "hello", None)
        event = self.handled[0]
        self.assertEqual(event.text, "hello")
        self.assertEqual(event.source.user_id, "owner")
        self.assertEqual(event.source.chat_type, "dm")
        self.assertEqual(event.source.chat_id, self.chat)
        self.assertEqual(event.message_id, msg["id"])
        self.assertEqual([e["type"] for e in _drain(self.q)], ["message.created"])

    async def test_format_tool_preview_marks_progress_line(self):
        from agent.display import ToolPreview
        preview = self.adapter.format_tool_preview(ToolPreview(text="ls -la"))
        self.assertIn(TOOL_MARK, preview)
        await self.adapter.send(self.chat, f"💻 Running {preview}")
        msg = self.store.list_messages(self.chat)[0]
        self.assertEqual((msg["role"], msg["content"]), ("tool", "💻 Running ls -la"))

    async def test_marker_on_any_line_of_progress_bubble(self):
        from agent.display import ToolPreview
        marked = self.adapter.format_tool_preview(ToolPreview(text="README.md"))
        sent = await self.adapter.send(self.chat, f"💻 terminal...\n📖 Reading {marked}")
        self.assertEqual(self.store.list_messages(self.chat)[0]["role"], "tool")
        await self.adapter.edit_message(self.chat, sent.message_id,
                                        f"💻 terminal...\n📖 Reading {marked}\n🔍 Searching {marked}", finalize=True)
        msg = self.store.list_messages(self.chat)[0]
        self.assertEqual(msg["role"], "tool")
        self.assertNotIn(TOOL_MARK, msg["content"])

    async def test_pending_template_line_is_tool(self):
        # Preview-less progress lines bypass format_tool_preview; they render as Hermes' tool_pending template.
        from agent.display import get_tool_emoji
        from agent.i18n import t
        line = t("gateway.progress.tool_pending", emoji=get_tool_emoji("terminal", default="⚙️"), tool="terminal")
        await self.adapter.send(self.chat, f"{line}\n{line} (×3)")
        self.assertEqual(self.store.list_messages(self.chat)[0]["role"], "tool")

    async def test_ordinary_text_stays_assistant(self):
        for text in ("Thinking...", "🤔 hmm...", "네.", "💻 Running ls -la"):
            await self.adapter.send(self.chat, text)
        self.assertEqual({m["role"] for m in self.store.list_messages(self.chat)}, {"assistant"})

    async def test_interim_send_is_system(self):
        await self.adapter.send(self.chat, "⏳ Working — 3 min", metadata={"_interim_send": True})
        msg = self.store.list_messages(self.chat)[0]
        self.assertEqual((msg["role"], msg["status"]), ("system", "final"))

    async def test_status_callback_send_is_system(self):
        r = await self.adapter.send_or_update_status(
            self.chat, "lifecycle", "⚠️ Provider fallback: a unavailable; using b for this response.")
        self.assertTrue(r.success)
        self.assertEqual(self.store.list_messages(self.chat)[0]["role"], "system")

    async def test_warning_is_system(self):
        with mock.patch.object(HermesAppAdapter, "warning_notifications_enabled", return_value=True):
            r = await self.adapter.emit_warning(self.chat, "⚠️ stuck")
        self.assertTrue(r.success)
        self.assertEqual(self.store.list_messages(self.chat)[0]["role"], "system")
        with mock.patch.object(HermesAppAdapter, "warning_notifications_enabled", return_value=False):
            self.assertIsNone(await self.adapter.emit_warning(self.chat, "⚠️ hidden"))
        self.assertEqual(len(self.store.list_messages(self.chat)), 1)

    async def test_streaming_cursor_stripped_from_sends_and_edits(self):
        sent = await self.adapter.send(self.chat, "부분 ▉", metadata={"expect_edits": True})
        self.assertEqual(self.store.list_messages(self.chat)[0]["content"], "부분")
        await self.adapter.edit_message(self.chat, sent.message_id, "부분 더 ▉")
        self.assertEqual(self.store.list_messages(self.chat)[0]["content"], "부분 더")
        await self.adapter.edit_message(self.chat, sent.message_id, "부분 더 끝", finalize=True)
        self.assertEqual(self.store.list_messages(self.chat)[0]["content"], "부분 더 끝")

    async def test_status_updates_edit_one_row_per_key(self):
        r1 = await self.adapter.send_or_update_status(self.chat, "ctx", "컨텍스트 80%")
        r2 = await self.adapter.send_or_update_status(self.chat, "ctx", "컨텍스트 90%")
        self.assertEqual(r1.message_id, r2.message_id)
        rows = self.store.list_messages(self.chat)
        self.assertEqual([(m["role"], m["content"]) for m in rows], [("system", "컨텍스트 90%")])
        await self.adapter.send_or_update_status(self.chat, "other", "다른 상태")
        self.assertEqual(len(self.store.list_messages(self.chat)), 2)
        self.assertEqual([e["type"] for e in _drain(self.q)],
                         ["message.created", "message.updated", "message.created"])

    async def test_connect_finalizes_rows_left_streaming(self):
        stale = self.store.add_message(self.chat, "assistant", "끊긴 답", status="streaming", platform_message_id="p")
        secrets = {"HERMES_APP_TOKEN": "tok", "HERMES_APP_PORT": "0"}
        with mock.patch("hermes_app.adapter.get_scoped_secret",
                        side_effect=lambda n, d=None, **k: secrets.get(n, d)):
            self.assertTrue(await self.adapter.connect())
        self.addAsyncCleanup(self.adapter.disconnect)
        row = self.store.list_messages(self.chat)[0]
        self.assertEqual(row["id"], stale["id"])
        self.assertEqual(row["status"], "final")

    def _connect_secrets(self, port="0"):
        secrets = {"HERMES_APP_TOKEN": "tok", "HERMES_APP_PORT": port}
        return mock.patch("hermes_app.adapter.get_scoped_secret",
                          side_effect=lambda n, d=None, **k: secrets.get(n, d))

    async def test_connect_marks_stuck_pending_failed(self):
        stuck, _ = self.adapter.store_user_message(self.chat, "멈춘 메시지", "k1")
        done, _ = self.adapter.store_user_message(self.chat, "전달된 메시지", "k2")
        self.store.set_dispatch_state(done["id"], "delivered")
        _drain(self.q)
        with self._connect_secrets():
            self.assertTrue(await self.adapter.connect())
        self.addAsyncCleanup(self.adapter.disconnect)
        events = _drain(self.q)
        self.assertEqual([e["type"] for e in events], ["message.updated"])
        self.assertEqual((events[0]["data"]["id"], events[0]["data"]["dispatch_state"]), (stuck["id"], "failed"))
        self.assertEqual(self.store.get_message(done["id"])["dispatch_state"], "delivered")

    async def test_second_connect_is_noop(self):
        with self._connect_secrets():
            self.assertTrue(await self.adapter.connect())
            self.addAsyncCleanup(self.adapter.disconnect)
            runner = self.adapter._runner
            # Arrives after the first connect: a live in-flight message and a fresh card must survive.
            live, _ = self.adapter.store_user_message(self.chat, "진행 중", "k1")
            await self.adapter.send_clarify(self.chat, "q", None, "cid1", "sk1")
            self.store.add_message(self.chat, "assistant", "스트리밍", status="streaming", platform_message_id="p")
            _drain(self.q)
            self.assertTrue(await self.adapter.connect(is_reconnect=True))
        self.assertIs(self.adapter._runner, runner)
        self.assertEqual(_drain(self.q), [])
        self.assertEqual(self.store.get_message(live["id"])["dispatch_state"], "pending")
        self.assertEqual(self.store.get_prompt_by_clarify_id("cid1")["state"], "open")
        self.assertEqual(self.store.list_messages(self.chat)[-1]["status"], "streaming")

    async def test_bad_port_returns_false(self):
        with self._connect_secrets("abc"), self.assertLogs("hermes_app.adapter", "ERROR") as logs:
            self.assertFalse(await self.adapter.connect())
        self.assertIsNone(self.adapter._runner)
        self.assertIn("abc", logs.output[0])
        self.assertIn("ValueError", logs.output[0])
        self.assertNotIn("tok", logs.output[0])

    async def test_start_server_failure_returns_false(self):
        with self._connect_secrets(), mock.patch("hermes_app.adapter.start_server",
                                                 side_effect=OSError(98, "in use")), \
                self.assertLogs("hermes_app.adapter", "ERROR") as logs:
            self.assertFalse(await self.adapter.connect())
        self.assertIsNone(self.adapter._runner)
        self.assertIn("OSError", logs.output[0])

    async def test_failed_bind_leaves_shared_rows_alone(self):
        # A second adapter that cannot own the port must not sweep the live instance's rows.
        streaming = self.store.add_message(self.chat, "assistant", "진행 중 답", status="streaming",
                                           platform_message_id="p")
        pending, _ = self.adapter.store_user_message(self.chat, "보내는 중", "k1")
        await self.adapter.send_clarify(self.chat, "q", None, "cid1", "sk1")
        _drain(self.q)
        with self._connect_secrets(), mock.patch("hermes_app.adapter.start_server",
                                                 side_effect=OSError(48, "in use")), \
                self.assertLogs("hermes_app.adapter", "ERROR"):
            self.assertFalse(await self.adapter.connect())
        self.assertEqual(self.store.get_message(streaming["id"])["status"], "streaming")
        self.assertEqual(self.store.get_message(pending["id"])["dispatch_state"], "pending")
        self.assertEqual(self.store.get_prompt_by_clarify_id("cid1")["state"], "open")
        self.assertEqual(_drain(self.q), [])

    async def test_failed_sweep_releases_port_and_retry_sweeps(self):
        import socket
        with socket.socket() as probe:  # a free port to check it is released, not just any port
            probe.bind(("127.0.0.1", 0))
            port = str(probe.getsockname()[1])
        stale = self.store.add_message(self.chat, "assistant", "끊긴 답", status="streaming", platform_message_id="p")
        with self._connect_secrets(port), \
                mock.patch.object(self.store, "fail_stuck_dispatches", side_effect=RuntimeError("db")), \
                self.assertLogs("hermes_app.adapter", "ERROR") as logs:
            self.assertFalse(await self.adapter.connect())
        self.assertIsNone(self.adapter._runner)
        self.assertIn("RuntimeError", logs.output[0])
        with socket.socket() as probe:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            probe.bind(("127.0.0.1", int(port)))  # released: binds again
        self.store.add_message(self.chat, "assistant", "또 끊긴 답", status="streaming", platform_message_id="p2")
        with self._connect_secrets(port):
            self.assertTrue(await self.adapter.connect())
        self.addAsyncCleanup(self.adapter.disconnect)
        self.assertIsNotNone(self.adapter._runner)
        self.assertEqual({m["status"] for m in self.store.list_messages(self.chat) if m["role"] == "assistant"},
                         {"final"})  # the retry ran the sweeps
        self.assertEqual(self.store.get_message(stale["id"])["status"], "final")

    async def test_undo_does_not_bump_original_chat(self):
        msg, _ = self.adapter.store_user_message(self.chat, "옮길 메시지", "k1")
        before = self.store.get_conversation(self.chat)["last_active_at"]
        moved = self.adapter.undo_route(msg["id"], "undo-1")
        self.assertNotEqual(moved["chat_id"], self.chat)
        self.assertEqual(self.store.get_conversation(self.chat)["last_active_at"], before)
        self.assertEqual(self.store.list_messages(self.chat)[-1]["role"], "system")

    async def test_dispatch_failure_posts_system_row_and_marks_failed(self):
        async def boom(event):
            raise RuntimeError("boom")

        self.adapter.handle_message = boom
        msg, _ = self.adapter.store_user_message(self.chat, "hi", "k1")
        with self.assertRaises(RuntimeError):
            await self.adapter.dispatch_user_message(msg)
        rows = self.store.list_messages(self.chat)
        self.assertEqual(rows[0]["dispatch_state"], "failed")
        self.assertEqual((rows[1]["role"], rows[1]["content"]),
                         ("system", "Hermes 전달 실패 · 재전송 필요"))
        events = _drain(self.q)
        self.assertIn("message.updated", [e["type"] for e in events])
        self.assertEqual(events[-1]["data"]["role"], "system")

    async def test_dispatch_failure_for_deleted_chat_posts_nothing(self):
        async def boom(event):
            self.store.delete_conversation(self.chat)
            raise RuntimeError("boom")

        self.adapter.handle_message = boom
        msg, _ = self.adapter.store_user_message(self.chat, "hi", "k3")
        _drain(self.q)
        with self.assertRaises(RuntimeError):
            await self.adapter.dispatch_user_message(msg)
        self.assertEqual(self.store.list_messages(self.chat), [])
        self.assertEqual(_drain(self.q), [])

    async def test_store_user_message_for_deleted_chat(self):
        self.store.delete_conversation(self.chat)
        self.assertEqual(self.adapter.store_user_message(self.chat, "hi", "k4"), (None, False))
        self.assertEqual(_drain(self.q), [])

    async def test_successful_dispatch_marks_delivered(self):
        msg = await _submit(self.adapter, self.chat, "hi", "k2")
        self.assertEqual(self.store.get_message_by_client_msg_id("k2")["dispatch_state"], "delivered")
        self.assertEqual(msg["content"], "hi")

    def _fill(self, n):
        """n final user/assistant rows; the last one is an assistant reply stored through send()."""
        for i in range(n - 1):
            self.store.add_message(self.chat, "user" if i % 2 == 0 else "assistant", f"m{i}")

    async def _wait_summary(self):
        task = self.adapter._summary_tasks.get(self.chat)
        if task is not None:
            await task

    async def test_summary_after_sixth_final_message(self):
        calls = []

        async def llm(messages, timeout):
            calls.append(messages)
            return "요약"

        self.adapter._llm = llm
        self._fill(6)
        await self.adapter.send(self.chat, "여섯째 답")
        await self._wait_summary()
        conv = self.store.get_conversation(self.chat)
        self.assertEqual(conv["summary"], "요약")
        self.assertEqual(self.store.messages_since_summary(self.chat), 0)
        self.assertEqual(len(calls), 1)

    async def test_no_summary_below_threshold_or_while_in_flight(self):
        calls = []
        gate = asyncio.Event()

        async def llm(messages, timeout):
            calls.append(1)
            await gate.wait()
            return "요약"

        self.adapter._llm = llm
        self._fill(5)
        await self.adapter.send(self.chat, "다섯째")
        self.assertEqual((calls, self.adapter._summary_tasks), ([], {}))
        self.store.add_message(self.chat, "user", "여섯째")
        await self.adapter.send(self.chat, "일곱째")
        await asyncio.sleep(0)
        await self.adapter.send(self.chat, "여덟째")
        await asyncio.sleep(0)
        self.assertEqual(len(calls), 1)
        gate.set()
        await self._wait_summary()

    async def test_summary_failure_is_swallowed(self):
        async def llm(messages, timeout):
            raise RuntimeError("boom")

        self.adapter._llm = llm
        self._fill(6)
        with self.assertLogs("hermes_app.adapter", "WARNING"):
            await self.adapter.send(self.chat, "여섯째 답")
            await self._wait_summary()
        self.assertIsNone(self.store.get_conversation(self.chat)["summary"])


class StopTest(AdapterTestBase):
    def _running(self):
        key = self.adapter._source_session_key(self.adapter._source_for(self.chat))
        self.adapter._active_sessions[key] = asyncio.Event()

    async def test_stop_sends_stop_command_to_session(self):
        self._running()
        self.assertTrue(await self.adapter.stop(self.chat))
        self.assertEqual(len(self.handled), 1)
        event = self.handled[0]
        self.assertEqual(event.text, "/stop")
        self.assertEqual(event.source.chat_id, self.chat)
        self.assertEqual(event.get_command(), "stop")

    async def test_stop_marks_streaming_message_interrupted(self):
        self._running()
        sent = await self.adapter.send(self.chat, "작성 중", metadata={"expect_edits": True})
        _drain(self.q)
        self.assertTrue(await self.adapter.stop(self.chat))
        msgs = self.store.list_messages(self.chat)
        self.assertEqual([(m["role"], m["status"], m["content"]) for m in msgs],
                         [("assistant", "interrupted", "작성 중"), ("system", "final", "답변 중단됨")])
        events = _drain(self.q)
        self.assertEqual([e["type"] for e in events], ["message.updated", "message.created"])
        self.assertEqual(events[0]["data"]["status"], "interrupted")
        self.assertEqual(events[1]["data"]["content"], "답변 중단됨")
        # a late finalize edit from the cancelled turn does not undo the stop
        edit = await self.adapter.edit_message(self.chat, sent.message_id, "마무리", finalize=True)
        self.assertTrue(edit.success)
        self.assertEqual(self.store.list_messages(self.chat)[0]["status"], "interrupted")
        self.assertEqual(_drain(self.q), [])

    async def test_stop_without_running_turn_returns_false(self):
        self.assertFalse(await self.adapter.stop(self.chat))
        self.assertEqual(self.handled, [])
        self.assertEqual(self.store.list_messages(self.chat), [])

    async def test_stop_ack_reply_not_stored(self):
        self._running()

        async def reply(event):  # core answers /stop with an EphemeralReply, sent by _dispatch_inline_reply
            return EphemeralReply("⚡ Stopped")

        self.adapter.set_message_handler(reply)
        del self.adapter.handle_message  # use the real base implementation for the inline-reply path
        self.assertTrue(await self.adapter.stop(self.chat))
        self.assertEqual([m["content"] for m in self.store.list_messages(self.chat)], ["답변 중단됨"])
        later = await self.adapter.send(self.chat, "다음 답변")
        self.assertTrue(later.success)
        self.assertEqual(self.store.list_messages(self.chat)[-1]["content"], "다음 답변")

    async def test_normal_send_during_stop_window_is_stored(self):
        self._running()

        async def racing(event):
            await self.adapter.send(event.source.chat_id, "마지막 답변")

        self.adapter.handle_message = racing
        self.assertTrue(await self.adapter.stop(self.chat))
        self.assertEqual([m["content"] for m in self.store.list_messages(self.chat)], ["마지막 답변", "답변 중단됨"])

    async def test_finalize_during_cancel_keeps_interrupted(self):
        self._running()
        sent = await self.adapter.send(self.chat, "작성 중", metadata={"expect_edits": True})

        async def cancelling(event):
            await self.adapter.edit_message(self.chat, sent.message_id, "끝", finalize=True)

        self.adapter.handle_message = cancelling
        self.assertTrue(await self.adapter.stop(self.chat))
        self.assertEqual(self.store.list_messages(self.chat)[0]["status"], "interrupted")

    async def test_stop_survives_handle_message_error(self):
        self._running()
        await self.adapter.send(self.chat, "작성 중", metadata={"expect_edits": True})

        async def boom(event):
            raise RuntimeError("x")

        self.adapter.handle_message = boom
        with self.assertLogs("hermes_app.adapter", level="WARNING"):
            self.assertTrue(await self.adapter.stop(self.chat))
        msgs = self.store.list_messages(self.chat)
        self.assertEqual([(m["status"], m["content"]) for m in msgs], [("interrupted", "작성 중"), ("final", "답변 중단됨")])

    def _real_core(self, reply):
        """Use the real base handle_message with ``reply`` as Hermes' message handler."""
        self.adapter.set_message_handler(reply)
        del self.adapter.handle_message

    async def test_stop_plain_text_reply_not_stored(self):
        self._running()

        async def reply(event):  # core can answer /stop with a plain string (slash_commands.py: no active task)
            return "중지할 활성 작업이 없습니다."

        self._real_core(reply)
        self.assertTrue(await self.adapter.stop(self.chat))
        self.assertEqual([m["content"] for m in self.store.list_messages(self.chat)], ["답변 중단됨"])

    async def test_stop_reply_dropped_when_turn_ended_just_before(self):
        """The turn ends between the check and the hand-off: core runs /stop as a normal turn task and answers
        "no active task"; that reply is dropped too."""
        replied = asyncio.Event()

        async def reply(event):
            replied.set()
            return "중지할 활성 작업이 없습니다."

        self._real_core(reply)
        with mock.patch.object(self.adapter, "is_turn_running", return_value=True):
            self.assertTrue(await self.adapter.stop(self.chat))
        await asyncio.wait_for(replied.wait(), 2)
        for _ in range(10):
            await asyncio.sleep(0.01)
        self.assertEqual([m["content"] for m in self.store.list_messages(self.chat)], ["답변 중단됨"])

    async def test_followup_started_by_stop_keeps_its_reply(self):
        """Core drains a follow-up right after /stop in a task created inside the stop hand-off; that turn's
        reply must not be dropped as if it answered the stop."""
        self._running()
        key = self.adapter._source_session_key(self.adapter._source_for(self.chat))
        followup = MessageEvent(text="다음 질문", source=self.adapter._source_for(self.chat))
        self.adapter._pending_messages[key] = followup
        answered = asyncio.Event()

        async def reply(event):
            if event is followup:
                answered.set()
                return EphemeralReply("다음 답변")
            return EphemeralReply("⚡ Stopped")

        self._real_core(reply)
        self.assertTrue(await self.adapter.stop(self.chat))
        await asyncio.wait_for(answered.wait(), 2)
        for _ in range(20):
            await asyncio.sleep(0.01)
            if any(m["content"] == "다음 답변" for m in self.store.list_messages(self.chat)):
                break
        contents = [m["content"] for m in self.store.list_messages(self.chat)]
        self.assertIn("다음 답변", contents)
        self.assertNotIn("⚡ Stopped", contents)

    async def test_stop_before_any_reply_ends_answering(self):
        msg = await _submit(self.adapter, self.chat, "질문", "s1")
        self.assertEqual(self.store.get_message(msg["id"])["dispatch_state"], "delivered")
        self._running()
        row = [c for c in self.store.list_conversations() if c["chat_id"] == self.chat][0]
        self.assertTrue(row["answering"])
        self.assertTrue(await self.adapter.stop(self.chat))
        row = [c for c in self.store.list_conversations() if c["chat_id"] == self.chat][0]
        self.assertFalse(row["answering"])

    async def test_is_turn_running_follows_session_guard(self):
        self.assertFalse(self.adapter.is_turn_running(self.chat))
        self._running()
        self.assertTrue(self.adapter.is_turn_running(self.chat))


class InboxAndPromptTest(AdapterTestBase):
    """Inbox delivery, approval/clarify cards and report follow-ups (M3)."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.approvals, self.clarifies = [], []
        self.approval_result, self.clarify_result = 1, True

        def fake_resolve_approval(session_key, choice):
            self.approvals.append((session_key, choice))
            return self.approval_result

        def fake_resolve_clarify(clarify_id, text):
            self.clarifies.append((clarify_id, text))
            return self.clarify_result

        self.adapter.resolve_approval = fake_resolve_approval
        self.adapter.resolve_clarify = fake_resolve_clarify

    def _approval(self, chat_id=None, command="rm -rf /tmp/x"):
        return ExecApprovalPrompt(
            chat_id=chat_id or self.chat, session_key="sk1", text="⚠️ 위험한 명령\nrm -rf /tmp/x",
            actions=[("Allow Once", "once", "primary"), ("Allow Session", "session", ""), ("Deny", "deny", "danger")],
            command=command, description="임시 폴더 삭제", smart_denied=False)

    async def test_delete_with_open_approval_denies_and_resolves(self):
        sent = await self.adapter._send_exec_approval_prompt(self._approval())
        prompt = self.store.get_prompt_by_message_id(sent.message_id)
        [item] = self.store.list_inbox()
        _drain(self.q)
        self.assertTrue(await self.adapter.delete_conversation(self.chat))
        self.assertEqual(self.approvals, [("sk1", "deny")])
        self.assertIsNone(self.store.get_conversation(self.chat))
        resolved = self.store.get_inbox_item(item["id"])
        self.assertIsNotNone(resolved["resolved_at"])
        self.assertIsNone(resolved["chat_id"])
        events = _drain(self.q)
        self.assertEqual([e["type"] for e in events], ["prompt.resolved"])
        self.assertEqual((events[0]["data"]["id"], events[0]["data"]["state"], events[0]["data"]["answer"]),
                         (prompt["id"], "answered", "deny"))
        self.assertEqual(self.store.list_inbox()[0]["id"], item["id"])
        self.assertFalse(any(i["prompt"] for i in self.store.list_inbox()))  # prompt row deleted with the chat

    async def test_delete_with_open_clarify_cancels(self):
        from tools.clarify_gateway import CANCELLED
        await self.adapter.send_clarify(self.chat, "어느 쪽?", ["A", "B"], "clar1", "sess")
        [item] = self.store.list_inbox()
        _drain(self.q)
        self.assertTrue(await self.adapter.delete_conversation(self.chat))
        self.assertEqual(self.clarifies, [("clar1", CANCELLED)])
        self.assertIsNotNone(self.store.get_inbox_item(item["id"])["resolved_at"])
        events = _drain(self.q)
        self.assertEqual([(e["type"], e["data"]["state"]) for e in events], [("prompt.resolved", "closed")])

    async def test_delete_skips_closed_prompts_and_marks_unresolvable_expired(self):
        sent = await self.adapter._send_exec_approval_prompt(self._approval())
        await self.adapter.answer_prompt(self.store.get_prompt_by_message_id(sent.message_id)["id"], choice="once")
        await self.adapter.send_clarify(self.chat, "?", None, "clar2", "sess")
        self.clarify_result = False  # Hermes already ended the question
        _drain(self.q)
        self.assertTrue(await self.adapter.delete_conversation(self.chat))
        self.assertEqual(self.approvals, [("sk1", "once")])  # the answered card is not denied again
        self.assertEqual([(e["type"], e["data"]["state"]) for e in _drain(self.q)],
                         [("prompt.resolved", "expired")])

    async def test_delete_unknown_chat(self):
        self.assertFalse(await self.adapter.delete_conversation("c_nope"))

    async def test_inbox_send_stores_without_ws_client(self):
        # No app connected: the delivery still succeeds and the item waits in the store.
        self.hub.unsubscribe(self.q)
        result = await self.adapter.send(INBOX_CHAT, "Cronjob Response: NAS 감시\n(job_id: j1)\n\n결과 본문",
                                         metadata={"job_id": "j1"})
        self.assertTrue(result.success)
        [item] = self.store.list_inbox()
        self.assertEqual(result.message_id, item["id"])
        self.assertEqual((item["kind"], item["title"], item["body"], item["source_job"]),
                         ("cron", "NAS 감시", "결과 본문", "j1"))
        self.assertEqual(self.store.unread_count(), 1)
        q = self.hub.subscribe()
        second = await self.adapter.send(INBOX_CHAT, "Cronjob Response: 둘째\n(job_id: j1)\n\n본문",
                                        metadata={"job_id": "j1"})
        events = _drain(q)
        self.assertEqual([e["type"] for e in events], ["inbox.created"])
        self.assertEqual(events[0]["data"], self.store.get_inbox_item(second.message_id))

    async def test_inbox_send_strips_cron_separator_line(self):
        # The real cron wrapper (cron/scheduler_delivery.py) puts a dashed rule under the job_id line.
        await self.adapter.send(INBOX_CHAT, "Cronjob Response: NAS 감시\n(job_id: j1)\n-------------\n\n결과",
                                metadata={"job_id": "j1"})
        self.assertEqual(self.store.list_inbox()[0]["body"], "결과")

    async def test_incident_kind(self):
        await self.adapter.send(INBOX_CHAT, "Cronjob Response: Hermes 오류 원인 분석\n(job_id: j2)\n\n원인")
        self.assertEqual(self.store.list_inbox()[0]["kind"], "incident")

    async def test_incident_title_from_report_heading(self):
        await self.adapter.send(
            INBOX_CHAT, "Cronjob Response: Hermes 오류 원인 분석\n(job_id: j2)\n\n# 🔍 NAS NFS 마운트 감시 오류 분석\n\n- 원인")
        item = self.store.list_inbox()[0]
        self.assertEqual((item["kind"], item["title"]), ("incident", "NAS NFS 마운트 감시 오류 분석"))

    async def test_incident_title_bold_and_multi(self):
        await self.adapter.send(
            INBOX_CHAT, "Cronjob Response: Hermes 오류 원인 분석\n(job_id: j2)\n\n**🔍 [백업] 오류 분석**\n- a\n\n---\n**🔍 [NAS] 오류 분석**\n- b")
        self.assertEqual(self.store.list_inbox()[0]["title"], "백업 외 1건 오류 분석")

    async def test_incident_title_unwrapped_and_no_title_keeps_job_name(self):
        with mock.patch("hermes_app.adapter._job_name", return_value="Hermes 오류 원인 분석"):
            await self.adapter.send(INBOX_CHAT, "# 백업 오류 분석\n원인", metadata={"job_id": "j2"})
            await self.adapter.send(INBOX_CHAT, "원인만 있음", metadata={"job_id": "j2"})
        titles = [i["title"] for i in self.store.list_inbox()]
        self.assertEqual(sorted(titles), sorted(["백업 오류 분석", "Hermes 오류 원인 분석"]))

    async def test_legacy_incident_row_served_with_derived_title(self):
        item = self.store.add_inbox_item("incident", "Hermes 오류 원인 분석", "# 레거시 작업 오류 분석\n원인")
        self.assertEqual(item["title"], "레거시 작업 오류 분석")
        self.assertEqual(self.store.get_inbox_item(item["id"])["title"], "레거시 작업 오류 분석")
        self.assertEqual(self.store.list_inbox()[0]["title"], "레거시 작업 오류 분석")
        raw = self.store._db.execute("SELECT title FROM inbox WHERE id = ?", (item["id"],)).fetchone()["title"]
        self.assertEqual(raw, "Hermes 오류 원인 분석")  # the DB row is not rewritten

    async def test_non_incident_cron_title_untouched(self):
        await self.adapter.send(INBOX_CHAT, "Cronjob Response: NAS 감시\n(job_id: j1)\n\n# 다른 제목 오류 분석\n본문")
        item = self.store.list_inbox()[0]
        self.assertEqual((item["kind"], item["title"]), ("cron", "NAS 감시"))

    async def test_inbox_send_banner_before_cron_header(self):
        # A provider-fallback banner is prepended before the cron wrapper: title stays the job name,
        # the report reads first and the banner moves to the end.
        banner = "⚠️ Provider fallback: a unavailable; using b for this response."
        await self.adapter.send(INBOX_CHAT, f"{banner}\n\nCronjob Response: NAS 감시\n(job_id: j1)\n-------------\n\n결과",
                                metadata={"job_id": "j1"})
        item = self.store.list_inbox()[0]
        self.assertEqual((item["kind"], item["title"], item["body"]), ("cron", "NAS 감시", f"결과\n\n{banner}"))

    async def test_incident_kind_with_banner(self):
        await self.adapter.send(INBOX_CHAT, "⚠️ Provider fallback: x\n\nCronjob Response: Hermes 오류 원인 분석\n(job_id: j2)\n\n원인")
        self.assertEqual(self.store.list_inbox()[0]["kind"], "incident")

    async def test_inbox_send_unwrapped_uses_job_name(self):
        # cron.wrap_response: false delivers the bare output; the title comes from the job record.
        with mock.patch("hermes_app.adapter._job_name", return_value="NAS 감시"):
            await self.adapter.send(INBOX_CHAT, "⚠️ Provider fallback: x\n\nOK", metadata={"job_id": "j1"})
        item = self.store.list_inbox()[0]
        self.assertEqual((item["kind"], item["title"], item["body"]),
                         ("cron", "NAS 감시", "⚠️ Provider fallback: x\n\nOK"))

    async def test_incident_kind_unwrapped(self):
        with mock.patch("hermes_app.adapter._job_name", return_value="Hermes 오류 원인 분석"):
            await self.adapter.send(INBOX_CHAT, "원인", metadata={"job_id": "j2"})
        self.assertEqual(self.store.list_inbox()[0]["kind"], "incident")

    async def test_inbox_send_unknown_job_falls_back_to_first_line(self):
        with mock.patch("hermes_app.adapter._job_name", return_value=None):
            await self.adapter.send(INBOX_CHAT, "본문 첫줄\n둘째", metadata={"job_id": "gone"})
        self.assertEqual(self.store.list_inbox()[0]["title"], "본문 첫줄")

    async def test_inbox_send_without_header(self):
        first = "가" * 70
        content = f"{first}\n둘째 줄"
        await self.adapter.send(INBOX_CHAT, content, metadata={"_interim_send": True})
        item = self.store.list_inbox()[0]
        self.assertEqual((item["kind"], item["title"], item["body"], item["source_job"]),
                         ("cron", "가" * 60, content, None))

    async def test_inbox_send_without_header_skips_leading_blank_lines(self):
        content = "\n  \n  첫 내용 줄  \n둘째 줄"
        await self.adapter.send(INBOX_CHAT, content)
        item = self.store.list_inbox()[0]
        self.assertEqual((item["title"], item["body"]), ("첫 내용 줄", content))

    async def test_headerless_markdown_title(self):
        await self.adapter.send(INBOX_CHAT, "\n# 일일 보고\n## 요약\n내용")
        self.assertEqual(self.store.list_inbox()[0]["title"], "일일 보고")

    async def test_connect_expires_prompts_left_open(self):
        # Hermes keeps pending approvals/clarifies in memory: after a gateway restart no edit or
        # retire call will ever close the old cards, so connect() closes them as expired.
        await self.adapter._send_exec_approval_prompt(self._approval())
        await self.adapter.send_clarify(self.chat, "어느 쪽?", ["a"], "cl1", "sk1")
        answered = self.store.add_prompt("clarify", self.chat, {"question": "q"})
        self.store.close_prompt(answered["id"], "answered", "a")
        _drain(self.q)
        secrets = {"HERMES_APP_TOKEN": "tok", "HERMES_APP_PORT": "0"}
        with mock.patch("hermes_app.adapter.get_scoped_secret",
                        side_effect=lambda n, d=None, **k: secrets.get(n, d)):
            self.assertTrue(await self.adapter.connect())
        self.addAsyncCleanup(self.adapter.disconnect)
        events = _drain(self.q)
        self.assertEqual([e["type"] for e in events], ["prompt.resolved", "prompt.resolved"])
        self.assertEqual({e["data"]["kind"] for e in events}, {"approval", "clarify"})
        for e in events:
            self.assertEqual(e["data"]["state"], "expired")
            self.assertEqual(e["data"], public_prompt(self.store.get_prompt(e["data"]["id"])))
        self.assertTrue(all(i["resolved_at"] for i in self.store.list_inbox()))
        self.assertEqual(self.store.get_prompt(answered["id"])["state"], "answered")

    async def test_inbox_status_and_warning_are_notices(self):
        r = await self.adapter.send_or_update_status(INBOX_CHAT, "lifecycle", "게이트웨이 재시작")
        self.assertTrue(r.success)
        with mock.patch.object(HermesAppAdapter, "warning_notifications_enabled", return_value=True):
            w = await self.adapter.emit_warning(INBOX_CHAT, "⚠️ stuck")
        self.assertTrue(w.success)
        self.assertEqual({(i["kind"], i["body"]) for i in self.store.list_inbox()},
                         {("notice", "게이트웨이 재시작"), ("notice", "⚠️ stuck")})

    async def test_approval_prompt_creates_card_prompt_and_inbox(self):
        result = await self.adapter._send_exec_approval_prompt(self._approval())
        self.assertTrue(result.success)
        self.assertTrue(result.message_id)
        [msg] = self.store.list_messages(self.chat)
        self.assertEqual((msg["role"], msg["status"], msg["content"]), ("system", "final", "⚠️ 위험한 명령\nrm -rf /tmp/x"))
        self.assertEqual(msg["platform_message_id"], result.message_id)
        prompt = self.store.get_prompt(msg["prompt_id"])
        self.assertEqual((prompt["kind"], prompt["session_key"], prompt["message_id"], prompt["state"]),
                         ("approval", "sk1", result.message_id, "open"))
        self.assertEqual([a["choice"] for a in prompt["payload"]["actions"]], ["once", "session", "deny"])
        self.assertEqual(prompt["payload"]["actions"][0], {"label": "Allow Once", "choice": "once"})
        self.assertEqual((prompt["payload"]["command"], prompt["payload"]["description"],
                          prompt["payload"]["smart_denied"]), ("rm -rf /tmp/x", "임시 폴더 삭제", False))
        [item] = self.store.list_inbox()
        self.assertEqual((item["kind"], item["title"], item["body"], item["chat_id"], item["prompt_id"]),
                         ("approval", "승인 요청: rm -rf /tmp/x", "임시 폴더 삭제", self.chat, prompt["id"]))
        events = _drain(self.q)
        self.assertEqual([e["type"] for e in events], ["message.created", "prompt.created", "inbox.created"])
        self.assertEqual(events[1]["data"], public_prompt(prompt))
        self.assertNotIn("session_key", events[1]["data"])
        self.assertEqual(events[2]["data"]["id"], item["id"])

    async def test_approval_prompt_unknown_chat(self):
        result = await self.adapter._send_exec_approval_prompt(self._approval(chat_id="c_nope"))
        self.assertFalse(result.success)
        self.assertEqual(result.error, "unknown chat")
        self.assertEqual(self.store.list_inbox(), [])

    async def test_approval_inbox_title_truncates_command(self):
        await self.adapter._send_exec_approval_prompt(self._approval(command="x" * 80))
        self.assertEqual(self.store.list_inbox()[0]["title"], "승인 요청: " + "x" * 60)

    async def test_approval_timeout_edit_expires_prompt(self):
        sent = await self.adapter._send_exec_approval_prompt(self._approval())
        _drain(self.q)
        result = await self.adapter.edit_message(self.chat, sent.message_id, "시간 초과")
        self.assertTrue(result.success)
        prompt = self.store.get_prompt_by_message_id(sent.message_id)
        self.assertEqual(prompt["state"], "expired")
        msg = self.store.list_messages(self.chat)[0]
        self.assertEqual((msg["content"], msg["status"]), ("시간 초과", "final"))
        events = _drain(self.q)
        self.assertEqual([e["type"] for e in events], ["message.updated", "prompt.resolved"])
        self.assertEqual(events[1]["data"], public_prompt(prompt))

    async def test_answer_approval_ok(self):
        sent = await self.adapter._send_exec_approval_prompt(self._approval())
        pid = self.store.get_prompt_by_message_id(sent.message_id)["id"]
        _drain(self.q)
        status, prompt = await self.adapter.answer_prompt(pid, choice="once")
        self.assertEqual(status, "ok")
        self.assertEqual((prompt["state"], prompt["answer"]), ("answered", "once"))
        self.assertNotIn("session_key", prompt)
        self.assertEqual(self.approvals, [("sk1", "once")])
        self.assertIsNotNone(self.store.list_inbox()[0]["resolved_at"])
        self.assertEqual([e["type"] for e in _drain(self.q)], ["prompt.resolved"])

    async def test_answer_approval_invalid_choice(self):
        sent = await self.adapter._send_exec_approval_prompt(self._approval())
        pid = self.store.get_prompt_by_message_id(sent.message_id)["id"]
        status, prompt = await self.adapter.answer_prompt(pid, choice="always")
        self.assertEqual((status, prompt["state"]), ("invalid", "open"))
        status, _ = await self.adapter.answer_prompt(pid, text="once")
        self.assertEqual(status, "invalid")
        self.assertEqual(self.approvals, [])

    async def test_answer_expired_approval(self):
        sent = await self.adapter._send_exec_approval_prompt(self._approval())
        pid = self.store.get_prompt_by_message_id(sent.message_id)["id"]
        self.approval_result = 0
        _drain(self.q)
        status, prompt = await self.adapter.answer_prompt(pid, choice="deny")
        self.assertEqual((status, prompt["state"]), ("expired", "expired"))
        self.assertEqual(self.store.get_prompt(pid)["state"], "expired")
        self.assertEqual([e["type"] for e in _drain(self.q)], ["prompt.resolved"])
        status, _ = await self.adapter.answer_prompt(pid, choice="deny")
        self.assertEqual(status, "closed")
        self.assertEqual(len(self.approvals), 1)

    async def test_answer_unknown_prompt(self):
        self.assertEqual(await self.adapter.answer_prompt("p_nope", choice="once"), ("not_found", None))

    async def test_clarify_normalizes_dict_choices(self):
        result = await self.adapter.send_clarify(self.chat, "어느 쪽?", ["A", {"label": "B"}, {"value": "C"}],
                                                 "cid1", "sk1")
        self.assertTrue(result.success)
        prompt = self.store.get_prompt_by_clarify_id("cid1")
        self.assertEqual((prompt["kind"], prompt["session_key"], prompt["message_id"]),
                         ("clarify", "sk1", result.message_id))
        self.assertEqual(prompt["payload"], {"question": "어느 쪽?", "choices": ["A", "B", "C"], "recommended": [],
                                             "skippable": False, "skip_text": None})
        [msg] = self.store.list_messages(self.chat)
        self.assertEqual((msg["role"], msg["prompt_id"]), ("system", prompt["id"]))
        [item] = self.store.list_inbox()
        self.assertEqual((item["kind"], item["title"], item["chat_id"], item["prompt_id"]),
                         ("clarify", "질문: 어느 쪽?", self.chat, prompt["id"]))
        self.assertEqual([e["type"] for e in _drain(self.q)], ["message.created", "prompt.created", "inbox.created"])

    async def test_clarify_payload_cleaned(self):
        question = '어느 쪽으로 갈까요?\nReply "skip" to skip this question.'
        await self.adapter.send_clarify(self.chat, question, ["A (Recommended)", "B"], "cid20", "sk1")
        prompt = self.store.get_prompt_by_clarify_id("cid20")
        self.assertEqual(prompt["payload"], {
            "question": "어느 쪽으로 갈까요?", "choices": ["A", "B"], "recommended": [0],
            "skippable": True, "skip_text": "skip"})
        [msg] = self.store.list_messages(self.chat)
        self.assertEqual(msg["content"], "어느 쪽으로 갈까요?")
        self.assertEqual(self.store.list_inbox()[0]["body"], "어느 쪽으로 갈까요?")
        self.assertNotIn("raw_choices", public_prompt(prompt)["payload"])

    async def test_clarify_payload_localized_skip_hint_and_plain(self):
        await self.adapter.send_clarify(self.chat, "질문\n이 질문을 건너뛰려면 \"skip\"이라고 답장하세요.", None,
                                        "cid21", "sk1")
        payload = self.store.get_prompt_by_clarify_id("cid21")["payload"]
        self.assertEqual((payload["question"], payload["skippable"], payload["skip_text"]), ("질문", True, "skip"))
        await self.adapter.send_clarify(self.chat, "그냥 질문", ["x", "y"], "cid22", "sk1")
        payload = self.store.get_prompt_by_clarify_id("cid22")["payload"]
        self.assertEqual((payload["question"], payload["recommended"], payload["skippable"], payload["skip_text"]),
                         ("그냥 질문", [], False, None))

    async def test_answer_clarify_maps_clean_choice(self):
        # Hermes' _match_label() ignores the "(Recommended)" suffix on both sides (tools/clarify_gateway.py:126),
        # so the clean text the app sends needs no mapping back.
        await self.adapter.send_clarify(self.chat, "q", ["A (Recommended)", "B"], "cid23", "sk1")
        pid = self.store.get_prompt_by_clarify_id("cid23")["id"]
        status, prompt = await self.adapter.answer_prompt(pid, text="A")
        self.assertEqual((status, prompt["answer"]), ("ok", "A"))
        self.assertEqual(self.clarifies[-1], ("cid23", "A"))

    async def test_clarify_dict_choice_fallbacks(self):
        await self.adapter.send_clarify(self.chat, "q", [{"text": "T", "value": "V"}, {"other": 1}], "cid2", "sk1")
        self.assertEqual(self.store.get_prompt_by_clarify_id("cid2")["payload"]["choices"], ["T", "{'other': 1}"])

    async def test_clarify_without_choices(self):
        await self.adapter.send_clarify(self.chat, "자유롭게 답해 줘", None, "cid3", "sk1")
        self.assertEqual(self.store.get_prompt_by_clarify_id("cid3")["payload"]["choices"], [])

    async def test_clarify_unknown_chat(self):
        result = await self.adapter.send_clarify("c_nope", "q", None, "cid4", "sk1")
        self.assertEqual((result.success, result.error), (False, "unknown chat"))

    async def test_answer_clarify_and_retire(self):
        await self.adapter.send_clarify(self.chat, "어느 쪽?", ["A", "B"], "cid5", "sk1")
        pid = self.store.get_prompt_by_clarify_id("cid5")["id"]
        status, _ = await self.adapter.answer_prompt(pid, text="  ")
        self.assertEqual(status, "invalid")
        status, prompt = await self.adapter.answer_prompt(pid, text="B")
        self.assertEqual((status, prompt["state"], prompt["answer"]), ("ok", "answered", "B"))
        self.assertEqual(self.clarifies, [("cid5", "B")])

        sent = await self.adapter.send_clarify(self.chat, "다른 질문", None, "cid6", "sk1")
        _drain(self.q)
        await self.adapter.retire_clarify_card("cid6", "시간이 지나 닫혔어요")
        prompt = self.store.get_prompt_by_clarify_id("cid6")
        self.assertEqual(prompt["state"], "closed")
        card = [m for m in self.store.list_messages(self.chat) if m["platform_message_id"] == sent.message_id][0]
        self.assertEqual(card["content"], "시간이 지나 닫혔어요")
        self.assertEqual([e["type"] for e in _drain(self.q)], ["prompt.resolved", "message.updated"])

    async def test_retire_without_notice_keeps_card_and_is_idempotent(self):
        await self.adapter.send_clarify(self.chat, "질문", None, "cid7", "sk1")
        _drain(self.q)
        await self.adapter.retire_clarify_card("cid7", "")
        self.assertEqual(self.store.list_messages(self.chat)[0]["content"], "질문")
        self.assertEqual([e["type"] for e in _drain(self.q)], ["prompt.resolved"])
        await self.adapter.retire_clarify_card("cid7", "")
        await self.adapter.retire_clarify_card("cid_unknown", "x")
        self.assertEqual(_drain(self.q), [])

    async def test_answer_expired_clarify(self):
        await self.adapter.send_clarify(self.chat, "q", None, "cid8", "sk1")
        pid = self.store.get_prompt_by_clarify_id("cid8")["id"]
        self.clarify_result = False
        status, prompt = await self.adapter.answer_prompt(pid, text="늦은 답")
        self.assertEqual((status, prompt["state"]), ("expired", "expired"))

    async def test_double_answer_resolves_once(self):
        gate = asyncio.Event()
        calls = []

        async def slow_resolve(session_key, choice):
            calls.append(choice)
            await gate.wait()
            return 1

        # A resolver that yields mid-call proves the claim, not just the lack of awaits, blocks the second answer.
        self.adapter.resolve_approval = slow_resolve
        sent = await self.adapter._send_exec_approval_prompt(self._approval())
        pid = self.store.get_prompt_by_message_id(sent.message_id)["id"]
        loop = asyncio.get_running_loop()
        loop.call_later(0.01, gate.set)
        results = await asyncio.gather(self.adapter.answer_prompt(pid, choice="once"),
                                       self.adapter.answer_prompt(pid, choice="deny"))
        self.assertEqual(sorted(s for s, _ in results), ["closed", "ok"])
        self.assertEqual(len(calls), 1)

    async def test_followup_context_prepended_once(self):
        item = self.store.add_inbox_item("incident", "오류 분석", "원인은 디스크 부족", source_job="j9")
        conv = self.adapter.start_followup(item["id"])
        self.assertEqual(conv["title"], "오류 분석")
        [sys_row] = self.store.list_messages(conv["chat_id"])
        self.assertEqual((sys_row["role"], sys_row["content"]), ("system", "📥 오류 분석\n\n원인은 디스크 부족"))
        self.assertIsNotNone(self.store.get_inbox_item(item["id"])["read_at"])
        self.assertIn("message.created", [e["type"] for e in _drain(self.q)])

        await _submit(self.adapter, conv["chat_id"], "왜 그래?", "f1")
        await _submit(self.adapter, conv["chat_id"], "고치려면?", "f2")
        self.assertEqual(self.handled[0].text,
                         FOLLOWUP_PREFIX.format(body="원인은 디스크 부족", text="왜 그래?"))
        self.assertIn("<report>\n원인은 디스크 부족\n</report>", self.handled[0].text)
        self.assertEqual(self.handled[1].text, "고치려면?")
        users = [m["content"] for m in self.store.list_messages(conv["chat_id"]) if m["role"] == "user"]
        self.assertEqual(users, ["왜 그래?", "고치려면?"])

    async def test_followup_context_restored_when_dispatch_fails(self):
        item = self.store.add_inbox_item("cron", "보고", "본문")
        chat_id = self.adapter.start_followup(item["id"])["chat_id"]

        async def boom(event):
            raise RuntimeError("boom")

        self.adapter.handle_message = boom
        msg, _ = self.adapter.store_user_message(chat_id, "질문", "f3")
        with self.assertRaises(RuntimeError):
            await self.adapter.dispatch_user_message(msg)
        self.assertEqual(self.store.pop_pending_context(chat_id), "본문")

    def test_hermes_sees_card_hooks_and_default_resolvers(self):
        # Hermes renders approvals as cards only when the hook is overridden, and looks up retire on the class.
        self.assertTrue(HermesAppAdapter.supports_exec_approval_buttons())
        self.assertTrue(callable(getattr(HermesAppAdapter, "retire_clarify_card", None)))
        fresh = HermesAppAdapter(PlatformConfig(enabled=True, extra={}), store=self.store, hub=self.hub)
        self.assertEqual(fresh.resolve_approval("sk_nothing_pending", "once"), 0)
        self.assertIs(fresh.resolve_clarify("cid_unknown", "x"), False)

    async def test_followup_unknown_item(self):
        self.assertIsNone(self.adapter.start_followup("i_nope"))



class AttachmentDispatchTest(AdapterTestBase):
    async def test_undo_route_moves_attachments_to_the_new_message(self):
        cached = pathlib.Path(self._tmp.name) / "p.png"
        cached.write_bytes(b"png")
        att = self.store.add_attachment("image", "p.png", "image/png", 3, str(cached), data=b"png")
        orig = self.store.add_message(self.chat, "user", "hi", attachment_ids=[att["id"]])
        msg = self.adapter.undo_route(orig["id"], "undo1")
        self.assertEqual([a["id"] for a in msg["attachments"]], [att["id"]])
        self.assertEqual(self.store.get_message(orig["id"])["attachments"], [])
        # clients learn of the move: updated events for both rows, and since-sync refetches them
        updates = {e["data"]["id"]: e["data"] for e in _drain(self.q) if e["type"] == "message.updated"}
        self.assertEqual(len(updates[msg["id"]]["attachments"]), 1)
        self.assertEqual(updates[orig["id"]]["attachments"], [])
        old = self.store.list_messages(self.chat, since=orig["updated_at"])
        self.assertEqual([(m["id"], m["attachments"]) for m in old if m["id"] == orig["id"]], [(orig["id"], [])])
        new = self.store.list_messages(msg["chat_id"], since=orig["updated_at"])
        self.assertEqual([(m["id"], len(m["attachments"])) for m in new], [(msg["id"], 1)])
        await self.adapter.dispatch_user_message(msg)
        self.assertEqual(self.handled[0].media_urls, [str(cached)])

    async def test_undo_of_queued_message_removes_the_original(self):
        key = self.adapter._source_session_key(self.adapter._source_for(self.chat))
        self.adapter._active_sessions[key] = asyncio.Event()
        self.addAsyncCleanup(self.adapter.disconnect)
        att = self.store.add_attachment("file", "보고서.pdf", "application/pdf", 3, "/cache/r.pdf")
        orig, _ = self.adapter.store_user_message(self.chat, "", "q1", attachment_ids=[att["id"]])
        self.assertEqual(orig["dispatch_state"], "queued")
        _drain(self.q)
        msg = self.adapter.undo_route(orig["id"], "undo1")
        self.assertIsNone(self.store.get_message(orig["id"]))
        self.assertEqual([a["id"] for a in msg["attachments"]], [att["id"]])
        self.assertEqual(self.store.get_conversation(msg["chat_id"])["title"], "보고서.pdf")  # attachment-only
        events = _drain(self.q)
        self.assertIn({"type": "message.deleted", "data": {"id": orig["id"], "chat_id": self.chat}}, events)
        self.assertNotIn(orig["id"], [e["data"].get("id") for e in events if e["type"] == "message.updated"])
        # the old chat's queue has nothing left to send
        self.assertIsNone(self.store.next_queued(self.chat))
        self.adapter._active_sessions.pop(key)
        self.adapter.kick_queue(self.chat)
        await asyncio.sleep(0.05)
        self.assertEqual(self.handled, [])

    async def test_dispatch_marks_files_not_inlined_and_text_formats_as_text(self):
        paths = []
        for name in ("p.png", "d.json", "c.yaml", "r.pdf"):
            path = pathlib.Path(self._tmp.name) / name
            path.write_bytes(b"x")
            paths.append(path)
        ids = [self.store.add_attachment(kind, p.name, mime, 1, str(p))["id"] for p, (kind, mime) in zip(paths, (
            ("image", "image/png"), ("file", "application/json"), ("file", "application/yaml"),
            ("file", "application/pdf")))]
        msg = self.store.add_message(self.chat, "user", "봐줘", attachment_ids=ids)
        await self.adapter.dispatch_user_message(msg)
        event = self.handled[0]
        self.assertEqual(event.media_text_inlined, [None, False, False, False])
        self.assertEqual(event.media_types, ["image/png", "text/plain", "text/plain", "application/pdf"])
        self.assertEqual(self.store.get_message(msg["id"])["attachments"][1]["mime"], "application/json")  # app view

    async def test_dispatch_recaches_file_pruned_by_core(self):
        gone = pathlib.Path(self._tmp.name) / "pruned.txt"  # never written: core already removed it
        att = self.store.add_attachment("file", "메모.txt", "text/plain", 5, str(gone), data=b"hello")
        recached = []

        def cache_document(data, filename):
            path = pathlib.Path(self._tmp.name) / f"new_{filename}"
            path.write_bytes(data)
            recached.append(path)
            return str(path)

        self.adapter.cache_document = cache_document
        msg = self.store.add_message(self.chat, "user", "", attachment_ids=[att["id"]])
        await self.adapter.dispatch_user_message(msg)
        self.assertEqual(self.handled[0].media_urls, [str(recached[0])])
        self.assertEqual(recached[0].read_bytes(), b"hello")
        self.assertEqual(self.store.get_attachment(att["id"])["path"], str(recached[0]))

    async def test_plain_message_has_no_media(self):
        msg = await _submit(self.adapter, self.chat, "hello", "p1")
        self.assertEqual(msg["attachments"], [])
        self.assertEqual((self.handled[0].media_urls, self.handled[0].message_type.name), ([], "TEXT"))


class SettingsTest(AdapterTestBase):
    """/model and /reasoning handed to core for one conversation."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.adapter.QUEUE_POLL_FAST = self.adapter.QUEUE_POLL_SLOW = 0.005
        self.adapter.QUEUE_START_TIMEOUT = 0.02
        self.adapter.catalog = FakeCatalog()
        self.key = self.adapter._source_session_key(self.adapter._source_for(self.chat))
        self.addAsyncCleanup(self.adapter.disconnect)

    async def _settle(self, n=20):
        for _ in range(n):
            await asyncio.sleep(0.01)

    def _set(self, model, reasoning):
        self.store.set_settings(self.chat, model=model, reasoning=reasoning)

    async def test_commands_go_to_the_chat_session_in_order(self):
        self._set({"provider": "openrouter", "id": "anthropic/claude-fable-5"}, "high")
        self.adapter.apply_settings(self.chat)
        await self._settle()
        self.assertEqual([e.text for e in self.handled],
                         ["/model anthropic/claude-fable-5 --provider openrouter --session", "/reasoning high"])
        self.assertEqual([e.source.chat_id for e in self.handled], [self.chat] * 2)
        self.assertEqual([e.get_command() for e in self.handled], ["model", "reasoning"])

    async def test_reset_sends_default_model_and_reasoning_reset(self):
        self._set(None, None)
        self.adapter.apply_settings(self.chat)
        await self._settle()
        self.assertEqual([e.text for e in self.handled],
                         ["/model gpt-6.1-sol --provider openai-codex --session", "/reasoning reset"])

    async def test_only_the_changed_setting_is_sent(self):
        self._set(None, "low")
        self.adapter.apply_settings(self.chat, model=False)
        await self._settle()
        self.assertEqual([e.text for e in self.handled], ["/reasoning low"])

    async def test_settings_change_waits_for_running_turn(self):
        self.adapter._active_sessions[self.key] = asyncio.Event()
        self._set(None, "max")
        self.adapter.apply_settings(self.chat, model=False)
        await self._settle(10)
        self.assertEqual(self.handled, [])  # nothing injected while the turn runs, and it is not interrupted
        self.assertIn(self.key, self.adapter._active_sessions)
        self.adapter._active_sessions.pop(self.key)
        await self._settle()
        self.assertEqual([e.text for e in self.handled], ["/reasoning max"])

    async def test_settings_go_before_messages_sent_after_and_after_messages_sent_before(self):
        self.adapter._active_sessions[self.key] = asyncio.Event()
        await _submit(self.adapter, self.chat, "전", "c1")
        self._set(None, "low")
        self.adapter.apply_settings(self.chat, model=False)
        late = await _submit(self.adapter, self.chat, "후", "c2")
        self.assertEqual(late["dispatch_state"], "queued")

        async def handle(event):
            self.handled.append(event)
            self.adapter._active_sessions[self.key] = asyncio.Event()
            asyncio.get_running_loop().call_later(0.03, lambda: self.adapter._active_sessions.pop(self.key, None))

        self.adapter.handle_message = handle
        self.adapter._active_sessions.pop(self.key)
        await self._settle(60)
        self.assertEqual([e.text for e in self.handled], ["전", "/reasoning low", "후"])

    async def test_message_after_change_on_idle_chat_queues_behind_it(self):
        self._set(None, "low")
        self.adapter.apply_settings(self.chat, model=False)
        msg = await _submit(self.adapter, self.chat, "다음", "c1")
        self.assertEqual(msg["dispatch_state"], "queued")
        await self._settle(30)
        self.assertEqual([e.text for e in self.handled], ["/reasoning low", "다음"])

    async def test_model_command_reply_not_stored(self):
        async def reply(event):
            return "✅ Model switched to **x** (session only)"

        self.adapter.set_message_handler(reply)
        del self.adapter.handle_message  # real base implementation: reply goes through _process_message_background
        self._set({"provider": "openrouter", "id": "m"}, "low")
        self.adapter.apply_settings(self.chat)
        await self._settle(60)
        self.assertEqual(self.store.list_messages(self.chat), [])
        later = await self.adapter.send(self.chat, "진짜 답변")
        self.assertTrue(later.success)
        self.assertEqual([m["content"] for m in self.store.list_messages(self.chat)], ["진짜 답변"])

    async def test_command_reply_not_stored_on_inline_path(self):
        self.adapter._active_sessions[self.key] = asyncio.Event()  # a turn runs: core answers inline

        async def reply(event):
            return EphemeralReply("Reasoning set") if event.get_command() == "reasoning" else "switched"

        self.adapter.set_message_handler(reply)
        del self.adapter.handle_message
        await self.adapter.handle_message(self.adapter._command_event(self.chat, "/reasoning high"))
        await self.adapter.handle_message(self.adapter._command_event(self.chat, "/model x --session"))
        await self._settle()
        self.assertEqual(self.store.list_messages(self.chat), [])

    def _real_handler(self, handler):
        self.adapter.set_message_handler(handler)
        del self.adapter.handle_message  # real base implementation

    async def test_cost_guard_confirmation_is_resolved_once_for_own_model_command(self):
        resolved = []

        async def resolve(session_key, confirm_id, choice):
            resolved.append((session_key, confirm_id, choice))
            return "✅ Model switched"

        self.adapter.resolve_slash_confirm = resolve
        sent = []

        async def handler(event):
            if event.get_command() == "model":  # core: _request_slash_confirm -> adapter.send_slash_confirm
                result = await self.adapter.send_slash_confirm(
                    event.source.chat_id, "t", "m", "sess", "7", metadata=None)
                sent.append(result.success)
                return None
            return "ok"

        self._real_handler(handler)
        self._set({"provider": "openrouter", "id": "m"}, None)
        self.adapter.apply_settings(self.chat, reasoning=False)
        await self._settle(60)
        self.assertEqual((sent, resolved), ([True], [("sess", "7", "once")]))
        self.assertEqual(self.store.list_messages(self.chat), [])
        self.assertEqual(self.store.get_conversation(self.chat)["model"], {"provider": "openrouter", "id": "m"})

    async def test_other_confirmations_keep_core_default(self):
        result = await self.adapter.send_slash_confirm(self.chat, "t", "m", "sess", "1")
        self.assertFalse(result.success)

        async def handler(event):
            return (await self.adapter.send_slash_confirm(self.chat, "t", "m", "sess", "2")).success and None

        self._real_handler(handler)  # a user-typed /model (not the plugin's own event) is not auto-confirmed
        event = MessageEvent(text="/model x", source=self.adapter._source_for(self.chat))
        calls = []
        self.adapter.resolve_slash_confirm = lambda *a: calls.append(a)
        await self.adapter.handle_message(event)
        await self._settle(10)
        self.assertEqual(calls, [])

    async def test_failed_confirmation_reverts(self):
        async def resolve(*args):
            return None  # stale: nothing was switched

        self.adapter.resolve_slash_confirm = resolve

        async def handler(event):
            await self.adapter.send_slash_confirm(event.source.chat_id, "t", "m", "s", "1")

        self._real_handler(handler)
        self._set({"provider": "openrouter", "id": "m"}, None)
        self.adapter.apply_settings(self.chat, reasoning=False)
        await self._settle(60)
        self.assertIsNone(self.store.get_conversation(self.chat)["model"])

    async def test_core_error_reply_reverts_model_and_publishes(self):
        texts = []

        async def handler(event):
            texts.append(event.text)
            return "❌ Error: unknown model"

        self._real_handler(handler)
        self._set({"provider": "openrouter", "id": "bad"}, "high")
        self.adapter.apply_settings(self.chat, previous={"model": None, "reasoning": "low"})
        q = self.hub.subscribe()
        await self._settle(60)
        self.assertEqual(texts, ["/model bad --provider openrouter --session"])  # reasoning command dropped
        conv = self.store.get_conversation(self.chat)
        self.assertEqual((conv["model"], conv["reasoning"]), (None, "low"))
        events = [e for e in _drain(q) if e["type"] == "conversation.updated"]
        self.assertEqual(events[-1]["data"], {"chat_id": self.chat, "model": None, "reasoning": "low"})
        self.assertEqual(self.store.list_messages(self.chat), [])

    async def test_core_reasoning_error_reverts_only_reasoning(self):
        async def handler(event):
            return "⚠️ Unknown argument: `x`" if event.get_command() == "reasoning" else "Model switched to `m`"

        self._real_handler(handler)
        model = {"provider": "openrouter", "id": "m"}
        self._set(model, "max")
        self.adapter.apply_settings(self.chat, previous={"model": None, "reasoning": None})
        await self._settle(80)
        conv = self.store.get_conversation(self.chat)
        self.assertEqual((conv["model"], conv["reasoning"]), (model, None))

    async def test_default_resolution_failure_keeps_pending_then_succeeds(self):
        calls = []

        class Flaky(FakeCatalog):
            async def get(self):
                calls.append(1)
                if len(calls) == 1:
                    raise RuntimeError("catalog down")
                return await super().get()

        self.adapter.catalog = Flaky()
        self.adapter.QUEUE_POLL_SLOW = 0.01
        self._set(None, None)
        with self.assertLogs("hermes_app.adapter", "WARNING"):
            self.adapter.apply_settings(self.chat)
            await self._settle(50)
        self.assertEqual([e.text for e in self.handled],
                         ["/model gpt-6.1-sol --provider openai-codex --session", "/reasoning reset"])

    async def test_default_resolution_gives_up_and_reverts(self):
        class Down:
            async def get(self):
                raise RuntimeError("down")

        self.adapter.catalog = Down()
        self.adapter.QUEUE_POLL_SLOW = 0.005
        self._set(None, None)
        prev = {"model": {"provider": "openrouter", "id": "m"}, "reasoning": "low"}
        with self.assertLogs("hermes_app.adapter", "WARNING"):
            self.adapter.apply_settings(self.chat, previous=prev)
            await self._settle(60)
        self.assertEqual(self.handled, [])
        self.assertNotIn(self.chat, self.adapter._settings_pending)
        self.assertEqual(self.store.get_conversation(self.chat)["model"], prev["model"])

    async def test_stored_settings_reapplied_on_first_dispatch_after_start(self):
        self._set({"provider": "openrouter", "id": "m"}, "low")
        await _submit(self.adapter, self.chat, "안녕", "c1")
        self.assertEqual([e.text for e in self.handled],
                         ["/model m --provider openrouter --session", "/reasoning low", "안녕"])
        await _submit(self.adapter, self.chat, "또", "c2")
        self.assertEqual(len(self.handled), 4)  # only once per chat

    async def test_core_skew_refusal_counts_as_failure(self):
        from agent.i18n import t
        from hermes_app.adapter import _is_core_failure
        bare = t("gateway.model.err_skew", boot_rev="abc123", disk_rev="def456")
        self.assertTrue(_is_core_failure(bare))  # even without core's error_prefix around it
        self.assertTrue(_is_core_failure(t("gateway.model.error_prefix", error=bare)))
        self.assertFalse(_is_core_failure("Model switched to `m`"))

    async def test_messages_queue_until_both_settings_commands_are_through(self):
        seen = []

        async def handle(event):
            self.handled.append(event)
            if event.get_command() == "model":
                # between the two commands no turn runs and nothing is pending: the change itself must hold the line
                seen.append(self.adapter.should_queue(self.chat))
                seen.append((await _submit(self.adapter, self.chat, "사이", "c1"))["dispatch_state"])

        self.adapter.handle_message = handle
        self._set({"provider": "openrouter", "id": "m"}, "high")
        self.adapter.apply_settings(self.chat)
        await self._settle(60)
        self.assertEqual(seen, [True, "queued"])
        self.assertEqual([e.text for e in self.handled],
                         ["/model m --provider openrouter --session", "/reasoning high", "사이"])
        self.assertFalse(self.adapter.should_queue(self.chat))

    async def test_model_values_that_could_smuggle_flags_are_never_sent(self):
        from hermes_app.adapter import _command_token
        self.assertEqual(_command_token("anthropic/claude-fable-5:free"), "anthropic/claude-fable-5:free")
        for bad in ("m --global", "--global", "\u2014global", "a\tb", ""):
            with self.assertRaises(ValueError):
                _command_token(bad)
        prev = {"model": None, "reasoning": "low"}
        self._set({"provider": "openrouter", "id": "m --global"}, "high")
        with self.assertLogs("hermes_app.adapter", "WARNING"):
            self.adapter.apply_settings(self.chat, previous=prev)
            await self._settle(30)
        self.assertEqual(self.handled, [])
        conv = self.store.get_conversation(self.chat)
        self.assertEqual((conv["model"], conv["reasoning"]), (None, "low"))  # given up at once, not retried

    async def test_refused_reapply_keeps_stored_settings_and_retries_next_dispatch(self):
        refuse = [True]

        async def handle(event):
            self.handled.append(event)
            if event.get_command() == "model" and refuse[0]:
                self.adapter._command_failures[self.chat] = "Error: stale code"  # what _note_own_reply records

        self.adapter.handle_message = handle
        model = {"provider": "openrouter", "id": "m"}
        self._set(model, "low")
        with self.assertLogs("hermes_app.adapter", "WARNING"):
            await _submit(self.adapter, self.chat, "하나", "c1")
        self.assertEqual([e.text for e in self.handled], ["/model m --provider openrouter --session", "하나"])
        conv = self.store.get_conversation(self.chat)
        self.assertEqual((conv["model"], conv["reasoning"]), (model, "low"))  # the owner's choice is kept
        self.assertNotIn(self.chat, self.adapter._settings_synced)
        refuse[0] = False
        self.handled.clear()
        await _submit(self.adapter, self.chat, "둘", "c2")
        self.assertEqual([e.text for e in self.handled],
                         ["/model m --provider openrouter --session", "/reasoning low", "둘"])
        self.assertIn(self.chat, self.adapter._settings_synced)

    async def test_reset_command_reapplies_stored_settings_before_the_next_message(self):
        self._set({"provider": "provider-a", "id": "model-a"}, "high")
        commands = ["/model model-a --provider provider-a --session", "/reasoning high"]
        await _submit(self.adapter, self.chat, "하나", "c1")
        for text, cid in (("/reset", "c2"), ("둘", "c3"), ("셋", "c4")):
            await _submit(self.adapter, self.chat, text, cid)
        # core's /reset opens a session on the profile default: the stored choice goes in again, once
        self.assertEqual([e.text for e in self.handled], [*commands, "하나", "/reset", *commands, "둘", "셋"])

    async def test_new_command_alias_and_bot_suffix_count_as_a_new_session(self):
        self._set({"provider": "provider-a", "id": "model-a"}, None)
        for text, cid in (("하나", "c1"), ("/NEW@bot", "c2"), ("둘", "c3")):
            await _submit(self.adapter, self.chat, text, cid)
        self.assertEqual([e.text for e in self.handled][-2:], ["/model model-a --provider provider-a --session", "둘"])

    async def test_reset_without_stored_settings_sends_nothing_extra(self):
        for text, cid in (("하나", "c1"), ("/reset", "c2"), ("둘", "c3")):
            await _submit(self.adapter, self.chat, text, cid)
        self.assertEqual([e.text for e in self.handled], ["하나", "/reset", "둘"])

    def _fake_core(self):
        """Core's route entry (session id, persisted /model override) and in-memory reasoning override for the chat,
        set by the plugin's own commands as core would."""
        core = SimpleNamespace(sid="session-1", model=None, reasoning=None)
        runner = SimpleNamespace(
            _profile_name_for_source=lambda *args, **kwargs: None,
            session_store=SimpleNamespace(peek_session_id=lambda key: core.sid if key == self.key else None,
                                          get_model_override=lambda key: core.model if key == self.key else None),
            _peek_session_state=lambda key: SimpleNamespace(
                conversation=SimpleNamespace(reasoning_override=core.reasoning)) if key == self.key else None)
        self.adapter.gateway_runner = runner

        async def handle(event):
            self.handled.append(event)
            if event.get_command() == "model":
                core.model = {"model": event.get_command_args().split()[0]}
            elif event.get_command() == "reasoning":
                core.reasoning = {"effort": event.get_command_args()}

        self.adapter.handle_message = handle
        return core

    def _boundary(self, core, sid):
        """A conversation boundary core made on its own (/resume, a suspended or compression-exhausted route)."""
        core.sid, core.model, core.reasoning = sid, None, None

    async def test_core_session_boundary_reapplies_stored_settings_once(self):
        core = self._fake_core()
        self._set({"provider": "provider-b", "id": "model-b"}, "low")
        commands = ["/model model-b --provider provider-b --session", "/reasoning low"]
        await _submit(self.adapter, self.chat, "하나", "c1")
        await _submit(self.adapter, self.chat, "둘", "c2")  # same session: nothing again
        self._boundary(core, "session-2")
        await _submit(self.adapter, self.chat, "셋", "c3")
        await _submit(self.adapter, self.chat, "넷", "c4")
        self.assertEqual([e.text for e in self.handled], [*commands, "하나", "둘", *commands, "셋", "넷"])

    async def test_compression_rotation_keeps_settings_and_sends_nothing(self):
        core = self._fake_core()
        self._set({"provider": "provider-b", "id": "model-b"}, "low")
        await _submit(self.adapter, self.chat, "하나", "c1")
        core.sid = "session-1-compressed"  # new id, same conversation: core kept both overrides
        await _submit(self.adapter, self.chat, "둘", "c2")
        self.assertEqual([e.text for e in self.handled][-2:], ["하나", "둘"])
        core.reasoning = None  # only the reasoning level is gone: only it goes in again
        core.sid = "session-1-compressed-2"
        await _submit(self.adapter, self.chat, "셋", "c3")
        self.assertEqual([e.text for e in self.handled][-2:], ["/reasoning low", "셋"])

    async def test_resume_resends_only_when_core_switched_the_conversation(self):
        core = self._fake_core()
        self._set({"provider": "provider-a", "id": "model-a"}, None)
        command = "/model model-a --provider provider-a --session"
        await _submit(self.adapter, self.chat, "하나", "c1")
        await _submit(self.adapter, self.chat, "/resume", "c2")  # bare /resume only lists sessions
        await _submit(self.adapter, self.chat, "둘", "c3")
        await _submit(self.adapter, self.chat, "/resume older", "c4")
        self._boundary(core, "session-0")  # what core's /resume did
        await _submit(self.adapter, self.chat, "셋", "c5")
        self.assertEqual([e.text for e in self.handled],
                         [command, "하나", "/resume", "둘", "/resume older", command, "셋"])

    async def test_only_new_and_its_alias_count_as_a_reset(self):
        self._set({"provider": "provider-a", "id": "model-a"}, None)
        command = "/model model-a --provider provider-a --session"
        await _submit(self.adapter, self.chat, "하나", "c1")
        await _submit(self.adapter, self.chat, "/newline", "c2")  # another word, not /new
        await _submit(self.adapter, self.chat, "둘", "c3")
        await _submit(self.adapter, self.chat, "  /reset", "c4")  # core reads it as /reset too
        await _submit(self.adapter, self.chat, "셋", "c5")
        texts = [e.text for e in self.handled]
        self.assertEqual(texts.count(command), 2)
        self.assertEqual(texts[-2:], [command, "셋"])
        self.assertEqual(texts[2:4], ["/newline", "둘"])

    async def test_unreadable_core_session_warns_once_per_chat(self):
        def broken(key):
            raise RuntimeError("store")

        self.adapter.gateway_runner = SimpleNamespace(_profile_name_for_source=lambda *args, **kwargs: None,
                                                      session_store=SimpleNamespace(peek_session_id=broken))
        with self.assertLogs("hermes_app.adapter", "WARNING") as logs:
            for i in range(3):
                await _submit(self.adapter, self.chat, f"m{i}", f"c{i}")
        self.assertEqual(sum("core session of a chat unresolved" in line for line in logs.output), 1)

    async def test_deleting_a_chat_forgets_its_settings_bookkeeping(self):
        self._fake_core()
        self._set({"provider": "provider-a", "id": "model-a"}, None)
        await _submit(self.adapter, self.chat, "하나", "c1")
        self.assertIn(self.chat, self.adapter._settings_session)
        await self.adapter.purge_conversation(self.chat)
        self.assertNotIn(self.chat, self.adapter._settings_session)
        self.assertNotIn(self.chat, self.adapter._settings_synced)

    async def test_gateway_restart_reapplies_stored_settings(self):
        self._set({"provider": "provider-a", "id": "model-a"}, "low")
        await _submit(self.adapter, self.chat, "하나", "c1")
        restarted = HermesAppAdapter(PlatformConfig(enabled=True, extra={}), store=self.store, hub=self.hub)
        restarted.catalog = FakeCatalog()
        handled = []

        async def handle(event):
            handled.append(event)

        restarted.handle_message = handle
        await _submit(restarted, self.chat, "둘", "c2")
        await _submit(restarted, self.chat, "셋", "c3")
        self.assertEqual([e.text for e in handled],
                         ["/model model-a --provider provider-a --session", "/reasoning low", "둘", "셋"])

    async def test_default_chat_sends_nothing_extra_on_first_dispatch(self):
        await _submit(self.adapter, self.chat, "안녕", "c1")
        self.assertEqual([e.text for e in self.handled], ["안녕"])


class _StoreBackedCore:
    """Core's route store for real (gateway/session.py ``SessionStore`` in a temp dir, state.db pinned off) under the
    parts of core a chat's model goes through, following core's code: ``/model --session`` creates the route before it
    persists the override (slash_commands_model.py ``_record_model_switch``) and keeps it in the conversation scope;
    ``/new`` / ``/reset`` clears that scope and replaces the route (slash_commands_session.py, session.py
    ``reset_session``); a turn uses the in-memory override, else the persisted one (run_agent_cache.py
    ``_rehydrate_session_model_override``), else the default. ``turns`` records the model each message ran on."""

    DEFAULT = "default-model"

    def __init__(self, sessions_dir: pathlib.Path):
        from gateway.config import GatewayConfig
        from gateway.session import SessionStore
        self.session_store = SessionStore(sessions_dir, GatewayConfig())
        self.session_store._db = None  # never the live state.db
        self.memory: dict[str, dict] = {}  # session key -> conversation scope: model / reasoning overrides
        self.turns: list[str] = []

    def _profile_name_for_source(self, *args, **kwargs):
        return None

    def _peek_session_state(self, key):
        scope = self.memory.get(key)
        return None if scope is None else SimpleNamespace(
            conversation=SimpleNamespace(reasoning_override=scope.get("reasoning")))

    def restart(self):
        self.memory.clear()

    async def handle(self, event):
        store = self.session_store
        key = store._generate_session_key(event.source)
        command = event.get_command()
        if command == "model":
            model, _, rest = event.get_command_args().partition(" --provider ")
            override = {"model": model, "provider": rest.split()[0]}
            store.get_or_create_session(event.source)
            store.set_model_override(key, override)
            self.memory.setdefault(key, {})["model"] = override
        elif command == "reasoning":
            self.memory.setdefault(key, {})["reasoning"] = {"effort": event.get_command_args()}
        elif command in ("new", "reset"):
            self.memory.pop(key, None)
            if store.reset_session(key) is None:
                store.get_or_create_session(event.source, force_new=True)
        else:
            store.get_or_create_session(event.source)
            override = self.memory.get(key, {}).get("model") or store.get_model_override(key)
            if override is not None:
                self.memory.setdefault(key, {})["model"] = override
            self.turns.append(override["model"] if override else self.DEFAULT)


class SettingsCoreStoreTest(AdapterTestBase):
    """A new chat's chosen model against core's real route store: every message runs on it, also after a reset."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.adapter.QUEUE_POLL_FAST = self.adapter.QUEUE_POLL_SLOW = 0.005
        self.adapter.QUEUE_START_TIMEOUT = 0.02
        self.adapter.catalog = FakeCatalog()
        home = pathlib.Path(self._tmp.name) / "home"
        patcher = mock.patch.dict("os.environ", {"HERMES_HOME": str(home)})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.core = _StoreBackedCore(home / "sessions")
        self.adapter.gateway_runner = self.core

        async def handle(event):
            self.handled.append(event)
            await self.core.handle(event)

        self.adapter.handle_message = handle
        # disconnect() makes core write gateway_state.json under HERMES_HOME from a background thread: wait for that
        # write, or it can land while the temp dir is being removed.
        from gateway.status import flush_runtime_status
        self.addCleanup(lambda: self.assertTrue(flush_runtime_status(timeout=30)))
        self.addAsyncCleanup(self.adapter.disconnect)
        # What POST /messages does for a new chat with a chosen model (server.py post_message).
        self.store.set_settings(self.chat, model={"provider": "provider-a", "id": "model-a"}, reasoning="high")
        self.adapter.apply_settings(self.chat)

    async def _send(self, *texts):
        for i, text in enumerate(texts):
            await _submit(self.adapter, self.chat, text, f"{text}-{len(self.handled)}-{i}")
            for _ in range(40):  # the first message queues behind /model and /reasoning
                if self.store.next_queued(self.chat) is None and not self.adapter._chat_busy(self.chat):
                    break
                await asyncio.sleep(0.01)

    async def test_first_message_and_the_rest_run_on_the_chosen_model(self):
        await self._send("하나", "둘")
        self.assertEqual(self.core.turns, ["model-a", "model-a"])
        key = self.adapter._source_session_key(self.adapter._source_for(self.chat))
        self.assertEqual(self.core.session_store.get_model_override(key)["model"], "model-a")

    async def test_a_typed_reset_keeps_the_chosen_model(self):
        await self._send("하나", "/reset", "둘", "셋")
        self.assertEqual(self.core.turns, ["model-a"] * 3)
        self.assertEqual([e.text for e in self.handled].count("/model model-a --provider provider-a --session"), 2)

    async def test_a_gateway_restart_keeps_the_chosen_model(self):
        await self._send("하나")
        self.core.restart()
        await self._send("둘")
        self.assertEqual(self.core.turns, ["model-a", "model-a"])


class FakeCatalog:
    async def get(self):
        return {"default": {"provider": "openai-codex", "model": "gpt-6.1-sol", "reasoning": "medium"},
                "providers": []}


class QueueTest(AdapterTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.adapter.QUEUE_POLL_FAST = self.adapter.QUEUE_POLL_SLOW = 0.005
        self.adapter.QUEUE_START_TIMEOUT = 0.05
        self.key = self.adapter._source_session_key(self.adapter._source_for(self.chat))
        self.addAsyncCleanup(self.adapter.disconnect)

    def _run(self):
        self.adapter._active_sessions[self.key] = asyncio.Event()

    def _finish(self):
        self.adapter._active_sessions.pop(self.key, None)

    async def _settle(self, n=20):
        for _ in range(n):
            await asyncio.sleep(0.01)

    async def test_message_while_running_is_queued(self):
        self._run()
        msg = await _submit(self.adapter, self.chat, "대기", "c1")
        self.assertEqual(msg["dispatch_state"], "queued")
        await self._settle(3)
        self.assertEqual(self.handled, [])
        self._finish()
        await self._settle()
        self.assertEqual([e.text for e in self.handled], ["대기"])
        self.assertEqual(self.store.get_message(msg["id"])["dispatch_state"], "delivered")

    async def test_queue_drains_in_order_after_turn_end(self):
        self._run()
        for i in range(3):
            await _submit(self.adapter, self.chat, f"m{i}", f"c{i}")

        async def handle(event):  # like core: the session guard is taken before handle_message returns
            self.assertFalse(self.adapter.is_turn_running(self.chat))  # never handed over mid-turn
            self.handled.append(event)
            self._run()

        self.adapter.handle_message = handle
        for i in range(3):
            self._finish()
            await self._settle(10)
            self.assertEqual([e.text for e in self.handled], [f"m{j}" for j in range(i + 1)])

    async def test_drain_waits_for_guard_set_after_handoff(self):
        """The guard can appear a moment after handle_message returns: the next message must still wait."""
        self._run()
        for i in range(2):
            await _submit(self.adapter, self.chat, f"m{i}", f"c{i}")

        async def handle(event):
            self.handled.append(event)
            asyncio.get_running_loop().call_later(0.02, self._run)

        self.adapter.handle_message = handle
        self.adapter.QUEUE_START_TIMEOUT = 1.0
        self._finish()
        await self._settle(10)
        self.assertEqual([e.text for e in self.handled], ["m0"])
        self._finish()
        await self._settle(10)
        self.assertEqual([e.text for e in self.handled], ["m0", "m1"])

    async def test_new_message_queues_behind_existing_queue_even_when_idle(self):
        self._run()
        await _submit(self.adapter, self.chat, "a", "c1")
        self._finish()
        msg = await _submit(self.adapter, self.chat, "b", "c2")
        self.assertEqual(msg["dispatch_state"], "queued")
        await self._settle()
        self.assertEqual([e.text for e in self.handled], ["a", "b"])

    async def test_queued_message_dispatched_once_after_stop(self):
        self._run()
        await _submit(self.adapter, self.chat, "다음", "c1")
        self.assertTrue(await self.adapter.stop(self.chat))
        await self._settle(5)
        self.assertEqual([e.text for e in self.handled], ["/stop"])  # held: core has not released the session
        self._finish()
        await self._settle()
        self.assertEqual([e.text for e in self.handled], ["/stop", "다음"])
        self.assertFalse(await self.adapter.stop(self.chat))
        await self._settle(5)
        self.assertEqual([e.text for e in self.handled], ["/stop", "다음"])

    async def test_send_while_handoff_in_flight_queues(self):
        """Two sends to an idle chat back to back: the first hand-off is decided but its task has not reached
        handle_message yet; the second must queue and go only after the first turn."""
        first, _ = self.adapter.store_user_message(self.chat, "첫째", "c1")
        self.assertEqual(first["dispatch_state"], "pending")
        self.adapter.reserve_dispatch(self.chat)  # what the server does synchronously before spawning the task
        second, _ = self.adapter.store_user_message(self.chat, "둘째", "c2")
        self.assertEqual(second["dispatch_state"], "queued")
        self.adapter.kick_queue(self.chat)
        await self._settle(3)
        self.assertEqual(self.handled, [])  # the drain waits for the in-flight hand-off

        async def handle(event):  # like core: the turn's guard is taken before handle_message returns
            self.handled.append(event)
            self._run()

        self.adapter.handle_message = handle
        await self.adapter.dispatch_user_message(first, reserved=True)
        self.assertEqual(self.adapter._dispatching, {})
        await self._settle(5)
        self.assertEqual([e.text for e in self.handled], ["첫째"])
        self._finish()
        await self._settle()
        self.assertEqual([e.text for e in self.handled], ["첫째", "둘째"])

    async def test_hook_wakes_queue(self):
        self.adapter.QUEUE_POLL_FAST = self.adapter.QUEUE_POLL_SLOW = 30
        self._run()
        await _submit(self.adapter, self.chat, "x", "c1")
        await self._settle(3)
        self._finish()
        await self._settle(3)
        self.assertEqual(self.handled, [])  # asleep in the long poll
        from gateway.platforms.base import ProcessingOutcome
        event = MessageEvent(text="y", source=self.adapter._source_for(self.chat))
        await self.adapter.on_processing_complete(event, ProcessingOutcome.SUCCESS)
        await self._settle(5)
        self.assertEqual([e.text for e in self.handled], ["x"])

    async def test_hook_after_disconnect_starts_nothing(self):
        self._run()
        await _submit(self.adapter, self.chat, "x", "c1")
        await self.adapter.disconnect()
        self._finish()
        from gateway.platforms.base import ProcessingOutcome
        event = MessageEvent(text="y", source=self.adapter._source_for(self.chat))
        await self.adapter.on_processing_complete(event, ProcessingOutcome.SUCCESS)
        await self._settle(5)
        self.assertEqual(self.handled, [])
        self.assertEqual(self.adapter._drain_tasks, {})

    async def test_cancel_vs_dispatch_race(self):
        self._run()
        msg = await _submit(self.adapter, self.chat, "취소될 것", "c1")
        self.assertTrue(self.store.cancel_queued(msg["id"]))
        self._finish()
        await self._settle(5)
        self.assertEqual(self.handled, [])
        self._run()
        msg = await _submit(self.adapter, self.chat, "넘어갈 것", "c2")
        self.assertTrue(self.store.claim_queued(msg["id"]))  # the drain got there first
        self.assertFalse(self.store.cancel_queued(msg["id"]))
        self.assertFalse(self.store.claim_queued(msg["id"]))

    async def test_answering_ignores_queued(self):
        self._run()
        await _submit(self.adapter, self.chat, "대기", "c1")
        row = [c for c in self.store.list_conversations() if c["chat_id"] == self.chat][0]
        self.assertFalse(row["answering"])

    async def test_restart_keeps_queued(self):
        self._run()
        msg = await _submit(self.adapter, self.chat, "남음", "c1")
        self.store.add_message(self.chat, "user", "멈춘 것")  # a pending hand-off cut off by the restart
        self.assertEqual(len(self.store.fail_stuck_dispatches()), 1)
        self.assertEqual(self.store.get_message(msg["id"])["dispatch_state"], "queued")
        self.assertEqual(self.store.chats_with_queued(), [self.chat])
        self._finish()
        self.adapter.kick_queue(self.chat)  # what connect() does for chats_with_queued()
        await self._settle()
        self.assertEqual([e.text for e in self.handled], ["남음"])

    async def test_failed_queued_handoff_is_marked_failed_and_next_still_goes(self):
        self._run()
        first = await _submit(self.adapter, self.chat, "실패", "c1")
        await _submit(self.adapter, self.chat, "다음", "c2")

        async def handle(event):
            if event.text == "실패":
                raise RuntimeError("x")
            self.handled.append(event)

        self.adapter.handle_message = handle
        self._finish()
        with self.assertLogs("hermes_app.adapter", level="WARNING"):
            await self._settle()
        self.assertEqual(self.store.get_message(first["id"])["dispatch_state"], "failed")
        self.assertEqual([e.text for e in self.handled], ["다음"])

    async def test_voice_instruction_on_queued_voice_turn_only(self):
        from hermes_app.adapter import VOICE_INSTRUCTION
        self._run()
        voice = await _submit(self.adapter, self.chat, "날씨", "v1", via="voice")
        await _submit(self.adapter, self.chat, "typed", "v2")
        self._finish()
        await self._settle()
        self.assertEqual([e.text for e in self.handled], [f"{VOICE_INSTRUCTION}\n날씨", "typed"])
        self.assertEqual(self.store.get_message(voice["id"])["content"], "날씨")  # stored text stays as spoken
        self.assertEqual(self.handled[0].raw_message["content"], "날씨")


async def _loop_drained() -> None:
    """Return once every callback already handed to the running loop has run (call_soon is FIFO)."""
    done = asyncio.get_running_loop().create_future()
    asyncio.get_running_loop().call_soon(done.set_result, None)
    await done


class ToolHookTest(AdapterTestBase):
    """Structured tool cards from core's pre/post_tool_call hooks (called from worker threads)."""

    SECRET = "sk-proj-" + "a1B2c3D4" * 5

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.adapter._loop = asyncio.get_running_loop()
        env = {"HERMES_SESSION_PLATFORM": "hermes-app", "HERMES_SESSION_CHAT_ID": self.chat}
        patcher = mock.patch("hermes_app.adapter.get_session_env", lambda name, default="": env.get(name, default))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.env = env
        self.adapter._turn_open.add(self.chat)  # a turn of this chat is running (dispatch -> processing complete)

    async def hook(self, which, **kw):
        await asyncio.to_thread(getattr(self.adapter, f"on_{which}_tool_call"), **kw)
        await _loop_drained()  # the loop has run what the hook handed over

    def tool_rows(self):
        return [m for m in self.store.list_messages(self.chat) if m["role"] == "tool"]

    async def test_pre_tool_call_creates_running_tool_row(self):
        await self.hook("pre", tool_name="terminal", args={"command": "ls -la"}, tool_call_id="call_1")
        (row,) = self.tool_rows()
        self.assertEqual((row["tool"]["call_id"], row["tool"]["name"], row["tool"]["status"]),
                         ("call_1", "terminal", "running"))
        self.assertEqual(row["tool"]["summary"], "terminal ls -la")
        self.assertIsNone(row["tool"]["result"])
        self.assertEqual([e["type"] for e in _drain(self.q)], ["message.created"])

    async def test_post_tool_call_updates_status_duration_result(self):
        for status, expected, err in (("ok", "ok", None), ("error", "failed", "boom")):
            call = f"call_{status}"
            await self.hook("pre", tool_name="terminal", args={"command": "x"}, tool_call_id=call)
            _drain(self.q)
            await self.hook("post", tool_name="terminal", args={"command": "x"}, result='{"output": "done"}',
                            tool_call_id=call, duration_ms=1234, status=status, error_message=err)
            tool = next(m for m in self.tool_rows() if m["tool"]["call_id"] == call)["tool"]
            self.assertEqual((tool["status"], tool["duration_ms"], tool["error"]), (expected, 1234, err))
            self.assertIn("done", tool["result"])
            self.assertEqual([e["type"] for e in _drain(self.q)], ["message.updated"])
        self.assertEqual(len(self.tool_rows()), 2)  # updated in place, no second row per call

    async def test_post_without_pre_creates_finished_row(self):
        await self.hook("post", tool_name="read_file", args={"path": "/a"}, result="{}", tool_call_id="c9",
                        duration_ms=5, status="ok")
        (row,) = self.tool_rows()
        self.assertEqual(row["tool"]["status"], "ok")
        self.assertEqual([e["type"] for e in _drain(self.q)], ["message.created"])

    async def test_hooks_ignore_other_platforms_and_unknown_chats(self):
        self.env["HERMES_SESSION_PLATFORM"] = "telegram"
        await self.hook("pre", tool_name="terminal", args={}, tool_call_id="a")
        await self.hook("post", tool_name="terminal", args={}, result="x", tool_call_id="a", status="ok")
        self.env["HERMES_SESSION_PLATFORM"] = ""  # no session context (cron, subagent thread)
        await self.hook("pre", tool_name="terminal", args={}, tool_call_id="b")
        self.env.update(HERMES_SESSION_PLATFORM="hermes-app", HERMES_SESSION_CHAT_ID="c_deleted")
        await self.hook("pre", tool_name="terminal", args={}, tool_call_id="c")
        await self.hook("post", tool_name="terminal", args={}, result="x", tool_call_id="c", status="ok")
        self.assertEqual(self.tool_rows(), [])
        self.assertTrue(self.q.empty())

    async def test_chat_resolved_from_core_session_context_in_worker_thread(self):
        from gateway.session_context import clear_session_vars, set_session_vars
        mock.patch.stopall()  # use the real ContextVars, as core binds them
        tokens = set_session_vars(platform="hermes-app", chat_id=self.chat)
        try:
            await self.hook("pre", tool_name="terminal", args={"command": "ls"}, tool_call_id="ctx1")
        finally:
            clear_session_vars(tokens)
        self.assertEqual(len(self.tool_rows()), 1)

    async def test_tool_args_result_redacted_and_truncated(self):
        args = {"command": f"curl -H 'Authorization: Bearer {self.SECRET}' https://u:pw@h.example/x?token=abc123456",
                "pad": "p" * 5000}
        await self.hook("pre", tool_name="terminal", args=args, tool_call_id="r1")
        await self.hook("post", tool_name="terminal", args=args, tool_call_id="r1", status="ok", duration_ms=1,
                        result=f'{{"output": "OPENAI_API_KEY={self.SECRET}", "pad": "{"z" * 9000}"}}')
        (row,) = self.tool_rows()
        tool = row["tool"]
        for text in (tool["args"], tool["result"], tool["summary"], row["content"]):
            self.assertNotIn(self.SECRET, text)
            self.assertNotIn("pw@", text)
        self.assertLessEqual(len(tool["args"]), 2048)
        self.assertLessEqual(len(tool["result"]), 4096)

    async def test_hook_exception_never_raises(self):
        with mock.patch("hermes_app.adapter._tool_record", side_effect=RuntimeError("boom")):
            with self.assertLogs("hermes_app.adapter", "WARNING"):
                self.assertIsNone(await asyncio.to_thread(
                    self.adapter.on_pre_tool_call, tool_name="t", args={}, tool_call_id="x"))
                self.assertIsNone(await asyncio.to_thread(
                    self.adapter.on_post_tool_call, tool_name="t", args={}, result="", tool_call_id="x"))
        with mock.patch.object(self.store, "add_message", side_effect=RuntimeError("db")):
            with self.assertLogs("hermes_app.adapter", "WARNING"):
                await self.hook("pre", tool_name="t", args={}, tool_call_id="y")  # fails on the loop, only logged
        self.adapter._loop = None  # not connected: dropped quietly
        self.assertIsNone(await asyncio.to_thread(
            self.adapter.on_pre_tool_call, tool_name="t", args={}, tool_call_id="z"))

    async def test_summary_one_line_80_chars(self):
        await self.hook("pre", tool_name="terminal", tool_call_id="s1",
                        args={"command": "echo one\n  two\tthree " + "x" * 200})
        summary = self.tool_rows()[0]["tool"]["summary"]
        self.assertEqual(len(summary), 80)
        self.assertNotIn("\n", summary)
        self.assertTrue(summary.startswith("terminal echo one two three "))
        self.assertTrue(summary.endswith("…"))

    async def test_patch_result_stored_as_diff_with_path(self):
        import json
        diff = "--- a/src/app.py\n+++ b/src/app.py\n@@ -1,2 +1,2 @@\n-old\n+new\n keep\n"
        result = json.dumps({"success": True, "diff": diff, "files_modified": ["/w/src/app.py"]})
        await self.hook("pre", tool_name="patch", args={"path": "src/app.py", "old_string": "old"}, tool_call_id="p1")
        await self.hook("post", tool_name="patch", args={"path": "src/app.py"}, result=result, tool_call_id="p1",
                        status="ok", duration_ms=9)
        tool = self.tool_rows()[0]["tool"]
        self.assertEqual((tool["diff"], tool["path"], tool["diff_truncated"]), (diff, "/w/src/app.py", False))
        self.assertNotIn("@@", tool["result"])  # the diff is kept once, in its own field

        big = "--- a/f\n+++ b/f\n@@ -1 +1 @@\n" + "+line\n" * 20000
        await self.hook("post", tool_name="patch", args={"path": "f"}, result=json.dumps({"diff": big}),
                        tool_call_id="p2", status="ok")
        tool = next(m for m in self.tool_rows() if m["tool"]["call_id"] == "p2")["tool"]
        self.assertTrue(tool["diff_truncated"])
        self.assertEqual(len(tool["diff"]), 32 * 1024)

    async def test_result_truncated_flag(self):
        import json
        await self.hook("post", tool_name="terminal", args={"command": "x"}, tool_call_id="r1", status="ok",
                        result=json.dumps({"output": "a" * 9000, "exit_code": 0}))
        await self.hook("post", tool_name="terminal", args={"command": "y"}, tool_call_id="r2", status="ok",
                        result=json.dumps({"output": "short", "exit_code": 0}))
        rows = {m["tool"]["call_id"]: m["tool"] for m in self.tool_rows()}
        self.assertTrue(rows["r1"]["result_truncated"])
        self.assertFalse(rows["r2"]["result_truncated"])

    async def test_unified_diff_detected_in_terminal_result(self):
        import json
        out = "On branch main\ndiff --git a/x.txt b/x.txt\nindex 1..2 100644\n--- a/x.txt\n+++ b/x.txt\n@@ -1 +1 @@\n-a\n+b\n"
        await self.hook("post", tool_name="terminal", args={"command": "git diff"}, tool_call_id="g1", status="ok",
                        result=json.dumps({"output": out, "exit_code": 0}))
        await self.hook("post", tool_name="terminal", args={"command": "ls"}, tool_call_id="g2", status="ok",
                        result=json.dumps({"output": "a.txt\n", "exit_code": 0}))
        rows = {m["tool"]["call_id"]: m["tool"] for m in self.tool_rows()}
        self.assertTrue(rows["g1"]["diff"].startswith("diff --git a/x.txt"))
        self.assertEqual(rows["g1"]["path"], "x.txt")
        self.assertIsNone(rows["g2"]["diff"])
        self.assertIsNone(rows["g2"]["path"])
        self.assertNotIn("@@", rows["g1"]["result"])  # the diff is kept once, in its own field
        self.assertIn("On branch main", rows["g1"]["result"])
        self.assertIn("a.txt", rows["g2"]["result"])

    async def test_running_cards_failed_when_adapter_restarts(self):
        await self.hook("pre", tool_name="terminal", args={}, tool_call_id="old")
        _drain(self.q)
        (msg,) = self.store.settle_running_tools()
        self.assertEqual(msg["tool"]["status"], "failed")
        self.assertEqual(self.store.settle_running_tools(), [])

    async def test_settle_for_one_chat_leaves_other_chats_and_finished_cards(self):
        other = self.store.create_conversation("다른 대화")["chat_id"]
        self.adapter._turn_open.add(other)
        await self.hook("pre", tool_name="terminal", args={}, tool_call_id="mine")
        await self.hook("post", tool_name="terminal", args={}, result="x", tool_call_id="done", status="ok")
        self.env["HERMES_SESSION_CHAT_ID"] = other
        await self.hook("pre", tool_name="terminal", args={}, tool_call_id="theirs")
        (msg,) = self.store.settle_running_tools(self.chat)
        self.assertEqual((msg["tool"]["call_id"], msg["tool"]["status"]), ("mine", "failed"))
        statuses = {m["tool"]["call_id"]: m["tool"]["status"] for m in self.tool_rows()}
        self.assertEqual(statuses, {"mine": "failed", "done": "ok"})
        theirs = [m for m in self.store.list_messages(other) if m["role"] == "tool"]
        self.assertEqual(theirs[0]["tool"]["status"], "running")

    async def test_running_cards_settled_at_turn_end(self):
        from gateway.platforms.base import ProcessingOutcome
        await self.hook("pre", tool_name="terminal", args={}, tool_call_id="lost")
        _drain(self.q)
        event = MessageEvent(text="y", source=self.adapter._source_for(self.chat))
        await self.adapter.on_processing_complete(event, ProcessingOutcome.SUCCESS)
        (row,) = self.tool_rows()
        self.assertEqual(row["tool"]["status"], "failed")
        updated = [e for e in _drain(self.q) if e["type"] == "message.updated"]
        self.assertEqual(updated[0]["data"]["tool"]["status"], "failed")
        # an end hook still in flight at turn end corrects the card
        await self.hook("post", tool_name="terminal", args={}, result="x", tool_call_id="lost", status="ok")
        self.assertEqual([m["tool"]["status"] for m in self.tool_rows()], ["ok"])

    async def test_running_cards_settled_on_stop(self):
        key = self.adapter._source_session_key(self.adapter._source_for(self.chat))
        self.adapter._active_sessions[key] = asyncio.Event()
        await self.hook("pre", tool_name="terminal", args={}, tool_call_id="cut")
        _drain(self.q)
        self.assertTrue(await self.adapter.stop(self.chat))
        (row,) = self.tool_rows()
        self.assertEqual(row["tool"]["status"], "failed")
        self.assertIn("message.updated", [e["type"] for e in _drain(self.q)])

    async def test_hooks_outside_a_running_turn_are_dropped(self):
        """Core's background memory/skill review runs after the answer with the chat's session context."""
        self.adapter._turn_open.clear()
        await self.hook("pre", tool_name="skill_view", args={}, tool_call_id="bg1")
        await self.hook("post", tool_name="skill_view", args={}, result="x", tool_call_id="bg1", status="ok")
        await self.hook("post", tool_name="skill_manage", args={}, result="x", tool_call_id="bg2", status="ok")
        self.assertEqual(self.tool_rows(), [])
        self.assertTrue(self.q.empty())

    async def _core_turn(self, event, during):
        """Run ``event`` through core's real handle_message / turn task; ``during`` runs inside the turn."""
        del self.adapter.handle_message  # the base adapter's, not the test double
        finished = asyncio.Event()

        async def handler(ev):
            await during()
            return None

        self.adapter.set_message_handler(handler)
        real_complete = self.adapter.on_processing_complete

        async def complete(ev, outcome):
            await real_complete(ev, outcome)
            finished.set()

        self.adapter.on_processing_complete = complete
        await self.adapter.handle_message(event)
        await asyncio.wait_for(finished.wait(), 5)

    async def test_turn_window_follows_core_processing(self):
        """Opened by core's on_processing_start for every turn, closed by on_processing_complete."""
        self.adapter._turn_open.clear()

        async def tools():
            await self.hook("pre", tool_name="terminal", args={}, tool_call_id="in_turn")
            await self.hook("post", tool_name="terminal", args={}, result="x", tool_call_id="in_turn", status="ok")

        user = self.store.add_message(self.chat, "user", "질문")
        event = MessageEvent(text="질문", source=self.adapter._source_for(self.chat, user["id"]), message_id=user["id"])
        await self._core_turn(event, tools)
        await self.hook("pre", tool_name="skill_view", args={}, tool_call_id="after")
        await self.hook("post", tool_name="skill_view", args={}, result="x", tool_call_id="after", status="ok")
        self.assertEqual([(m["tool"]["call_id"], m["tool"]["status"]) for m in self.tool_rows()], [("in_turn", "ok")])
        self.assertNotIn(self.chat, self.adapter._turn_open)

    async def test_turn_core_starts_itself_records_tools(self):
        """A turn core starts on its own (auto-resume, wake, its own follow-up drain) never passes _dispatch."""
        self.adapter._turn_open.clear()

        async def tools():
            await self.hook("pre", tool_name="terminal", args={}, tool_call_id="resumed")

        event = MessageEvent(text="resume", source=self.adapter._source_for(self.chat), internal=True)
        await self._core_turn(event, tools)
        self.assertEqual([m["tool"]["call_id"] for m in self.tool_rows()], ["resumed"])

    async def test_own_command_does_not_open_or_close_the_window(self):
        from gateway.platforms.base import ProcessingOutcome
        command = self.adapter._command_event(self.chat, "/model x")
        self.adapter._turn_open.clear()
        await self.adapter.on_processing_start(command)
        self.assertNotIn(self.chat, self.adapter._turn_open)
        self.adapter._turn_open.add(self.chat)
        await self.adapter.on_processing_complete(command, ProcessingOutcome.SUCCESS)
        self.assertIn(self.chat, self.adapter._turn_open)

    async def test_end_hook_after_window_closed_updates_the_turns_card(self):
        await self.hook("pre", tool_name="terminal", args={"command": "x"}, tool_call_id="late_end")
        self.adapter._turn_open.discard(self.chat)  # the turn ended while the tool's end hook was in flight
        await self.hook("post", tool_name="terminal", args={"command": "x"}, result='{"output": "done"}',
                        tool_call_id="late_end", duration_ms=7, status="ok")
        (row,) = self.tool_rows()
        self.assertEqual((row["tool"]["status"], row["tool"]["duration_ms"]), ("ok", 7))

    async def test_failed_handoff_closes_turn_window(self):
        self.adapter._turn_open.clear()

        async def boom(event):
            raise RuntimeError("x")

        self.adapter.handle_message = boom
        with self.assertRaises(RuntimeError):
            await self.adapter.dispatch_user_message(self.store.add_message(self.chat, "user", "실패"))
        await self.hook("pre", tool_name="terminal", args={}, tool_call_id="late")
        self.assertEqual(self.tool_rows(), [])

    async def test_terminal_output_after_diff_is_not_diff(self):
        import json
        out = ("diff --git a/x.txt b/x.txt\n--- a/x.txt\n+++ b/x.txt\n@@ -1,2 +1,2 @@\n-a\n+b\n same\n"
               "\\ No newline at end of file\n"
               "diff --git a/y.txt b/y.txt\n--- a/y.txt\n+++ b/y.txt\n@@ -1 +1 @@\n-c\n+d\n"
               "2 files changed\nDone in 0.2s\n")
        await self.hook("post", tool_name="terminal", args={"command": "git diff; echo"}, tool_call_id="t1",
                        status="ok", result=json.dumps({"output": out, "exit_code": 0}))
        tool = self.tool_rows()[0]["tool"]
        self.assertTrue(tool["diff"].endswith("-c\n+d\n"), tool["diff"])
        self.assertIn("diff --git a/y.txt", tool["diff"])
        self.assertNotIn("files changed", tool["diff"])
        self.assertIn("2 files changed", tool["result"])
        self.assertIn("Done in 0.2s", tool["result"])
        self.assertNotIn("@@", tool["result"])

    def test_diff_length_rules(self):
        from hermes_app.adapter import _diff_length
        # counted hunk: a "--- " line inside the counts is a removed line, not a new file
        text = "--- a/f\n+++ b/f\n@@ -2,2 +2,1 @@\n--- x\n ctx\ntrailing\n"
        self.assertEqual(text[:_diff_length(text)], "--- a/f\n+++ b/f\n@@ -2,2 +2,1 @@\n--- x\n ctx\n")
        # unreadable counts: body lines are taken until something else appears
        text = "--- a/f\n+++ b/f\n@@ nonsense @@\n-a\n+b\nplain\n"
        self.assertEqual(text[:_diff_length(text)], "--- a/f\n+++ b/f\n@@ nonsense @@\n-a\n+b\n")
        # omitted count means one line; CRLF kept
        text = "--- a/f\r\n+++ b/f\r\n@@ -1 +1 @@\r\n-a\r\n+b\r\nafter\r\n"
        self.assertEqual(text[:_diff_length(text)], "--- a/f\r\n+++ b/f\r\n@@ -1 +1 @@\r\n-a\r\n+b\r\n")


class TypingAndReviewStatusTest(AdapterTestBase):
    async def test_stop_typing_publishes_typing_stopped(self):
        await self.adapter.send_typing(self.chat)
        await self.adapter.stop_typing(self.chat)
        await self.adapter.stop_typing(self.chat, metadata={"thread_id": "x"})  # core may forward metadata
        self.assertEqual([(e["type"], e["data"]) for e in _drain(self.q)],
                         [("typing", {"chat_id": self.chat})] + [("typing.stopped", {"chat_id": self.chat})] * 2)

    async def test_core_stops_typing_through_the_override(self):
        await self.adapter._stop_typing_quietly(self.chat, {"thread_id": "x"})  # core's path after cancelling the loop
        self.assertEqual([e["type"] for e in _drain(self.q)], ["typing.stopped"])

    async def test_background_review_status_dropped_outside_a_turn(self):
        review = "💾 자기 개선 리뷰: 기억 갱신"
        result = await self.adapter.send(self.chat, review, metadata={"_interim_send": True})
        self.assertTrue(result.success)
        self.assertEqual(self.store.list_messages(self.chat), [])
        self.assertTrue(self.q.empty())
        # other status lines outside a turn, and the same line inside a running turn, are still shown
        await self.adapter.send(self.chat, "게이트웨이 재시작 중", metadata={"_interim_send": True})
        self.adapter._turn_open.add(self.chat)
        await self.adapter.send(self.chat, review, metadata={"_interim_send": True})
        self.assertEqual([(m["role"], m["content"]) for m in self.store.list_messages(self.chat)],
                         [("system", "게이트웨이 재시작 중"), ("system", review)])


class ConnectHooksTest(AdapterTestBase):
    async def test_failed_start_leaves_no_hook_target(self):
        from hermes_app import adapter as mod
        with mock.patch.object(mod, "get_scoped_secret", lambda name, default="": "tok" if name.endswith("TOKEN") else ""), \
                mock.patch.object(mod, "start_server", mock.AsyncMock(side_effect=OSError("in use"))), \
                self.assertLogs("hermes_app.adapter", "ERROR"):
            self.assertFalse(await self.adapter.connect())
        self.assertIsNone(self.adapter._loop)
        self.assertNotIn(self.adapter, mod._ACTIVE)

    async def test_successful_start_registers_hook_target(self):
        from hermes_app import adapter as mod
        self.addCleanup(mod._deactivate, self.adapter)
        with mock.patch.object(mod, "get_scoped_secret", lambda name, default="": "tok" if name.endswith("TOKEN") else ""), \
                mock.patch.object(mod, "start_server", mock.AsyncMock(return_value=mock.AsyncMock())):
            self.assertTrue(await self.adapter.connect())
        self.assertIs(self.adapter._loop, asyncio.get_running_loop())
        self.assertIn(self.adapter, mod._ACTIVE)
        self.adapter._runner = None


class ReasoningHookTest(AdapterTestBase):
    """Thinking fragments from core's on_stream_delta hook (worker thread) land on the turn's reply row."""

    SECRET = "sk-proj-" + "a1B2c3D4" * 5

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.adapter._loop = asyncio.get_running_loop()
        self.adapter._reasoning_flush_s = 0.02
        env = {"HERMES_SESSION_PLATFORM": "hermes-app", "HERMES_SESSION_CHAT_ID": self.chat}
        patcher = mock.patch("hermes_app.adapter.get_session_env", lambda name, default="": env.get(name, default))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.env = env

    async def delta(self, text, kind="reasoning", turn_id="t1", pause=0.0):
        await asyncio.to_thread(self.adapter.on_stream_delta, delta=text, kind=kind, turn_id=turn_id, iteration=1,
                                session_id="s")
        await _loop_drained()
        if pause:
            await asyncio.sleep(pause)

    async def flushed(self):
        await asyncio.sleep(self.adapter._reasoning_flush_s * 4)
        await _loop_drained()

    def reply(self):
        return next(m for m in self.store.list_messages(self.chat) if m["role"] == "assistant")

    async def test_reasoning_deltas_accumulate_on_turn_message(self):
        sent = await self.adapter.send(self.chat, "답", metadata={"expect_edits": True})  # row exists first
        _drain(self.q)
        await self.delta("먼저 ")
        await self.delta("생각한다")
        await self.flushed()
        row = self.reply()
        self.assertEqual(row["reasoning"], "먼저 생각한다")
        events = [e for e in _drain(self.q) if e["type"] == "message.updated"]
        self.assertEqual(len(events), 1)  # throttled: the two fragments are one update
        self.assertEqual(events[0]["data"]["reasoning"], "먼저 생각한다")
        await self.adapter.edit_message(self.chat, sent.message_id, "답변", finalize=True)
        self.assertEqual(self.reply()["reasoning"], "먼저 생각한다")  # later text edits keep it

    async def test_reasoning_before_first_text_attaches_when_row_is_created(self):
        await self.delta("조각 하나")
        await self.flushed()
        self.assertEqual([m for m in self.store.list_messages(self.chat) if m["role"] == "assistant"], [])
        _drain(self.q)
        await self.adapter.send(self.chat, "본문", metadata={"expect_edits": True})
        created = [e for e in _drain(self.q) if e["type"] == "message.created"]
        self.assertEqual(created[0]["data"]["reasoning"], "조각 하나")  # already on the first event
        self.assertEqual(self.reply()["reasoning"], "조각 하나")

    async def test_message_without_reasoning_has_null_fields(self):
        await self.adapter.send(self.chat, "본문")
        row = self.reply()
        self.assertEqual((row["reasoning"], row["reasoning_ms"]), (None, None))

    async def test_text_deltas_ignored(self):
        await self.adapter.send(self.chat, "x", metadata={"expect_edits": True})
        await self.delta("보이는 글", kind="text")
        await self.flushed()
        self.assertIsNone(self.reply()["reasoning"])
        self.assertEqual(self.adapter._reasoning, {})

    async def test_reasoning_redacted_and_capped(self):
        await self.adapter.send(self.chat, "x", metadata={"expect_edits": True})
        await self.delta(f"키는 OPENAI_API_KEY={self.SECRET} 이다 ")
        await self.delta("가" * 30000)
        await self.flushed()
        text = self.reply()["reasoning"]
        self.assertNotIn(self.SECRET, text)
        self.assertLessEqual(len(text), 20 * 1024)
        self.assertGreater(len(text), 10000)

    async def test_raw_thinking_buffer_stays_near_stored_size(self):
        from hermes_app.adapter import _REASONING_RAW_MAX
        await self.adapter.send(self.chat, "x", metadata={"expect_edits": True})
        for _ in range(5):
            await self.delta("나" * 30000)
        self.assertLessEqual(len(self.adapter._reasoning[self.chat]["raw"]), _REASONING_RAW_MAX)
        self.assertLess(_REASONING_RAW_MAX, 22 * 1024)  # each flush redacts at most this much on the loop
        with mock.patch("hermes_app.adapter._redact", side_effect=lambda t: t) as redact:
            await self.flushed()
            self.assertEqual(redact.call_count, 1)  # once per flush; nothing more is appended past the cap
            await self.delta("다")
            await self.flushed()
            self.assertEqual(redact.call_count, 1)

    async def test_reasoning_other_platform_ignored(self):
        await self.adapter.send(self.chat, "x", metadata={"expect_edits": True})
        self.env["HERMES_SESSION_PLATFORM"] = "telegram"
        await self.delta("다른 플랫폼")
        self.env["HERMES_SESSION_PLATFORM"] = ""  # no session context (cron, subagent thread)
        await self.delta("문맥 없음")
        self.env.update(HERMES_SESSION_PLATFORM="hermes-app", HERMES_SESSION_CHAT_ID="c_deleted")
        await self.delta("없는 대화")
        await self.flushed()
        self.assertIsNone(self.reply()["reasoning"])
        self.assertEqual(self.adapter._reasoning.get("c_deleted", {}).get("row_id"), None)

    async def test_reasoning_ms_measured(self):
        await self.adapter.send(self.chat, "x", metadata={"expect_edits": True})
        await self.delta("a", pause=0.12)
        await self.delta("b")
        await self.flushed()
        ms = self.reply()["reasoning_ms"]
        self.assertGreaterEqual(ms, 100)
        self.assertLess(ms, 1500)

    async def test_new_turn_does_not_inherit_old_thinking(self):
        await self.delta("옛 생각", turn_id="t1")  # no reply row ever came for t1
        await self.flushed()
        await self.adapter.dispatch_user_message(self.store.add_message(self.chat, "user", "다음 질문"))
        await self.adapter.send(self.chat, "답", metadata={"expect_edits": True})
        self.assertIsNone(self.reply()["reasoning"])
        await self.delta("새 생각", turn_id="t2")
        await self.flushed()
        self.assertEqual(self.reply()["reasoning"], "새 생각")

    async def test_hook_exception_never_raises(self):
        with mock.patch.object(self.adapter, "_hook_chat", side_effect=RuntimeError("boom")):
            with self.assertLogs("hermes_app.adapter", "WARNING"):
                self.assertIsNone(await asyncio.to_thread(self.adapter.on_stream_delta, delta="x", kind="reasoning"))
        self.adapter._loop = None  # not connected: dropped quietly
        self.assertIsNone(await asyncio.to_thread(self.adapter.on_stream_delta, delta="x", kind="reasoning"))

    async def test_chat_resolved_from_core_session_context_in_worker_thread(self):
        from gateway.session_context import clear_session_vars, set_session_vars
        mock.patch.stopall()  # use the real ContextVars, as core binds them (the hook worker runs in that copy)
        await self.adapter.send(self.chat, "x", metadata={"expect_edits": True})
        tokens = set_session_vars(platform="hermes-app", chat_id=self.chat)
        try:
            await self.delta("문맥에서")
        finally:
            clear_session_vars(tokens)
        await self.flushed()
        self.assertEqual(self.reply()["reasoning"], "문맥에서")



class PinnedChatBase(AdapterTestBase):
    """A served ``support`` profile behind a fake multiplexing runner, and one conversation pinned to it."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.runner = FakeRunner()
        self.adapter.gateway_runner = self.runner
        self.pinned = self.store.create_conversation("support 대화", profile="support")["chat_id"]
        self.loads = 0

        def served():
            self.loads += 1
            return frozenset({"default", "support"})

        self.adapter.load_served_profiles = served

    def key(self, chat_id):
        return self.adapter._source_session_key(self.adapter._source_for(chat_id))

    def ours(self):
        return [r for r in self.runner.config.profile_routes if r.name.startswith("hermes-app:")]


class ProfileConversationTest(PinnedChatBase):
    """A conversation pinned to a Hermes profile: every hand-off and key check carries ``source.profile``."""

    def test_source_carries_profile_and_keeps_transport(self):
        source = self.adapter._source_for(self.pinned, "m1")
        self.assertEqual((source.profile, source.chat_id, source.message_id), ("support", self.pinned, "m1"))
        self.assertIs(source._transport_adapter_ref(), self.adapter)  # replace_source kept the provenance
        self.assertIsNone(self.adapter._source_for(self.chat).profile)
        self.assertEqual(self.key(self.pinned), f"agent:support:hermes-app:dm:{self.pinned}")
        self.assertEqual(self.key(self.chat), f"agent:main:hermes-app:dm:{self.chat}")

    async def test_turn_check_stop_and_commands_use_the_profile_key(self):
        self.adapter._active_sessions[f"agent:main:hermes-app:dm:{self.pinned}"] = asyncio.Event()
        self.assertFalse(self.adapter.is_turn_running(self.pinned))  # the default lane is not this chat's
        self.adapter._active_sessions[self.key(self.pinned)] = asyncio.Event()
        self.assertTrue(self.adapter.is_turn_running(self.pinned))
        self.assertEqual(self.adapter._command_event(self.pinned, "/model x --session").source.profile, "support")
        self.assertTrue(await self.adapter.stop(self.pinned))
        self.assertEqual([(e.text, e.source.profile) for e in self.handled], [("/stop", "support")])

    async def test_dispatch_hands_off_under_the_profile(self):
        msg, _ = self.adapter.store_user_message(self.pinned, "너는 누구야?", "k1")
        await self.adapter.dispatch_user_message(msg)
        (event,) = self.handled
        self.assertEqual((event.text, event.source.profile), ("너는 누구야?", "support"))
        self.assertEqual(self.store.get_message(msg["id"])["dispatch_state"], "delivered")

    async def test_unserved_profile_fails_the_message_without_hand_off(self):
        from hermes_app.adapter import PROFILE_UNAVAILABLE, PROFILE_UNAVAILABLE_TEXT
        self.adapter.load_served_profiles = lambda: frozenset({"default"})  # support parked / deleted meanwhile
        msg, _ = self.adapter.store_user_message(self.pinned, "안녕", "k1")
        _drain(self.q)
        with self.assertLogs("hermes_app.adapter", "WARNING"):
            await self.adapter.dispatch_user_message(msg)
        self.assertEqual(self.handled, [])
        row = self.store.get_message(msg["id"])
        self.assertEqual((row["dispatch_state"], row["dispatch_error"]), ("failed", PROFILE_UNAVAILABLE))
        self.assertEqual(self.store.list_messages(self.pinned)[-1]["content"], PROFILE_UNAVAILABLE_TEXT)
        self.assertEqual([e["type"] for e in _drain(self.q)], ["message.updated", "message.created"])
        self.assertNotIn(self.pinned, self.adapter._dispatching)

    async def test_default_conversation_never_reads_the_served_set(self):
        self.adapter.load_served_profiles = mock.Mock(side_effect=AssertionError("not for default chats"))
        msg, _ = self.adapter.store_user_message(self.chat, "안녕", "k1")
        await self.adapter.dispatch_user_message(msg)
        self.assertEqual(len(self.handled), 1)
        self.adapter.load_served_profiles.assert_not_called()

    async def test_served_set_is_read_off_the_loop_and_cached(self):
        import threading
        threads = []

        def served():
            threads.append(threading.get_ident())
            return frozenset({"default", "support"})

        self.adapter.load_served_profiles = served
        self.assertEqual(await self.adapter.served_profiles(), {"default", "support"})
        self.assertEqual(await self.adapter.served_profiles(), {"default", "support"})
        self.assertEqual(len(threads), 1)  # reused within the TTL
        self.assertNotEqual(threads[0], threading.get_ident())
        at, names = self.adapter._served_cache
        self.adapter._served_cache = (at - 60, names)  # expired
        await self.adapter.served_profiles()
        self.assertEqual(len(threads), 2)

    async def test_failed_served_read_counts_as_none_and_is_not_cached(self):
        self.adapter.load_served_profiles = mock.Mock(side_effect=OSError("profiles dir"))
        with self.assertLogs("hermes_app.adapter", "WARNING"):
            self.assertEqual(await self.adapter.served_profiles(), frozenset())
        self.assertIsNone(self.adapter._served_cache)

    def test_real_served_set_reads_core(self):
        from hermes_app.adapter import _served_profile_names
        with mock.patch("hermes_cli.profiles.profiles_to_serve",
                        return_value=[("default", pathlib.Path("/h")), ("support", pathlib.Path("/h/profiles/support"))]) as p:
            self.assertEqual(_served_profile_names(), {"default", "support"})
        p.assert_called_once_with(multiplex=True)

    async def test_dispatch_installs_the_route_core_admits_the_turn_by(self):
        from gateway.profile_routing import ProfileRoute, match_profile_route
        msg, _ = self.adapter.store_user_message(self.pinned, "안녕", "k1")
        await self.adapter.dispatch_user_message(msg)
        route = ProfileRoute(name=f"hermes-app:{self.pinned}", platform="hermes-app", profile="support",
                             chat_id=self.pinned, bot_profile="default")
        self.assertEqual(self.runner.config.profile_routes, [route])
        # The matcher core's _binding uses: the default bot (adapter_profile None), no user_id.
        self.assertEqual(match_profile_route(self.runner.config.profile_routes, "hermes-app", chat_id=self.pinned,
                                             adapter_profile=None), route)
        self.assertIsNone(match_profile_route(self.runner.config.profile_routes, "hermes-app", chat_id=self.chat))
        self.assertIsNone(match_profile_route(self.runner.config.profile_routes, "hermes-app", chat_id=self.pinned,
                                              adapter_profile="support"))  # never a secondary bot's route
        # build_source now stamps the profile through core's own resolver, as replace_source does.
        self.assertEqual(self.adapter.build_source(chat_id=self.pinned, user_id="owner").profile, "support")
        self.assertIsNone(self.adapter.build_source(chat_id=self.chat, user_id="owner").profile)
        await self.adapter.dispatch_user_message(self.adapter.store_user_message(self.pinned, "또", "k2")[0])
        self.assertEqual(self.runner.config.profile_routes, [route])  # idempotent

    async def test_no_runner_fails_the_message_instead_of_running_under_default(self):
        from hermes_app.adapter import PROFILE_UNAVAILABLE
        self.adapter.gateway_runner = None
        msg, _ = self.adapter.store_user_message(self.pinned, "안녕", "k1")
        with self.assertLogs("hermes_app.adapter", "WARNING"):
            await self.adapter.dispatch_user_message(msg)
        self.assertEqual(self.handled, [])
        self.assertEqual(self.store.get_message(msg["id"])["dispatch_error"], PROFILE_UNAVAILABLE)

    def test_core_rejects_a_route_to_an_unserved_profile(self):
        self.runner.config._runtime_profile_homes = [("default", pathlib.Path("/hermes/default"))]
        self.assertTrue(self.adapter._ensure_profile_route(self.pinned, "support"))
        source = self.adapter.build_source(chat_id=self.pinned, user_id="owner")
        self.assertTrue(source.profile_route_rejected)  # core drops it: never a turn under the default profile

    def test_foreign_routes_are_kept_and_the_list_stays_most_specific_first(self):
        from gateway.profile_routing import parse_profile_routes
        from hermes_app import profile_routes
        foreign = parse_profile_routes([
            {"name": "guild", "platform": "discord", "guild_id": "g", "profile": "support"},
            {"name": "user", "platform": "telegram", "user_id": "9", "profile": "support"},
            {"name": "chan", "platform": "discord", "chat_id": "1", "profile": "support"}])
        config = self.runner.config
        config.profile_routes = list(foreign)
        before = config.profile_routes
        profile_routes.sync_routes(config, {"c_b": "support", "c_a": "ops"})
        self.assertIsNot(config.profile_routes, before)  # replaced, never mutated under a reader
        self.assertEqual([r.name for r in config.profile_routes],
                         ["user", "chan", "hermes-app:c_a", "hermes-app:c_b", "guild"])
        ranks = [r.specificity for r in config.profile_routes]
        self.assertEqual(ranks, sorted(ranks, reverse=True))
        profile_routes.set_route(config, "c_a", "support")
        self.assertEqual({r.name: r.profile for r in self.ours()}, {"hermes-app:c_a": "support", "hermes-app:c_b": "support"})
        profile_routes.drop_route(config, "c_b")
        profile_routes.drop_route(config, "c_missing")
        self.assertEqual([r.name for r in self.ours()], ["hermes-app:c_a"])
        profile_routes.sync_routes(config, {})
        self.assertEqual(config.profile_routes, foreign)

    async def test_connect_rebuilds_routes_and_disconnect_removes_them(self):
        from gateway.profile_routing import ProfileRoute
        from hermes_app import adapter as mod
        foreign = ProfileRoute(name="chan", platform="discord", chat_id="1", profile="support")
        stale = ProfileRoute(name="hermes-app:c_gone", platform="hermes-app", chat_id="c_gone", profile="support")
        self.runner.config.profile_routes = [foreign, stale]
        self.store.create_conversation("꺼진 프로필", profile="parked-one")  # not served: no route
        self.adapter.load_served_profiles = lambda: frozenset({"default", "support"})
        # The foreign route already makes support a satellite (the user's own config): core's rule reads gateway.run.
        with mock.patch.object(mod, "get_scoped_secret",
                               lambda name, default="": "tok" if name.endswith("TOKEN") else ""), \
                mock.patch.object(mod, "start_server", mock.AsyncMock(return_value=mock.AsyncMock())), \
                core_run_stub():
            self.assertTrue(await self.adapter.connect())
        self.assertEqual({r.name: r.profile for r in self.ours()}, {f"hermes-app:{self.pinned}": "support"})
        self.assertIn(foreign, self.runner.config.profile_routes)
        await self.adapter.disconnect()
        self.assertEqual(self.runner.config.profile_routes, [foreign])

    async def test_deleting_a_conversation_drops_its_route(self):
        self.adapter._ensure_profile_route(self.pinned, "support")
        self.assertTrue(await self.adapter.delete_conversation(self.pinned))
        self.assertEqual(self.ours(), [])

    async def test_stop_and_settings_commands_are_gated_like_messages(self):
        self.adapter.QUEUE_POLL_FAST = self.adapter.QUEUE_POLL_SLOW = 0.005
        self.adapter.QUEUE_START_TIMEOUT = 0.02
        self.adapter._active_sessions[self.key(self.pinned)] = asyncio.Event()
        self.adapter.load_served_profiles = lambda: frozenset({"default"})  # support parked meanwhile
        with self.assertLogs("hermes_app.adapter", "WARNING"):
            self.assertFalse(await self.adapter.stop(self.pinned))
        del self.adapter._active_sessions[self.key(self.pinned)]
        self.store.set_settings(self.pinned, model=None, reasoning="high")
        with self.assertLogs("hermes_app.adapter", "WARNING"):
            self.adapter.apply_settings(self.pinned, model=False, reasoning=True)
            await self.adapter._drain_tasks[self.pinned]
        self.assertEqual(self.handled, [])  # neither /stop nor /reasoning reached core
        self.assertEqual(self.ours(), [])
        self.assertEqual(self.store.get_conversation(self.pinned)["reasoning"], "high")  # the choice is kept
        self.assertNotIn(self.pinned, self.adapter._settings_synced)  # and re-sent by the next hand-off
        self.adapter.load_served_profiles = lambda: frozenset({"default", "support"})
        self.adapter._served_cache = None
        await self.adapter.dispatch_user_message(self.adapter.store_user_message(self.pinned, "다시", "k1")[0])
        self.assertEqual([(e.text, e.source.profile) for e in self.handled],
                         [("/reasoning high", "support"), ("다시", "support")])
        self.assertEqual([r.name for r in self.ours()], [f"hermes-app:{self.pinned}"])

    def test_served_set_prefers_the_runner_reservation(self):
        self.runner.config._runtime_profile_homes = [("default", pathlib.Path("/h")), ("x", pathlib.Path("/h/x"))]
        self.assertEqual(self.adapter._read_served_profiles(), {"default", "x"})
        self.adapter.gateway_runner = None
        with mock.patch("hermes_cli.profiles.profiles_to_serve", return_value=[("default", pathlib.Path("/h"))]):
            self.assertEqual(self.adapter._read_served_profiles(), {"default"})


class ProfileSideEffectTest(PinnedChatBase):
    """D3/D5/toolsets/catalog: what a pinned conversation must not change outside the app, and what it uses."""

    def discord(self):
        from gateway.config import Platform
        stub = object()
        self.runner.adapters = {Platform.DISCORD: stub, Platform("hermes-app"): self.adapter}
        return Platform.DISCORD, stub

    async def test_app_route_never_lends_the_default_bot_to_the_profile(self):
        from gateway.profile_routing import ProfileRoute
        discord, default_bot = self.discord()
        await self.adapter.dispatch_user_message(self.adapter.store_user_message(self.pinned, "안녕", "k1")[0])
        self.assertEqual(len(self.ours()), 1)
        # Core's own rules (gateway/authz_mixin.py): support is no satellite, so what send_message's _live_adapter
        # resolves for a support turn (_authorization_adapter(platform, active profile)) is nothing, not the default bot.
        self.assertFalse(self.runner._is_shared_bot_satellite("support"))
        self.assertIsNone(self.runner._authorization_adapter(discord, "support"))
        self.assertEqual(self.runner._adapters_for_profile("support"), {})
        # The hazard the route shape avoids: the same route with bot_profile None lends support the default bot.
        self.runner.config.profile_routes = [ProfileRoute(name="x", platform="hermes-app", profile="support",
                                                          chat_id=self.pinned)]
        with core_run_stub():
            self.assertTrue(self.runner._is_shared_bot_satellite("support"))
            self.assertIs(self.runner._authorization_adapter(discord, "support"), default_bot)

    async def test_a_route_core_would_count_as_satellite_fails_closed(self):
        from hermes_app.adapter import PROFILE_UNAVAILABLE
        self.discord()
        self.runner._is_shared_bot_satellite = lambda profile: True  # a core change that counts "default" too
        msg, _ = self.adapter.store_user_message(self.pinned, "안녕", "k1")
        with self.assertLogs("hermes_app.adapter", "ERROR"):
            await self.adapter.dispatch_user_message(msg)
        self.assertEqual(self.handled, [])
        self.assertEqual(self.store.get_message(msg["id"])["dispatch_error"], PROFILE_UNAVAILABLE)
        self.assertEqual(self.ours(), [])
        with self.assertLogs("hermes_app.adapter", "ERROR"):
            await self.adapter._sync_profile_routes()  # connect's rebuild refuses it too
        self.assertEqual(self.ours(), [])

    async def test_a_satellite_made_by_the_users_own_routes_is_not_the_apps_doing(self):
        from gateway.profile_routing import parse_profile_routes
        discord, default_bot = self.discord()
        self.runner.config.profile_routes = parse_profile_routes(
            [{"name": "chan", "platform": "discord", "chat_id": "1", "profile": "support"}])
        with core_run_stub():
            await self.adapter.dispatch_user_message(self.adapter.store_user_message(self.pinned, "안녕", "k1")[0])
            self.assertIs(self.runner._authorization_adapter(discord, "support"), default_bot)  # as before the app
        self.assertEqual(len(self.handled), 1)
        self.assertEqual(len(self.ours()), 1)

    async def test_home_channel_notice_is_dropped_in_profile_conversations_only(self):
        from agent.i18n import t
        notice = t("gateway.notify.no_home_channel", lang="ko", platform="Hermes-App", sethome_cmd="/sethome")
        english = t("gateway.notify.no_home_channel", lang="en", platform="Hermes-App", sethome_cmd="/sethome")
        with mock.patch("agent.i18n._resolve_language", lambda home: "ko"):  # the profile's language
            self.assertTrue((await self.adapter.send(self.pinned, notice)).success)
        self.assertTrue((await self.adapter.send(self.pinned, english)).success)
        self.assertEqual(self.store.list_messages(self.pinned), [])
        await self.adapter.send(self.pinned, "📬 우편함 정리 끝")  # an ordinary reply that starts the same way
        await self.adapter.send(self.chat, english)  # a default conversation keeps core's notice
        self.assertEqual([m["content"] for m in self.store.list_messages(self.pinned)], ["📬 우편함 정리 끝"])
        self.assertEqual([m["content"] for m in self.store.list_messages(self.chat)], [english])

    def test_toolsets_come_from_the_profile_not_the_app_default(self):
        home = pathlib.Path(self._tmp.name) / "support"
        home.mkdir()
        (home / "config.yaml").write_text("platform_toolsets:\n  cli: [connections, web]\n", encoding="utf-8")
        with mock.patch("hermes_cli.profiles.get_profile_dir", lambda name: home):
            pinned = self.adapter.toolsets_for_source(self.adapter._source_for(self.pinned))
            default = self.adapter.toolsets_for_source(self.adapter._source_for(self.chat))
        self.assertEqual(pinned, ["connections", "web"])
        self.assertIsNone(default)  # core's own platform_toolsets.hermes-app

    async def test_pinned_settings_use_the_profile_catalog(self):
        from hermes_app.models import ModelCatalog
        profile_catalog = ModelCatalog(lambda: {"default": {"provider": "anthropic", "model": "claude-x",
                                                            "reasoning": "low"}, "providers": []})
        asked = []

        class Profiles:
            async def catalog(self, name):
                asked.append(name)
                return profile_catalog

        self.adapter.profiles = Profiles()
        self.adapter.catalog = mock.Mock(side_effect=AssertionError("the default catalog is not support's"))
        self.assertIs(await self.adapter.catalog_for(self.pinned), profile_catalog)
        commands = await self.adapter._settings_commands(self.pinned, {"model": True, "reasoning": False})
        self.assertEqual(commands, [("model", "/model claude-x --provider anthropic --session")])
        self.assertEqual(asked, ["support", "support"])

    async def test_router_offers_pinned_conversations_only_while_their_profile_is_served(self):
        seen = []

        class Router:
            async def route(self, text, candidates):
                seen.append({c["chat_id"]: c["profile"] for c in candidates})

        self.adapter.router = Router()
        parked = self.store.create_conversation("꺼진 대화", profile="parked-one")["chat_id"]
        await self.adapter.route_new_message("안녕")
        self.assertEqual(seen, [{self.chat: None, self.pinned: "support"}])
        self.assertNotIn(parked, seen[0])


def _load_plugin_copy(name: str):
    """Import the plugin package a second time under another module name, the way core loads it once per profile
    scope (``hermes_plugins.hermes_app__home_<digest>``); returns that copy's adapter module."""
    import importlib
    import importlib.util
    plugin_dir = pathlib.Path(__file__).resolve().parents[1] / "hermes_app"
    spec = importlib.util.spec_from_file_location(name, plugin_dir / "__init__.py",
                                                  submodule_search_locations=[str(plugin_dir)])
    package = importlib.util.module_from_spec(spec)
    sys.modules[name] = package
    spec.loader.exec_module(package)
    return importlib.import_module(f"{name}.adapter")


class HookBridgeTest(AdapterTestBase):
    """A profile turn calls the hooks of the profile's own copy of the plugin; they reach the default adapter."""

    COPY = "hermes_app_profile_copy"

    async def asyncSetUp(self):
        await super().asyncSetUp()
        from hermes_app import adapter as mod
        self.mod = mod
        self.copy = _load_plugin_copy(self.COPY)
        self.addCleanup(self._unload_copy)
        bridge = mod._bridge()
        saved, saved_active = set(bridge), set(mod._ACTIVE)
        bridge.clear()
        mod._ACTIVE.clear()

        def restore():
            bridge.clear()
            bridge.update(saved)
            mod._ACTIVE.clear()
            mod._ACTIVE.update(saved_active)

        self.addCleanup(restore)
        self.adapter._loop = asyncio.get_running_loop()
        self.adapter._turn_open.add(self.chat)

    def _unload_copy(self):
        for name in [n for n in sys.modules if n == self.COPY or n.startswith(self.COPY + ".")]:
            del sys.modules[name]

    async def call(self, hook, platform="hermes-app", **kw):
        from gateway.session_context import clear_session_vars, set_session_vars
        tokens = set_session_vars(platform=platform, chat_id=self.chat)
        try:
            result = await asyncio.to_thread(hook, **kw)
        finally:
            clear_session_vars(tokens)
        await _loop_drained()
        return result

    def tool_rows(self):
        return [m for m in self.store.list_messages(self.chat) if m["role"] == "tool"]

    def test_the_copy_is_a_separate_module(self):
        self.assertIsNot(self.copy, self.mod)
        self.assertIsNot(self.copy._ACTIVE, self.mod._ACTIVE)
        self.assertIs(self.copy._bridge(), self.mod._bridge())  # the one thing both copies share

    async def test_profile_copy_hooks_reach_the_registered_adapter(self):
        self.mod._activate(self.adapter)
        self.assertEqual(self.copy._ACTIVE, set())
        await self.call(self.copy._pre_tool_call, tool_name="web_search", args={"query": "날씨"}, tool_call_id="c1")
        (row,) = self.tool_rows()
        self.assertEqual((row["tool"]["name"], row["tool"]["status"]), ("web_search", "running"))
        await self.call(self.copy._post_tool_call, tool_name="web_search", args={"query": "날씨"}, result="{}",
                        tool_call_id="c1", duration_ms=12, status="ok")
        (row,) = self.tool_rows()
        self.assertEqual(row["tool"]["status"], "ok")
        await self.call(self.copy._on_stream_delta, delta="생각 중", kind="reasoning", turn_id="t1")
        self.assertEqual(self.adapter._reasoning[self.chat]["raw"], "생각 중")
        self.adapter._drop_reasoning(self.chat)

    async def test_profile_copy_hooks_are_noops_without_a_registered_adapter(self):
        for hook, kw in ((self.copy._pre_tool_call, {"tool_name": "t", "args": {}, "tool_call_id": "c1"}),
                         (self.copy._post_tool_call, {"tool_name": "t", "args": {}, "result": "", "status": "ok"}),
                         (self.copy._on_stream_delta, {"delta": "x", "kind": "reasoning"})):
            self.assertIsNone(await self.call(hook, **kw))
        self.assertEqual(self.store.list_messages(self.chat), [])
        self.assertNotIn(self.chat, self.adapter._reasoning)

    async def test_profile_copy_hooks_ignore_other_platforms(self):
        self.mod._activate(self.adapter)
        await self.call(self.copy._pre_tool_call, platform="discord", tool_name="t", args={}, tool_call_id="c1")
        await self.call(self.copy._on_stream_delta, platform="discord", delta="x", kind="reasoning")
        self.assertEqual(self.store.list_messages(self.chat), [])
        self.assertNotIn(self.chat, self.adapter._reasoning)

    async def test_own_copy_prefers_its_own_adapters(self):
        self.mod._activate(self.adapter)
        self.assertEqual(self.mod._hook_adapters(), [self.adapter])
        self.mod._ACTIVE.discard(self.adapter)  # only in the bridge: the default copy then uses it too
        self.assertEqual(self.mod._hook_adapters(), [self.adapter])

    async def test_connect_and_disconnect_maintain_the_bridge(self):
        with mock.patch.object(self.mod, "get_scoped_secret",
                               lambda name, default="": "tok" if name.endswith("TOKEN") else ""), \
                mock.patch.object(self.mod, "start_server", mock.AsyncMock(return_value=mock.AsyncMock())):
            self.assertTrue(await self.adapter.connect())
        self.assertIn(self.adapter, self.mod._bridge())
        await self.adapter.disconnect()
        self.assertNotIn(self.adapter, self.mod._bridge())
        self.assertNotIn(self.adapter, self.mod._ACTIVE)

    async def test_profile_copy_never_starts_a_second_server(self):
        self.mod._activate(self.adapter)
        store = self.copy.Store(pathlib.Path(self._tmp.name) / "copy.db")
        self.addCleanup(store.close)
        other = self.copy.HermesAppAdapter(PlatformConfig(enabled=True, extra={}), store=store)
        start = mock.AsyncMock()
        with mock.patch.object(self.copy, "get_scoped_secret", lambda name, default="": "tok"), \
                mock.patch.object(self.copy, "start_server", start), \
                self.assertLogs(self.COPY + ".adapter", "WARNING"):
            self.assertFalse(await other.connect())
        start.assert_not_called()
        self.assertNotIn(other, self.mod._bridge())

    def test_profile_scope_without_token_does_not_enable_the_platform(self):
        """In a named profile's secret scope a missing HERMES_APP_TOKEN is a miss, never the default's value
        from the process environment: core's enablement probe then skips the platform for that profile."""
        import os
        from agent.secret_scope import (reset_multiplex_context, reset_secret_scope, set_multiplex_context,
                                        set_secret_scope)
        multiplex = set_multiplex_context(True)
        scope = set_secret_scope({}, profile_home=self._tmp.name)
        try:
            with mock.patch.dict(os.environ, {"HERMES_APP_TOKEN": "default-token"}):
                self.assertFalse(self.copy._token_configured())
                self.assertIsNone(self.copy._env_enablement())
        finally:
            reset_secret_scope(scope)
            reset_multiplex_context(multiplex)


class PushTest(AdapterTestBase):
    """Event wiring of push notifications: the sender is fake, never APNs."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        from hermes_app.push import ApnsConfig, PushService
        self.sent = []

        async def sender(environment, token, payload):
            self.sent.append(payload)
            return 200, None

        self.adapter.push = PushService(ApnsConfig("/k.p8", "K", "T"), self.store, sender=sender)
        self.store.upsert_device("a" * 64, "sandbox", {})

    async def _settle_push(self):
        for _ in range(5):
            await asyncio.sleep(0)
        await asyncio.gather(*list(self.adapter.notifier._tasks))

    async def _turn(self, outcome_name="SUCCESS", reply="답장 본문", chat=None):
        from gateway.platforms.base import ProcessingOutcome
        chat = chat or self.chat
        event = MessageEvent(text="질문", source=self.adapter._source_for(chat))
        await self.adapter.on_processing_start(event)
        if reply:
            await self.adapter.send(chat, reply)
        await self.adapter.on_processing_complete(event, getattr(ProcessingOutcome, outcome_name))
        await self._settle_push()

    async def test_reply_only_when_app_not_connected(self):
        await self._turn()
        self.assertEqual(self.sent, [])  # the app's socket (self.q) is subscribed
        self.hub.unsubscribe(self.q)
        await self._turn(reply="새 답장")
        [p] = self.sent
        self.assertEqual(p["aps"]["alert"], {"title": "테스트", "body": "새 답장"})
        self.assertEqual(p["chat_id"], self.chat)

    async def test_failed_turn_and_stopped_turn(self):
        self.hub.unsubscribe(self.q)
        await self._turn("FAILURE", reply=None)
        self.assertEqual([p["aps"]["alert"]["title"] for p in self.sent], ["답장 실패 · 테스트"])
        self.sent.clear()
        await self._turn("CANCELLED")
        self.assertEqual(self.sent, [])

    async def test_reply_from_an_earlier_turn_is_not_resent(self):
        self.hub.unsubscribe(self.q)
        await self._turn(reply="첫 답장")
        self.sent.clear()
        await self._turn(reply=None)  # a turn with no reply of its own
        self.assertEqual(self.sent, [])

    async def test_group_lane_turn_not_sent(self):
        self.hub.unsubscribe(self.q)
        from hermes_app.group_runner import LANE_SEP
        from gateway.platforms.base import ProcessingOutcome
        lane = f"{self.chat}{LANE_SEP}writer"
        event = MessageEvent(text="질문", source=self.adapter._source_for(lane))
        await self.adapter.on_processing_start(event)
        await self.adapter.on_processing_complete(event, ProcessingOutcome.FAILURE)
        await self._settle_push()
        self.assertEqual(self.sent, [])

    async def test_cron_results_and_repeat_suppression(self):
        for body in ("디스크 정상", "또 정상"):
            await self.adapter.send(INBOX_CHAT, f"Cronjob Response: NAS 감시\n(job_id: j1)\n-------------\n\n{body}",
                                    metadata={"job_id": "j1"})
        await self._settle_push()
        self.assertEqual([p["aps"]["alert"]["title"] for p in self.sent], ["작업 완료 · NAS 감시"])
        self.assertEqual(len(self.store.list_inbox()), 2)  # suppressed pushes still keep the inbox item
        self.sent.clear()
        await self.adapter.send(INBOX_CHAT, "Cronjob Response: 백업\n(job_id: j2)\n-------------\n\n"
                                "⚠️ Cron '백업' failed: disk full. See the full run with `hermes cron runs j2`.",
                                metadata={"job_id": "j2"})
        await self._settle_push()
        self.assertEqual([(p["aps"]["alert"]["title"], p["job_id"]) for p in self.sent], [("작업 실패 · 백업", "j2")])

    async def test_prompt_cards_always_notify(self):
        for i in range(2):
            await self.adapter.send_clarify(self.chat, "어느 쪽?", ["A", "B"], f"cl{i}", "sk")
        await self._settle_push()
        self.assertEqual([p["aps"]["alert"]["title"] for p in self.sent], ["질문: 어느 쪽?"] * 2)
        self.assertTrue(all(p["inbox_id"].startswith("i_") for p in self.sent))

    async def test_memory_cards_notify(self):
        item = self.store.add_inbox_item("memory", "기억 추가 · 기본", "사용자: 1", prompt_id="p_m")
        self.adapter.memory_inbox.on_created(item)
        await self._settle_push()
        self.assertEqual([p["aps"]["alert"]["title"] for p in self.sent], ["기억 추가 · 기본"])

    async def test_push_failures_never_break_events(self):
        from hermes_app.push import ApnsConfig, PushService

        async def broken(environment, token, payload):
            raise RuntimeError("curl failed")

        self.adapter.push = PushService(ApnsConfig("/k.p8", "K", "T"), self.store, sender=broken)
        self.hub.unsubscribe(self.q)
        q = self.hub.subscribe()
        result = await self.adapter.send(INBOX_CHAT, "Cronjob Response: NAS\n(job_id: j1)\n\n본문",
                                         metadata={"job_id": "j1"})
        self.assertTrue(result.success)
        self.assertEqual([e["type"] for e in _drain(q)], ["inbox.created"])
        self.hub.unsubscribe(q)
        with mock.patch.object(self.adapter.notifier, "_service", side_effect=RuntimeError("boom")):
            result = await self.adapter.send(INBOX_CHAT, "Cronjob Response: NAS2\n(job_id: j3)\n\n본문",
                                             metadata={"job_id": "j3"})
            self.assertTrue(result.success)
            await self._turn("FAILURE", reply=None)
        await self._settle_push()
        self.assertEqual(len(self.store.list_inbox()), 2)
        with mock.patch.object(self.store, "list_devices", side_effect=RuntimeError("db")):
            await self.adapter.send_clarify(self.chat, "q?", [], "cl9", "sk")
            await self._settle_push()
        self.assertEqual(len(self.store.list_inbox()), 3)

    async def test_disabled_push_by_default(self):
        adapter = HermesAppAdapter(PlatformConfig(enabled=True, extra={}), store=self.store, hub=Hub())
        self.assertFalse(adapter.push.enabled)
        await adapter.send(INBOX_CHAT, "Cronjob Response: NAS\n(job_id: j1)\n\n본문", metadata={"job_id": "j1"})
        self.assertEqual(adapter.notifier._tasks, set())


if __name__ == "__main__":
    unittest.main()


class TitleWatchTest(AdapterTestBase):
    """After a turn the core's summary title (state.db, title_source 'llm') reaches the app as conversation.title."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.adapter.TITLE_CHECK_DELAYS = (0.01, 0.03, 0.06)
        self.root = pathlib.Path(self._tmp.name) / "profiles"
        (self.root / "default").mkdir(parents=True)
        db = sqlite3.connect(self.root / "default" / "state.db")
        with db:
            db.execute("CREATE TABLE sessions(id, session_key, source, title, title_source, started_at)")
        db.close()
        patcher = mock.patch("hermes_cli.profiles.get_profile_dir", side_effect=lambda name: self.root / name)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.auto = self.store.create_conversation()["chat_id"]
        self.store.add_message(self.auto, "user", "첫 질문")
        self.store._db.execute("UPDATE conversations SET title = '첫 질문' WHERE chat_id = ?", (self.auto,))
        self.store._db.commit()
        _drain(self.q)

    def core_title(self, chat_id: str, title: str, source: str = "llm") -> None:
        db = sqlite3.connect(self.root / "default" / "state.db")
        with db:
            db.execute("INSERT INTO sessions VALUES (?, ?, 'hermes-app', ?, ?, 1)",
                       (chat_id, f"agent:main:hermes-app:dm:{chat_id}", title, source))
        db.close()

    async def turn_end(self, chat_id: str) -> None:
        from gateway.platforms.base import ProcessingOutcome
        event = MessageEvent(text="y", source=self.adapter._source_for(chat_id))
        await self.adapter.on_processing_complete(event, ProcessingOutcome.SUCCESS)

    async def finished(self, chat_id: str) -> list[dict]:
        task = self.adapter._title_tasks.get(chat_id)
        if task is not None:
            await asyncio.wait_for(task, 2)
        return [e for e in _drain(self.q) if e["type"] == "conversation.title"]

    async def turn_start(self, chat_id: str) -> None:
        event = MessageEvent(text="y", source=self.adapter._source_for(chat_id))
        await self.adapter.on_processing_start(event)

    async def test_title_landing_mid_turn_is_told_before_the_turn_ends(self):
        # Core writes its summary title in the turn's first seconds, while a tool-heavy turn can run for minutes.
        await self.turn_start(self.auto)
        await asyncio.sleep(0.02)
        self.core_title(self.auto, "요약 제목")
        await asyncio.sleep(0.1)  # the turn is still running
        self.assertEqual([e["data"]["title"] for e in _drain(self.q) if e["type"] == "conversation.title"], ["요약 제목"])
        self.assertEqual(self.store.get_conversation(self.auto)["title"], "요약 제목")

    async def test_turn_start_and_end_keep_one_watch_and_tell_once(self):
        await self.turn_start(self.auto)
        started = self.adapter._title_tasks[self.auto]
        await self.turn_end(self.auto)
        await asyncio.sleep(0)
        self.assertTrue(started.cancelled())
        self.assertIsNot(self.adapter._title_tasks[self.auto], started)
        self.assertEqual(len(self.adapter._title_tasks), 1)
        self.core_title(self.auto, "요약 제목")
        self.assertEqual([e["data"]["title"] for e in await self.finished(self.auto)], ["요약 제목"])
        self.assertNotIn(self.auto, self.adapter._title_tasks)
        # Found during the turn: the end's watch tells nothing again.
        await self.turn_start(self.auto)
        await asyncio.sleep(0.1)
        await self.turn_end(self.auto)
        self.assertEqual(await self.finished(self.auto), [])
        self.assertEqual(self.adapter._title_tasks, {})

    async def test_turn_start_starts_no_watch_for_manual_secret_or_lane(self):
        from hermes_app.group_runner import LANE_SEP
        manual = self.store.create_conversation("직접 지은 이름")["chat_id"]
        secret = self.adapter.create_secret_conversation()["chat_id"]
        for chat in (manual, secret, f"{self.auto}{LANE_SEP}p"):
            await self.turn_start(chat)
        self.assertEqual(self.adapter._title_tasks, {})

    async def test_title_that_lands_is_told_once(self):
        await self.turn_end(self.auto)
        await asyncio.sleep(0.02)  # the first check found nothing yet
        self.core_title(self.auto, "요약 제목")
        self.assertEqual(await self.finished(self.auto),
                         [{"type": "conversation.title", "data": {"chat_id": self.auto, "title": "요약 제목"}}])
        await self.turn_end(self.auto)  # the next turn: the same title is not told again
        self.assertEqual(await self.finished(self.auto), [])

    async def test_title_is_stored_automatic_and_followed(self):
        self.core_title(self.auto, "요약 제목")
        await self.turn_end(self.auto)
        self.assertEqual(len(await self.finished(self.auto)), 1)
        conv = self.store.get_conversation(self.auto)
        self.assertEqual((conv["title"], conv["title_is_manual"]), ("요약 제목", 0))
        # After a restart (nothing kept in memory) the stored title is the one told: no repeat.
        self.adapter._title_tasks.clear()
        await self.turn_end(self.auto)
        self.assertEqual(await self.finished(self.auto), [])
        # Core's title changes later: still followed.
        db = sqlite3.connect(self.root / "default" / "state.db")
        with db:
            db.execute("UPDATE sessions SET title = '새 요약' WHERE id = ?", (self.auto,))
        db.close()
        await self.turn_end(self.auto)
        self.assertEqual([e["data"]["title"] for e in await self.finished(self.auto)], ["새 요약"])
        self.assertEqual(self.store.get_conversation(self.auto)["title"], "새 요약")

    async def test_pinned_profile_title_is_read_under_its_session_key(self):
        pinned = self.store.create_conversation(profile="work")["chat_id"]
        self.store.add_message(pinned, "user", "첫 질문")
        (self.root / "work").mkdir()
        db = sqlite3.connect(self.root / "work" / "state.db")
        with db:
            db.execute("CREATE TABLE sessions(id, session_key, source, title, title_source, started_at)")
            db.execute("INSERT INTO sessions VALUES (?, ?, 'hermes-app', '프로필 요약', 'llm', 1)",
                       (pinned, self.adapter.title_session_keys(pinned)[0]))
        db.close()
        await self.turn_end(pinned)
        self.assertEqual([e["data"] for e in await self.finished(pinned)], [{"chat_id": pinned, "title": "프로필 요약"}])

    async def test_purge_cancels_the_watch(self):
        await self.turn_end(self.auto)
        task = self.adapter._title_tasks[self.auto]
        await self.adapter.purge_conversation(self.auto)
        await asyncio.sleep(0)
        self.assertTrue(task.cancelled())
        self.assertNotIn(self.auto, self.adapter._title_tasks)

    async def test_save_auto_title_skips_manual_and_secret(self):
        manual = self.store.create_conversation("직접 지은 이름")["chat_id"]
        secret = self.adapter.create_secret_conversation()["chat_id"]
        self.assertEqual(self.store.save_auto_titles({manual: "요약", secret: "요약", self.auto: "요약"}), {self.auto})
        self.assertEqual(self.store.get_conversation(manual)["title"], "직접 지은 이름")
        self.assertIsNone(self.store.get_conversation(secret)["title"])

    async def test_manual_secret_unchanged_and_non_llm_titles_are_not_told(self):
        manual = self.store.create_conversation("직접 지은 이름")["chat_id"]
        secret = self.adapter.create_secret_conversation()["chat_id"]
        same = self.store.create_conversation()["chat_id"]
        self.store._db.execute("UPDATE conversations SET title = '같은 제목' WHERE chat_id = ?", (same,))
        self.store._db.commit()
        for chat, title in ((manual, "덮어쓰면 안 됨"), (secret, "시크릿"), (same, "같은 제목")):
            self.core_title(chat, title)
        self.core_title(self.auto, "첫 질문 그대로", source="deterministic")
        for chat in (manual, secret, same, self.auto):
            await self.turn_end(chat)
        for chat in (manual, secret, same, self.auto):
            self.assertEqual(await self.finished(chat), [], chat)

    async def test_deleted_chat_stops_the_watch(self):
        await self.turn_end(self.auto)
        self.assertTrue(self.store.delete_conversation(self.auto))
        self.core_title(self.auto, "요약 제목")
        self.assertEqual(await self.finished(self.auto), [])

    async def test_overlapping_turn_restarts_the_watch(self):
        await self.turn_end(self.auto)
        first = self.adapter._title_tasks[self.auto]
        await self.turn_end(self.auto)
        second = self.adapter._title_tasks[self.auto]
        self.assertIsNot(first, second)
        await asyncio.sleep(0)
        self.assertTrue(first.cancelled())
        self.core_title(self.auto, "요약 제목")
        self.assertEqual(len(await self.finished(self.auto)), 1)

    async def test_disconnect_cancels_the_watch(self):
        await self.turn_end(self.auto)
        task = self.adapter._title_tasks[self.auto]
        await self.adapter.disconnect()
        await asyncio.sleep(0)
        self.assertTrue(task.cancelled())
        self.assertEqual(self.adapter._title_tasks, {})


class ReplyPushTitleTest(AdapterTestBase):
    """A reply push of a chat that may still get core's summary title waits for it (up to REPLY_PUSH_TITLE_WAIT)."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        from hermes_app.push import ApnsConfig, PushService
        self.adapter.TITLE_CHECK_DELAYS = (0.01, 0.03, 0.5)
        self.adapter.REPLY_PUSH_TITLE_WAIT = 0.1
        self.root = pathlib.Path(self._tmp.name) / "profiles"
        (self.root / "default").mkdir(parents=True)
        db = sqlite3.connect(self.root / "default" / "state.db")
        with db:
            db.execute("CREATE TABLE sessions(id, session_key, source, title, title_source, started_at)")
        db.close()
        patcher = mock.patch("hermes_cli.profiles.get_profile_dir", side_effect=lambda name: self.root / name)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.sent = []

        async def sender(environment, token, payload):
            self.sent.append(payload)
            return 200, None

        self.adapter.push = PushService(ApnsConfig("/k.p8", "K", "T"), self.store, sender=sender)
        self.store.upsert_device("a" * 64, "sandbox", {})
        self.auto = self.store.create_conversation()["chat_id"]
        self.store.add_message(self.auto, "user", "첫 질문")
        self.store._db.execute("UPDATE conversations SET title = '첫 질문' WHERE chat_id = ?", (self.auto,))
        self.store._db.commit()
        self.hub.unsubscribe(self.q)  # the app is not on screen

    core_title = TitleWatchTest.core_title

    async def turn(self, chat=None, reply="답장 본문", outcome_name="SUCCESS"):
        from gateway.platforms.base import ProcessingOutcome
        chat = chat or self.auto
        event = MessageEvent(text="질문", source=self.adapter._source_for(chat))
        await self.adapter.on_processing_start(event)
        if reply:
            await self.adapter.send(chat, reply)
        await self.adapter.on_processing_complete(event, getattr(ProcessingOutcome, outcome_name))

    async def settle(self, wait: float = 0.0):
        if wait:
            await asyncio.sleep(wait)
        for _ in range(5):
            await asyncio.sleep(0)
        await asyncio.gather(*list(self.adapter.notifier._tasks))

    async def watch_done(self, chat=None):
        task = self.adapter._title_tasks.get(chat or self.auto)
        if task is not None:
            await asyncio.wait_for(task, 2)
        await self.settle()

    def alerts(self):
        return [p["aps"]["alert"] for p in self.sent]

    async def test_summary_title_found_is_the_push_title(self):
        await self.turn()
        await self.settle(0.015)
        self.assertEqual(self.sent, [])  # held: no summary title yet
        self.core_title(self.auto, "요약 제목")
        await self.watch_done()
        self.assertEqual(self.alerts(), [{"title": "요약 제목", "body": "답장 본문"}])

    async def test_no_summary_title_within_the_wait_sends_the_title_it_has(self):
        await self.turn()
        await self.settle(0.05)
        self.assertEqual(self.sent, [])
        await self.settle(0.2)  # past REPLY_PUSH_TITLE_WAIT, while the watch still runs to its last check
        self.assertIn(self.auto, self.adapter._title_tasks)
        self.assertEqual(self.alerts(), [{"title": "첫 질문", "body": "답장 본문"}])
        self.core_title(self.auto, "늦은 요약")
        await self.watch_done()
        self.assertEqual(len(self.sent), 1)  # the late title is stored, the push is not repeated
        self.assertEqual(self.store.get_conversation(self.auto)["title"], "늦은 요약")

    async def test_summary_title_already_there_goes_at_once(self):
        self.adapter.REPLY_PUSH_TITLE_WAIT = 5.0
        self.core_title(self.auto, "요약 제목")
        await self.turn()
        await self.watch_done()  # within the 2 s limit: no wait for the 5 s bound
        self.assertEqual(self.alerts(), [{"title": "요약 제목", "body": "답장 본문"}])

    async def test_manual_title_goes_at_once(self):
        manual = self.store.create_conversation("직접 지은 이름")["chat_id"]
        await self.turn(manual)
        self.assertNotIn(manual, self.adapter._held_pushes)
        await self.settle()
        self.assertEqual(self.alerts(), [{"title": "직접 지은 이름", "body": "답장 본문"}])

    async def test_app_connecting_while_held_skips_the_push(self):
        await self.turn()
        self.hub.subscribe()  # the owner opened the app meanwhile: the reply is on screen
        self.core_title(self.auto, "요약 제목")
        await self.watch_done()
        self.assertEqual(self.sent, [])

    async def test_app_on_screen_at_the_turn_end_never_pushes(self):
        q = self.hub.subscribe()
        await self.turn()
        self.hub.unsubscribe(q)  # left right after seeing it
        self.core_title(self.auto, "요약 제목")
        await self.watch_done()
        self.assertEqual(self.sent, [])

    async def test_overlapping_turn_sends_the_earlier_push_once(self):
        await self.turn(reply="첫 답장")
        await self.turn(reply="둘째 답장")  # not the first reply any more: not held
        await self.settle()
        self.assertEqual(self.alerts(), [{"title": "첫 질문", "body": "첫 답장"},  # sent now, not dropped
                                         {"title": "첫 질문", "body": "둘째 답장"}])
        self.assertEqual(self.adapter._held_pushes, {})
        self.core_title(self.auto, "요약 제목")
        await self.watch_done()
        self.assertEqual(len(self.sent), 2)

    async def test_later_turn_of_a_chat_never_named_goes_at_once(self):
        self.adapter.REPLY_PUSH_TITLE_WAIT = 5.0
        self.store.add_message(self.auto, "assistant", "지난 답장")
        await asyncio.sleep(0.001)
        await self.turn(reply="새 답장")
        self.assertNotIn(self.auto, self.adapter._held_pushes)
        await self.settle()
        self.assertEqual(self.alerts(), [{"title": "첫 질문", "body": "새 답장"}])

    async def test_app_seen_while_held_skips_the_push_even_if_closed_again(self):
        await self.turn()
        q = self.hub.subscribe()
        await asyncio.sleep(0.015)  # a check runs while the app is connected
        self.hub.unsubscribe(q)
        await self.settle(0.2)  # past the wait: the app is gone again when it would be sent
        self.assertEqual(self.sent, [])
        await self.watch_done()
        self.assertEqual((self.sent, self.adapter._held_pushes), ([], {}))

    async def test_failed_turn_waits_for_the_title_too(self):
        await self.turn(reply=None, outcome_name="FAILURE")
        await self.settle(0.015)
        self.assertEqual(self.sent, [])
        self.core_title(self.auto, "요약 제목")
        await self.watch_done()
        self.assertEqual([a["title"] for a in self.alerts()], ["답장 실패 · 요약 제목"])

    async def test_purge_drops_the_held_push(self):
        await self.turn()
        await self.adapter.purge_conversation(self.auto)
        await self.settle(0.2)
        self.assertEqual(self.sent, [])
        self.assertEqual(self.adapter._held_pushes, {})

    async def test_deleted_chat_drops_the_held_push(self):
        await self.turn()
        self.assertTrue(self.store.delete_conversation(self.auto))
        await self.watch_done()
        self.assertEqual(self.sent, [])

    async def test_disconnect_sends_the_held_push(self):
        await self.turn()
        await self.adapter.disconnect()
        await self.settle()
        self.assertEqual(self.alerts(), [{"title": "첫 질문", "body": "답장 본문"}])
        self.assertEqual(self.adapter._held_pushes, {})
