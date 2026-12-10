import asyncio
import json
import pathlib
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from aiohttp.test_utils import TestClient, TestServer  # noqa: E402
from gateway.config import PlatformConfig  # noqa: E402
from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402

from hermes_app import group  # noqa: E402
from hermes_app.adapter import HermesAppAdapter, _is_tool_progress  # noqa: E402
from hermes_app.server import build_app  # noqa: E402
from tests.fake_runner import FakeRunner  # noqa: E402
from tests.test_group_runner import GID, FakeProfiles, _drain, _summary  # noqa: E402
from tests.test_group_tools import GroupToolsBase  # noqa: E402
from tests.test_server import AUTH, TOKEN  # noqa: E402

ONLY_APP_CHAT = "Hermes 앱 일반 대화 전용"
BRIEF = "배포 지연 원인을 같이 봐 줘. 09시부터 지연이 늘었음."
PROPOSAL = {"title": "배포 지연 점검", "facilitator": "default", "members": ["ana", "bo"], "brief": BRIEF}


def setUpModule():
    platform_registry.register(PlatformEntry(
        name="hermes-app", label="Hermes App", adapter_factory=HermesAppAdapter,
        check_fn=lambda: True, source="builtin"))
    _is_tool_progress("warm up")


def tearDownModule():
    platform_registry.unregister("hermes-app")


class ProposeBase(GroupToolsBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.chat = self.store.create_conversation("업무")["chat_id"]
        self.client = TestClient(TestServer(build_app(self.adapter, TOKEN)))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    async def propose(self, chat_id=None, platform="hermes-app", **over):
        args = {**PROPOSAL, **over}
        return await self.tool("group_propose", args, chat_id=self.chat if chat_id is None else chat_id,
                               platform=platform)

    def cards(self, chat_id=None, state="open"):
        rows = self.store._db.execute("SELECT id FROM prompts WHERE chat_id = ? AND kind = 'group_proposal'",
                                      (self.chat if chat_id is None else chat_id,)).fetchall()
        cards = [self.store.get_prompt(r["id"]) for r in rows]
        return [c for c in cards if state is None or c["state"] == state]

    async def proposed(self, **over):
        self.assertEqual(await self.propose(**over), {"ok": True, "status": "proposed"})
        (card,) = self.cards()
        return card

    async def answer(self, pid, **body):
        resp = await self.client.post(f"/prompts/{pid}/answer", json=body, headers=AUTH)
        await self.settle()
        return resp

    def groups(self):
        return [c for c in self.store.list_conversations() if c.get("kind") == "group" and c["chat_id"] != GID]

    def lane_turns(self, gid, profile):
        return [e for e in self.handled if e.source.chat_id == f"{gid}~{profile}" and e.text != "/stop"]


class ProposeToolTest(ProposeBase):
    async def test_refused_outside_an_ordinary_app_chat(self):
        for kw in ({"chat_id": GID}, {"chat_id": f"{GID}~default"}, {"chat_id": f"{GID}~ana"},
                   {"chat_id": "c_nope"}, {"chat_id": ""}, {"platform": "discord"}):
            self.assertEqual(await self.propose(**kw), {"error": ONLY_APP_CHAT}, kw)
        self.assertEqual(self.cards(None) + self.cards(GID, None), [])
        self.assertEqual(self.store.list_inbox(), [])

    async def test_refused_without_a_serving_adapter(self):
        self.adapters.clear()
        self.assertEqual(await self.propose(), {"error": ONLY_APP_CHAT})

    async def test_validation_reasons(self):
        cases = [
            ({"title": ""}, "title must be 1-80 characters"),
            ({"title": 3}, "title must be a string"),
            ({"members": []}, "members must be 1-5 profiles"),
            ({"members": ["ana", "ana"]}, "duplicate member"),
            ({"members": ["ana", "default"]}, "facilitator must not be a member"),
            ({"members": "ana"}, "members must be a list of profile names"),
            ({"plan_confirm": "yes"}, "plan_confirm must be a boolean"),
            ({"brief": ""}, "brief must be 1-4000 characters"),
            ({"brief": "  "}, "brief must be 1-4000 characters"),
            ({"brief": "가" * 4001}, "brief must be 1-4000 characters"),
            ({"brief": None}, "brief must be 1-4000 characters"),
        ]
        for over, error in cases:
            self.assertEqual(await self.propose(**over), {"error": error}, over)
        self.assertEqual(self.cards(), [])

    async def test_ineligible_profile_lists_the_eligible_ones(self):
        self.adapter.profiles.rows["cy"] = _summary("cy", "씨", enabled=False)
        self.adapter.profiles.rows["di"] = _summary("di", "디", parked=True)
        for over, name in (({"members": ["ana", "cy"]}, "cy"), ({"members": ["ghost"]}, "ghost"),
                           ({"facilitator": "di"}, "di")):
            result = await self.propose(**over)
            self.assertEqual(result["error"], f"profile not eligible: {name}")
            self.assertEqual(result["eligible"], [
                {"name": "default", "display_name": "기본", "description": "기본 설명"},
                {"name": "ana", "display_name": "에이나", "description": "에이나 설명"},
                {"name": "bo", "display_name": "보", "description": "보 설명"}])
        self.assertEqual(self.cards(), [])

    async def test_proposal_posts_a_card_and_an_inbox_item(self):
        card = await self.proposed()
        self.assertEqual(card["payload"], {"title": "배포 지연 점검", "facilitator": "default",
                                           "members": ["ana", "bo"], "plan_confirm": True, "brief": BRIEF})
        self.assertEqual((card["kind"], card["chat_id"], card["state"]), ("group_proposal", self.chat, "open"))
        (item,) = self.store.list_inbox()
        self.assertEqual((item["title"], item["chat_id"], item["prompt_id"]),
                         ("그룹 제안: 배포 지연 점검", self.chat, card["id"]))
        (msg,) = [m for m in self.store.list_messages(self.chat) if m["prompt_id"] == card["id"]]
        self.assertEqual(msg["role"], "system")
        self.assertEqual(self.groups(), [])  # only a proposal: nothing is created

    async def test_plan_confirm_off_and_trimmed_fields(self):
        card = await self.proposed(title="  팀  ", plan_confirm=False, brief=f"  {BRIEF}  ")
        self.assertEqual((card["payload"]["title"], card["payload"]["plan_confirm"], card["payload"]["brief"]),
                         ("팀", False, BRIEF))

    async def test_null_plan_confirm_means_the_default(self):
        card = await self.proposed(plan_confirm=None)
        self.assertIs(card["payload"]["plan_confirm"], True)

    async def test_second_proposal_closes_the_first_card(self):
        """Review Focus 4: one open proposal card per conversation."""
        first = await self.proposed()
        self.assertEqual(await self.propose(title="다른 팀"), {"ok": True, "status": "proposed"})
        (second,) = self.cards()
        self.assertEqual(second["payload"]["title"], "다른 팀")
        self.assertEqual(self.store.get_prompt(first["id"])["state"], "closed")
        items = {i["prompt_id"]: i for i in self.store.list_inbox()}
        self.assertIsNotNone(items[first["id"]]["resolved_at"])
        self.assertIsNone(items[second["id"]]["resolved_at"])


class ProposalAnswerTest(ProposeBase):
    async def test_create_makes_the_group_and_hands_the_brief_to_the_facilitator(self):
        card = await self.proposed()
        resp = await self.answer(card["id"], choice="create")
        self.assertEqual(resp.status, 200)
        body = await resp.json()
        self.assertEqual((body["state"], body["answer"]), ("answered", "create"))
        (conv,) = self.groups()
        gid = conv["chat_id"]
        self.assertEqual(body["payload"]["group_chat_id"], gid)
        self.assertNotIn("error", body["payload"])
        g = self.store.get_group(gid)
        self.assertEqual((conv["title"], g["facilitator"], g["members"], g["plan_confirm"]),
                         ("배포 지연 점검", "default", ["ana", "bo"], 1))
        rows = self.store.list_messages(gid)
        self.assertEqual([(m["role"], m["content"]) for m in rows[:2]],
                         [("system", "이전 대화에서 넘어온 요청"), ("user", BRIEF)])
        (turn,) = self.lane_turns(gid, "default")
        self.assertIn(BRIEF, turn.text)
        self.assertEqual(self.lane_turns(gid, "ana") + self.lane_turns(gid, "bo"), [])
        self.assertEqual(g["request_state"], "running")
        (link,) = [m for m in self.store.list_messages(self.chat) if m["content"] == "그룹으로 이어감"]
        self.assertEqual((link["role"], link["link_chat_id"]), ("system", gid))
        resp = await self.client.get(f"/conversations/{self.chat}/messages", headers=AUTH)
        listed = [m for m in (await resp.json())["messages"] if m["content"] == "그룹으로 이어감"]
        self.assertEqual(listed[0]["link_chat_id"], gid)
        self.assertEqual(self.cards(), [])
        self.assertIsNotNone(self.store.list_inbox()[0]["resolved_at"])
        self.assertIsNone(self.store.get_prompt(card["id"])["payload"].get("error"))

    async def test_create_with_an_edited_lineup(self):
        card = await self.proposed()
        edited = {"title": "고친 팀", "facilitator": "ana", "members": ["default"], "plan_confirm": False}
        resp = await self.answer(card["id"], choice="create", text=json.dumps(edited, ensure_ascii=False))
        self.assertEqual(resp.status, 200)
        (conv,) = self.groups()
        g = self.store.get_group(conv["chat_id"])
        self.assertEqual((conv["title"], g["facilitator"], g["members"], g["plan_confirm"]),
                         ("고친 팀", "ana", ["default"], 0))
        (turn,) = self.lane_turns(conv["chat_id"], "ana")
        self.assertIn(BRIEF, turn.text)
        self.assertEqual((await resp.json())["payload"]["group_chat_id"], conv["chat_id"])

    async def test_edited_lineup_keeps_unlisted_fields(self):
        card = await self.proposed()
        resp = await self.answer(card["id"], choice="create", text=json.dumps({"members": ["bo"]}))
        self.assertEqual(resp.status, 200)
        (conv,) = self.groups()
        g = self.store.get_group(conv["chat_id"])
        self.assertEqual((conv["title"], g["facilitator"], g["members"]), ("배포 지연 점검", "default", ["bo"]))

    async def test_ineligible_edited_lineup_keeps_the_card_open(self):
        """Review Focus 2: a member that lost eligibility meanwhile -> the reason, the card stays open."""
        card = await self.proposed()
        self.adapter.profiles.rows["bo"] = _summary("bo", "보", parked=True)
        resp = await self.answer(card["id"], choice="create", text=json.dumps({"members": ["ana", "bo"]}))
        self.assertEqual(resp.status, 422)
        body = await resp.json()
        self.assertEqual(body["error"], "profile not eligible: bo")
        self.assertEqual((body["prompt"]["id"], body["prompt"]["state"]), (card["id"], "open"))
        self.assertEqual(self.groups(), [])
        self.assertEqual(len(self.cards()), 1)
        self.assertIsNone(self.store.list_inbox()[0]["resolved_at"])
        # fixed, it then goes through and the reason is cleared
        resp = await self.answer(card["id"], choice="create", text=json.dumps({"members": ["ana"]}))
        self.assertEqual(resp.status, 200)
        self.assertNotIn("error", (await resp.json())["payload"])
        self.assertEqual(len(self.groups()), 1)

    async def test_bad_answers_are_400(self):
        card = await self.proposed()
        for body in ({}, {"choice": "yes"}, {"choice": 1}, {"text": "{}"}, {"choice": "create", "text": 3},
                     {"choice": "create", "text": "{not json"}, {"choice": "create", "text": "[1, 2]"}):
            self.assertEqual((await self.answer(card["id"], **body)).status, 400, body)
        self.assertEqual(len(self.cards()), 1)
        self.assertEqual(self.groups(), [])

    async def test_dismiss(self):
        card = await self.proposed()
        resp = await self.answer(card["id"], choice="dismiss")
        self.assertEqual(resp.status, 200)
        body = await resp.json()
        self.assertEqual((body["state"], body["answer"]), ("answered", "dismiss"))
        self.assertNotIn("group_chat_id", body["payload"])
        self.assertEqual(self.groups(), [])
        self.assertEqual([m for m in self.store.list_messages(self.chat) if m["content"] == "그룹으로 이어감"], [])
        self.assertEqual((await self.answer(card["id"], choice="create")).status, 409)
        self.assertEqual(self.groups(), [])

    async def test_double_create_makes_one_group(self):
        """Review Focus 1: two concurrent creates -> one ok, one 409; one group, the brief sent once."""
        card = await self.proposed()
        rows = FakeProfiles().rows

        async def slow_list():
            await asyncio.sleep(0.05)
            return {"profiles": list(rows.values())}

        with mock.patch.object(self.adapter.profiles, "list", slow_list):
            first, second = await asyncio.gather(self.answer(card["id"], choice="create"),
                                                 self.answer(card["id"], choice="create"))
        self.assertEqual(sorted([first.status, second.status]), [200, 409])
        (conv,) = self.groups()
        self.assertEqual(len(self.lane_turns(conv["chat_id"], "default")), 1)
        self.assertEqual([m["content"] for m in self.store.list_messages(conv["chat_id"]) if m["role"] == "user"],
                         [BRIEF])
        self.assertEqual(len([m for m in self.store.list_messages(self.chat) if m["content"] == "그룹으로 이어감"]), 1)

    async def test_origin_deleted_during_create(self):
        """Review Focus 3: the original conversation goes while the answer runs -> the group is made, no link."""
        card = await self.proposed()
        rows = FakeProfiles().rows
        adapter, chat = self.adapter, self.chat

        async def deleting_list():
            await adapter.delete_conversation(chat)
            return {"profiles": list(rows.values())}

        with mock.patch.object(self.adapter.profiles, "list", deleting_list):
            resp = await self.answer(card["id"], choice="create")
        self.assertEqual(resp.status, 200)
        body = await resp.json()
        self.assertEqual(body["state"], "answered")
        self.assertIsNone(self.store.get_conversation(self.chat))
        (conv,) = self.groups()
        self.assertEqual(body["payload"]["group_chat_id"], conv["chat_id"])
        self.assertEqual(len(self.lane_turns(conv["chat_id"], "default")), 1)
        link = self.store._db.execute("SELECT COUNT(*) FROM messages WHERE content = '그룹으로 이어감'").fetchone()[0]
        self.assertEqual(link, 0)
        waiting = self.store._db.execute(
            "SELECT COUNT(*) FROM inbox WHERE prompt_id = ? AND resolved_at IS NULL", (card["id"],)).fetchone()[0]
        self.assertEqual(waiting, 0)

    async def test_card_survives_restart_and_create_works(self):
        """Review Focus 5: the open proposal card is kept by a restart; create then works."""
        card = await self.proposed()
        other = self.store.add_prompt("clarify", self.chat, {"question": "?"}, clarify_id="x")
        restarted = HermesAppAdapter(PlatformConfig(enabled=True, extra={}), store=self.store, hub=self.hub)
        handled = []

        async def fake_handle_message(event):
            handled.append(event)
            await restarted.on_processing_start(event)

        restarted.handle_message = fake_handle_message
        restarted.gateway_runner = FakeRunner(served=tuple(sorted(self.served)))
        restarted.load_served_profiles = lambda: self.served
        restarted.profiles = FakeProfiles()
        restarted._startup_sweeps()
        self.assertEqual(self.store.get_prompt(card["id"])["state"], "open")
        self.assertEqual(self.store.get_prompt(other["id"])["state"], "expired")
        status, prompt = await restarted.answer_prompt(card["id"], choice="create")
        await restarted.group_runner.wait_tasks()
        await asyncio.sleep(0)
        self.assertEqual((status, prompt["state"]), ("ok", "answered"))
        (conv,) = self.groups()
        self.assertEqual(prompt["payload"]["group_chat_id"], conv["chat_id"])
        self.assertEqual([e.source.chat_id for e in handled], [f"{conv['chat_id']}~default"])


class ProposalFixTest(ProposeBase):
    async def test_a_brief_starting_with_a_mention_still_goes_to_the_facilitator(self):
        brief = "@ana " + BRIEF
        card = await self.proposed(brief=brief)
        self.assertEqual((await self.answer(card["id"], choice="create")).status, 200)
        (conv,) = self.groups()
        gid = conv["chat_id"]
        (turn,) = self.lane_turns(gid, "default")
        self.assertIn(brief, turn.text)
        self.assertEqual(self.lane_turns(gid, "ana") + self.lane_turns(gid, "bo"), [])
        self.assertEqual(self.store.get_group(gid)["request_state"], "running")
        self.assertEqual([m["content"] for m in self.store.list_messages(gid) if m["role"] == "user"], [brief])

    async def test_answered_card_shows_the_lineup_created(self):
        card = await self.proposed()
        edited = {"title": "  고친 팀 ", "facilitator": "ana", "members": ["default"], "plan_confirm": False}
        _drain(self.q)
        resp = await self.answer(card["id"], choice="create", text=json.dumps(edited, ensure_ascii=False))
        self.assertEqual(resp.status, 200)
        (conv,) = self.groups()
        want = {"title": "고친 팀", "facilitator": "ana", "members": ["default"], "plan_confirm": False,
                "brief": BRIEF, "group_chat_id": conv["chat_id"]}
        self.assertEqual((await resp.json())["payload"], want)
        self.assertEqual(self.store.get_prompt(card["id"])["payload"], want)
        (resolved,) = [e for e in _drain(self.q) if e["type"] == "prompt.resolved"]
        self.assertEqual(resolved["data"]["payload"], want)

    async def test_failed_create_is_published(self):
        card = await self.proposed()
        _drain(self.q)
        resp = await self.answer(card["id"], choice="create", text=json.dumps({"members": ["ghost"]}))
        self.assertEqual(resp.status, 422)
        (updated,) = [e for e in _drain(self.q) if e["type"] == "prompt.updated"]
        self.assertEqual((updated["data"]["id"], updated["data"]["state"]), (card["id"], "open"))
        self.assertEqual(updated["data"]["payload"]["error"], "profile not eligible: ghost")
        self.assertNotIn("session_key", updated["data"])  # public shape


class CreateGroupTest(ProposeBase):
    async def test_create_group_returns_the_conversation_or_a_reason(self):
        conv, error = await group.create_group(self.adapter, " 팀 ", "default", ["ana"], True)
        self.assertIsNone(error)
        self.assertEqual((conv["kind"], conv["title"]), ("group", "팀"))
        self.assertIn(f"{conv['chat_id']}~ana", {r.chat_id for r in self.adapter.gateway_runner.config.profile_routes})
        self.assertEqual(await group.create_group(self.adapter, "팀", "default", ["ghost"], True),
                         (None, "profile not eligible: ghost"))
        self.assertEqual(await group.create_group(self.adapter, "팀", "default", ["ana"], "yes"),
                         (None, "plan_confirm must be a boolean"))

    async def test_post_groups_still_creates_and_reports_a_profile_list_failure(self):
        resp = await self.client.post("/groups", headers=AUTH, json={"title": "팀", "facilitator": "default",
                                                                     "members": ["ana"]})
        self.assertEqual(resp.status, 201)
        self.assertEqual((await resp.json())["group"]["plan_confirm"], True)

        async def broken():
            raise OSError("no")

        with mock.patch.object(self.adapter.profiles, "list", broken):
            resp = await self.client.post("/groups", headers=AUTH, json={"title": "팀", "facilitator": "default",
                                                                         "members": ["ana"]})
            self.assertEqual((resp.status, (await resp.json())["error"]), (500, "profiles unavailable"))
            self.assertEqual(await self.propose(), {"error": "profiles unavailable"})
        self.assertEqual(len(self.groups()), 1)


if __name__ == "__main__":
    unittest.main()
