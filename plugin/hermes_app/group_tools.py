"""A group chat's facilitator tools (``group_ask``, ``group_plan``, ``group_finish``), its plan approval card and the
pre-approval write block. New groups are no longer made (hosted rooms replaced them); the ones there are keep working.

Core loads this plugin once per profile, so every profile's copy registers the tools; a call reaches the serving
adapter the way the tool-card hooks do (``_hook_adapters``) and runs on that adapter's loop. Core v0.23.4 cannot hide
a tool per conversation, so each handler checks its caller instead: only a hermes-app turn in the lane of the group's
current facilitator gets through, everything else gets ``{"error": ONLY_FACILITATOR}``.
"""
import asyncio
import concurrent.futures
import json
import logging

from gateway.session_context import get_session_env

from . import group as group_rules
from .group_runner import AWAITING_PLAN, IDLE, LANE_SEP
from .store import public_prompt

PLATFORM = "hermes-app"
TOOLSET = "hermes-app-group"
ONLY_FACILITATOR = "Hermes 앱 그룹 진행자 전용"
BLOCK_TEXT = "승인 전에는 바꾸지 말고 의견만 (계획 확인 대기)"
REVISE_TEXT = "계획 수정 요청"
PLAN_KIND = "group_plan"
PLAN_TITLE = "계획 확인: {name}"
PLAN_CHOICES = ("approve", "revise")
CALL_TIMEOUT_S = 60.0
PROPOSAL_KIND = "group_proposal"
PROPOSAL_CHOICES = ("create", "dismiss")

# Tools that change something outside the conversation, blocked in every lane of a plan-confirm group until this
# request's plan is approved (core registration names; memory's and skill_manage's actions all write). Core v0.23.4
# has no agent-callable send_message, but an MCP server or plugin may register one.
# terminal, process_manage and MCP tools are intentionally not blocked (the spec accepts changes made through them).
WRITE_TOOLS = frozenset({"write_file", "patch", "send_message", "memory", "skill_manage", "computer_use"})
# Tools with read and write actions: the actions that only read. Any other action, also a missing or unknown one,
# counts as a write (normalized the way core reads it: stripped, lower case).
READ_ACTIONS = {"cronjob_manage": frozenset({"list"})}

_ASK = {
    "name": "group_ask",
    "description": ("Hermes 앱 그룹 진행자 전용. 그룹 멤버 한 명에게 의견·확인을 요청한다. 바로 돌아오고, 답은 다음 턴에 "
                    "\"<이름>의 답:\"으로 온다."),
    "parameters": {
        "type": "object",
        "properties": {
            "member": {"type": "string", "description": "멤버 프로필 이름"},
            "message": {"type": "string", "description": "멤버에게 보낼 요청"},
        },
        "required": ["member", "message"],
    },
}
_PLAN = {
    "name": "group_plan",
    "description": ("Hermes 앱 그룹 진행자 전용. 실행 계획 제출: 멤버마다 맡을 일(진행자는 담당 불가). 계획 확인이 켜진 "
                    "그룹은 사용자가 승인해야 실행되고, 승인 전에는 바꾸지 말고 의견만."),
    "parameters": {
        "type": "object",
        "properties": {
            "assignments": {
                "type": "array",
                "items": {
                    "type": "object",
                    "properties": {
                        "member": {"type": "string", "description": "담당 멤버 프로필 이름"},
                        "task": {"type": "string", "description": "맡길 일"},
                    },
                    "required": ["member", "task"],
                },
            },
            "note": {"type": "string", "description": "계획에 붙일 설명(선택)"},
        },
        "required": ["assignments"],
    },
}
_FINISH = {
    "name": "group_finish",
    "description": "Hermes 앱 그룹 진행자 전용. 이번 요청의 마무리 보고를 그룹에 올리고 요청을 끝낸다.",
    "parameters": {
        "type": "object",
        "properties": {"summary": {"type": "string", "description": "마무리 보고"}},
        "required": ["summary"],
    },
}
SCHEMAS = (_ASK, _PLAN, _FINISH)

logger = logging.getLogger(__name__)


def is_write(tool_name: str, args) -> bool:
    if tool_name in WRITE_TOOLS:
        return True
    reads = READ_ACTIONS.get(tool_name)
    if reads is None:
        return False
    action = args.get("action") if isinstance(args, dict) else None
    return str(action or "").strip().lower() not in reads


def _background_review() -> bool:
    """Core's background memory/skill review fork (tools.skill_provenance write origin), which runs after a turn with
    the turn's session context; its writes go through Hermes' own memory/skill write approval."""
    try:
        from tools.skill_provenance import is_background_review
        return is_background_review()
    except Exception:
        return False


def _text(value) -> str | None:
    return value.strip() if isinstance(value, str) and value.strip() else None


class GroupTools:
    def __init__(self, adapter):
        self.adapter = adapter

    @property
    def store(self):
        return self.adapter.store

    @property
    def runner(self):
        return self.adapter.group_runner

    # -- who is calling -----------------------------------------------------------------------------------------

    def facilitator_group(self, chat_id) -> dict | None:
        """The group whose current facilitator's lane ``chat_id`` is (a former facilitator's lane is not), else
        None. A store read: safe from core's tool threads."""
        if not isinstance(chat_id, str) or LANE_SEP not in chat_id:
            return None
        where = self.store.group_of_lane(chat_id)
        if where is None:
            return None
        g = self.store.get_group(where[0])
        return g if g is not None and g["facilitator"] == where[1] else None

    def _member(self, g: dict, value) -> str | None:
        """A member's profile name from its profile or display name."""
        name = _text(value)
        if name is None:
            return None
        name = name.lstrip("@")
        if name in g["members"]:
            return name
        return next((m for m in g["members"] if self.runner._name(m) == name), None)

    def _is_facilitator(self, g: dict, value) -> bool:
        name = (_text(value) or "").lstrip("@")
        return bool(name) and name in (g["facilitator"], self.runner._name(g["facilitator"]))

    def _not_member(self, g: dict) -> dict:
        return {"error": "그룹 멤버 아님", "members": list(g["members"])}

    # -- tools (on the adapter's loop) --------------------------------------------------------------------------

    async def call(self, name: str, chat_id: str, args) -> dict:
        g = self.facilitator_group(chat_id)
        if g is None:
            return {"error": ONLY_FACILITATOR}
        args = args if isinstance(args, dict) else {}
        if name == "group_ask":
            return await self._ask(g, args)
        if name == "group_plan":
            return await self._plan(g, args)
        if name == "group_finish":
            return await self._finish(g, args)
        return {"error": ONLY_FACILITATOR}

    async def _ask(self, g: dict, args: dict) -> dict:
        if self._is_facilitator(g, args.get("member")):
            return {"error": "진행자 자신에게는 요청 불가", "members": list(g["members"])}
        member, message = self._member(g, args.get("member")), _text(args.get("message"))
        if member is None:
            return self._not_member(g)
        if message is None:
            return {"error": "message 없음"}
        return await self.runner.ask(g["chat_id"], member, message)

    async def _plan(self, g: dict, args: dict) -> dict:
        raw = args.get("assignments")
        if not isinstance(raw, list) or not raw:
            return {"error": "assignments 없음"}
        assignments = []
        for a in raw:
            if not isinstance(a, dict):
                return {"error": "assignments 항목은 {member, task}"}
            if self._is_facilitator(g, a.get("member")):
                return {"error": "진행자는 담당 불가", "members": list(g["members"])}
            member, task = self._member(g, a.get("member")), _text(a.get("task"))
            if member is None:
                return self._not_member(g)
            if task is None:
                return {"error": "task 없음"}
            assignments.append({"member": member, "task": task})
        note = _text(args.get("note"))
        group = g["chat_id"]
        if g["request_state"] == IDLE:
            return {"error": "진행 중인 요청 없음"}
        if self.runner.executing(group):
            return {"error": "앞 계획 실행 중 · 끝난 뒤 다시"}
        plan_json = json.dumps({"assignments": assignments, "note": note}, ensure_ascii=False)
        if not g["plan_confirm"]:
            # Nothing to approve: counted as approved (switching plan confirmation mid-request is refused anyway).
            self.runner._set(group, plan_json=plan_json, plan_approved=1)
            await self.runner.execute(group, assignments)
            if (self.store.get_group(group) or {}).get("request_state") == IDLE:
                return {"error": "limit"}  # past the member-turn limit: the request ended
            return {"ok": True, "status": "executing"}
        for prompt in self.store.open_prompts(group):  # a newer plan replaces the waiting one
            if prompt["kind"] == PLAN_KIND:
                self.adapter._close_prompt(prompt["id"], "closed")
        self.runner._set(group, request_state=AWAITING_PLAN, plan_json=plan_json, plan_approved=0)
        lines = [f"- {self.runner._name(a['member'])}: {a['task']}" for a in assignments]
        body = "\n".join(lines + ([note] if note else []))
        title = (self.store.get_conversation(group) or {}).get("title") or ""
        self.adapter._store_prompt_card(
            PLAN_KIND, group, f"계획\n{body}", {"request_id": g["request_id"], "assignments": assignments, "note": note},
            session_key=None, inbox_title=PLAN_TITLE.format(name=title), inbox_body=body,
            author_profile=g["facilitator"])
        return {"ok": True, "status": "awaiting_approval"}

    async def _finish(self, g: dict, args: dict) -> dict:
        summary = _text(args.get("summary"))
        if summary is None:
            return {"error": "summary 없음"}
        if g["request_state"] == IDLE:
            return {"error": "진행 중인 요청 없음"}
        await self.runner.finish(g["chat_id"], summary)
        return {"ok": True}

    # -- the plan card ------------------------------------------------------------------------------------------

    async def answer_plan(self, prompt: dict, choice, text=None) -> tuple[str, dict | None]:
        """The owner's answer to a plan card: ``approve`` executes the plan, ``revise`` sends ``text`` (or
        REVISE_TEXT) to the facilitator in the same request. ``closed`` for an answered card, ``expired`` for the card
        of a request that is no longer waiting for it, ``invalid`` for another choice."""
        prompt_id = prompt["id"]
        if prompt["state"] != "open" or prompt_id in self.adapter._answering:
            return "closed", public_prompt(prompt)
        if choice not in PLAN_CHOICES:
            return "invalid", public_prompt(prompt)
        self.adapter._answering.add(prompt_id)  # claimed: a concurrent answer now sees "closed"
        try:
            group = prompt["chat_id"]
            g = self.store.get_group(group)
            if (g is None or g["request_id"] != prompt["payload"].get("request_id")
                    or g["request_state"] != AWAITING_PLAN):
                self.adapter._close_prompt(prompt_id, "expired")
                return "expired", public_prompt(self.store.get_prompt(prompt_id))
            closed = self.adapter._close_prompt(prompt_id, "answered", choice)
            if closed is None:
                return "closed", public_prompt(self.store.get_prompt(prompt_id))
            if choice == "approve":
                self.runner._set(group, plan_approved=1)
                await self.runner.execute(group, prompt["payload"]["assignments"])
            else:
                words = _text(text)
                self.runner.revise(group, f"{REVISE_TEXT}: {words}" if words else REVISE_TEXT)
            return "ok", public_prompt(closed)
        finally:
            self.adapter._answering.discard(prompt_id)

    # -- the proposal card ---------------------------------------------------------------------------------------

    async def answer_proposal(self, prompt: dict, choice) -> tuple[str, dict | None]:
        """The owner's answer to a proposal card left from before the hosted rooms: ``dismiss`` closes it (``ok``),
        ``create`` is ``failed`` (REPLACED in ``payload.error``, the card stays open, published as
        ``prompt.updated``). ``closed`` for an answered card, ``invalid`` for another choice."""
        prompt_id = prompt["id"]
        if prompt["state"] != "open":
            return "closed", public_prompt(prompt)
        if choice not in PROPOSAL_CHOICES:
            return "invalid", public_prompt(prompt)
        if choice == "dismiss":
            closed = self.adapter._close_prompt(prompt_id, "answered", choice)
            if closed is None:
                return "closed", public_prompt(self.store.get_prompt(prompt_id) or prompt)
            return "ok", public_prompt(closed)
        failed = {**prompt, "payload": {**prompt["payload"], "error": group_rules.REPLACED}}
        updated = public_prompt(self.store.update_prompt_payload(prompt_id, failed["payload"]) or failed)
        self.adapter.hub.publish({"type": "prompt.updated", "data": updated})  # other clients see the reason
        return "failed", updated

    # -- pre-approval write block (core's pre_tool_call, in core's tool thread) ---------------------------------

    def pre_tool_block(self, chat_id, tool_name: str, args) -> str | None:
        """BLOCK_TEXT for a write tool in any lane of a plan-confirm group whose current request has no approved
        plan (owner request turns and ``@member`` messages alike, also outside a request), else None. Core's
        background memory/skill review is exempt: Hermes' own write approval governs it. Fails closed: a write in a
        lane-shaped chat whose check fails is blocked."""
        if not is_write(tool_name, args) or not isinstance(chat_id, str) or LANE_SEP not in chat_id:
            return None
        if _background_review():
            return None
        try:
            where = self.store.group_of_lane(chat_id)
            g = self.store.get_group(where[0]) if where is not None else None
            if g is None or not g["plan_confirm"]:
                return None
            if g["request_state"] != IDLE and g["plan_approved"]:
                return None
        except Exception as exc:
            logger.warning("hermes-app: pre-approval write check failed (%s); blocked", type(exc).__name__)
        return BLOCK_TEXT


# -- core registration --------------------------------------------------------------------------------------------


def _running_loop():
    try:
        return asyncio.get_running_loop()
    except RuntimeError:
        return None


def _dispatch(name: str, args, adapters) -> dict:
    refused = {"error": ONLY_FACILITATOR}
    if get_session_env("HERMES_SESSION_PLATFORM") != PLATFORM:
        return refused
    chat_id = get_session_env("HERMES_SESSION_CHAT_ID") or ""
    for adapter in adapters():
        tools, loop = getattr(adapter, "group_tools", None), getattr(adapter, "_loop", None)
        if tools is None or loop is None or loop.is_closed():
            continue
        if tools.facilitator_group(chat_id) is None:
            continue
        if _running_loop() is loop:  # waiting here would stall the loop the call needs
            return {"error": "도구 실행 실패"}
        future = asyncio.run_coroutine_threadsafe(tools.call(name, chat_id, args), loop)
        try:
            return future.result(timeout=CALL_TIMEOUT_S)
        except concurrent.futures.TimeoutError:
            future.cancel()
            logger.warning("hermes-app: group tool timed out")
            return {"error": "시간 초과"}
        except Exception as exc:
            logger.warning("hermes-app: group tool failed (%s)", type(exc).__name__)
            return {"error": "도구 실행 실패"}
    return refused


def _handler(name: str, adapters):
    def handler(args, **_kwargs) -> str:
        return json.dumps(_dispatch(name, args, adapters), ensure_ascii=False)
    return handler


def register_tools(ctx, adapters) -> None:
    """Register the three tools in TOOLSET (never overriding a tool of the same name). ``adapters``: the hook
    adapter list of this copy of the plugin."""
    for schema in SCHEMAS:
        ctx.register_tool(name=schema["name"], toolset=TOOLSET, schema=schema, handler=_handler(schema["name"], adapters),
                          description=schema["description"], emoji="👥")
