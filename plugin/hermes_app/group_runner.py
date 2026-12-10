"""Group chats at run time: the owner's requests, the facilitator woken by its members' answers, lane output copied into
the group, and the per-request limits.

Every lane is an ordinary hidden conversation (``"<group>~<profile>"``) whose turns go through the adapter's own
hand-off path (queue, ``reserve_dispatch``, ``dispatch_user_message``), one at a time per lane. Lane rows are never
published: the hub's screen hands each lane message event to ``on_lane_output``, which keeps a copy in the group with
the lane's ``author_profile`` (streaming edits, tool cards, thinking and stops included). A lane turn ends with core's
``on_processing_complete`` hook for that turn's event (``on_turn_end``); ``typing.stopped`` is not used, since core
sends it mid-turn too.
"""
import asyncio
import logging
import re
import uuid
from dataclasses import dataclass, field

from . import group as group_rules
from .store import DISPATCH_DELIVERED, DISPATCH_FAILED, DISPATCH_PENDING, STATUS_INTERRUPTED

MAX_MEMBER_TURNS = 12
MAX_FACILITATOR_TURNS = 16
LIMIT_TEXT = "요청당 한도 도달 · 계속하려면 메시지"
STOPPED_TEXT = "중단됨"
FAILED_TEXT = "실행 실패 · {reason}"
REASON_CONCURRENCY = "동시 실행 한도"
REASON_PROFILE = "프로필 사용 불가"
REASON_HANDOFF = "Hermes 전달 실패"
APPROVAL_WAIT_TEXT = "{name} 승인 대기"
ANSWER_TEXT = "{name}의 답:\n{answer}"
NO_ANSWER = "(답 없음)"
ANSWER_MAX = 6000  # characters of one member answer handed to the facilitator
RECENT_LINES = 8  # recent group lines a member's ask carries
RECENT_LINE_MAX = 500
RECENT_MAX = 3000
WAKE_DELAY_S = 0.5  # member answers arriving this close together while the facilitator is idle wake it once
LANE_SEP = "~"
MENTION_ENDS = ",:，"  # besides whitespace, what may follow an @name
IDLE, RUNNING, AWAITING_PLAN, EXECUTING = "idle", "running", "awaiting_plan", "executing"
# Core's admission refusal at max_concurrent_sessions (hermes_cli/active_sessions.py active_session_limit_message),
# delivered as the refused turn's reply.
_SESSION_LIMIT = re.compile(r"^Hermes is at the active session limit \(\d+/\d+\)")
_LANE_EVENTS = ("message.created", "message.updated", "message.deleted", "typing", "typing.stopped")

logger = logging.getLogger(__name__)


@dataclass
class _Turn:
    group: str
    profile: str
    kind: str  # "facilitator" | "ask" | "execute" | "direct"
    request_id: str | None  # None: a direct @member turn, outside any request
    chunks: list = field(default_factory=list)  # a facilitator turn's wake items (put back if the turn fails)
    intro: bool = False  # a facilitator turn that carried the group introduction
    started: bool = False  # core's processing-start hook came for it

    @property
    def lane(self) -> str:
        return f"{self.group}{LANE_SEP}{self.profile}"


@dataclass
class _Request:
    """In-memory side of a group's running request (the counts and state live in app.db)."""
    request_id: str
    text: str = ""
    facilitator_open: bool = False  # a facilitator turn was handed off and has not ended
    wake: list = field(default_factory=list)  # [(text, from_owner)] waiting for the facilitator's next turn
    pending: dict = field(default_factory=lambda: {"ask": 0, "execute": 0})  # member turns not yet ended
    intro: bool = False  # the next facilitator turn starts with the group introduction
    timer: asyncio.TimerHandle | None = None  # a debounced wake-up (WAKE_DELAY_S)

    def cancel_timer(self) -> None:
        if self.timer is not None:
            self.timer.cancel()
            self.timer = None


class GroupRunner:
    def __init__(self, adapter):
        self.adapter = adapter
        self._turns: dict[str, _Turn] = {}  # lane user-row id -> the turn it hands off
        self._requests: dict[str, _Request] = {}  # group -> its running request
        self._introduced: dict[str, tuple] = {}  # group -> line-up the facilitator was last introduced to
        self._rejected: set[str] = set()  # lanes whose running turn core refused
        self._closing: set[str] = set()  # groups being deleted: their lane output is dropped
        self._summaries: dict[str, dict] = {}  # profile -> last read summary (display names, descriptions)
        self._tasks: set[asyncio.Task] = set()
        self._watchdogs: set[asyncio.Task] = set()  # hand-offs waiting for core to start their turn
        self.wake_delay = WAKE_DELAY_S

    @property
    def store(self):
        return self.adapter.store

    # -- lookups ------------------------------------------------------------------------------------------------

    def is_group(self, chat_id: str) -> bool:
        return (self.store.get_conversation(chat_id) or {}).get("kind") == "group"

    def lane_of(self, chat_id: str) -> tuple[str, str] | None:
        """(group, profile) of a lane conversation, else None."""
        if not isinstance(chat_id, str) or LANE_SEP not in chat_id:
            return None
        return self.store.group_of_lane(chat_id)

    def _name(self, profile: str) -> str:
        return (self._summaries.get(profile) or {}).get("display_name") or profile

    async def _read_profiles(self) -> dict[str, dict]:
        """{name: summary} (also refreshes the display names); {} when the list cannot be read."""
        try:
            rows = (await self.adapter.profiles.list())["profiles"]
        except Exception as exc:
            logger.warning("hermes-app: group profile list failed (%s)", type(exc).__name__)
            return {}
        self._summaries = {r["name"]: r for r in rows}
        return self._summaries

    async def _eligible(self, profiles: list[str]) -> list[bool]:
        summaries = await self._read_profiles()
        return [group_rules.eligible(summaries.get(p)) for p in profiles]

    # -- owner messages -----------------------------------------------------------------------------------------

    async def user_message(self, group_chat_id: str, text: str, client_msg_id: str | None, *,
                           to_facilitator: bool = False) -> dict:
        """Store the owner's message in the group and hand it on: ``@<member> …`` straight to that member's lane (the
        facilitator is not woken), anything else to the facilitator, as a new request when none is running, else as
        part of the running one (counts carry on). A repeated ``client_msg_id`` returns the stored row and does
        nothing. ``to_facilitator``: always the facilitator, even after a leading ``@<member>`` (a proposed group's
        brief). KeyError for an unknown group."""
        if client_msg_id is not None:
            existing = self.store.get_message_by_client_msg_id(client_msg_id)
            if existing is not None:
                return existing
        if self.store.get_group(group_chat_id) is None:
            raise KeyError(group_chat_id)
        await self._read_profiles()  # display names for @mentions and the introduction
        msg = self.store.add_message(group_chat_id, "user", text, client_msg_id=client_msg_id)
        if msg is None:
            raise KeyError(group_chat_id)
        if msg["dispatch_state"] != DISPATCH_PENDING:  # a concurrent repeat stored it during the await
            return msg
        # The group row is not a hand-off itself (its lane rows are): never offered for re-sending.
        msg = self.store.set_dispatch_state(msg["id"], DISPATCH_DELIVERED)
        self.adapter.hub.publish({"type": "message.created", "data": msg})
        g = self.store.get_group(group_chat_id)
        if g is None:
            return msg
        mention = None if to_facilitator else self._mention(text, g)
        if mention is not None:
            member, rest = mention
            await self._direct(group_chat_id, member, rest)
            return msg
        if g["request_state"] == IDLE:
            req = self._new_request(group_chat_id, g, text)
        else:
            req = self._request(group_chat_id, g)
        req.wake.append((text, True))
        self._poke(group_chat_id)
        return msg

    def _mention(self, text: str, g: dict) -> tuple[str, str] | None:
        """(member, text after the mention) for a message starting ``@<profile name or display name>``: any case,
        followed by whitespace, MENTION_ENDS or the end; the longest name wins (the app's GroupPresentation.mention
        reads it the same way)."""
        s = text.lstrip()
        if not s.startswith("@"):
            return None
        body = s[1:]
        aliases = [(alias, m) for m in g["members"] for alias in {m, self._name(m)} if alias]
        for alias, member in sorted(aliases, key=lambda a: len(a[0]), reverse=True):
            n = len(alias)
            if body[:n].lower() == alias.lower() and (len(body) == n or body[n].isspace() or body[n] in MENTION_ENDS):
                rest = body[n:].lstrip()
                if rest and rest[0] in MENTION_ENDS:
                    rest = rest[1:]
                return member, rest.strip()
        return None

    async def _direct(self, group: str, member: str, text: str) -> None:
        title = (self.store.get_conversation(group) or {}).get("title") or ""
        turn = _Turn(group, member, "direct", None)
        (ok,) = await self._eligible([member])
        if not self._current(turn):  # stopped or deleted during the read
            return
        if not ok:
            self._settle(turn, failure=REASON_PROFILE)
            return
        self._open_turn(turn, f"(그룹 \"{title}\"에서 나에게 바로 온 메시지)\n{text}")

    def _new_request(self, group: str, g: dict, text: str) -> _Request:
        rid = f"r_{uuid.uuid4().hex}"
        self._set(group, request_id=rid, request_state=RUNNING, member_turns=0, facilitator_turns=0, plan_json=None,
                  plan_approved=0)
        lineup = (g["facilitator"], tuple(g["members"]), bool(g["plan_confirm"]))
        req = self._requests[group] = _Request(rid, text=text, intro=self._introduced.get(group) != lineup)
        self._introduced[group] = lineup
        return req

    def _request(self, group: str, g: dict) -> _Request:
        """The group's in-memory request, made from app.db when the plugin restarted meanwhile (a kept plan)."""
        req = self._requests.get(group)
        if req is None or req.request_id != g["request_id"]:
            req = self._requests[group] = _Request(g["request_id"] or f"r_{uuid.uuid4().hex}",
                                                   text=self._latest_owner_text(group))
        return req

    def _latest_owner_text(self, group: str) -> str:
        rows = self.store.list_messages(group, limit=50)
        return next((m["content"] for m in reversed(rows) if m["role"] == "user"), "")

    # -- facilitator tools (Task 4) -----------------------------------------------------------------------------

    async def ask(self, group_chat_id: str, member: str, message: str) -> dict:
        """Open a turn in ``member``'s lane (the facilitator's request, the group request and recent group lines).
        Returns at once; the answer wakes the facilitator. ``{"error": "limit"}`` past MAX_MEMBER_TURNS (the request
        ends)."""
        g = self.store.get_group(group_chat_id)
        if g is None:
            return {"error": "unknown group"}
        if member not in g["members"]:
            return {"error": "not a member"}
        if g["request_state"] == IDLE:
            return {"error": "no request"}
        if g["member_turns"] + 1 > MAX_MEMBER_TURNS:
            self._limit(group_chat_id)
            return {"error": "limit"}
        self._set(group_chat_id, member_turns=g["member_turns"] + 1)
        req = self._request(group_chat_id, g)
        turn = _Turn(group_chat_id, member, "ask", req.request_id)
        self._register(turn)
        text = (f"진행자 {self._name(g['facilitator'])}의 요청:\n{message}\n\n그룹 요청 원문:\n{req.text}"
                f"\n\n최근 그룹 대화:\n{self._recent(group_chat_id)}")
        try:
            (ok,) = await self._eligible([member])
        except asyncio.CancelledError:  # the registered turn never opens: it must not hold the request
            self._unregister(turn)
            raise
        if not self._current(turn):  # stopped, ended or deleted during the read: nothing opens
            self._unregister(turn)
            return {"error": "no request"}
        if ok:
            self._open_turn(turn, text, registered=True)
        else:
            self._settle(turn, failure=REASON_PROFILE)
        return {"ok": True, "status": "requested"}

    async def execute(self, group_chat_id: str, assignments: list[dict]) -> None:
        """The plan's execution turns, opened in the assigned lanes together; the facilitator is woken once all of
        them have ended. Past MAX_MEMBER_TURNS nothing opens and the request ends."""
        g = self.store.get_group(group_chat_id)
        if g is None or g["request_state"] == IDLE or not assignments:
            return
        if g["member_turns"] + len(assignments) > MAX_MEMBER_TURNS:
            self._limit(group_chat_id)
            return
        self._set(group_chat_id, request_state=EXECUTING, member_turns=g["member_turns"] + len(assignments))
        req = self._request(group_chat_id, g)
        plan = "\n".join(f"- {self._name(a['member'])}: {a['task']}" for a in assignments)
        turns = [_Turn(group_chat_id, a["member"], "execute", req.request_id) for a in assignments]
        for turn in turns:  # all counted before any can end: one wake-up for the whole set
            self._register(turn)
        try:
            oks = await self._eligible([a["member"] for a in assignments])
        except asyncio.CancelledError:  # the registered turns never open: they must not hold the request
            for turn in turns:
                self._unregister(turn)
            raise
        if not self._current(turns[0]):  # stopped, ended or deleted during the read: nothing opens
            for turn in turns:
                self._unregister(turn)
            return
        for turn, a, ok in zip(turns, assignments, oks):
            if not ok:
                self._settle(turn, failure=REASON_PROFILE)
                continue
            self._open_turn(turn, f"실행 단계 · 진행자 {self._name(g['facilitator'])}가 맡긴 일:\n{a['task']}"
                                  f"\n\n그룹 요청 원문:\n{req.text}\n\n계획 전체:\n{plan}", registered=True)

    async def finish(self, group_chat_id: str, summary: str) -> None:
        """The facilitator's closing summary in the group; the request ends."""
        g = self.store.get_group(group_chat_id)
        if g is None or g["request_state"] == IDLE:
            return
        self._line(group_chat_id, summary, role="assistant", author=g["facilitator"])
        self._end_request(group_chat_id)

    def executing(self, group_chat_id: str) -> bool:
        """Execution turns of the running request have not all ended yet."""
        req = self._requests.get(group_chat_id)
        return req is not None and req.pending["execute"] > 0

    def revise(self, group_chat_id: str, text: str) -> None:
        """The owner asked for changes to the waiting plan: ``text`` (kept in the group as the owner's message) goes
        to the facilitator in the same request, which runs again (so it can end as usual)."""
        g = self.store.get_group(group_chat_id)
        if g is None or g["request_state"] == IDLE:
            return
        req = self._request(group_chat_id, g)
        self._set(group_chat_id, request_state=RUNNING)
        msg = self.store.add_message(group_chat_id, "user", text)
        if msg is not None:
            msg = self.store.set_dispatch_state(msg["id"], DISPATCH_DELIVERED)
            self.adapter.hub.publish({"type": "message.created", "data": msg})
        req.wake.append((text, True))
        self._poke(group_chat_id)

    # -- turns --------------------------------------------------------------------------------------------------

    def _register(self, turn: _Turn, step: int = 1) -> None:
        req = self._requests.get(turn.group)
        if turn.kind in ("ask", "execute") and req is not None and req.request_id == turn.request_id:
            req.pending[turn.kind] = max(0, req.pending[turn.kind] + step)

    def _unregister(self, turn: _Turn) -> None:
        self._register(turn, -1)

    def _current(self, turn: _Turn) -> bool:
        """The turn may still open: its group is not being deleted and, for a request's turn, that request is
        still the running one (in memory and in app.db)."""
        if turn.group in self._closing:
            return False
        g = self.store.get_group(turn.group)
        if g is None:
            return False
        if turn.request_id is None:
            return True
        req = self._requests.get(turn.group)
        return (req is not None and req.request_id == turn.request_id == g["request_id"]
                and g["request_state"] != IDLE)

    def _open_turn(self, turn: _Turn, text: str, *, registered: bool = False) -> None:
        """Store the lane's input row and hand it to core through the adapter (queued behind a turn the lane is
        running, so a lane never runs two turns at once)."""
        if turn.group in self._closing:  # being deleted: nothing new reaches core
            if registered:
                self._unregister(turn)
            return
        if not registered:
            self._register(turn)
        queued = self.adapter.should_queue(turn.lane)
        msg = self.store.add_message(turn.lane, "user", text, queued=queued, touch=False)
        if msg is None:  # the lane is gone (group deleted meanwhile)
            self._settle(turn, failure=REASON_HANDOFF)
            return
        self._turns[msg["id"]] = turn
        if queued:  # the lane queue hands it off; its claim (seen by the screen) starts the watchdog
            self.adapter.kick_queue(turn.lane)
            return
        self.adapter.reserve_dispatch(turn.lane)
        self._spawn(self.adapter.dispatch_user_message(msg, reserved=True))
        self._watch(msg["id"])

    def _watch(self, msg_id: str) -> None:
        task = asyncio.get_running_loop().create_task(self._watchdog(msg_id))
        self._watchdogs.add(task)
        task.add_done_callback(self._watchdogs.discard)

    async def _watchdog(self, msg_id: str) -> None:
        """A handed-off lane turn whose processing never starts (core dropped it) would hold the request forever:
        once the hand-off is through, wait QUEUE_START_TIMEOUT for core's processing-start, longer while core holds
        the lane's session or a pending slot, then settle the turn as a failed hand-off."""
        poll, loop = self.adapter.QUEUE_POLL_FAST, asyncio.get_running_loop()
        turn = self._turns.get(msg_id)
        while turn is not None and self._turns.get(msg_id) is turn and not turn.started:
            row = self.store.get_message(msg_id)
            if row is None or row["dispatch_state"] != DISPATCH_PENDING:
                break
            await asyncio.sleep(poll)  # the hand-off is still on its way
        deadline = loop.time() + self.adapter.QUEUE_START_TIMEOUT
        while turn is not None and self._turns.get(msg_id) is turn and not turn.started:
            row = self.store.get_message(msg_id)
            if row is None or row["dispatch_state"] == DISPATCH_FAILED:
                return  # the failed row settles it (see on_lane_output)
            if loop.time() >= deadline and not self._core_holds(turn.lane):
                del self._turns[msg_id]
                self._settle(turn, failure=REASON_HANDOFF)
                return
            await asyncio.sleep(poll)

    def _core_holds(self, lane: str) -> bool:
        """Core still has the lane: a turn runs there or an event waits in its pending slot."""
        try:
            key = self.adapter._source_session_key(self.adapter._source_for(lane))
        except Exception:
            return False
        return key in self.adapter._active_sessions or key in self.adapter._pending_messages

    def on_turn_start(self, event) -> None:
        """Core's processing-start hook: the handed-off turn really runs (the watchdog stands down)."""
        turn = self._turns.get(getattr(event, "message_id", None) or "")
        if turn is not None and turn.lane == getattr(event.source, "chat_id", None):
            turn.started = True

    def _spawn(self, coro) -> None:
        task = asyncio.get_running_loop().create_task(coro)
        self._tasks.add(task)
        task.add_done_callback(self._task_done)

    def _task_done(self, task: asyncio.Task) -> None:
        self._tasks.discard(task)
        if not task.cancelled() and task.exception() is not None:  # the failed row already reported it
            logger.warning("hermes-app: group lane hand-off failed (%s)", type(task.exception()).__name__)

    async def wait_tasks(self) -> None:
        """Wait for the hand-offs started so far (tests, shutdown)."""
        if self._tasks:
            await asyncio.gather(*list(self._tasks), return_exceptions=True)

    def on_turn_end(self, event) -> None:
        """Core's turn-finished hook for a chat (every turn, also a refused or stopped one). Only turns this runner
        handed off count."""
        try:
            lane = getattr(event.source, "chat_id", None)
            if self.lane_of(lane) is None:
                return
            msg_id = getattr(event, "message_id", None) or ""
            if msg_id in self._turns and self._requeued(event, msg_id):
                return  # core put the event back in its pending slot: the real run (and its end) comes later
            rejected = lane in self._rejected
            self._rejected.discard(lane)
            turn = self._turns.pop(msg_id, None)
            if turn is None:
                return
            if rejected:
                self._settle(turn, failure=REASON_CONCURRENCY)
            else:
                self._settle(turn, answer=self._answer(event.message_id, lane))
        except Exception as exc:
            logger.warning("hermes-app: group turn end failed (%s)", type(exc).__name__)

    def _requeued(self, event, msg_id: str) -> bool:
        """Core re-queued this event: its adapter pending slot (BasePlatformAdapter._pending_messages, keyed by the
        session key) holds an event with the same message id, and the completion hook fired for the deferred one."""
        try:
            pending = self.adapter._pending_messages.get(self.adapter._source_session_key(event.source))
        except Exception:
            return False
        return pending is not None and getattr(pending, "message_id", None) == msg_id

    def _answer(self, msg_id: str, lane: str) -> str:
        """The assistant text a lane turn produced (rows after its input row)."""
        start = self.store.get_message(msg_id)
        since = start["created_at"] if start else ""
        parts = [m["content"] for m in self.store.list_messages(lane, limit=50)
                 if m["role"] == "assistant" and m["created_at"] >= since and m["status"] != STATUS_INTERRUPTED
                 and m["content"].strip() and not _SESSION_LIMIT.match(m["content"])]
        return "\n\n".join(parts)

    def _settle(self, turn: _Turn, *, answer: str | None = None, failure: str | None = None) -> None:
        """A lane turn ended (or could not start): a failure is shown in the group; a member's answer goes to the
        facilitator; a facilitator turn that leaves nothing to wait for ends the request (Review Focus 1)."""
        if turn.group in self._closing:
            return
        if failure is not None:
            self._line(turn.group, f"{self._name(turn.profile)}: {FAILED_TEXT.format(reason=failure)}",
                       author=turn.profile)
        req = self._requests.get(turn.group)
        g = self.store.get_group(turn.group)
        if (req is None or g is None or turn.request_id is None or req.request_id != turn.request_id
                or g["request_id"] != turn.request_id or g["request_state"] == IDLE):
            return  # a direct turn, or a request that already ended
        if turn.kind == "facilitator":
            req.facilitator_open = False
            if failure is not None:
                # What it was to read waits for the next try; with no member turn out there is none to come.
                req.wake[:0] = turn.chunks
                req.intro = req.intro or turn.intro
                if not any(req.pending.values()):
                    self._end_request(turn.group)
                return
            self._poke(turn.group)
            g = self.store.get_group(turn.group)
            if (turn.group in self._requests and not req.facilitator_open and not req.wake
                    and not any(req.pending.values()) and g["request_state"] != AWAITING_PLAN):
                self._end_request(turn.group)
            return
        req.pending[turn.kind] = max(0, req.pending[turn.kind] - 1)
        text = FAILED_TEXT.format(reason=failure) if failure is not None else (answer or NO_ANSWER)
        if len(text) > ANSWER_MAX:
            text = text[:ANSWER_MAX - 1] + "…"
        req.wake.append((ANSWER_TEXT.format(name=self._name(turn.profile), answer=text), False))
        if self.wake_delay <= 0 or req.facilitator_open:
            self._poke(turn.group)
        elif req.timer is None:  # answers arriving close together wake the idle facilitator once
            req.timer = asyncio.get_running_loop().call_later(self.wake_delay, self._poke_later, turn.group, req)

    def _poke_later(self, group: str, req: _Request) -> None:
        req.timer = None
        if self._requests.get(group) is req:
            try:
                self._poke(group)
            except Exception as exc:
                logger.warning("hermes-app: group wake-up failed (%s)", type(exc).__name__)

    def _poke(self, group: str) -> None:
        """Open the facilitator's next turn with everything waiting for it, unless its turn is still running (then
        it goes in once that turn ends) or execution turns are still out (members' answers wait for all of them)."""
        req = self._requests.get(group)
        if req is None or req.facilitator_open or not req.wake or group in self._closing:
            return
        if req.pending["execute"] and not any(owner for _, owner in req.wake):
            return
        g = self.store.get_group(group)
        if g is None or g["request_state"] == IDLE or g["request_id"] != req.request_id:
            req.wake.clear()
            return
        if g["facilitator_turns"] + 1 > MAX_FACILITATOR_TURNS:
            self._limit(group)
            return
        req.cancel_timer()
        chunks, intro = list(req.wake), req.intro
        req.wake.clear()
        req.intro = False
        label = intro or len(chunks) > 1  # the owner's words told apart from members' answers
        text = "\n\n".join(f"[내 메시지]\n{t}" if owner and label else t for t, owner in chunks)
        if intro:
            text = f"{self._intro(group, g)}\n\n{text}"
        self._set(group, facilitator_turns=g["facilitator_turns"] + 1)
        req.facilitator_open = True
        self._open_turn(_Turn(group, g["facilitator"], "facilitator", req.request_id, chunks=chunks, intro=intro),
                        text)

    def _intro(self, group: str, g: dict) -> str:
        title = (self.store.get_conversation(group) or {}).get("title") or ""
        lines = [f"[그룹 대화 \"{title}\" 안내]",
                 "너는 이 그룹의 진행자야. 내(사용자) 요청을 받아 멤버들과 나눠 진행해. 멤버끼리는 직접 넘기지 않고 너를 거쳐.",
                 "멤버:"]
        for m in g["members"]:
            desc = ((self._summaries.get(m) or {}).get("description") or "").strip()
            lines.append(f"- {m} ({self._name(m)})" + (f": {desc}" if desc else ""))
        lines += ["진행 원칙: 먼저 필요한 멤버 의견을 듣고, 실행 계획을 세우고, 결과를 모아 보고해. 판단이 필요하면 나에게 물어봐.",
                  "도구: group_ask(member, message) 멤버에게 묻기(바로 돌아오고, 답은 다음 턴에 \"<이름>의 답:\"으로 옴), "
                  "group_plan(assignments, note) 실행 계획(진행자는 담당 불가), group_finish(summary) 마무리 보고.",
                  f"한도: 요청당 멤버 턴 {MAX_MEMBER_TURNS}회, 진행자 턴 {MAX_FACILITATOR_TURNS}회."]
        if g["plan_confirm"]:
            lines.append("계획 확인: group_plan 뒤 내가 승인해야 실행돼. 승인 전에는 바꾸지 말고 의견만.")
        return "\n".join(lines)

    def _recent(self, group: str) -> str:
        """The latest owner and assistant lines of the group, newest last, within RECENT_MAX characters."""
        rows = [m for m in self.store.list_messages(group, limit=40)
                if m["role"] in ("user", "assistant") and m["status"] != "streaming" and m["content"].strip()]
        lines = []
        for m in rows[-RECENT_LINES:]:
            who = self._name(m["author_profile"]) if m.get("author_profile") else "나"
            body = " ".join(m["content"].split())
            lines.append(f"{who}: {body[:RECENT_LINE_MAX]}")
        out = "\n".join(lines)
        return out[-RECENT_MAX:] if out else "(없음)"

    # -- request state ------------------------------------------------------------------------------------------

    def _set(self, group: str, **fields) -> None:
        self.store.set_request(group, **fields)
        if "request_state" in fields:
            self.adapter.hub.publish({"type": "group.updated",
                                      "data": {"chat_id": group, "request_state": fields["request_state"]}})

    def _end_request(self, group: str) -> None:
        req = self._requests.pop(group, None)
        if req is not None:
            req.cancel_timer()
        for prompt in self.store.open_prompts(group):  # a plan card waiting for this request goes with it
            if prompt["kind"] == "group_plan":
                self.adapter._close_prompt(prompt["id"], "closed")
        try:
            self._set(group, request_state=IDLE)
        except KeyError:  # deleted meanwhile
            pass

    def _limit(self, group: str) -> None:
        self._drop_queued(group)  # nothing of this request runs after the limit line
        self._line(group, LIMIT_TEXT)
        self._end_request(group)

    def _line(self, group: str, text: str, *, role: str = "system", author: str | None = None,
              prompt_id: str | None = None) -> None:
        msg = self.store.add_message(group, role, text, author_profile=author, prompt_id=prompt_id)
        if msg is not None:
            self.adapter.hub.publish({"type": "message.created", "data": msg})

    # -- lane output (hub screen) -------------------------------------------------------------------------------

    def screen(self, event: dict) -> bool:
        """Hub screen: a lane's message and typing events never reach the app; they are copied into the group
        (``on_lane_output``) instead. Prompt and inbox events of a lane go out as they are (the card lives in the
        inbox). Never raises."""
        data = event.get("data")
        chat_id = data.get("chat_id") if isinstance(data, dict) else None
        if event.get("type") not in _LANE_EVENTS or not isinstance(chat_id, str) or LANE_SEP not in chat_id:
            return True
        try:
            where = self.store.group_of_lane(chat_id)
            if where is None:  # not a lane after all, or one deleted with its group
                conv = self.store.get_conversation(chat_id)
                return conv is not None and conv.get("kind") != "lane"
            if event["type"] in ("message.created", "message.updated"):
                self.on_lane_output(chat_id, data)
            elif event["type"] in ("typing", "typing.stopped"):
                self._lane_typing(where[0], event["type"])
        except Exception as exc:
            logger.warning("hermes-app: group lane event failed (%s)", type(exc).__name__)
        return False

    def on_lane_output(self, lane_id: str, msg: dict) -> None:
        """A lane row was stored or changed: its assistant replies and tool cards are copied into the group with the
        lane's profile as author (an edit edits the same copy); an approval or question card becomes a
        ``<name> 승인 대기`` line carrying the card's prompt id; a failed hand-off of the lane's input fails that turn.
        Dropped while the group is being deleted."""
        where = self.lane_of(lane_id)
        if where is None:
            return
        group, profile = where
        if group in self._closing:
            return
        role = msg.get("role")
        if role == "user":
            if msg.get("dispatch_state") == DISPATCH_PENDING and msg["id"] in self._turns:
                self._watch(msg["id"])  # the lane queue just claimed it for hand-off
            elif msg.get("dispatch_state") == DISPATCH_FAILED:
                turn = self._turns.pop(msg["id"], None)
                if turn is not None:
                    # dispatch_error is only ever set for a profile that is not served or routed (PROFILE_UNAVAILABLE)
                    self._settle(turn, failure=REASON_PROFILE if msg.get("dispatch_error") else REASON_HANDOFF)
            return
        if role == "system":
            if msg.get("prompt_id"):
                row, created = self.store.mirror_message(
                    group, msg, profile, content=APPROVAL_WAIT_TEXT.format(name=self._name(profile)), update=False)
                if created:
                    self.adapter.hub.publish({"type": "message.created", "data": row})
            return  # the lane's own notices (stop line, hand-off failure, status) are the runner's to say
        if role == "assistant" and _SESSION_LIMIT.match(msg.get("content") or ""):
            self._rejected.add(lane_id)  # core refused the turn: shown as a failure when it ends
            return
        if role not in ("assistant", "tool"):
            return
        row, created = self.store.mirror_message(group, msg, profile)
        if row is not None:
            self.adapter.hub.publish({"type": "message.created" if created else "message.updated", "data": row})

    def _lane_typing(self, group: str, kind: str) -> None:
        if group in self._closing:
            return
        if kind == "typing.stopped" and any(c.startswith(group + LANE_SEP) for c in self.adapter._turn_open):
            return  # another lane of the group (or this one, mid-turn) is still working
        self.adapter.hub.publish({"type": kind, "data": {"chat_id": group}})

    # -- stop, delete, restart ----------------------------------------------------------------------------------

    async def stop(self, group_chat_id: str, *, notice: bool = True) -> bool:
        """Stop every lane's turn, drop queued lane turns, waiting wake-ups and an open plan card, and end the request
        (``중단됨`` in the group). False when nothing was running."""
        g = self.store.get_group(group_chat_id)
        if g is None:
            return False
        active = g["request_state"] != IDLE
        req = self._requests.pop(group_chat_id, None)
        if req is not None:
            req.cancel_timer()
        for key in [k for k, t in self._turns.items() if t.group == group_chat_id]:
            del self._turns[key]
        lanes = self.store.lane_ids(group_chat_id)
        self._drop_queued(group_chat_id)
        for lane in lanes:
            self._rejected.discard(lane)
        for prompt in self.store.open_prompts(group_chat_id):  # the plan card
            self.adapter._close_prompt(prompt["id"], "closed")
        if active:
            self._set(group_chat_id, request_state=IDLE, plan_json=None, plan_approved=0)
        results = await asyncio.gather(*(self.adapter.stop_handed_off(lane) for lane in lanes),
                                       return_exceptions=True)
        for r in results:
            if isinstance(r, BaseException):
                logger.warning("hermes-app: stopping a group lane failed (%s)", type(r).__name__)
        stopped = any(r is True for r in results)
        if notice and (active or stopped):
            self._line(group_chat_id, STOPPED_TEXT)
        return active or stopped

    async def close(self, group_chat_id: str) -> None:
        """Before a group is deleted: stop it quietly; lane output arriving until ``closed`` is dropped."""
        self._closing.add(group_chat_id)
        await self.stop(group_chat_id, notice=False)

    def closed(self, group_chat_id: str) -> None:
        self._closing.discard(group_chat_id)
        self._introduced.pop(group_chat_id, None)

    def _drop_queued(self, group: str) -> None:
        for lane in self.store.lane_ids(group):
            self._cancel_queued(lane)

    def _cancel_queued(self, lane: str) -> None:
        while (queued := self.store.next_queued(lane)) is not None:
            self.store.cancel_queued(queued["id"])
            self._turns.pop(queued["id"], None)

    def recover(self) -> None:
        """At startup (restart sweeps): a request cut off while running or executing ends as ``중단됨`` (core cut
        its lane turns); one waiting for plan approval is kept, so approving it still executes. Lane turns queued
        before the restart are dropped (nothing tracks them any more)."""
        for g in self.store.groups_in_request():
            if g["request_state"] in (RUNNING, EXECUTING):
                self._set(g["chat_id"], request_state=IDLE)
                self._line(g["chat_id"], STOPPED_TEXT)
        for lane in self.store.lane_ids():
            self._cancel_queued(lane)

    def reset(self) -> None:
        """Disconnect: forget in-memory state (hand-off tasks are cancelled)."""
        for task in [*self._tasks, *self._watchdogs]:
            task.cancel()
        self._tasks.clear()
        self._watchdogs.clear()
        for req in self._requests.values():
            req.cancel_timer()
        self._turns.clear()
        self._requests.clear()
        self._rejected.clear()
