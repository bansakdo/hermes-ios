import pathlib
import sys
from urllib.parse import quote

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from tests.test_server import AUTH, ServerTestBase, setUpModule, tearDownModule  # noqa: E402,F401


def ts(i: int) -> str:
    return f"2026-01-01T00:{i // 60:02d}:{i % 60:02d}.000000+09:00"


def q(i: int) -> str:
    return quote(ts(i), safe="")


class MessagesWindowTest(ServerTestBase):
    def _seed(self, stamps: list[int]) -> tuple[str, list[str]]:
        """One message per entry, created_at = ts(stamp); equal stamps are siblings (rowid order = list order)."""
        chat = self.store.create_conversation("w")["chat_id"]
        ids = []
        for n, s in enumerate(stamps):
            m = self.store.add_message(chat, "assistant", f"m{n}")
            with self.store._lock:
                self.store._db.execute("UPDATE messages SET created_at = ?, updated_at = ? WHERE id = ?",
                                       (ts(s), ts(s), m["id"]))
                self.store._db.commit()
            ids.append(m["id"])
        return chat, ids

    async def _get(self, chat: str, qs: str = ""):
        resp = await self.client.get(f"/conversations/{chat}/messages{qs}", headers=AUTH)
        return resp.status, await resp.json()

    def _contents(self, body) -> list[str]:
        return [m["content"] for m in body["messages"]]

    async def test_default_and_before_carry_flags(self):
        chat, ids = self._seed(list(range(10)))
        status, body = await self._get(chat, "?limit=4")
        self.assertEqual((status, self._contents(body)), (200, ["m6", "m7", "m8", "m9"]))
        self.assertEqual((body["has_older"], body["has_newer"]), (True, False))
        _, body = await self._get(chat, f"?limit=4&before={q(6)}")
        self.assertEqual(self._contents(body), ["m2", "m3", "m4", "m5"])
        self.assertEqual((body["has_older"], body["has_newer"]), (True, True))
        _, body = await self._get(chat, f"?limit=4&before={q(4)}")
        self.assertEqual(self._contents(body), ["m0", "m1", "m2", "m3"])
        self.assertEqual((body["has_older"], body["has_newer"]), (False, True))
        _, body = await self._get(chat)
        self.assertEqual((len(body["messages"]), body["has_older"], body["has_newer"]), (10, False, False))

    async def test_after_is_strict_ascending_with_flags(self):
        chat, _ = self._seed(list(range(10)))
        _, body = await self._get(chat, f"?after={q(2)}&limit=3")
        self.assertEqual(self._contents(body), ["m3", "m4", "m5"])
        self.assertEqual((body["has_older"], body["has_newer"]), (True, True))
        _, body = await self._get(chat, f"?after={q(2)}&limit=50")
        self.assertEqual(self._contents(body), [f"m{i}" for i in range(3, 10)])
        self.assertEqual((body["has_older"], body["has_newer"]), (True, False))
        _, body = await self._get(chat, f"?after={q(9)}")
        self.assertEqual(body["messages"], [])
        self.assertEqual((body["has_older"], body["has_newer"]), (True, False))

    async def test_after_siblings_in_rowid_order(self):
        chat, _ = self._seed([1, 2, 2, 2, 3])
        _, body = await self._get(chat, f"?after={q(1)}")
        self.assertEqual(self._contents(body), ["m1", "m2", "m3", "m4"])

    async def test_around_window_and_flags(self):
        chat, ids = self._seed(list(range(20)))
        _, body = await self._get(chat, f"?around={ids[10]}&limit=6")
        self.assertEqual(self._contents(body), ["m7", "m8", "m9", "m10", "m11", "m12", "m13"])
        self.assertEqual((body["has_older"], body["has_newer"]), (True, True))
        _, body = await self._get(chat, f"?around={ids[1]}&limit=6")
        self.assertEqual(self._contents(body)[:2], ["m0", "m1"])
        self.assertEqual((body["has_older"], body["has_newer"]), (False, True))
        _, body = await self._get(chat, f"?around={ids[19]}&limit=6")
        self.assertEqual(self._contents(body)[-1], "m19")
        self.assertEqual((body["has_older"], body["has_newer"]), (True, False))

    async def test_around_includes_all_same_created_at_siblings(self):
        chat, ids = self._seed([1, 2, 3, 5, 5, 5, 5, 6, 7, 8])
        _, body = await self._get(chat, f"?around={ids[4]}&limit=4")
        self.assertEqual(self._contents(body), ["m1", "m2", "m3", "m4", "m5", "m6", "m7", "m8"])
        self.assertEqual(body["messages"][0]["created_at"], ts(2))

    async def test_around_unknown_id_is_404_and_other_chat_id_too(self):
        chat, _ = self._seed([1, 2])
        other, other_ids = self._seed([1, 2])
        self.assertEqual((await self._get(chat, "?around=m_nope"))[0], 404)
        self.assertEqual((await self._get(chat, f"?around={other_ids[0]}"))[0], 404)

    async def test_since_with_after_or_around_is_400_and_since_has_no_flags(self):
        chat, ids = self._seed([1, 2, 3])
        self.assertEqual((await self._get(chat, f"?since={q(1)}&after={q(1)}"))[0], 400)
        self.assertEqual((await self._get(chat, f"?since={q(1)}&around={ids[0]}"))[0], 400)
        status, body = await self._get(chat, f"?since={q(1)}")
        self.assertEqual(status, 200)
        self.assertEqual(self._contents(body), ["m1", "m2"])
        self.assertNotIn("has_older", body)
        self.assertNotIn("has_newer", body)

    async def test_before_page_never_splits_a_sibling_group(self):
        chat, _ = self._seed([1, 2, 3, 4, 4, 4, 5, 6])  # m3..m5 share ts(4)
        _, p1 = await self._get(chat, "?limit=3")  # newest 3 would be m5(ts4) m6 m7 -> group extended
        self.assertEqual(self._contents(p1), ["m3", "m4", "m5", "m6", "m7"])
        _, p2 = await self._get(chat, f"?limit=3&before={q(4)}")
        self.assertEqual(self._contents(p2), ["m0", "m1", "m2"])
        _, p3 = await self._get(chat, f"?limit=2&before={q(5)}")  # cut inside the ts(4) group
        self.assertEqual(self._contents(p3), ["m3", "m4", "m5"])
        self.assertEqual((p3["has_older"], p3["has_newer"]), (True, True))
        _, p4 = await self._get(chat, f"?limit=2&before={q(4)}")
        self.assertEqual(self._contents(p3) + self._contents(p4), ["m3", "m4", "m5", "m1", "m2"])
        self.assertEqual(sorted(self._contents(p3) + self._contents(p4) + ["m0", "m6", "m7"]),
                         sorted(f"m{i}" for i in range(8)))

    async def test_after_page_never_splits_a_sibling_group(self):
        chat, _ = self._seed([1, 2, 3, 3, 3, 4, 5, 6])  # m2..m4 share ts(3)
        _, p1 = await self._get(chat, f"?after={q(1)}&limit=2")  # cut inside the ts(3) group
        self.assertEqual(self._contents(p1), ["m1", "m2", "m3", "m4"])
        _, p2 = await self._get(chat, f"?after={q(3)}&limit=2")
        self.assertEqual(self._contents(p2), ["m5", "m6"])
        self.assertEqual(self._contents(p1) + self._contents(p2) + ["m0"], [f"m{i}" for i in (1, 2, 3, 4, 5, 6, 0)])

    async def test_empty_before_window_flags(self):
        chat, _ = self._seed(list(range(5)))
        status, body = await self._get(chat, f"?before={q(0)}")
        self.assertEqual((status, body["messages"]), (200, []))
        self.assertEqual((body["has_older"], body["has_newer"]), (False, True))

    async def test_around_limit_one_returns_target_group(self):
        chat, ids = self._seed([1, 2, 2, 3])
        _, body = await self._get(chat, f"?around={ids[1]}&limit=1")
        self.assertEqual(self._contents(body), ["m1", "m2"])
        self.assertEqual((body["has_older"], body["has_newer"]), (True, True))
        _, body = await self._get(chat, f"?around={ids[0]}&limit=1")
        self.assertEqual(self._contents(body), ["m0"])
        self.assertEqual((body["has_older"], body["has_newer"]), (False, True))

    async def test_before_with_after_is_400(self):
        chat, _ = self._seed([1, 2, 3])
        self.assertEqual((await self._get(chat, f"?before={q(3)}&after={q(1)}"))[0], 400)

    async def test_around_edges_never_split_sibling_groups(self):
        # older edge group ts(2) = m1..m3, target m5 (ts5), newer edge group ts(8) = m7..m9
        chat, ids = self._seed([1, 2, 2, 2, 4, 5, 6, 8, 8, 8, 9])
        _, body = await self._get(chat, f"?around={ids[5]}&limit=4")  # half=2: cut lands inside both groups
        got = self._contents(body)
        self.assertEqual(got, ["m1", "m2", "m3", "m4", "m5", "m6", "m7", "m8", "m9"])
        first, last = body["messages"][0]["created_at"], body["messages"][-1]["created_at"]
        _, older = await self._get(chat, f"?before={quote(first, safe='')}")
        _, newer = await self._get(chat, f"?after={quote(last, safe='')}")
        self.assertEqual(self._contents(older), ["m0"])
        self.assertEqual(self._contents(newer), ["m10"])
        everything = self._contents(older) + got + self._contents(newer)
        self.assertEqual(sorted(everything), sorted(f"m{i}" for i in range(11)))
