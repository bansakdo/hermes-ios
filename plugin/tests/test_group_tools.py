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
from gateway.session_context import clear_session_vars, set_session_vars  # noqa: E402

import hermes_app  # noqa: E402
from hermes_app import adapter as adapter_mod  # noqa: E402
from hermes_app import group_tools  # noqa: E402
from hermes_app.adapter import HermesAppAdapter, _is_tool_progress  # noqa: E402
from hermes_app.group_tools import BLOCK_TEXT, ONLY_FACILITATOR, READ_ACTIONS, TOOLSET, WRITE_TOOLS  # noqa: E402
from hermes_app.server import build_app  # noqa: E402
from tests.fake_runner import FakeRunner  # noqa: E402
from tests.test_group_runner import GID, FakeProfiles, GroupRunnerBase, _drain, _lane  # noqa: E402
from tests.test_server import AUTH, TOKEN  # noqa: E402

TOOLS = ("group_ask", "group_plan", "group_finish")
PLAN = [{"member": "ana", "task": "수정·테스트"}, {"member": "bo", "task": "배포 후 감시"}]


def setUpModule():
    platform_registry.register(PlatformEntry(
        name="hermes-app", label="Hermes App", adapter_factory=HermesAppAdapter,
        check_fn=lambda: True, source="builtin"))
    _is_tool_progress("warm up")


def tearDownModule():
    platform_registry.unregister("hermes-app")


class _Ctx:
    def __init__(self):
        self.tools = []
        self.hooks = []

    def register_platform(self, **kwargs):
        pass

    def register_auxiliary_task(self, key, **kwargs):
        pass

    def register_hook(self, name, callback):
        self.hooks.append((name, callback))

    def register_tool(self, **kwargs):
        self.tools.append(kwargs)


class GroupToolsBase(GroupRunnerBase):
    """The facilitator tools called the way core calls them: the registered handler in a worker thread, with the
    turn's session variables; the serving adapter is the only connected one."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.adapter._loop = asyncio.get_running_loop()
        self.adapters = [self.adapter]
        ctx = _Ctx()
        group_tools.register_tools(ctx, lambda: list(self.adapters))
        self.handlers = {t["name"]: t["handler"] for t in ctx.tools}

    async def in_turn(self, fn, *args, chat_id=None, platform="hermes-app", **kw):
        """Run ``fn`` in a worker thread inside a turn of ``chat_id`` (default: the facilitator lane)."""
        tokens = set_session_vars(platform=platform, chat_id=_lane("default") if chat_id is None else chat_id)
        try:
            return await asyncio.to_thread(fn, *args, **kw)
        finally:
            clear_session_vars(tokens)

    async def tool(self, name, args, **kw):
        raw = await self.in_turn(self.handlers[name], args, **kw)
        self.assertIsInstance(raw, str)  # core's registry takes a string result
        await self.settle()
        return json.loads(raw)

    async def block(self, tool_name, args=None, *, chat_id):
        return await self.in_turn(adapter_mod._pre_tool_call, tool_name=tool_name, args=args or {},
                                  tool_call_id="c1", chat_id=chat_id)

    def plan_cards(self, gid=GID):
        return [p for p in self.store.open_prompts(gid) if p["kind"] == "group_plan"]


class RegistrationTest(unittest.TestCase):
    def setUp(self):
        self.ctx = _Ctx()
        hermes_app.register(self.ctx)

    def test_registers_four_tools_in_the_group_toolset(self):
        self.assertEqual([t["name"] for t in self.ctx.tools], [*TOOLS, "group_propose"])
        for t in self.ctx.tools:
            self.assertEqual(t["toolset"], TOOLSET)
            self.assertEqual(TOOLSET, "hermes-app-group")
            lead = "Hermes 앱 일반 대화 전용." if t["name"] == "group_propose" else "Hermes 앱 그룹 진행자 전용."
            self.assertTrue(t["description"].startswith(lead), t["name"])
            self.assertEqual(t["schema"]["name"], t["name"])
            self.assertEqual(t["schema"]["description"], t["description"])
            self.assertTrue(callable(t["handler"]))

    def test_schemas(self):
        schemas = {t["name"]: t["schema"]["parameters"] for t in self.ctx.tools}
        self.assertEqual(schemas["group_ask"]["required"], ["member", "message"])
        self.assertEqual(schemas["group_plan"]["required"], ["assignments"])
        item = schemas["group_plan"]["properties"]["assignments"]["items"]
        self.assertEqual(item["required"], ["member", "task"])
        self.assertIn("note", schemas["group_plan"]["properties"])
        self.assertEqual(schemas["group_finish"]["required"], ["summary"])
        self.assertEqual(schemas["group_propose"]["required"], ["title", "facilitator", "members", "brief"])
        self.assertIn("plan_confirm", schemas["group_propose"]["properties"])

    def test_never_shadows_a_core_tool(self):
        from toolsets import _HERMES_CORE_TOOLS
        for t in self.ctx.tools:
            self.assertFalse(t.get("override", False))
            self.assertNotIn(t["name"], _HERMES_CORE_TOOLS)

    def test_hooks_unchanged(self):
        self.assertEqual([n for n, _ in self.ctx.hooks], ["pre_tool_call", "post_tool_call", "on_stream_delta"])


class WriteListTest(unittest.TestCase):
    """The pre-approval write list, pinned to core's tool registration names (v0.23.4)."""

    def test_write_tools_are_core_names(self):
        from toolsets import _HERMES_CORE_TOOLS
        self.assertEqual(WRITE_TOOLS, frozenset({"write_file", "patch", "send_message", "memory", "skill_manage",
                                                 "computer_use"}))
        for name in WRITE_TOOLS - {"send_message"}:  # core has no agent-callable send_message; MCP/plugins may
            self.assertIn(name, _HERMES_CORE_TOOLS)
        try:  # core >= 1.0 moved the subagent tool lists
            from agent.subagents.toolsets import DELEGATE_BLOCKED_TOOLS
        except ImportError:
            from tools.delegate_tool_toolsets import DELEGATE_BLOCKED_TOOLS
        self.assertIn("send_message", DELEGATE_BLOCKED_TOOLS)
        self.assertIn("cronjob_manage", _HERMES_CORE_TOOLS)
        for allowed in ("terminal", "process_manage", "read_file", "search_files", "web_search", "browser_exec",
                        "skill_view"):
            self.assertIn(allowed, _HERMES_CORE_TOOLS)
            self.assertFalse(group_tools.is_write(allowed, {}), allowed)

    def test_cronjob_write_actions(self):
        from tools import cronjob_tools
        actions = set(cronjob_tools._JOBLESS_ACTIONS) | set(cronjob_tools._JOB_ACTIONS)
        self.assertEqual(READ_ACTIONS, {"cronjob_manage": frozenset({"list"})})
        self.assertFalse(group_tools.is_write("cronjob_manage", {"action": "list"}))
        self.assertFalse(group_tools.is_write("cronjob_manage", {"action": " List "}))  # core normalizes the same
        for action in actions - {"list"}:
            self.assertTrue(group_tools.is_write("cronjob_manage", {"action": action}), action)
        self.assertTrue(group_tools.is_write("cronjob_manage", {}))  # unknown: counted as a write

    def test_memory_and_skill_manage_have_only_write_actions(self):
        from tools.memory_tool import MEMORY_SCHEMA
        from tools.skill_manager_tool import SKILL_MANAGE_SCHEMA
        ops = MEMORY_SCHEMA["parameters"]["properties"]["operations"]["items"]["properties"]["action"]["enum"]
        self.assertEqual(set(ops), {"add", "patch", "remove"})
        branches = SKILL_MANAGE_SCHEMA["parameters"]["properties"]["operations"]["items"]["anyOf"]
        self.assertEqual({b["properties"]["action"]["enum"][0] for b in branches},
                         {"create", "patch", "write_file", "remove_file", "delete"})
        for name in ("memory", "skill_manage", "write_file", "patch", "send_message"):
            self.assertTrue(group_tools.is_write(name, {"action": "anything"}), name)


class CallerCheckTest(GroupToolsBase):
    ARGS = {"group_ask": {"member": "ana", "message": "봐줘"}, "group_plan": {"assignments": PLAN},
            "group_finish": {"summary": "끝"}}

    async def assert_refused_everywhere(self, **kw):
        for name in TOOLS:
            self.assertEqual(await self.tool(name, self.ARGS[name], **kw), {"error": ONLY_FACILITATOR}, (name, kw))

    async def test_refused_outside_the_facilitator_lane(self):
        await self.say("점검해 줘")
        plain = self.store.create_conversation()["chat_id"]
        with mock.patch.object(self.runner, "ask") as ask, mock.patch.object(self.runner, "execute") as execute, \
                mock.patch.object(self.runner, "finish") as finish:
            await self.assert_refused_everywhere(chat_id=plain)  # an ordinary conversation
            await self.assert_refused_everywhere(chat_id=_lane("ana"))  # a member's lane
            await self.assert_refused_everywhere(chat_id=GID)  # the group itself
            await self.assert_refused_everywhere(chat_id=_lane("default"), platform="discord")  # another platform
            await self.assert_refused_everywhere(chat_id="")  # CLI, cron: no chat
        for m in (ask, execute, finish):
            m.assert_not_called()
        self.assertEqual(self.group()["request_state"], "running")
        self.assertEqual(self.turns("ana") + self.turns("bo"), [])

    async def test_refused_in_a_former_facilitators_lane(self):
        await self.say("점검해 줘")
        self.store.update_group(GID, facilitator="bo", members=["ana"])
        await self.assert_refused_everywhere(chat_id=_lane("default"))
        self.assertEqual(self.turns("ana"), [])

    async def test_refused_without_a_serving_adapter(self):
        await self.say("점검해 줘")
        self.adapters.clear()
        await self.assert_refused_everywhere()

    async def test_profile_copy_handler_reaches_the_serving_adapter(self):
        """A named profile's turn calls the tool its own copy of the plugin registered (adapter bridge)."""
        from tests.test_adapter import _load_plugin_copy
        name = "hermes_app_tools_copy"
        copy = _load_plugin_copy(name)
        self.addCleanup(lambda: [sys.modules.pop(n) for n in list(sys.modules) if n.split(".")[0] == name])
        bridge = adapter_mod._bridge()
        saved = set(bridge)
        bridge.clear()
        bridge.add(self.adapter)
        self.addCleanup(lambda: (bridge.clear(), bridge.update(saved)))
        ctx = _Ctx()
        copy.register(ctx)
        handler = {t["name"]: t["handler"] for t in ctx.tools}["group_ask"]
        await self.say("점검해 줘")
        raw = await self.in_turn(handler, {"member": "ana", "message": "봐줘"})
        await self.settle()
        self.assertEqual(json.loads(raw), {"ok": True, "status": "requested"})
        self.assertEqual(len(self.turns("ana")), 1)


class AskTest(GroupToolsBase):
    async def test_ask_opens_member_turn_and_returns_at_once(self):
        await self.say("배포 누락 원인 찾아 줘")
        self.assertEqual(await self.tool("group_ask", {"member": "ana", "message": "09시 로그 봐줘"}),
                         {"ok": True, "status": "requested"})
        (turn,) = self.turns("ana")
        self.assertIn("09시 로그 봐줘", turn.text)
        self.assertEqual(self.group()["member_turns"], 1)
        self.assertEqual(self.group()["request_state"], "running")  # the member has not answered: still running

    async def test_ask_calls_the_runner(self):
        await self.say("점검")
        with mock.patch.object(self.runner, "ask", mock.AsyncMock(return_value={"ok": True, "status": "requested"})) \
                as ask:
            self.assertEqual(await self.tool("group_ask", {"member": "에이나", "message": " 봐줘 "}),
                             {"ok": True, "status": "requested"})
        ask.assert_awaited_once_with(GID, "ana", "봐줘")  # a display name resolves to the profile

    async def test_ask_rejects_non_members_and_bad_input(self):
        await self.say("점검")
        for args in ({"member": "zed", "message": "봐줘"}, {"member": "default", "message": "봐줘"},
                     {"member": "ana", "message": "  "}, {"member": "ana"}, {"message": "봐줘"}):
            result = await self.tool("group_ask", args)
            self.assertIn("error", result, args)
        self.assertEqual(self.turns("ana") + self.turns("bo"), [])
        self.assertEqual(self.group()["member_turns"], 0)


class PlanTest(GroupToolsBase):
    async def confirmed(self):
        self.store.update_group(GID, plan_confirm=True)
        await self.say("어제 배포 누락 고쳐 줘")
        _drain(self.q)

    async def test_plan_without_confirmation_executes_at_once(self):
        await self.say("고쳐 줘")
        self.assertEqual(await self.tool("group_plan", {"assignments": PLAN}), {"ok": True, "status": "executing"})
        self.assertEqual(self.group()["request_state"], "executing")
        self.assertEqual(self.group()["plan_approved"], 1)  # no card to approve: the plan counts as approved
        self.assertIn("수정·테스트", self.turns("ana")[0].text)
        self.assertIn("배포 후 감시", self.turns("bo")[0].text)
        self.assertEqual(self.plan_cards(), [])

    async def test_plan_rejects_facilitator_and_non_members(self):
        await self.say("고쳐 줘")
        for assignments in ([{"member": "default", "task": "직접 수정"}], [{"member": "기본", "task": "직접 수정"}],
                            [{"member": "zed", "task": "x"}], [{"member": "ana", "task": ""}], [], "ana", None,
                            [{"member": "ana", "task": "ok"}, {"member": "zed", "task": "x"}]):
            result = await self.tool("group_plan", {"assignments": assignments})
            self.assertIn("error", result, assignments)
        self.assertEqual(self.turns("ana") + self.turns("bo"), [])
        self.assertEqual(self.group()["request_state"], "running")
        self.assertEqual(self.group()["member_turns"], 0)

    async def test_plan_with_confirmation_posts_card_and_waits(self):
        await self.confirmed()
        rid = self.group()["request_id"]
        result = await self.tool("group_plan", {"assignments": PLAN, "note": "배포는 장 마감 뒤"})
        self.assertEqual(result, {"ok": True, "status": "awaiting_approval"})
        self.assertEqual(self.turns("ana") + self.turns("bo"), [])  # nothing runs before approval
        g = self.group()
        self.assertEqual((g["request_state"], g["plan_approved"]), ("awaiting_plan", 0))
        (card,) = self.plan_cards()
        self.assertEqual(card["payload"], {"request_id": rid, "assignments": PLAN, "note": "배포는 장 마감 뒤"})
        row = next(m for m in self.rows("system") if m["prompt_id"] == card["id"])
        self.assertEqual(row["author_profile"], "default")
        self.assertIn("수정·테스트", row["content"])
        (item,) = [i for i in self.store.list_inbox() if i["prompt_id"] == card["id"]]
        self.assertEqual((item["kind"], item["title"], item["chat_id"]), ("group_plan", "계획 확인: 점검 팀", GID))
        types = [e["type"] for e in _drain(self.q)]
        for t in ("group.updated", "message.created", "prompt.created", "inbox.created"):
            self.assertIn(t, types)
        # the facilitator's turn ends with the plan waiting: the request does not end (Review Focus 1)
        await self.end("default", "계획 올렸어요")
        self.assertEqual(self.group()["request_state"], "awaiting_plan")
        self.assertEqual(len(self.turns("default")), 1)

    async def test_second_plan_replaces_the_open_card(self):
        await self.confirmed()
        await self.tool("group_plan", {"assignments": PLAN})
        (first,) = self.plan_cards()
        await self.tool("group_plan", {"assignments": PLAN[:1]})
        (second,) = self.plan_cards()
        self.assertNotEqual(first["id"], second["id"])
        self.assertEqual(self.store.get_prompt(first["id"])["state"], "closed")

    async def test_finish_ends_request_and_closes_the_card(self):
        await self.confirmed()
        await self.tool("group_plan", {"assignments": PLAN})
        self.assertEqual(await self.tool("group_finish", {"summary": "계획만 정리하고 마침"}), {"ok": True})
        self.assertEqual(self.group()["request_state"], "idle")
        self.assertEqual(self.plan_cards(), [])
        last = self.rows("assistant")[-1]
        self.assertEqual((last["author_profile"], last["content"]), ("default", "계획만 정리하고 마침"))

    async def test_finish_calls_the_runner(self):
        await self.say("정리")
        with mock.patch.object(self.runner, "finish", mock.AsyncMock()) as finish:
            self.assertEqual(await self.tool("group_finish", {"summary": " 요약 "}), {"ok": True})
            self.assertIn("error", await self.tool("group_finish", {"summary": ""}))
        finish.assert_awaited_once_with(GID, "요약")


class PlanAnswerTest(GroupToolsBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.store.update_group(GID, plan_confirm=True)
        self.client = TestClient(TestServer(build_app(self.adapter, TOKEN)))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    async def planned(self):
        await self.say("고쳐 줘")
        await self.tool("group_plan", {"assignments": PLAN})
        await self.end("default", "계획 올렸어요")
        (card,) = self.plan_cards()
        return card

    async def answer(self, pid, **body):
        resp = await self.client.post(f"/prompts/{pid}/answer", json=body, headers=AUTH)
        await self.settle()
        return resp

    async def test_approve_executes_the_plan(self):
        card = await self.planned()
        resp = await self.answer(card["id"], choice="approve")
        self.assertEqual(resp.status, 200)
        body = await resp.json()
        self.assertEqual((body["state"], body["answer"]), ("answered", "approve"))
        g = self.group()
        self.assertEqual((g["request_state"], g["plan_approved"]), ("executing", 1))
        self.assertIn("수정·테스트", self.turns("ana")[0].text)
        self.assertIn("배포 후 감시", self.turns("bo")[0].text)
        self.assertEqual(self.plan_cards(), [])
        self.assertIsNotNone(next(i for i in self.store.list_inbox() if i["prompt_id"] == card["id"])["resolved_at"])
        await self.end("ana", "수정 완료")
        await self.end("bo", "감시 이상 없음")
        self.assertEqual(self.turns("default")[-1].text, "에이나의 답:\n수정 완료\n\n보의 답:\n감시 이상 없음")

    async def test_revise_sends_the_text_to_the_facilitator(self):
        card = await self.planned()
        rid = self.group()["request_id"]
        resp = await self.answer(card["id"], choice="revise", text="배포는 내일로")
        self.assertEqual(resp.status, 200)
        self.assertEqual((await resp.json())["state"], "answered")
        self.assertEqual(self.plan_cards(), [])
        self.assertEqual(self.turns("ana") + self.turns("bo"), [])
        self.assertIn("계획 수정 요청: 배포는 내일로", self.turns("default")[-1].text)
        g = self.group()
        self.assertEqual((g["request_id"], g["request_state"], g["plan_approved"]), (rid, "running", 0))
        self.assertEqual(self.rows("user")[-1]["content"], "계획 수정 요청: 배포는 내일로")
        await self.end("default", "알겠어요, 계획 고칠게요")  # nothing left to wait for: the request ends normally
        self.assertEqual(self.group()["request_state"], "idle")

    async def test_revise_without_text(self):
        card = await self.planned()
        await self.answer(card["id"], choice="revise", text="  ")
        self.assertTrue(self.turns("default")[-1].text.endswith("\n계획 수정 요청")
                        or self.turns("default")[-1].text == "계획 수정 요청", self.turns("default")[-1].text)
        self.assertEqual(self.rows("user")[-1]["content"], "계획 수정 요청")

    async def test_closed_card_is_409(self):
        card = await self.planned()
        self.assertEqual((await self.answer(card["id"], choice="approve")).status, 200)
        for body in ({"choice": "approve"}, {"choice": "revise", "text": "다시"}):
            resp = await self.answer(card["id"], **body)
            self.assertEqual(resp.status, 409)
        self.assertEqual(len(self.turns("ana")), 1)  # executed once

    async def test_bad_choice_is_400(self):
        card = await self.planned()
        for body in ({}, {"choice": "yes"}, {"choice": 1}, {"text": "고쳐"}, {"choice": "revise", "text": 3}):
            self.assertEqual((await self.answer(card["id"], **body)).status, 400, body)
        self.assertEqual(len(self.plan_cards()), 1)

    async def test_card_of_an_ended_request_is_409(self):
        card = await self.planned()
        await self.runner.stop(GID)
        self.assertEqual((await self.answer(card["id"], choice="approve")).status, 409)
        self.assertEqual(self.turns("ana"), [])

    async def test_approve_after_restart_executes(self):
        """Review Focus 5: the waiting card survives a gateway restart; approving it then executes."""
        card = await self.planned()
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
        await restarted.sync_group_routes()
        self.assertEqual(self.store.get_prompt(card["id"])["state"], "open")
        self.assertEqual(self.group()["request_state"], "awaiting_plan")
        status, prompt = await restarted.answer_prompt(card["id"], choice="approve")
        await restarted.group_runner.wait_tasks()
        await asyncio.sleep(0)
        self.assertEqual((status, prompt["state"]), ("ok", "answered"))
        self.assertEqual(sorted(e.source.chat_id for e in handled), [_lane("ana"), _lane("bo")])
        self.assertEqual(self.group()["request_state"], "executing")

    async def test_restart_still_expires_other_cards(self):
        await self.planned()
        other = self.store.add_prompt("clarify", GID, {"question": "?"}, clarify_id="x")
        self.adapter._startup_sweeps()
        self.assertEqual(self.store.get_prompt(other["id"])["state"], "expired")
        self.assertEqual(len(self.plan_cards()), 1)


class WriteBlockTest(GroupToolsBase):
    """Core's pre_tool_call hook as registered (``_pre_tool_call``), with this adapter the connected one."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        bridge = adapter_mod._bridge()
        saved, saved_active = set(bridge), set(adapter_mod._ACTIVE)
        bridge.clear()
        adapter_mod._ACTIVE.clear()

        def restore():
            bridge.clear()
            bridge.update(saved)
            adapter_mod._ACTIVE.clear()
            adapter_mod._ACTIVE.update(saved_active)

        self.addCleanup(restore)
        adapter_mod._activate(self.adapter)

    async def confirmed(self):
        self.store.update_group(GID, plan_confirm=True)
        await self.say("고쳐 줘")

    async def test_lanes_cannot_write_before_approval(self):
        await self.confirmed()
        for lane in (_lane("default"), _lane("ana"), _lane("bo")):
            for tool, args in (("write_file", {"path": "a", "content": "x"}), ("patch", {}), ("memory", {}),
                               ("skill_manage", {}), ("send_message", {}), ("cronjob_manage", {"action": "create"})):
                self.assertEqual(await self.block(tool, args, chat_id=lane),
                                 {"action": "block", "message": BLOCK_TEXT}, (lane, tool))
            for tool, args in (("terminal", {"command": "tail log"}), ("read_file", {"path": "a"}),
                               ("search_files", {}), ("cronjob_manage", {"action": "list"})):
                self.assertIsNone(await self.block(tool, args, chat_id=lane), (lane, tool))
        await self.tool("group_plan", {"assignments": PLAN})  # still blocked while the card waits
        self.assertEqual(await self.block("write_file", chat_id=_lane("ana")), {"action": "block", "message": BLOCK_TEXT})

    async def test_blocked_call_still_gets_its_tool_card(self):
        await self.confirmed()
        self.adapter._turn_open.add(_lane("ana"))
        await self.block("write_file", {"path": "a"}, chat_id=_lane("ana"))
        await asyncio.sleep(0)
        (row,) = [m for m in self.store.list_messages(_lane("ana")) if m["role"] == "tool"]
        self.assertEqual(row["tool"]["name"], "write_file")
        # core then emits post_tool_call with status "blocked" and the block text as the error: a failed card
        await self.in_turn(adapter_mod._post_tool_call, tool_name="write_file", args={"path": "a"},
                           result=json.dumps({"error": BLOCK_TEXT}), tool_call_id="c1", status="blocked",
                           error_type="plugin_block", error_message=BLOCK_TEXT, chat_id=_lane("ana"))
        await asyncio.sleep(0)
        (row,) = [m for m in self.store.list_messages(_lane("ana")) if m["role"] == "tool"]
        self.assertEqual((row["tool"]["status"], row["tool"]["error"]), ("failed", BLOCK_TEXT))
        (copy,) = self.rows("tool")  # the group's copy too
        self.assertEqual(copy["tool"]["status"], "failed")

    async def test_any_blocked_call_shows_failed(self):
        """Another hook's veto (a guardrail, another plugin) in an ordinary chat is a failed card too."""
        plain = self.store.create_conversation()["chat_id"]
        self.adapter._turn_open.add(plain)
        await self.in_turn(adapter_mod._pre_tool_call, tool_name="terminal", args={"command": "rm"},
                           tool_call_id="g1", chat_id=plain)
        await asyncio.sleep(0)
        await self.in_turn(adapter_mod._post_tool_call, tool_name="terminal", args={"command": "rm"},
                           result=json.dumps({"error": "guardrail"}), tool_call_id="g1", status="blocked",
                           error_message="guardrail", chat_id=plain)
        await asyncio.sleep(0)
        (row,) = [m for m in self.store.list_messages(plain) if m["role"] == "tool"]
        self.assertEqual((row["tool"]["status"], row["tool"]["error"]), ("failed", "guardrail"))

    async def test_direct_member_message_is_blocked_too(self):
        self.store.update_group(GID, plan_confirm=True)
        await self.say("@ana 설정 고쳐 줘")  # outside any request: no plan was approved
        self.assertEqual(await self.block("write_file", chat_id=_lane("ana")), {"action": "block", "message": BLOCK_TEXT})

    async def test_no_block_after_approval(self):
        await self.confirmed()
        await self.tool("group_plan", {"assignments": PLAN})
        (card,) = self.plan_cards()
        status, _ = await self.adapter.answer_prompt(card["id"], choice="approve")
        self.assertEqual(status, "ok")
        for lane in (_lane("default"), _lane("ana")):
            self.assertIsNone(await self.block("write_file", chat_id=lane))

    async def test_new_request_needs_approval_again(self):
        await self.confirmed()
        await self.tool("group_plan", {"assignments": PLAN})
        (card,) = self.plan_cards()
        await self.adapter.answer_prompt(card["id"], choice="approve")
        await self.tool("group_finish", {"summary": "끝"})
        await self.say("다음 일")
        self.assertEqual(await self.block("write_file", chat_id=_lane("ana")), {"action": "block", "message": BLOCK_TEXT})

    async def test_failed_check_blocks_a_lane_write(self):
        """Fail closed: a lane's write is blocked when the check itself fails; other calls go through."""
        await self.confirmed()
        self.store.update_group(GID, plan_confirm=False)
        with mock.patch.object(self.store, "get_group", side_effect=RuntimeError("db")), \
                self.assertLogs("hermes_app.group_tools", "WARNING") as logs:
            self.assertEqual(await self.block("write_file", chat_id=_lane("ana")),
                             {"action": "block", "message": BLOCK_TEXT})
            self.assertIsNone(await self.block("terminal", chat_id=_lane("ana")))
            plain = self.store.create_conversation()["chat_id"]
            self.assertIsNone(await self.block("write_file", chat_id=plain))
        self.assertTrue(all("db" not in line for line in logs.output))  # the exception type only
        self.assertIn("RuntimeError", logs.output[0])

    async def test_failed_adapter_wrapper_blocks_a_lane_write(self):
        """Fail closed in the adapter's hook wrapper too: the chat lookup or the check raising still blocks a
        hermes-app lane's write; reads, ordinary chats and other platforms go through."""
        plain = self.store.create_conversation()["chat_id"]
        blocked = {"action": "block", "message": BLOCK_TEXT}
        for target in ("_hook_chat", "group_tools"):
            with self.subTest(target=target), self.assertLogs("hermes_app.adapter", "WARNING") as logs:
                if target == "_hook_chat":
                    patch = mock.patch.object(self.adapter, "_hook_chat", side_effect=RuntimeError("비밀"))
                else:
                    patch = mock.patch.object(self.adapter.group_tools, "pre_tool_block",
                                              side_effect=RuntimeError("비밀"))
                with patch:
                    self.assertEqual(await self.block("write_file", chat_id=_lane("ana")), blocked)
                    self.assertEqual(await self.block("cronjob_manage", {"action": "create"}, chat_id=_lane("ana")),
                                     blocked)
                    self.assertIsNone(await self.block("read_file", chat_id=_lane("ana")))
                    self.assertIsNone(await self.block("write_file", chat_id=plain))
                    self.assertIsNone(await self.in_turn(adapter_mod._pre_tool_call, tool_name="write_file", args={},
                                                         tool_call_id="c1", chat_id=_lane("ana"),
                                                         platform="telegram"))
                checks = [line for line in logs.output if "pre-approval" in line]
                self.assertTrue(checks)
                self.assertTrue(all("비밀" not in line and "RuntimeError" in line for line in checks))

    async def test_background_review_is_not_blocked(self):
        """Core's background memory/skill review after a lane turn has its own write approval gate."""
        from tools.skill_provenance import BACKGROUND_REVIEW, reset_current_write_origin, set_current_write_origin
        await self.confirmed()

        def review_call(tool_name):
            token = set_current_write_origin(BACKGROUND_REVIEW)
            try:
                return adapter_mod._pre_tool_call(tool_name=tool_name, args={}, tool_call_id="r1")
            finally:
                reset_current_write_origin(token)

        for tool in ("memory", "skill_manage"):
            self.assertIsNone(await self.in_turn(review_call, tool, chat_id=_lane("ana")), tool)
        self.assertEqual(await self.block("memory", chat_id=_lane("ana")), {"action": "block", "message": BLOCK_TEXT})

    async def test_no_block_without_plan_confirmation_or_outside_groups(self):
        await self.say("고쳐 줘")  # plan_confirm off
        self.assertIsNone(await self.block("write_file", chat_id=_lane("ana")))
        self.store.update_group(GID, plan_confirm=True)
        plain = self.store.create_conversation()["chat_id"]
        self.assertIsNone(await self.block("write_file", chat_id=plain))
        tokens = set_session_vars(platform="discord", chat_id=_lane("ana"))
        try:
            self.assertIsNone(await asyncio.to_thread(adapter_mod._pre_tool_call, tool_name="write_file", args={}))
        finally:
            clear_session_vars(tokens)


class CancelTest(GroupToolsBase):
    async def test_cancelled_execute_leaves_no_pending_turns(self):
        await self.say("고쳐 줘")
        gate = asyncio.Event()

        async def stuck(_profiles):
            await gate.wait()

        with mock.patch.object(self.runner, "_eligible", stuck):
            task = asyncio.create_task(self.runner.execute(GID, PLAN))
            await asyncio.sleep(0.01)
            self.assertTrue(self.runner.executing(GID))
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task
        self.assertFalse(self.runner.executing(GID))
        self.assertEqual(self.runner._requests[GID].pending, {"ask": 0, "execute": 0})

    async def test_cancelled_ask_leaves_no_pending_turn(self):
        await self.say("봐 줘")

        async def stuck(_profiles):
            await asyncio.Event().wait()

        with mock.patch.object(self.runner, "_eligible", stuck):
            task = asyncio.create_task(self.runner.ask(GID, "ana", "확인"))
            await asyncio.sleep(0.01)
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task
        self.assertEqual(self.runner._requests[GID].pending, {"ask": 0, "execute": 0})


if __name__ == "__main__":
    unittest.main()
