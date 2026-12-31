import pathlib
import sqlite3
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from hermes_app.room_store import ALL_DEVICES, RoomStore  # noqa: E402
from hermes_app.store import Store  # noqa: E402
from tests.fake_rooms import Log  # noqa: E402


class RoomStoreTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = pathlib.Path(tmp.name) / "app.db"
        self.open()
        self.store.add_room({"room_id": "r1", "name": "방"})

    def open(self):
        self.base = Store(self.path)
        self.addCleanup(self.base.close)
        self.store = RoomStore(self.base)

    def add(self, client_id="c1", kind="user", card="t1", **over):
        return self.store.add_outbox("r1", client_id, kind, card, text="글", event_id=f"app:{client_id}",
                                     payload={"thread_id": card, "text": "글"}, created_at=1.0, **over)

    def test_a_page_and_its_cursor_are_one_step(self):
        log = Log()
        log.user()
        log.add("turn.tools", {"tools": ["큰 기록"]})
        self.store.commit_events("r1", log.events)
        self.assertEqual((self.store.get_room("r1")["cursor"], len(self.store.events("r1"))), (2, 1))
        broken = [{**log.user(), "seq": 3}, {"seq": 4, "kind": "x", "event_id": "e", "payload": {1, 2}}]
        with self.assertRaises(TypeError):
            self.store.commit_events("r1", broken)
        self.assertEqual((self.store.get_room("r1")["cursor"], len(self.store.events("r1"))), (2, 1))
        self.store.commit_events("r1", log.events[:1])  # a repeated page changes nothing
        self.assertEqual((self.store.get_room("r1")["cursor"], len(self.store.events("r1"))), (2, 1))

    def test_everything_survives_a_reopen(self):
        self.add(new_card=True)
        self.store.set_lead("r1", "m-beta")
        self.store.claim_notice("r1", "log:1", "phone")
        self.store.set_meta("synced_at", "5")
        self.base.close()
        self.open()
        self.assertEqual(self.store.get_outbox("r1", "c1")["payload"], {"thread_id": "t1", "text": "글"})
        self.assertEqual(self.store.get_room("r1")["lead_member_id"], "m-beta")
        self.assertFalse(self.store.claim_notice("r1", "log:1", "phone"))
        self.assertEqual(self.store.get_meta("synced_at"), "5")

    def test_a_row_knows_how_long_the_log_was(self):
        log = Log()
        log.discuss(("alpha", "a"))
        self.store.commit_events("r1", log.events)
        self.assertEqual(self.add()["after_seq"], len(log.events))
        self.store.reset_log("r1")  # that place means nothing in another log
        self.assertEqual(self.store.get_outbox("r1", "c1")["after_seq"], 0)

    def test_outbox_steps(self):
        row = self.add()
        self.assertIsNone(self.add())  # the id is taken
        self.assertTrue(self.store.claim(row["id"]))
        self.assertFalse(self.store.claim(row["id"]))
        self.assertFalse(self.store.cancel("r1", "c1"))
        self.assertEqual(self.store.rooms_to_send(), ["r1"])
        self.store.finish(row["id"], "sent")
        self.store.finish(row["id"], "refused")  # settled already
        self.assertEqual((self.store.get_outbox("r1", "c1")["state"], self.store.rooms_to_send()), ("sent", []))

    def test_cancelled_first_cannot_be_claimed(self):
        row = self.add()
        self.assertTrue(self.store.cancel("r1", "c1"))
        self.assertFalse(self.store.claim(row["id"]))

    def test_only_unsent_requests_are_dropped(self):
        self.add()
        sent = self.add("conclude:1", "conclude")
        self.store.claim(sent["id"])
        self.add("conclude:2", "conclude")
        self.add("conclude:3", "conclude", card="t2")
        self.store.drop_requests("r1", "t1")
        self.assertEqual([r["client_id"] for r in self.store.outbox("r1")], ["c1", "conclude:1", "conclude:3"])

    def test_a_reset_log_leaves_nothing_on_its_way(self):
        rows = [self.add(), self.add("c2"), self.add("conclude:1", "conclude"), self.add("c3")]
        for r in rows[:3]:
            self.store.claim(r["id"])
            self.store.finish(r["id"], "sent")
        self.store.mark_seen("r1", [rows[0]["id"], rows[2]["id"]])
        self.assertEqual([r["client_id"] for r in self.store.unseen("r1")], ["c2", "c3"])
        self.store.reset_log("r1")
        self.assertEqual([(r["client_id"], r["state"]) for r in self.store.unseen("r1")],
                         [("c1", "refused"), ("c2", "refused"), ("conclude:1", "cancelled"), ("c3", "queued")])
        self.store.mark_seen("r1", [rows[0]["id"], rows[2]["id"]])  # still in the restored log
        self.assertEqual([(r["client_id"], r["state"]) for r in self.store.outbox("r1")],
                         [("c1", "sent"), ("c2", "refused"), ("conclude:1", "sent"), ("c3", "queued")])

    def test_a_claim_for_nothing_can_be_undone(self):
        row = self.add()
        self.store.claim(row["id"])
        self.store.release(row["id"])
        self.assertTrue(self.store.cancel("r1", "c1"))
        self.store.release(row["id"])
        self.assertEqual(self.store.get_outbox("r1", "c1")["state"], "cancelled")

    def test_a_pinned_lead_stays(self):
        self.store.pin_cards("r1", ["t1"], "m-alpha")
        self.store.pin_cards("r1", ["t1", "t2"], "m-beta")
        self.assertEqual({c: p["lead_member_id"] for c, p in self.store.pins("r1").items()},
                         {"t1": "m-alpha", "t2": "m-beta"})

    def test_notices_are_per_device(self):
        self.assertTrue(self.store.claim_notice("r1", "log:1", "phone"))
        self.assertTrue(self.store.claim_notice("r1", "log:1", "tablet"))
        self.assertFalse(self.store.claim_notice("r1", "log:1", "phone"))
        self.assertEqual(self.store.done_notices("r1"), set())
        self.store.claim_notice("r1", "log:1", ALL_DEVICES)
        self.assertEqual(self.store.done_notices("r1"), {"log:1"})

    def test_deleting_a_room_leaves_nothing(self):
        self.store.commit_events("r1", [Log().user()])
        self.add()
        self.store.pin_cards("r1", ["t1"], "m-alpha")
        self.store.claim_notice("r1", "k", "phone")
        self.assertTrue(self.store.delete_room("r1"))
        self.assertFalse(self.store.delete_room("r1"))
        with sqlite3.connect(self.path) as db:
            for table in ("rooms", "room_events", "room_cards", "room_outbox", "room_notices"):
                self.assertEqual(db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0], 0, table)
        db.close()


if __name__ == "__main__":
    unittest.main()
