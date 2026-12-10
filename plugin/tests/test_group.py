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

    async def post(self, **over):
        body = {"title": "팀", "facilitator": "default", "members": ["ana", "bo", "cy"], "plan_confirm": True}
        body.update(over)
        resp = await self.client.post("/groups", json=body, headers=AUTH)
        return resp.status, await resp.json()

    async def test_create_installs_lane_routes(self):
        status, conv = await self.post()
        self.assertEqual(status, 201)
        self.assertEqual(conv["kind"], "group")
        self.assertNotIn("lanes", conv)
        self.assertEqual(conv["group"]["members"], ["ana", "bo", "cy"])
        gid = conv["chat_id"]
        self.assertEqual(self.routes(), {f"{gid}~ana": "ana", f"{gid}~bo": "bo", f"{gid}~cy": "cy"})
        status = (await self.client.get(f"/app/groups/{gid}", headers=AUTH)).status
        self.assertEqual(status, 200)
        self.assertEqual((await self.client.get("/groups/c_nope", headers=AUTH)).status, 404)
        self.assertEqual((await self.client.get(f"/groups/{self.store.create_conversation()['chat_id']}",
                                                headers=AUTH)).status, 404)

    async def test_create_rejections(self):
        cases = [
            ({"members": []}, "members must be 1-5 profiles"),
            ({"members": ["ana", "bo", "cy", "di", "ed", "flo"]}, "members must be 1-5 profiles"),
            ({"members": ["ana", "ana"]}, "duplicate member"),
            ({"members": ["ana", "default"]}, "facilitator must not be a member"),
            ({"members": ["ana", "ghost"]}, "profile not eligible: ghost"),
            ({"members": ["ana", "off"]}, "profile not eligible: off"),
            ({"members": ["ana", "solo"]}, "profile not eligible: solo"),
            ({"members": ["ana", "away"]}, "profile not eligible: away"),
            ({"facilitator": "away"}, "profile not eligible: away"),
            ({"title": ""}, "title must be 1-80 characters"),
            ({"title": 3}, "title must be a string"),
            ({"members": "ana"}, "members must be a list of profile names"),
            ({"plan_confirm": "yes"}, "plan_confirm must be a boolean"),
        ]
        for over, error in cases:
            status, body = await self.post(**over)
            self.assertEqual((status, body["error"]), (400, error), over)
        self.assertEqual(self.store.list_conversations(), [])
        self.assertEqual(self.routes(), {})

    async def test_patch_replaces_members_and_keeps_lane_history(self):
        _, conv = await self.post()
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
        _, conv = await self.post()
        gid = conv["chat_id"]
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json={"facilitator": "di"})
        self.assertEqual(resp.status, 200)
        self.assertIn(f"{gid}~di", self.routes())
        for body, error in (({"members": ["ana", "ghost"]}, "profile not eligible: ghost"),
                            ({"members": ["di"]}, "facilitator must not be a member"),
                            ({"members": []}, "members must be 1-5 profiles"),
                            ({"title": " "}, "title must be 1-80 characters")):
            resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json=body)
            self.assertEqual((resp.status, (await resp.json())["error"]), (400, error), body)
        self.assertEqual((await self.client.patch("/groups/c_nope", headers=AUTH, json={})).status, 404)

    async def test_lineup_change_rechecks_everyone_but_other_edits_are_lenient(self):
        _, conv = await self.post()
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
        _, conv = await self.post(facilitator="di", members=["default", "ed"])
        gid = conv["chat_id"]
        self.assertEqual(self.routes(), {f"{gid}~di": "di", f"{gid}~ed": "ed"})
        resp = await self.client.patch(f"/groups/{gid}", headers=AUTH, json={"facilitator": "flo"})
        self.assertEqual(resp.status, 200)
        self.assertEqual(self.routes(), {f"{gid}~flo": "flo", f"{gid}~ed": "ed"})
        self.assertIsNotNone(self.store.get_conversation(f"{gid}~di"))  # history kept

    async def test_patch_while_request_running_is_409(self):
        _, conv = await self.post()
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
        _, conv = await self.post()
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
        _, conv = await self.post()
        _, other = await self.post(title="다른 팀", members=["di"])
        gid = conv["chat_id"]
        self.assertEqual(len(self.routes()), 4)
        self.assertEqual((await self.client.delete(f"/conversations/{gid}", headers=AUTH)).status, 200)
        self.assertEqual(self.routes(), {f"{other['chat_id']}~di": "di"})
        self.assertIsNone(self.store.get_conversation(f"{gid}~ana"))
        self.assertEqual(self.store.lane_chat_ids(gid), {})

    async def test_reconnect_reinstalls_lane_routes(self):
        _, conv = await self.post()
        gid = conv["chat_id"]
        self.runner.config.profile_routes = []
        await self.adapter._sync_profile_routes()
        self.assertEqual(self.routes(), {f"{gid}~{p}": p for p in ("ana", "bo", "cy")})
        self.assertEqual([c["chat_id"] for c in self.store.list_conversations()], [gid])  # lanes stay hidden


if __name__ == "__main__":
    unittest.main()
