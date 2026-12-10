"""Secret conversations and the common delete (app rows + core sessions). Core is never reached: its delete calls are
fakes injected into the adapter, or into ``secret._core_api`` for the wrapper itself."""
import asyncio
import logging
import pathlib
import sqlite3
import sys
import tempfile
import unittest
from datetime import datetime, timedelta
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from hermes_app import group, secret  # noqa: E402
from hermes_app.router import RouteDecision  # noqa: E402
from hermes_app.store import Store  # noqa: E402
from tests.fake_runner import FakeRunner  # noqa: E402
from tests.test_server import (AUTH, FakeProfiles, FakeRouter, ServerTestBase, setUpModule,  # noqa: E402,F401
                               tearDownModule)


def _ago(store, chat_id, hours):
    when = (datetime.now().astimezone() - timedelta(hours=hours)).isoformat(timespec="microseconds")
    with store._lock:
        store._db.execute("UPDATE conversations SET last_active_at = ? WHERE chat_id = ?", (when, chat_id))
        store._db.commit()


class SecretStoreTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.store = Store(pathlib.Path(self._tmp.name) / "app.db")
        self.addCleanup(self.store.close)

    def test_secret_is_stored_and_hidden_everywhere(self):
        normal = self.store.create_conversation("평범한 대화")["chat_id"]
        hidden = self.store.create_conversation(profile="secret", secret=True)["chat_id"]
        self.store.add_message(normal, "user", "공통 단어 하나")
        self.store.add_message(hidden, "user", "공통 단어 비밀")
        conv = self.store.get_conversation(hidden)
        self.assertIs(conv["secret"], True)
        self.assertIs(self.store.get_conversation(normal)["secret"], False)
        self.assertIsNone(conv["title"])  # the first message never becomes its title
        self.assertEqual([c["chat_id"] for c in self.store.list_conversations(include_archived=True)], [normal])
        self.store.update_conversation(hidden, archived=True)
        self.assertEqual(self.store.list_conversations(archived_only=True), [])
        self.assertEqual(self.store.archived_count(), 0)
        found = self.store.search("공통")
        self.assertEqual([m["chat_id"] for m in found["messages"]], [normal])
        self.assertEqual(self.store.search("비밀"), {"conversations": [], "messages": []})
        self.store.update_conversation(hidden, archived=False, title="제목")
        self.assertEqual(self.store.search("제목")["conversations"], [])
        self.assertEqual([c["chat_id"] for c in self.store.route_candidates()], [normal])

    def test_secret_ids_by_idle_time(self):
        old = self.store.create_conversation(secret=True)["chat_id"]
        fresh = self.store.create_conversation(secret=True)["chat_id"]
        self.store.create_conversation("normal")
        _ago(self.store, old, 7)
        self.assertEqual(sorted(self.store.secret_chat_ids()), sorted([old, fresh]))
        cutoff = datetime.now().astimezone() - timedelta(hours=6)
        self.assertEqual(self.store.secret_chat_ids(idle_before=cutoff), [old])

    def test_core_purges_roundtrip(self):
        self.store.add_core_purges([("k1", None), ("k2", "secret"), ("k1", None)])
        self.assertEqual([(p["session_key"], p["profile"]) for p in self.store.core_purges()],
                         [("k1", None), ("k2", "secret")])
        self.store.remove_core_purge("k2", "secret")
        self.assertEqual([p["session_key"] for p in self.store.core_purges()], ["k1"])

    def test_old_database_gets_the_column(self):
        path = pathlib.Path(self._tmp.name) / "old.db"
        db = sqlite3.connect(path)
        db.execute("CREATE TABLE conversations (chat_id TEXT PRIMARY KEY, title TEXT, summary TEXT,"
                   " created_at TEXT NOT NULL, last_active_at TEXT NOT NULL, archived INTEGER NOT NULL DEFAULT 0)")
        db.execute("INSERT INTO conversations VALUES ('c_old', 't', NULL, '2026-01-01', '2026-01-01', 0)")
        db.commit()
        db.close()
        store = Store(path)
        self.addCleanup(store.close)
        self.assertIs(store.get_conversation("c_old")["secret"], False)
        self.assertEqual(store.secret_chat_ids(), [])


class FakeCore:
    """The adapter's two core calls, recording what they were asked; ``ids`` maps a session key to its core ids."""

    def __init__(self, ids=None, find_ok=True, delete_ok=True):
        self.ids, self.find_ok, self.delete_ok = dict(ids or {}), find_ok, delete_ok
        self.calls = []

    def find(self, keys, *, runner, home):
        keys = list(keys)
        self.calls.append(("find", keys, home))
        if not self.find_ok:
            return None
        return [sid for k in keys for sid in self.ids.get(k, ())]

    def delete(self, ids, *, runner, home):
        self.calls.append(("delete", list(ids), home))
        return self.delete_ok


class SecretTestBase(ServerTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.runner = FakeRunner(served=("default", "support", "secret"))
        self.evicted = []
        self.runner._evict_cached_agent = lambda key: self.evicted.append(key)
        self.adapter.gateway_runner = self.runner
        self.adapter.load_served_profiles = lambda: frozenset({"default", "support", "secret"})
        self.adapter.profiles = FakeProfiles(app_chat=("support", "secret"))
        self.core = FakeCore()
        self.adapter.find_core_sessions = self.core.find
        self.adapter.delete_core_sessions = self.core.delete
        self.adapter.check_secret_profile = lambda profile_dir: []  # a safe secret profile (no real config read)
        self.cache_dir = pathlib.Path(self._tmp.name) / "core-cache"
        self.adapter.core_cache_dirs = lambda: [self.cache_dir / "images", self.cache_dir / "documents"]
        patcher = mock.patch("hermes_app.adapter._profile_home",
                             lambda profile: pathlib.Path(self._tmp.name) / "homes" / (profile or "default"))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.router = FakeRouter(RouteDecision("new", None, 0.0, "r"))
        self.adapter.router = self.router
        self.profile_judged = []

        async def route_new_profile(text):
            self.profile_judged.append(text)
            raise AssertionError("the profile router must not run")

        self.adapter.route_new_profile = route_new_profile

    async def _post(self, **body):
        resp = await self.client.post("/messages", json=body, headers=AUTH)
        return resp, await resp.json()

    def _key(self, chat_id):
        return self.adapter._source_session_key(self.adapter._source_for(chat_id))

    async def _start_secret(self, text="비밀 이야기", client_msg_id="s1"):
        resp, body = await self._post(chat_id=None, text=text, client_msg_id=client_msg_id, secret=True)
        self.assertEqual(resp.status, 202, body)
        return body



class SecretApiTest(SecretTestBase):
    async def test_secret_start_pins_the_secret_profile_without_routers(self):
        body = await self._start_secret()
        chat = body["chat_id"]
        self.assertIs(body["secret"], True)
        self.assertEqual(body["profile"], "secret")
        self.assertEqual(self.router.calls, 0)
        self.assertEqual(self.profile_judged, [])
        conv = self.store.get_conversation(chat)
        self.assertTrue(conv["secret"])
        self.assertEqual(conv["profile"], "secret")
        await asyncio.sleep(0.05)
        self.assertEqual([(e.text, e.source.profile, e.source.chat_name) for e in self.handled],
                         [("비밀 이야기", "secret", secret.CHAT_NAME)])
        self.assertEqual(await self.adapter.get_chat_info(chat), {"name": secret.CHAT_NAME, "type": "dm"})
        # The follow-up message goes into the same chat (with or without the flag).
        resp, body2 = await self._post(chat_id=chat, text="두 번째", client_msg_id="s2", secret=True)
        self.assertEqual((resp.status, body2["routed"], body2["secret"]), (202, "existing", True))
        # Hidden from the list, search and archive count.
        listed = await (await self.client.get("/conversations", headers=AUTH)).json()
        self.assertEqual(listed["conversations"], [])
        found = await (await self.client.get("/search", params={"q": "비밀"}, headers=AUTH)).json()
        self.assertEqual(found, {"conversations": [], "messages": []})
        # A retry of the first message answers with the same chat.
        resp, again = await self._post(chat_id=None, text="비밀 이야기", client_msg_id="s1", secret=True)
        self.assertEqual((again["chat_id"], again["secret"]), (chat, True))

    async def test_missing_secret_profile_is_409_and_stores_nothing(self):
        self.adapter.load_served_profiles = lambda: frozenset({"default"})
        self.adapter._served_cache = None
        resp, body = await self._post(chat_id=None, text="x", client_msg_id="m1", secret=True)
        self.assertEqual((resp.status, body), (409, {"error": "secret_profile_missing"}))
        self.adapter.load_served_profiles = lambda: frozenset({"default", "secret"})
        self.adapter._served_cache = None
        self.adapter.profiles = FakeProfiles(app_chat=())  # served, but app chat off: its hooks would not run
        resp, body = await self._post(chat_id=None, text="x", client_msg_id="m1", secret=True)
        self.assertEqual((resp.status, body), (409, {"error": "secret_profile_missing"}))
        self.assertEqual(self.store.secret_chat_ids(), [])
        self.assertIsNone(self.store.get_message_by_client_msg_id("m1"))

    async def test_bad_secret_requests(self):
        normal = self.store.create_conversation("normal")["chat_id"]
        for body in ({"secret": "yes"}, {"secret": True, "profile": "support"}, {"secret": True, "chat_id": normal},
                     {"profile": "secret"}):
            resp, out = await self._post(text="x", **{"chat_id": None, **body})
            self.assertEqual(resp.status, 400, (body, out))
        self.assertEqual(self.store.secret_chat_ids(), [])

    async def test_secret_chat_cannot_be_handed_off_and_secret_is_no_handoff_target(self):
        chat = (await self._start_secret())["chat_id"]
        resp = await self.client.post(f"/conversations/{chat}/handoff", json={"profile": "support",
                                                                              "client_handoff_id": "h1"}, headers=AUTH)
        self.assertEqual(resp.status, 400)
        normal = self.store.create_conversation("normal")["chat_id"]
        resp = await self.client.post(f"/conversations/{normal}/handoff",
                                      json={"profile": "secret", "client_handoff_id": "h2"}, headers=AUTH)
        self.assertEqual(resp.status, 409)

    async def test_delete_purges_core_sessions_of_the_chat(self):
        chat = (await self._start_secret())["chat_id"]
        key = self._key(chat)
        self.core.ids = {key: ["s_a", "s_b"]}
        resp = await self.client.delete(f"/conversations/{chat}", headers=AUTH)
        self.assertEqual((resp.status, await resp.json()), (200, {"core_deleted": True}))
        self.assertIsNone(self.store.get_conversation(chat))
        self.assertFalse(self.adapter.is_secret_chat(chat))
        home = pathlib.Path(self._tmp.name) / "homes" / "secret"
        self.assertEqual(self.core.calls, [("find", [key, f"agent:main:hermes-app:dm:{chat}"], home),
                                           ("delete", ["s_a", "s_b"], home)])
        self.assertIn(key, self.evicted)
        self.assertEqual(self.store.core_purges(), [])

    async def test_ordinary_delete_also_purges_core(self):
        chat = self.store.create_conversation("normal")["chat_id"]
        self.store.add_message(chat, "user", "hi")
        self.core.ids = {self._key(chat): ["s_n"]}
        resp = await self.client.delete(f"/conversations/{chat}", headers=AUTH)
        self.assertEqual(await resp.json(), {"core_deleted": True})
        self.assertEqual(self.core.calls[-1], ("delete", ["s_n"], pathlib.Path(self._tmp.name) / "homes" / "default"))

    async def test_chat_never_handed_to_core_counts_as_deleted(self):
        chat = self.store.create_conversation("normal")["chat_id"]
        resp = await self.client.delete(f"/conversations/{chat}", headers=AUTH)
        self.assertEqual(await resp.json(), {"core_deleted": True})
        self.assertEqual([c[0] for c in self.core.calls], ["find"])

    async def test_core_unavailable_deletes_the_app_copy_and_retries_later(self):
        chat = (await self._start_secret())["chat_id"]
        key = self._key(chat)
        self.core.find_ok = False
        resp = await self.client.delete(f"/conversations/{chat}", headers=AUTH)
        self.assertEqual((resp.status, await resp.json()), (200, {"core_deleted": False}))
        self.assertIsNone(self.store.get_conversation(chat))
        self.assertIn(key, [p["session_key"] for p in self.store.core_purges()])
        # The hourly sweep retries once core answers again; then nothing is left to retry.
        self.core.find_ok, self.core.ids = True, {key: ["s_late"]}
        await self.adapter.sweep_secrets()
        self.assertIn(("delete", ["s_late"], pathlib.Path(self._tmp.name) / "homes" / "secret"), self.core.calls)
        self.assertEqual(self.store.core_purges(), [])

    async def test_core_raising_still_answers(self):
        chat = self.store.create_conversation("normal")["chat_id"]

        def boom(*_a, **_k):
            raise ImportError("core moved")

        self.adapter.find_core_sessions = boom
        resp = await self.client.delete(f"/conversations/{chat}", headers=AUTH)
        self.assertEqual((resp.status, await resp.json()), (200, {"core_deleted": False}))

    async def test_failed_core_delete_is_remembered_and_given_up_after_a_week(self):
        chat = self.store.create_conversation("normal")["chat_id"]
        self.core.ids, self.core.delete_ok = {self._key(chat): ["s1"]}, False
        result = await self.adapter.purge_conversation(chat)
        self.assertEqual(result, {"core_deleted": False})
        self.assertTrue(self.store.core_purges())
        await self.adapter.sweep_secrets(now=datetime.now().astimezone() + timedelta(days=8))
        self.assertEqual(self.store.core_purges(), [])

    async def test_delete_secret_route_removes_only_secret_chats(self):
        first = (await self._start_secret(client_msg_id="a"))["chat_id"]
        second = (await self._start_secret(text="또", client_msg_id="b"))["chat_id"]
        normal = self.store.create_conversation("normal")["chat_id"]
        resp = await self.client.delete("/conversations/secret", headers=AUTH)
        self.assertEqual((resp.status, await resp.json()), (202, {"deleted": 2}))  # answered before the deletes
        for _ in range(50):
            if not self.store.secret_chat_ids():
                break
            await asyncio.sleep(0.02)
        self.assertIsNone(self.store.get_conversation(first))
        self.assertIsNone(self.store.get_conversation(second))
        self.assertIsNotNone(self.store.get_conversation(normal))
        resp = await self.client.delete("/conversations/secret", headers=AUTH)
        self.assertEqual(await resp.json(), {"deleted": 0})

    async def test_already_gone_is_200(self):
        resp = await self.client.delete("/conversations/c_gone", headers=AUTH)
        self.assertEqual((resp.status, await resp.json()), (200, {"core_deleted": True, "already_gone": True}))

    async def test_secret_chat_cannot_be_patched(self):
        chat = (await self._start_secret())["chat_id"]
        for body in ({"title": "x"}, {"pinned": True}, {"archived": True}):
            resp = await self.client.patch(f"/conversations/{chat}", json=body, headers=AUTH)
            self.assertEqual(resp.status, 400, body)

    async def test_slash_commands_are_blocked_in_secret_chats(self):
        resp, body = await self._post(chat_id=None, text=" /btw 몰래", client_msg_id="c1", secret=True)
        self.assertEqual((resp.status, body), (400, {"error": "secret_command_blocked"}))
        self.assertEqual(self.store.secret_chat_ids(), [])
        chat = (await self._start_secret())["chat_id"]
        resp, body = await self._post(chat_id=chat, text="/background 일", client_msg_id="c2")
        self.assertEqual((resp.status, body), (400, {"error": "secret_command_blocked"}))
        self.assertIsNone(self.store.get_message_by_client_msg_id("c2"))
        normal = self.store.create_conversation("normal")["chat_id"]
        resp, _ = await self._post(chat_id=normal, text="/help", client_msg_id="c3")
        self.assertEqual(resp.status, 202)

    async def test_unsafe_secret_profile_is_409(self):
        seen = []
        self.adapter.check_secret_profile = lambda profile_dir: seen.append(profile_dir) or ["builtin_memory"]
        resp, body = await self._post(chat_id=None, text="x", client_msg_id="u1", secret=True)
        self.assertEqual((resp.status, body), (409, {"error": "secret_profile_unsafe", "reasons": ["builtin_memory"]}))
        self.assertEqual(seen, [pathlib.Path(self._tmp.name) / "homes" / "secret"])
        self.assertEqual(self.store.secret_chat_ids(), [])

    async def test_core_purge_is_written_ahead(self):
        chat = (await self._start_secret())["chat_id"]
        key = self._key(chat)
        during = []
        find = self.core.find

        def find_and_look(keys, **kw):
            during.append([p["session_key"] for p in self.store.core_purges()])
            return find(keys, **kw)

        self.adapter.find_core_sessions = find_and_look
        await self.client.delete(f"/conversations/{chat}", headers=AUTH)
        self.assertIn(key, during[0])  # recorded before the app rows went
        self.assertEqual(self.store.core_purges(), [])  # cleared once core's delete went through

    async def test_write_ahead_left_by_a_restart_is_finished_by_the_sweep(self):
        self.store.add_core_purges([("agent:secret:hermes-app:dm:c_lost", "secret")])
        self.core.ids = {"agent:secret:hermes-app:dm:c_lost": ["s_lost"]}
        await self.adapter.sweep_secrets()
        self.assertIn(("delete", ["s_lost"], pathlib.Path(self._tmp.name) / "homes" / "secret"), self.core.calls)
        self.assertEqual(self.store.core_purges(), [])

    async def test_write_ahead_is_dropped_when_the_delete_is_cancelled_or_fails(self):
        chat = (await self._start_secret())["chat_id"]

        async def cancelled(chat_id):
            raise asyncio.CancelledError()

        with mock.patch.object(self.adapter, "_end_turn_for_delete", cancelled):
            with self.assertRaises(asyncio.CancelledError):
                await self.adapter.purge_conversation(chat)
        self.assertEqual(self.store.core_purges(), [])
        with mock.patch.object(self.store, "delete_conversation", side_effect=sqlite3.OperationalError("locked")):
            with self.assertRaises(sqlite3.OperationalError):
                await self.adapter.purge_conversation(chat)
        self.assertEqual(self.store.core_purges(), [])
        self.assertIsNotNone(self.store.get_conversation(chat))
        self.assertNotIn("delete", [c[0] for c in self.core.calls])
        self.assertFalse(self.adapter._deleting)

    async def test_write_ahead_kept_when_a_step_after_the_row_delete_fails(self):
        chat = (await self._start_secret())["chat_id"]
        key = self._key(chat)
        real = self.adapter._delete_conversation

        async def rows_then_fail(chat_id, was_group):
            await real(chat_id, was_group)
            raise RuntimeError("route sync")

        with mock.patch.object(self.adapter, "_delete_conversation", rows_then_fail):
            with self.assertRaises(RuntimeError):
                await self.adapter.purge_conversation(chat)
        self.assertIsNone(self.store.get_conversation(chat))
        self.assertIn(key, [p["session_key"] for p in self.store.core_purges()])  # left for the sweep

    async def test_retry_skips_a_group_lane_key_while_its_parent_is_deleting(self):
        lane = "agent:secret:hermes-app:dm:c_grp~sarah"
        self.store.add_core_purges([(lane, "secret")])
        self.adapter._deleting.add("c_grp")
        await self.adapter._retry_core_purges()
        self.assertEqual(self.core.calls, [])

    async def test_retry_never_deletes_a_living_or_deleting_chat(self):
        chat = (await self._start_secret())["chat_id"]
        key = self._key(chat)
        self.assertTrue(key.endswith(":" + chat))  # the retry reads the chat id off the key
        self.core.ids = {key: ["s_live"]}
        self.store.add_core_purges([(key, "secret")])
        await self.adapter._retry_core_purges()
        self.assertEqual(self.core.calls, [])
        self.assertEqual([p["session_key"] for p in self.store.core_purges()], [key])
        gone = "agent:secret:hermes-app:dm:c_deleting"
        self.store.add_core_purges([(gone, "secret")])
        self.adapter._deleting.add("c_deleting")
        await self.adapter._retry_core_purges()
        self.assertEqual(self.core.calls, [])

    async def test_purge_all_takes_only_the_listed_ids(self):
        first = (await self._start_secret(client_msg_id="a"))["chat_id"]
        second = (await self._start_secret(text="또", client_msg_id="b"))["chat_id"]
        normal = self.store.create_conversation("normal")["chat_id"]
        self.assertEqual(await self.adapter.purge_all_secrets([first, normal]), 1)
        self.assertIsNone(self.store.get_conversation(first))
        self.assertIsNotNone(self.store.get_conversation(second))
        self.assertIsNotNone(self.store.get_conversation(normal))

    async def test_secret_started_after_the_bulk_delete_answer_is_kept(self):
        await self._start_secret(client_msg_id="a")
        resp = await self.client.delete("/conversations/secret", headers=AUTH)
        self.assertEqual(await resp.json(), {"deleted": 1})
        later = (await self._start_secret(text="새로", client_msg_id="b"))["chat_id"]
        await asyncio.sleep(0.2)
        self.assertEqual(self.store.secret_chat_ids(), [later])

    async def test_delete_removes_core_cache_copies_of_attachments(self):
        inside = self.cache_dir / "images" / "img_abc.jpg"
        inside.parent.mkdir(parents=True)
        inside.write_bytes(b"x")
        outside = pathlib.Path(self._tmp.name) / "elsewhere.jpg"
        outside.write_bytes(b"y")
        chat = self.store.create_conversation("normal")["chat_id"]
        ids = [self.store.add_attachment("image", n, "image/jpeg", 1, str(p))["id"]
               for n, p in (("a.jpg", inside), ("b.jpg", outside))]
        self.store.add_message(chat, "user", "", attachment_ids=ids)
        await self.client.delete(f"/conversations/{chat}", headers=AUTH)
        self.assertFalse(inside.exists())
        self.assertTrue(outside.exists())  # not in core's caches: left alone

    async def test_delete_drops_the_queue_and_starts_no_new_turn(self):
        chat = (await self._start_secret())["chat_id"]
        await asyncio.sleep(0.05)
        key = self._key(chat)
        self.adapter._active_sessions[key] = asyncio.Event()
        resp, body = await self._post(chat_id=chat, text="대기 중", client_msg_id="q1")
        self.assertEqual(body["message"]["dispatch_state"], "queued")
        self.adapter._settings_pending[chat] = {"model": True, "reasoning": False, "before": set()}
        handled = []

        async def handle(event):
            handled.append(event.text)
            if event.text == "/stop":
                self.adapter._active_sessions.pop(key, None)
                await asyncio.sleep(0.3)  # the drain wakes while the delete still waits
            if event.text != "/stop":
                raise AssertionError("a new turn started during the delete")

        self.adapter.handle_message = handle
        stored_during = []
        find = self.core.find

        def find_and_try(keys, **kw):
            stored_during.append(self.adapter.store_user_message(chat, "늦은 메시지", "late"))
            return find(keys, **kw)

        self.adapter.find_core_sessions = find_and_try
        resp = await self.client.delete(f"/conversations/{chat}", headers=AUTH)
        self.assertEqual(resp.status, 200)
        await asyncio.sleep(0.3)
        self.assertEqual(handled, ["/stop"])
        self.assertNotIn(chat, self.adapter._settings_pending)
        self.assertEqual(stored_during, [(None, False)])

    async def test_conversation_responses_are_not_cached(self):
        body = await self._start_secret()
        chat = body["chat_id"]
        att = self.store.add_attachment("image", "a.png", "image/png", 4, "/nonexistent", data=b"\x89PNG")
        for path in (f"/conversations/{chat}/messages", "/conversations", "/search?q=x", f"/attachments/{att['id']}",
                     "/inbox"):
            resp = await self.client.get(path, headers=AUTH)
            self.assertEqual(resp.headers.get("Cache-Control"), "no-store", path)
        resp = await self.client.delete(f"/conversations/{chat}", headers=AUTH)
        self.assertEqual(resp.headers.get("Cache-Control"), "no-store")

    async def test_sweep_deletes_idle_secret_chats_only(self):
        old = (await self._start_secret(client_msg_id="a"))["chat_id"]
        fresh = (await self._start_secret(text="또", client_msg_id="b"))["chat_id"]
        normal = self.store.create_conversation("normal")["chat_id"]
        _ago(self.store, old, 7)
        _ago(self.store, normal, 70)
        await asyncio.sleep(0.05)  # the hand-offs are done
        self.assertEqual(await self.adapter.sweep_secrets(), 1)
        self.assertIsNone(self.store.get_conversation(old))
        self.assertIsNotNone(self.store.get_conversation(fresh))
        self.assertIsNotNone(self.store.get_conversation(normal))

    async def test_delete_while_answering_stops_the_turn_before_core_delete(self):
        chat = (await self._start_secret())["chat_id"]
        await asyncio.sleep(0.05)
        key = self._key(chat)
        self.adapter._active_sessions[key] = asyncio.Event()
        order = []

        async def handle(event):
            order.append(("handled", event.text))
            if event.text == "/stop":
                self.adapter._active_sessions.pop(key, None)  # core releases the session once the turn ends

        self.adapter.handle_message = handle
        find = self.core.find
        self.adapter.find_core_sessions = lambda keys, **kw: (order.append(("find", None)), find(keys, **kw))[1]
        resp = await self.client.delete(f"/conversations/{chat}", headers=AUTH)
        self.assertEqual(resp.status, 200)
        self.assertEqual(order, [("handled", "/stop"), ("find", None)])

    async def test_deleting_a_handed_off_source_keeps_the_new_chat_sessions(self):
        source = self.store.create_conversation("source")["chat_id"]
        self.store.add_message(source, "user", "hi")
        resp = await self.client.post(f"/conversations/{source}/handoff",
                                      json={"profile": "support", "client_handoff_id": "h1"}, headers=AUTH)
        new_chat = (await resp.json())["chat_id"]
        new_key = self._key(new_chat)
        self.core.ids = {self._key(source): ["s_src"], new_key: ["s_new"]}
        await self.client.delete(f"/conversations/{source}", headers=AUTH)
        deleted = [sid for kind, ids, _home in self.core.calls if kind == "delete" for sid in ids]
        self.assertEqual(deleted, ["s_src"])
        self.assertIsNotNone(self.store.get_conversation(new_chat))


class SecretIsolationTest(SecretTestBase):
    """What a secret chat never reaches: summaries, the inbox, pushes, the profile router, undo, groups, tools."""

    async def test_no_summary_inbox_or_push(self):
        chat = (await self._start_secret())["chat_id"]
        self.adapter._llm = mock.AsyncMock(side_effect=AssertionError("no summary model call"))
        for i in range(12):
            self.store.add_message(chat, "assistant", f"답 {i}")
        self.adapter._maybe_summarize(chat)
        self.assertNotIn(chat, self.adapter._summary_tasks)
        events = self.hub.subscribe()
        self.adapter.notifier = mock.Mock()
        await self.adapter.send_clarify(chat, "어느 쪽?", ["a", "b"], "cl1", "sk1")
        kinds = []
        while not events.empty():
            kinds.append(events.get_nowait()["type"])
        self.assertEqual(kinds, ["message.created", "prompt.created"])
        self.assertEqual(self.store.list_inbox(), [])
        self.adapter.notifier.inbox_created.assert_not_called()
        self.adapter._turn_started_at[chat] = "2000-01-01"
        self.adapter._push_reply(chat, "success")
        self.adapter.notifier.reply_finished.assert_not_called()

    async def test_profile_router_never_offers_the_secret_profile(self):
        del self.adapter.route_new_profile  # the real one
        seen = []
        self.adapter.profiles.cards = {"secret": "비밀", "support": "지원"}

        async def route(text, cards):
            seen.append([c["name"] for c in cards])
            return None

        self.adapter.profile_router = SimpleNamespace(route=route)
        await self.adapter.route_new_profile("안녕")
        self.assertEqual(seen, [["support"]])

    async def test_undo_route_refuses_a_secret_message(self):
        body = await self._start_secret()
        resp = await self.client.post("/route/undo", json={"message_id": body["message"]["id"],
                                                           "client_msg_id": "u1"}, headers=AUTH)
        self.assertEqual(resp.status, 404)

    async def test_secret_profile_never_joins_a_group(self):
        rows = [{"name": "secret"}, {"name": "support"}]
        self.adapter.profiles.list = mock.AsyncMock(return_value={"profiles": rows})
        self.assertEqual(list(await group.profile_summaries(self.adapter)), ["support"])

    async def test_minimal_tools_and_block(self):
        chat = (await self._start_secret())["chat_id"]
        normal = self.store.create_conversation("normal")["chat_id"]
        self.assertEqual(self.adapter.toolsets_for_source(SimpleNamespace(chat_id=chat)), list(secret.TOOLSETS))
        self.assertIsNone(self.adapter.toolsets_for_source(SimpleNamespace(chat_id=normal)))
        with mock.patch.object(self.adapter, "_hook_chat", return_value=chat):
            for name in ("memory", "session_search", "skill_manage", "cronjob_manage", "delegate_task",
                         "send_message", "terminal", "mcp_some_server_tool"):
                self.assertEqual(self.adapter.pre_tool_block(tool_name=name), secret.BLOCK_TEXT, name)
            for name in sorted(secret.TOOLS):
                self.assertIsNone(self.adapter.pre_tool_block(tool_name=name), name)
        with mock.patch.object(self.adapter, "_hook_chat", return_value=normal):
            self.assertIsNone(self.adapter.pre_tool_block(tool_name="memory"))

    async def test_connect_reads_the_profile_name(self):
        self.assertEqual(secret.profile_name(None), "secret")
        self.assertEqual(secret.profile_name("  "), "secret")
        self.assertEqual(secret.profile_name("private"), "private")
        self.assertEqual(secret.profile_name("default"), "secret")
        with self.assertLogs("hermes_app.secret", "WARNING"):
            self.assertEqual(secret.profile_name("Bad Name!"), "secret")


class SecretLogFilterTest(unittest.TestCase):
    FMT = "conversation turn: session=%s model=%s provider=%s platform=%s history=%d msg=%r"

    def _env(self, chat_id, platform="hermes-app"):
        values = {"HERMES_SESSION_PLATFORM": platform, "HERMES_SESSION_CHAT_ID": chat_id}
        return mock.patch("gateway.session_context.get_session_env", lambda name, default="": values.get(name, default))

    def setUp(self):
        self.lines = []
        test = self

        class Capture(logging.Handler):
            def emit(self, record):
                test.lines.append(self.format(record))

        # A handler on the root logger, as core's queue handler is: records of any logger reach it by propagation.
        self.handler = Capture()
        self.handler.setFormatter(logging.Formatter("%(name)s %(message)s"))
        root = logging.getLogger()
        self.old_level = root.level
        root.setLevel(logging.INFO)
        root.addHandler(self.handler)
        self.filter = secret.SecretLogFilter(lambda chat: chat == "c_secret")
        secret.attach_log_filter(self.filter)
        self.addCleanup(self._cleanup)

    def _cleanup(self):
        secret.detach_log_filter(self.filter)
        root = logging.getLogger()
        root.removeHandler(self.handler)
        root.setLevel(self.old_level)

    def _log_all(self):
        logging.getLogger("agent.turn_context").info(self.FMT, "sid", "m", "p", "hermes-app", 3, "내 비밀 메시지")
        logging.getLogger("tools.web_tools").info("Web search via %s: '%s' (limit: %d)", "brave", "비밀 검색어", 5)
        logging.getLogger("agent.tool_executor").warning("Tool %s returned error (%.2fs): %s", "web_extract", 1.5,
                                                         "비밀 오류 내용")
        try:
            raise ValueError("비밀 예외")
        except ValueError:
            logging.getLogger("tools.vision_tools").exception("vision failed for %s", "비밀 이미지")

    def test_secret_turn_text_is_hidden_on_every_logger(self):
        with self._env("c_secret"):
            self._log_all()
        text = "\n".join(self.lines)
        self.assertNotIn("비밀", text)
        self.assertIn("msg='(시크릿)'", text)
        self.assertIn("history=3", text)  # numbers stay
        self.assertIn("(limit: 5)", text)
        self.assertIn("ValueError: (시크릿)", text)

    def test_other_turns_are_untouched(self):
        for env in (self._env("c_normal"), self._env("c_secret", platform="telegram")):
            self.lines.clear()
            with env:
                self._log_all()
            self.assertIn("내 비밀 메시지", "\n".join(self.lines))
            self.assertIn("비밀 검색어", "\n".join(self.lines))

    def test_non_string_message_and_broken_format_keep_no_text(self):
        from decimal import Decimal
        with self._env("c_secret"):
            logging.getLogger("x.obj").info({"비밀": "내용"})
            logging.getLogger("x.fmt").info("count %d of %s", Decimal("3"), "비밀")
        self.assertEqual(self.lines, ["x.obj (시크릿)", "x.fmt (시크릿)"])

    def test_attach_is_idempotent_and_detach_removes(self):
        secret.attach_log_filter(self.filter)
        self.assertEqual(self.handler.filters.count(self.filter), 1)
        secret.detach_log_filter(self.filter)
        self.assertNotIn(self.filter, self.handler.filters)


class UnsafeProfileTest(unittest.TestCase):
    def _reasons(self, yaml_text):
        with tempfile.TemporaryDirectory() as tmp:
            if yaml_text is not None:
                (pathlib.Path(tmp) / "config.yaml").write_text(yaml_text, encoding="utf-8")
            return secret.unsafe_reasons(pathlib.Path(tmp))

    def test_core_defaults_are_unsafe(self):
        self.assertEqual(self._reasons(None), ["builtin_memory", "background_review"])

    def test_safe_profile(self):
        self.assertEqual(self._reasons(
            "memory:\n  memory_enabled: false\n  user_profile_enabled: false\n  provider: ''\n"
            "auxiliary:\n  background_review:\n    enabled: false\n"), [])

    def test_judged_on_core_effective_values(self):
        raw_off = ("memory:\n  memory_enabled: false\n  user_profile_enabled: false\n"
                   "auxiliary:\n  background_review:\n    enabled: false\n")
        managed_on = {"memory": {"memory_enabled": True, "provider": "honcho"}, "auxiliary": {}}
        with mock.patch.object(secret, "effective_config", return_value=managed_on):  # e.g. a managed overlay
            self.assertEqual(self._reasons(raw_off), ["memory_provider", "builtin_memory", "background_review"])

    def test_unexpanded_reference_counts_as_on(self):
        cfg = {"memory": {"memory_enabled": "${MEM_ON}", "user_profile_enabled": False},
               "auxiliary": {"background_review": {"enabled": False}}}
        with mock.patch.object(secret, "effective_config", return_value=cfg):
            self.assertEqual(self._reasons(None), ["builtin_memory"])

    def test_unreadable_is_unsafe(self):
        with mock.patch.object(secret, "effective_config", side_effect=RuntimeError("scope")):
            self.assertEqual(self._reasons(None), ["unreadable"])

    def test_each_reason(self):
        off = "auxiliary:\n  background_review:\n    enabled: false\n"
        self.assertEqual(self._reasons(
            "memory:\n  memory_enabled: false\n  user_profile_enabled: false\n  provider: honcho\n" + off),
            ["memory_provider"])
        self.assertEqual(self._reasons("memory:\n  memory_enabled: false\n" + off), ["builtin_memory"])
        self.assertEqual(self._reasons(
            "memory:\n  memory_enabled: false\n  user_profile_enabled: false\n"), ["background_review"])


class CachedFilesTest(unittest.TestCase):
    def test_only_files_inside_the_caches(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            cache = root / "cache" / "images"
            cache.mkdir(parents=True)
            inside, outside = cache / "img_1.jpg", root / "other.jpg"
            inside.write_bytes(b"x")
            outside.write_bytes(b"y")
            sneaky = cache / ".." / ".." / "other.jpg"
            n = secret.remove_cached_files([str(inside), str(outside), str(sneaky), str(cache), "/nope"], [cache])
            self.assertEqual(n, 1)
            self.assertFalse(inside.exists())
            self.assertTrue(outside.exists())
            self.assertTrue(cache.is_dir())


class Guarded(Exception):
    pass


class CoreWrapperTest(unittest.TestCase):
    """``delete_core_sessions`` / ``find_core_sessions`` against a fake core store, in core's order."""

    def setUp(self):
        self.calls = []
        self.guarded_left = 0
        calls = self.calls

        test = self

        class Sessions:
            def delete(self, sid, **kw):
                calls.append(("delete", sid, kw))
                if test.guarded_left:
                    test.guarded_left -= 1
                    raise Guarded()
                return (sid, f"{sid}_chain")

            def list_sessions(self, query, window):
                calls.append(("list", query.session_key, window.limit))
                rows = {"k1": [SimpleNamespace(session=SimpleNamespace(session_id="s1"), lineage_ids=("s1", "s0"))]}
                return rows.get(query.session_key, [])

        class Routing:
            def sweep_routing_entries_for_sessions(self, ids):
                calls.append(("sweep", list(ids)))

        self.store = SimpleNamespace(sessions=Sessions(), routing=Routing(), scope=SimpleNamespace(profile_dir="/p"))
        self.runner = SimpleNamespace(session_store=SimpleNamespace(
            remove_by_session_id=lambda sid: calls.append(("route", sid))))
        self.home = pathlib.Path("/hermes/profiles/secret")

        class Query:
            def __init__(self, **kw):
                self.__dict__.update(kw)

        self.api = {
            "authority_for_home": lambda runner, home: SimpleNamespace(persistence=self.store),
            "after_sessions_removed": lambda store, home, ids, **kw: calls.append(("after", list(ids), home, kw)),
            "native_inputs_root": lambda: pathlib.Path("/media"),
            "SessionWriteGuarded": Guarded, "SessionQuery": Query,
            "SessionWindow": lambda limit: SimpleNamespace(limit=limit),
            "set_home": lambda path: calls.append(("set_home", path)) or "tok",
            "reset_home": lambda tok: calls.append(("reset_home", tok)),
            "get_home": lambda: pathlib.Path("/hermes"),
        }
        patcher = mock.patch.object(secret, "_core_api", lambda: self.api)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_delete_runs_core_steps_in_order(self):
        ok = secret.delete_core_sessions(["s1"], runner=self.runner, home=self.home)
        self.assertTrue(ok)
        kinds = [c[0] for c in self.calls]
        self.assertEqual(kinds, ["set_home", "delete", "after", "reset_home", "route", "route", "sweep"])
        _, sid, kw = self.calls[1]
        self.assertEqual((sid, kw), ("s1", {"refuse_guarded": True, "include_compression_chain": True,
                                            "media_root": "/media"}))
        self.assertEqual(self.calls[2], ("after", ["s1", "s1_chain"], "/p",
                                         {"reason": "delete", "primary": "s1", "sessions_dir": self.home / "sessions"}))
        self.assertEqual(self.calls[4:], [("route", "s1"), ("route", "s1_chain"), ("sweep", ["s1", "s1_chain"])])

    def test_ids_taken_by_an_earlier_chain_are_not_deleted_twice(self):
        secret.delete_core_sessions(["s1", "s1_chain"], runner=self.runner, home=self.home)
        self.assertEqual([c[1] for c in self.calls if c[0] == "delete"], ["s1"])

    def test_guarded_session_is_retried(self):
        self.guarded_left = 2
        waits = []
        self.assertTrue(secret.delete_core_sessions(["s1"], runner=self.runner, home=self.home, sleep=waits.append))
        self.assertEqual(waits, [secret.GUARD_WAIT_S] * 2)

    def test_still_guarded_is_false_and_keeps_routes(self):
        self.guarded_left = secret.GUARD_RETRIES
        ok = secret.delete_core_sessions(["s1"], runner=self.runner, home=self.home, sleep=lambda s: None)
        self.assertFalse(ok)
        self.assertNotIn("route", [c[0] for c in self.calls])

    def test_missing_core_api_is_false(self):
        def missing():
            raise ImportError("moved")

        with mock.patch.object(secret, "_core_api", missing):
            self.assertFalse(secret.delete_core_sessions(["s1"], runner=self.runner, home=self.home))
            self.assertIsNone(secret.find_core_sessions(["k1"], runner=self.runner, home=self.home))

    def test_no_runner_is_false(self):
        self.assertFalse(secret.delete_core_sessions(["s1"], runner=None, home=self.home))
        self.assertIsNone(secret.find_core_sessions(["k1"], runner=None, home=self.home))

    def test_nothing_to_delete_is_true_without_core(self):
        self.assertTrue(secret.delete_core_sessions([], runner=None, home=self.home))

    def test_find_lists_every_key_with_lineage(self):
        ids = secret.find_core_sessions(["k1", "k2", "k1", ""], runner=self.runner, home=self.home)
        self.assertEqual(ids, ["s1", "s0"])
        self.assertEqual([c for c in self.calls if c[0] == "list"], [("list", "k1", None), ("list", "k2", None)])

    def test_default_home_is_not_rebound(self):
        secret.delete_core_sessions(["s1"], runner=self.runner, home=pathlib.Path("/hermes"))
        self.assertNotIn("set_home", [c[0] for c in self.calls])



class CoreApiPresenceTest(unittest.TestCase):
    def test_real_core_api_imports(self):
        """The internals the wrapper names exist in the installed core (a core update that moves one fails here,
        while the app itself keeps working and reports core_deleted false)."""
        api = secret._core_api()
        self.assertTrue(all(callable(v) for v in api.values()))
        self.assertTrue(hasattr(api["SessionQuery"](session_key="k", include_children=True, include_archived=True,
                                                    include_hidden=True, include_subagents=True,
                                                    project_compression_tips=False), "session_key"))


if __name__ == "__main__":
    unittest.main()
