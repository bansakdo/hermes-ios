"""Proposal cards left from before the hosted rooms: they can be closed, but make no group any more."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from aiohttp.test_utils import TestClient, TestServer  # noqa: E402
from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402

from hermes_app.adapter import HermesAppAdapter, _is_tool_progress  # noqa: E402
from hermes_app.server import build_app  # noqa: E402
from tests.test_group_runner import GID, _drain  # noqa: E402
from tests.test_group_tools import GroupToolsBase  # noqa: E402
from tests.test_server import AUTH, TOKEN  # noqa: E402

PROPOSAL = {"title": "배포 지연 점검", "facilitator": "default", "members": ["ana", "bo"], "plan_confirm": True,
            "brief": "배포 지연 원인을 같이 봐 줘."}
REPLACED = "groups are replaced by rooms"


def setUpModule():
    platform_registry.register(PlatformEntry(
        name="hermes-app", label="Hermes App", adapter_factory=HermesAppAdapter,
        check_fn=lambda: True, source="builtin"))
    _is_tool_progress("warm up")


def tearDownModule():
    platform_registry.unregister("hermes-app")


class ProposalCardTest(GroupToolsBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.chat = self.store.create_conversation("업무")["chat_id"]
        self.adapter._store_prompt_card("group_proposal", self.chat, "그룹 제안: 배포 지연 점검", PROPOSAL,
                                        session_key=None, inbox_title="그룹 제안: 배포 지연 점검", inbox_body="요약")
        (self.card,) = self.store.open_prompts(self.chat)
        self.client = TestClient(TestServer(build_app(self.adapter, TOKEN)))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    async def answer(self, **body):
        resp = await self.client.post(f"/prompts/{self.card['id']}/answer", json=body, headers=AUTH)
        return resp.status, await resp.json()

    def groups(self):
        return [c for c in self.store.list_conversations() if c.get("kind") == "group" and c["chat_id"] != GID]

    async def test_create_is_refused_and_the_card_stays_open(self):
        _drain(self.q)
        for body in ({"choice": "create"}, {"choice": "create", "text": '{"members": ["ana"]}'}):
            status, answer = await self.answer(**body)
            self.assertEqual((status, answer["error"], answer["prompt"]["state"]), (422, REPLACED, "open"))
        self.assertEqual(self.groups(), [])
        self.assertIsNone(self.store.list_inbox()[0]["resolved_at"])
        updated = [e for e in _drain(self.q) if e["type"] == "prompt.updated"][0]["data"]
        self.assertEqual((updated["id"], updated["payload"]["error"]), (self.card["id"], REPLACED))
        self.assertNotIn("session_key", updated)  # public shape

    async def test_dismiss_closes_it_also_after_a_refused_create(self):
        await self.answer(choice="create")
        status, answer = await self.answer(choice="dismiss")
        self.assertEqual((status, answer["state"], answer["answer"]), (200, "answered", "dismiss"))
        self.assertIsNotNone(self.store.list_inbox()[0]["resolved_at"])
        self.assertEqual((await self.answer(choice="create"))[0], 409)
        self.assertEqual(self.groups(), [])

    async def test_bad_answers_are_400(self):
        for body in ({}, {"choice": "yes"}, {"choice": 1}, {"text": "{}"}):
            self.assertEqual((await self.answer(**body))[0], 400, body)
        self.assertEqual(len(self.store.open_prompts(self.chat)), 1)

    async def test_the_card_survives_a_restart(self):
        self.adapter._startup_sweeps()
        self.assertEqual(self.store.get_prompt(self.card["id"])["state"], "open")


if __name__ == "__main__":
    unittest.main()
