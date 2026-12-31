import sys
import unittest

sys.path.insert(0, ".")

from hermes_app import group  # noqa: E402
from tests.fake_runner import FakeRunner  # noqa: E402
from tests.test_server import AUTH, ServerTestBase  # noqa: E402

NAMES = ("default", "ana", "bo", "cy", "di", "ed", "flo")


def _summary(name, enabled=True, standalone=False, parked=False):
    return {"name": name, "is_default": name == "default", "standalone": standalone, "parked": parked,
            "app_chat": {"enabled": enabled, "auto_route": False}}


class FakeProfiles:
    """Only ``list()`` (the profile summaries); never a real HERMES home."""

    def __init__(self):
        self.rows = {n: _summary(n) for n in NAMES}
        self.rows["off"] = _summary("off", enabled=False)
        self.rows["solo"] = _summary("solo", standalone=True)
        self.rows["away"] = _summary("away", parked=True)

    async def list(self):
        return {"profiles": list(self.rows.values())}


class EligibleTest(unittest.TestCase):
    def test_rules(self):
        self.assertTrue(group.eligible(_summary("ana")))
        self.assertFalse(group.eligible(_summary("ana", enabled=False)))
        self.assertFalse(group.eligible(_summary("ana", standalone=True)))
        self.assertFalse(group.eligible(_summary("ana", parked=True)))
        self.assertFalse(group.eligible(None))


class GroupApiTest(ServerTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.runner = FakeRunner(served=NAMES + ("off", "solo", "away"))
        self.adapter.gateway_runner = self.runner
        self.adapter.load_served_profiles = lambda: frozenset(NAMES + ("off", "solo", "away"))
        self.adapter.profiles = FakeProfiles()

    def routes(self):
        return {r.chat_id: r.profile for r in self.runner.config.profile_routes}

    async def make(self, title="팀", facilitator="default", members=("ana", "bo", "cy")):
        """A group from before the hosted rooms, with its lane routes."""
        self.made = getattr(self, "made", 0) + 1
        conv = self.store.create_group(f"c_{self.made}", title, facilitator, list(members), True)
        await self.adapter.sync_group_routes()
        return conv

    async def test_new_groups_are_gone(self):
        body = {"title": "팀", "facilitator": "default", "members": ["ana"], "plan_confirm": True}
        for path in ("/groups", "/app/groups"):
            resp = await self.client.post(path, json=body, headers=AUTH)
            self.assertEqual((resp.status, await resp.json()), (410, {"error": "groups are replaced by rooms"}))
        self.assertEqual((await self.client.post("/groups", json=body)).status, 401)
        self.assertEqual(self.store.list_conversations(), [])

    async def test_existing_group_opens_and_takes_messages(self):
        gid = (await self.make())["chat_id"]
        self.assertEqual(self.routes(), {f"{gid}~ana": "ana", f"{gid}~bo": "bo", f"{gid}~cy": "cy"})
        resp = await self.client.get(f"/app/groups/{gid}", headers=AUTH)
        conv = await resp.json()
        self.assertEqual((resp.status, conv["kind"], conv["group"]["members"]), (200, "group", ["ana", "bo", "cy"]))
        self.assertNotIn("lanes", conv)
        resp = await self.client.post("/messages", json={"chat_id": gid, "text": "점검"}, headers=AUTH)
        self.assertIn(resp.status, (200, 201, 202))
        await self.adapter.group_runner.wait_tasks()
        self.assertEqual([m["content"] for m in self.store.list_messages(gid) if m["role"] == "user"], ["점검"])
        self.assertEqual((await self.client.get("/groups/c_nope", headers=AUTH)).status, 404)
        self.assertEqual((await self.client.get(f"/groups/{self.store.create_conversation()['chat_id']}",
                                                headers=AUTH)).status, 404)

    async def test_patch_replaces_members_and_keeps_lane_history(self):
        conv = await self.make()
        gid = conv["chat_id"]
        self.store.add_message(f"{gid}~cy", "assistant", "기록")
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json={
            "title": "새 이름", "members": ["ana", "di"], "plan_confirm": False})
        self.assertEqual(resp.status, 200)
        body = await resp.json()
        self.assertEqual((body["title"], body["group"]["members"], body["group"]["plan_confirm"]),
                         ("새 이름", ["ana", "di"], False))
        self.assertEqual(self.routes(), {f"{gid}~ana": "ana", f"{gid}~di": "di"})
        self.assertIsNotNone(self.store.get_conversation(f"{gid}~cy"))  # history kept, no route
        self.assertEqual(len(self.store.list_messages(f"{gid}~cy")), 1)
        # Re-adding the member brings the old lane (and its history) back.
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json={"members": ["ana", "cy"]})
        self.assertEqual(resp.status, 200)
        self.assertEqual(self.routes(), {f"{gid}~ana": "ana", f"{gid}~cy": "cy"})
        self.assertEqual(len(self.store.list_messages(f"{gid}~cy")), 1)

    async def test_patch_changes_facilitator_and_validates(self):
        conv = await self.make()
        gid = conv["chat_id"]
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json={"facilitator": "di"})
        self.assertEqual(resp.status, 200)
        self.assertIn(f"{gid}~di", self.routes())
        for body, error in (({"members": ["ana", "ghost"]}, "profile not eligible: ghost"),
                            ({"members": ["ana", "off"]}, "profile not eligible: off"),
                            ({"members": ["ana", "solo"]}, "profile not eligible: solo"),
                            ({"members": ["ana", "away"]}, "profile not eligible: away"),
                            ({"facilitator": "away"}, "profile not eligible: away"),
                            ({"members": ["ana", "bo", "cy", "default", "ed", "flo"]}, "members must be 1-5 profiles"),
                            ({"members": ["ana", "ana"]}, "duplicate member"),
                            ({"members": "ana"}, "members must be a list of profile names"),
                            ({"title": 3}, "title must be a string"),
                            ({"plan_confirm": "yes"}, "plan_confirm must be a boolean"),
                            ({"members": ["di"]}, "facilitator must not be a member"),
                            ({"members": []}, "members must be 1-5 profiles"),
                            ({"title": " "}, "title must be 1-80 characters")):
            resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json=body)
            self.assertEqual((resp.status, (await resp.json())["error"]), (400, error), body)
        self.assertEqual((await self.client.patch("/groups/c_nope", headers=AUTH, json={})).status, 404)

    async def test_lineup_change_rechecks_everyone_but_other_edits_are_lenient(self):
        conv = await self.make()
        gid = conv["chat_id"]
        self.adapter.profiles.rows["ana"] = _summary("ana", parked=True)  # became ineligible later
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json={"title": "이름", "plan_confirm": False})
        self.assertEqual(resp.status, 200)
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json={"members": ["ana", "bo", "di"]})
        self.assertEqual((resp.status, (await resp.json())["error"]), (400, "profile not eligible: ana"))
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json={"facilitator": "di"})
        self.assertEqual((resp.status, (await resp.json())["error"]), (400, "profile not eligible: ana"))
        self.assertEqual(self.store.get_group(gid)["members"], ["ana", "bo", "cy"])

    async def test_patch_facilitator_moves_the_lane_route(self):
        conv = await self.make(facilitator="di", members=["default", "ed"])
        gid = conv["chat_id"]
        self.assertEqual(self.routes(), {f"{gid}~di": "di", f"{gid}~ed": "ed"})
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json={"facilitator": "flo"})
        self.assertEqual(resp.status, 200)
        self.assertEqual(self.routes(), {f"{gid}~flo": "flo", f"{gid}~ed": "ed"})
        self.assertIsNotNone(self.store.get_conversation(f"{gid}~di"))  # history kept

    async def test_patch_while_request_running_is_409(self):
        conv = await self.make()
        gid = conv["chat_id"]
        self.store.update_group(gid, request_state="running")
        for body in ({"members": ["ana"]}, {"facilitator": "di"}):
            resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json=body)
            self.assertEqual((resp.status, (await resp.json())["error"]), (409, "request running"))
        # Turning plan confirmation on or off mid-request would leave the running request's write block unclear.
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json={"plan_confirm": False})
        self.assertEqual((resp.status, (await resp.json())["error"]), (409, "request running"))
        self.assertTrue(self.store.get_group(gid)["plan_confirm"])
        # Unchanged members, plan_confirm and a new title are still fine.
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH,
                                       json={"members": ["ana", "bo", "cy"], "title": "이름", "plan_confirm": True})
        self.assertEqual(resp.status, 200)
        self.assertEqual(self.store.get_group(gid)["members"], ["ana", "bo", "cy"])
        self.assertEqual(self.store.get_conversation(gid)["title"], "이름")

    async def test_request_starting_during_the_profile_read_is_409(self):
        conv = await self.make()
        gid = conv["chat_id"]
        profiles, store = self.adapter.profiles, self.store

        class Racing:
            async def list(self):  # a request starts while the profile list is read
                store.update_group(gid, request_state="running")
                return await profiles.list()

        self.adapter.profiles = Racing()
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json={"members": ["ana", "di"]})
        self.assertEqual((resp.status, (await resp.json())["error"]), (409, "request running"))
        self.assertEqual(self.store.get_group(gid)["members"], ["ana", "bo", "cy"])

    async def test_delete_drops_routes_and_lanes(self):
        conv = await self.make()
        other = await self.make(title="다른 팀", members=["di"])
        gid = conv["chat_id"]
        self.assertEqual(len(self.routes()), 4)
        self.assertEqual((await self.client.delete(f"/conversations/{gid}", headers=AUTH)).status, 200)
        self.assertEqual(self.routes(), {f"{other['chat_id']}~di": "di"})
        self.assertIsNone(self.store.get_conversation(f"{gid}~ana"))
        self.assertEqual(self.store.lane_chat_ids(gid), {})

    async def test_reconnect_reinstalls_lane_routes(self):
        conv = await self.make()
        gid = conv["chat_id"]
        self.runner.config.profile_routes = []
        await self.adapter._sync_profile_routes()
        self.assertEqual(self.routes(), {f"{gid}~{p}": p for p in ("ana", "bo", "cy")})
        self.assertEqual([c["chat_id"] for c in self.store.list_conversations()], [gid])  # lanes stay hidden


if __name__ == "__main__":
    unittest.main()
