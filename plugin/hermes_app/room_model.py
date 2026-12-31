"""A hosted room's log as cards: pure functions, no I/O.

One question (one ``thread_id``) is one card. A ``RoomLog`` takes the room's events as they come; its ``cards`` puts
them together with what only the driver status knows (who is writing, approvals, uncertain work) and what only the
relay knows (its outbox, the lead pinned to each card), and returns every card oldest first."""
import hashlib
import re
from copy import copy
from dataclasses import dataclass, field, replace
from datetime import datetime
from typing import Any

from .push import plain_text

OPEN, SETTLED, BOUNDED, STOPPED, SUPERSEDED = "open", "settled", "bounded", "stopped", "superseded"
# Outbox rows (room_store): saved, being sent (or sent with the answer lost), accepted, refused, taken back.
QUEUED, SENDING, SENT, REFUSED, CANCELLED = "queued", "sending", "sent", "refused", "cancelled"
USER, CONCLUDE = "user", "conclude"
RELAY, MEMBERS = "relay", "members"  # who sees to a conclusion: the relay asks the lead, or the members call it
MAX_CONTINUES = 5  # core's default when the driver status does not name it
SLOW_S = 120
MIN_OPINIONS = 2  # distinct members a conclusion needs
LINE_MAX = 200
PREPARE_PREFIX = "prepare:"  # core's Retry row for a room whose members could not be woken
_SCHEDULED_ACTORS = ("cron:", "cron-notice:")
_USAGE_REASONS = ("provider_quota_limit", "provider_rate_limit")
_MENTION = re.compile(r"@([A-Za-z0-9][A-Za-z0-9._:-]*)")  # core's mention rule (hosted_room_discussion)
_ASK = re.compile(r"(?<!\S)@user(?=$|[\s,:])", re.IGNORECASE)
_FENCE = re.compile(r"^\s*(```|~~~)")
_INLINE_CODE = re.compile(r"(`+)[^`]+\1")
_SENTENCE_END = re.compile(r"[.!?。！？](?=\s|$)")


def server_event_id(client_event_id: str) -> str:
    """The id core gives a user event sent with ``client_event_id``."""
    return "user:" + hashlib.sha256(client_event_id.encode("utf-8")).hexdigest()


def iso(ts: Any) -> str | None:
    if not isinstance(ts, (int, float)) or isinstance(ts, bool):
        return None
    return datetime.fromtimestamp(ts).astimezone().isoformat(timespec="microseconds")


def first_sentence(text: str | None) -> str | None:
    """The first sentence of the first line with words, without Markdown marks."""
    for line in plain_text((text or "")[:4000]).splitlines():
        line = " ".join(line.split())
        if not line:
            continue
        end = _SENTENCE_END.search(line)
        line = line[:end.end()] if end else line
        return line if len(line) <= LINE_MAX else line[:LINE_MAX - 1].rstrip() + "…"
    return None


def find_ask(text: str) -> str | None:
    """What ``text`` asks the user: the words after an ``@user`` that starts a line or follows a space, outside code
    blocks, inline code and quotes. None when it asks nothing."""
    fence = None
    lines = text.splitlines()
    for i, line in enumerate(lines):
        mark = _FENCE.match(line)
        if mark:
            fence = None if fence == mark.group(1) else fence or mark.group(1)
            continue
        if fence or line.lstrip().startswith(">"):
            continue
        found = _ASK.search(_INLINE_CODE.sub(lambda m: "`" * len(m.group(0)), line))
        if found:
            words = line[found.end():].strip(" ,:\t")
            return words or next((rest.strip() for rest in lines[i + 1:] if rest.strip()), "") or line.strip()
    return None


def mentions(text: str, members: list[dict]) -> list[str]:
    """Member ids ``text`` addresses, in roster order; everyone for ``@all`` / ``@everyone``."""
    handles = {m.casefold() for m in _MENTION.findall(text or "")}
    if handles & {"all", "everyone"}:
        return [m["member_id"] for m in members]
    return [m["member_id"] for m in members if str(m.get("handle", "")).casefold() in handles]


@dataclass
class Discussion:
    """One user message and the replies it started."""
    event_id: str
    seq: int
    conclude: bool
    lead: str | None = None  # who a conclusion request asked
    request_id: int = 0  # the outbox row it was sent from
    scheduled: bool = False  # posted by a scheduled job: it wakes only the members it names
    status: str = OPEN
    end_seq: int | None = None
    reason: str | None = None
    continues: int = 0
    resumed_seq: int | None = None
    fenced: bool = False  # a stop, a newer message or a membership change: core refuses Continue
    stopped: bool = False  # a stop came after its message
    last_reply_seq: int = 0
    lead_messages: dict[str, dict] = field(default_factory=dict)  # round-0 replies of the lead, not settled yet
    conclusion: dict | None = None
    settled_messages: set[str] = field(default_factory=set)
    deferred: dict[str, str] = field(default_factory=dict)  # held turns: {task_id: member_id}. A newer message in the
    # thread makes core cancel what they still bring, so an older discussion's hold nothing up.


@dataclass
class Notice:
    """Something worth a push, once per ``key``."""
    kind: str  # conclusion | answer | ask | no_conclusion
    seq: int
    since: int | None  # the event that made it true: the first look at a room ignores what is older. None: never old
    member_id: str | None = None
    text: str | None = None
    reason: str | None = None
    request: str | None = None  # the refused conclusion request it is about

    @property
    def key(self) -> str:
        return f"log:{self.seq}" if self.request is None else f"refused:{self.request}"


@dataclass
class Card:
    card_id: str
    view: dict
    in_log: bool
    open: bool  # work is going on, or waits on the user: a reply has to wait
    in_flight: bool  # something was sent whose event is not in the log yet
    last_at: float
    question_id: str | None = None  # its latest discussion that is not a conclusion request
    stopped: bool = False  # that discussion was stopped
    auto: tuple[str, int] | None = None  # (discussion, the seq it ended at) that is due an automatic conclusion
    continue_id: str | None = None
    continue_error: str | None = None
    notices: list[Notice] = field(default_factory=list)
    digest: str | None = None  # of ``view``, once someone needed it


class _Thread:
    def __init__(self, card_id: str):
        self.card_id = card_id
        self.question: dict | None = None
        self.discussions: list[Discussion] = []
        self.opinions: list[dict] = []
        self.replies: list[dict] = []
        self.states: dict[str, dict] = {}
        self.lines: dict[str, str] = {}
        self.asks: list[dict] = []
        self.answered_seq = 0
        self.last_at = 0.0
        self.version = 0  # moves with every event that touches the thread

    def copy(self) -> "_Thread":
        """One that a card can be worked out on, leaving this one as the log has it."""
        other = copy(self)
        other.discussions = [replace(d) for d in self.discussions]
        other.opinions, other.states = list(self.opinions), {m: dict(s) for m, s in self.states.items()}
        return other

    @property
    def current(self) -> Discussion:
        return self.discussions[-1]

    def set_state(self, member_id: str, state: str, at: Any = None, failure: str | None = None) -> None:
        self.states[member_id] = {"state": state, "since": at, "failure": failure}

    def end(self, disc: Discussion, status: str, seq: int, reason: str | None = None) -> None:
        disc.status, disc.end_seq, disc.reason = status, seq, reason
        if disc is self.current:
            for state in self.states.values():
                if state["state"] in ("waiting", "concluding"):
                    state["state"] = CANCELLED


def roster_of(members: list[dict]) -> list[dict]:
    """What of the members the log's words depend on."""
    return [{"member_id": m["member_id"], "handle": m.get("handle")} for m in members]


class RoomLog:
    """A room's events, each replayed once, for one roster. Not reusable after ``feed`` raised."""

    def __init__(self, members: list[dict]):
        self.members = roster_of(members)
        self.last_seq = 0
        self.size = 0
        self.threads: dict[str, _Thread] = {}
        self.discussions: dict[str, tuple[_Thread, Discussion]] = {}  # by the user event that started each
        self.tasks: dict[str, str] = {}  # {task_id: thread_id}
        self.routing_tasks: set[str] = set()
        self._cards: dict[str, tuple[tuple, Card]] = {}  # the last card of each thread and what it was made from

    def feed(self, events: list[dict], outbox: list[dict]) -> None:
        """Take the events after the last one. ``outbox``: the room's rows, those of these events among them."""
        rows = {server_event_id(r["event_id"]): r for r in outbox} if any(
            e["kind"] == "message.user" for e in events) else {}
        for event in events:
            if event["seq"] > self.last_seq:
                self._add(event, rows)
                self.last_seq = event["seq"]
                self.size += 1

    def _add(self, event: dict, outbox: dict[str, dict]) -> None:
        kind, payload, seq, at = event["kind"], event.get("payload") or {}, event["seq"], event.get("created_at")
        if kind == "message.user":
            thread = self.threads.setdefault(str(payload.get("thread_id")), _Thread(str(payload.get("thread_id"))))
            thread.version += 1
            for disc in thread.discussions:
                disc.fenced = True
                if disc.status == OPEN:
                    disc.status, disc.end_seq = SUPERSEDED, seq
            row = outbox.get(event["event_id"])
            conclude = row is not None and row["kind"] == CONCLUDE
            disc = Discussion(event["event_id"], seq, conclude, row["lead_member_id"] if conclude else None,
                              row["id"] if conclude else 0)
            thread.discussions.append(disc)
            self.discussions[disc.event_id] = (thread, disc)
            thread.last_at = max(thread.last_at, at or 0)
            if conclude:
                thread.set_state(disc.lead, "concluding", at)
                return
            thread.answered_seq = seq
            text = str(payload.get("text") or "")
            addressed = mentions(text, self.members)
            disc.scheduled = str((event.get("actor") or {}).get("id") or "").startswith(_SCHEDULED_ACTORS)
            if row is not None:
                entry = {"text": row["text"], "at": iso(at), "to": row["to_member"], "client_id": row["client_id"]}
            else:
                entry = {"text": text, "at": iso(at), "to": addressed[0] if len(addressed) == 1 else None,
                         "client_id": None}
            if thread.question is None:
                thread.question = {k: entry[k] for k in ("text", "at", "client_id")}
            else:
                thread.replies.append(entry)
            for member_id in addressed or ([] if disc.scheduled else [m["member_id"] for m in self.members]):
                thread.set_state(member_id, "waiting")
            return
        if kind in ("room.stop_requested", "room.members_changed"):
            for thread, disc in self.discussions.values():
                thread.version += 1
                disc.fenced = True
                if kind == "room.stop_requested":
                    disc.stopped = True
                    if disc.status == OPEN:
                        thread.end(disc, STOPPED, seq, "stopped")
            return
        thread, disc = self.discussions.get(str(payload.get("discussion_event_id")), (None, None))
        if disc is None:
            return
        thread.version += 1
        thread.last_at = max(thread.last_at, at or 0)
        if kind == "room.activity":
            if disc.status == OPEN:
                thread.end(disc, BOUNDED if payload.get("status") == BOUNDED else SETTLED, seq,
                           payload.get("reason_code"))
            return
        if kind == "room.continued":
            disc.status, disc.end_seq, disc.reason, disc.resumed_seq = OPEN, None, None, seq
            disc.continues += 1
            return
        if kind in ("room.routed", "room.assignment"):
            if payload.get("task_id"):
                self.routing_tasks.add(payload["task_id"])
            chosen = payload.get("member_ids") or []
            if disc is thread.current and chosen:
                thread.states = {m: s for m, s in thread.states.items() if s["state"] != "waiting" or m in chosen}
            return
        member_id, task_id = str(payload.get("member_id")), str(payload.get("task_id"))
        self.tasks[task_id] = thread.card_id
        if task_id in self.routing_tasks:  # the lead only handed the message on
            return
        current = disc is thread.current
        if kind == "message.member":
            text = str(payload.get("text") or "")
            disc.last_reply_seq = seq
            words = find_ask(text)
            if words is not None:
                thread.asks.append({"seq": seq, "member_id": member_id, "text": words})
            if current:
                thread.set_state(member_id, "done", at)
            if disc.conclude and member_id == disc.lead and payload.get("round_index") == 0:
                disc.lead_messages[event["event_id"]] = {"seq": seq, "member_id": member_id, "text": text,
                                                         "at": iso(at)}
                return
            thread.lines[member_id] = first_sentence(text)
            to = [m for m in payload.get("recipient_member_ids") or mentions(text, self.members) if m != member_id]
            thread.opinions.append({"seq": seq, "member_id": member_id, "to": to, "text": text, "passed": False,
                                    "at": iso(at), "event_id": event["event_id"], "discussion": disc.event_id,
                                    "round": payload.get("round_index") or 0})
        elif kind == "turn.settled":
            disc.deferred.pop(task_id, None)
            if payload.get("passed"):
                spoke = any(o["member_id"] == member_id and not o["passed"] and o["discussion"] == disc.event_id
                            for o in thread.opinions)
                if current and not spoke:
                    thread.set_state(member_id, "passed", at)
                thread.opinions.append({"seq": seq, "member_id": member_id, "to": [], "text": None, "passed": True,
                                        "at": iso(at), "discussion": disc.event_id})
                return
            disc.settled_messages.add(payload.get("message_event_id"))
            if payload.get("message_event_id") in disc.lead_messages:
                disc.conclusion = {**disc.lead_messages[payload["message_event_id"]], "settled": seq}
        elif kind == "turn.failed":
            disc.deferred.pop(task_id, None)
            if current:
                usage = payload.get("reason_code") in _USAGE_REASONS
                thread.set_state(member_id, "failed", at, "usage_limit" if usage else "error")
        elif kind == "turn.cancelled":
            disc.deferred.pop(task_id, None)
            if current:
                thread.set_state(member_id, CANCELLED, at)
        elif kind == "turn.deferred":
            disc.deferred[task_id] = member_id
            if current:
                thread.set_state(member_id, "deferred", at)

    def cards(self, *, status: dict | None = None, status_seq: int = 0, leads: dict[str, str] | None = None,
              default_lead: str | None = None, modes: dict[str, str] | None = None, outbox: list[dict] = (),
              online: bool = True, now: float = 0.0) -> list[Card]:
        """``status``: the driver status read when the log was ``status_seq`` long; ``leads`` and ``modes``: the lead
        and RELAY or MEMBERS (default RELAY) pinned to each card; ``outbox``: this room's rows, oldest first;
        ``online``: something can be sent now. A card nothing changed for is the same object as last time."""
        status = status or {}
        activity = status.get("member_activity") or []
        max_continues = status.get("max_continues") or MAX_CONTINUES
        leads = leads or {}
        approvals, uncertain = self._pending(status, activity, leads, default_lead)
        rows_of: dict[str, list[dict]] = {}
        for row in outbox:
            if row["state"] in (QUEUED, REFUSED) or self._in_flight(row):
                rows_of.setdefault(row["card_id"], []).append(row)
        sending = any(r["state"] == SENDING for rows in rows_of.values() for r in rows)
        cards = []
        for card_id, thread in self.threads.items():
            rows = rows_of.pop(card_id, [])
            live = [a for a in activity if a.get("thread_id") == card_id]
            cur = thread.current
            made_from = {
                "rows": rows, "lead": leads.get(card_id) or default_lead,
                "by_members": (modes or {}).get(card_id) == MEMBERS, "approvals": approvals.get(card_id, []),
                "uncertain": uncertain.get(card_id, []), "activity": live, "max_continues": max_continues,
                "stopping": cur.status == STOPPED and (status_seq < cur.end_seq or bool(live) or bool(
                    (status.get("counts") or {}).get("stopping"))),
                "online": online or not rows, "sending": sending and bool(rows), "now": now if live else 0.0}
            known = self._cards.get(card_id)
            if known is None or known[0] != (thread.version, made_from):
                known = (thread.version, made_from), _card(thread.copy(), members=self.members, **made_from)
                self._cards[card_id] = known
            cards.append(known[1])
        for card_id, rows in rows_of.items():
            card = _new_card(card_id, rows, leads.get(card_id) or default_lead, online, sending, max_continues)
            if card is not None:
                cards.append(card)
        return cards

    def _in_flight(self, row: dict) -> bool:
        """A row that is, or may be, on its way: its event is not in the log yet."""
        return row["state"] in (SENDING, SENT) and server_event_id(row["event_id"]) not in self.discussions

    def _pending(self, status: dict, activity: list[dict], leads: dict[str, str],
                 default_lead: str | None) -> tuple[dict[str, list[dict]], dict[str, list[dict]]]:
        """Per card: its approvals, and the work only the owner can settle, one item per attempt with every action
        core offers for it. Core offers Retry for a held answer only, and nothing but Discard for a local attempt
        whose outcome is unknown. What an older discussion held has no Retry here: core would cancel the answer."""
        approvals: dict[str, list[dict]] = {}
        uncertain: dict[str, list[dict]] = {}
        attempts: dict[tuple, dict] = {}
        for action in status.get("pending_actions") or []:
            owner = _owner(action, self.threads, self.tasks, activity)
            if owner is None:
                continue
            if action.get("kind") == "approval":
                approvals.setdefault(owner, []).append(approval_view(action))
                continue
            if action.get("kind") not in ("retry", "discard"):
                continue
            member_id, kind = action.get("member_id"), "unknown"
            if str(action.get("task_id")).startswith(PREPARE_PREFIX):
                # Members that were never woken: Retry works the same way, under whoever is still waiting.
                kind = "prepare"
                member_id = next((m for m, s in self.threads[owner].states.items() if s["state"] == "waiting"),
                                 leads.get(owner) or default_lead)
            key = (member_id, action.get("task_id"), action.get("execution_generation"))
            if key not in attempts:
                attempts[key] = dict(zip(("member_id", "task_id", "execution_generation"), key), kind=kind, actions=[])
                uncertain.setdefault(owner, []).append(attempts[key])
            if action["kind"] not in attempts[key]["actions"]:
                attempts[key]["actions"].append(action["kind"])
            if action["kind"] == "retry" and kind != "prepare":
                attempts[key]["kind"] = "deferred"
        for owner, items in uncertain.items():
            older = self.threads[owner].discussions[:-1]
            for item in items:
                if item["kind"] == "deferred" and any(item["task_id"] in d.deferred for d in older):
                    item["actions"].remove("retry")
            uncertain[owner] = [item for item in items if item["actions"]]
        return approvals, uncertain


def _members_conclusion(thread: _Thread, disc: Discussion, lead: str | None) -> tuple[dict | None, bool]:
    """How the members themselves got to a conclusion in ``disc``: (the lead's last settled reply after a member called
    it, None while the discussion runs or without one; whether a call is still unanswered). The lead's round-0 reply
    answers the user, so it is no conclusion."""
    found, called = None, False
    for o in thread.opinions:
        if o["discussion"] != disc.event_id or o["passed"] or o["event_id"] not in disc.settled_messages:
            continue
        if o["member_id"] != lead:
            called = called or lead in o["to"]
        else:
            if o["round"] >= 1 and (called or found is not None):
                found = o
            called = False
    return (found if disc.status in (SETTLED, BOUNDED) else None), called


def _owner(action: dict, threads: dict[str, _Thread], tasks: dict[str, str], activity: list[dict]) -> str | None:
    """The thread a pending action belongs to: the one the log or the live work names, else the oldest open
    discussion (core runs one at a time), else the newest."""
    if action.get("task_id") in tasks:
        return tasks[action["task_id"]]
    live = next((a.get("thread_id") for a in activity if a.get("member_id") == action.get("member_id")), None)
    if live in threads:
        return live
    ordered = sorted(threads.values(), key=lambda t: t.current.seq)
    return next((t.card_id for t in ordered if t.current.status == OPEN), ordered[-1].card_id if ordered else None)


def approval_view(action: dict) -> dict:
    approval = action.get("approval") or {}
    return {"member_id": action.get("member_id"), "task_id": action.get("task_id"),
            "execution_generation": action.get("execution_generation"), "request_id": action.get("request_id"),
            "command": approval.get("command"), "description": approval.get("description")}


def pending_view(row: dict, *, online: bool, waits_turn: bool) -> dict:
    if row["state"] == REFUSED:
        state = REFUSED
    elif row["state"] == QUEUED and not online:
        state = "waiting_connection"
    elif row["state"] == QUEUED and waits_turn:
        state = "waiting_turn"
    else:
        state = "sending"
    return {"client_id": row["client_id"], "text": row["text"], "to": row["to_member"], "state": state,
            "cancellable": row["state"] in (QUEUED, REFUSED)}


def _new_card(card_id: str, rows: list[dict], lead: str | None, online: bool, sending: bool,
              max_continues: int) -> Card | None:
    """The card of a question that is not in the log yet."""
    first = next((r for r in rows if r["new_card"]), None)
    if first is None:
        return None
    refused = first["state"] == REFUSED
    view = {"card_id": card_id,
            "question": {"text": first["text"], "at": iso(first["created_at"]), "client_id": first["client_id"]},
            "state": "no_conclusion" if refused else "collecting", "reason": "no_opinions" if refused else None,
            "note": None, "lead_member_id": lead, "members": [], "opinions": [], "opinion_count": 0,
            "failed_count": 0, "conclusion": None, "provisional": None, "answer": None, "ask": None, "approval": None,
            "uncertain": [], "replies": [],
            "pending": [pending_view(r, online=online, waits_turn=sending or r is not first) for r in rows],
            "actions": {"conclude": False, "continue": False, "stop": False}, "continues_left": max_continues}
    return Card(card_id, view, in_log=False, open=True, in_flight=False, last_at=first["created_at"],
                continue_error="not_paused")


def _live_states(thread: _Thread, activity: list[dict], now: float) -> None:
    """What the driver says right now, over what the log says."""
    for row in activity:
        member_id = row.get("member_id")
        if thread.current.conclude and member_id == thread.current.lead:
            continue  # stays "concluding"
        if row.get("status") == "queued":
            thread.set_state(member_id, "waiting")
        else:
            progress = row.get("progress_at") or row.get("started_at")
            slow = progress is not None and now - progress > SLOW_S
            thread.set_state(member_id, "slow" if slow else "writing", row.get("started_at"))


def _card(thread: _Thread, *, members, rows, lead, by_members, approvals, uncertain, activity, stopping, online,
          sending, now, max_continues) -> Card:
    """``thread`` is the card's own copy; ``sending``: some row of the room is on its way."""
    cur = thread.current
    # A held answer that was retried after its discussion ended is work again.
    resumed = cur.status in (SETTLED, BOUNDED) and any(a.get("member_id") in cur.deferred.values() for a in activity)
    if cur.status == OPEN or stopping or resumed:
        _live_states(thread, activity, now)
    unanswered = False
    if by_members:
        for disc in thread.discussions:
            if disc.conclude:
                continue
            found, unanswered = _members_conclusion(thread, disc, lead)
            if found is not None:  # it holds once the discussion is over: until then the lead may be called again
                disc.conclusion = {**found, "settled": disc.end_seq}
                thread.opinions.remove(found)
    last = next((d for d in reversed(thread.discussions) if d.conclusion), None)
    concluded = last and last.conclusion
    conclusion = concluded and {k: concluded[k] for k in ("seq", "member_id", "text", "at")}
    spoken = [o for o in thread.opinions if not o["passed"]]
    provisional = None
    if by_members and conclusion is None:
        provisional = next(({k: o[k] for k in ("seq", "member_id", "text", "at")} for o in reversed(spoken)
                            if o["member_id"] == lead and o["round"] == 0
                            and any(o["event_id"] in d.settled_messages for d in thread.discussions)), None)
    fresh = [o for o in spoken if concluded is None or o["seq"] > concluded["seq"]]
    ask = next((a for a in reversed(thread.asks) if a["seq"] > thread.answered_seq), None)
    waiting_rows = [r for r in rows if r["kind"] == USER and r["state"] != REFUSED]
    requested = any(r["kind"] == CONCLUDE and r["state"] != REFUSED for r in rows)
    concluding = requested or (cur.conclude and (cur.status == OPEN or resumed) and cur.conclusion is None)
    unknown = any(a["kind"] != "deferred" for a in uncertain)  # a held answer holds nothing up
    is_open = cur.status == OPEN or stopping or resumed or bool(approvals) or unknown

    question = next((d for d in reversed(thread.discussions) if not d.conclude), cur)  # kept while it is concluded
    # A refusal is past once the members said more or the discussion went on.
    refused = next((r for r in reversed(rows) if r["kind"] == CONCLUDE and r["state"] == REFUSED
                    and r["discussion_id"] == question.event_id and r["id"] > cur.request_id
                    and r["after_seq"] >= max(question.resumed_seq or 0, question.last_reply_seq)), None)
    # The card tells how its latest discussion ended; an older conclusion only stays to be read. The relay asks for a
    # conclusion over everything said since the last one, the members make theirs within one discussion. What was still
    # said to the last conclusion belongs to it.
    own = [o for o in spoken if o["discussion"] == cur.event_id]
    ready = {o["member_id"] for o in (own if by_members else fresh) if last is None or o["discussion"] != last.event_id}
    lead_held = cur.lead in cur.deferred.values()
    reason = answer = None
    can_conclude = bool(fresh)
    if approvals:
        state = "approval"
    elif unknown:
        state = "uncertain"
    elif stopping:
        state = "stopping"
    elif ask is not None:
        state = "question"
    elif concluding:
        state = "concluding"
    elif (cur.status == OPEN or resumed) and cur.conclusion is None:
        state = "collecting"
    elif refused:
        state, reason = "no_conclusion", "conclude_failed"
    elif cur.conclusion is not None:
        state = "conclusion"
    elif cur.status in (STOPPED, BOUNDED) and not (cur.conclude and cur.status == BOUNDED):
        state, reason = "no_conclusion", cur.reason
    elif cur.conclude:
        state, reason = "no_conclusion", "deferred" if lead_held else "lead_failed"
    elif len(ready) >= MIN_OPINIONS:
        state = "no_conclusion"
        reason = ("deferred" if cur.deferred else "lead_failed" if unanswered else
                  "stopped" if cur.stopped and not by_members else "not_called")
    elif own:
        state, can_conclude = "answer", False
        answer = {k: own[-1][k] for k in ("seq", "member_id", "text", "at")}
    elif cur.deferred:
        state, reason, can_conclude = "no_conclusion", "deferred", False
    else:
        state, reason = "no_conclusion", "no_opinions"

    paused = cur.status == BOUNDED and not cur.conclude
    left = max(0, max_continues - cur.continues)
    if paused:
        continue_error = ("superseded" if cur.fenced or waiting_rows or requested else
                          "used_up" if left == 0 else None)
    else:
        continue_error = "superseded" if any(d.status == BOUNDED for d in thread.discussions[:-1]) else "not_paused"
    settled = cur.status == SETTLED and not cur.conclude
    note = "no_more_opinions" if (question.status == SETTLED and question.resumed_seq is not None
                                  and question.last_reply_seq < question.resumed_seq) else None
    auto = None
    if (settled and not by_members and not cur.stopped and not is_open and not cur.deferred and not refused
            and not waiting_rows and not requested and len(ready) >= MIN_OPINIONS):
        auto = (cur.event_id, cur.end_seq)

    order = [m["member_id"] for m in members]
    states = sorted(thread.states.items(), key=lambda kv: order.index(kv[0]) if kv[0] in order else len(order))
    view = {
        "card_id": thread.card_id, "question": thread.question, "state": state, "reason": reason, "note": note,
        "lead_member_id": lead,
        "members": [{"member_id": m, "state": s["state"], "line": thread.lines.get(m), "since": iso(s["since"]),
                     "failure": s["failure"]} for m, s in states],
        "opinions": [{k: o[k] for k in ("seq", "member_id", "to", "text", "passed", "at")} for o in thread.opinions],
        "opinion_count": len(spoken), "failed_count": sum(s["state"] == "failed" for _, s in states),
        "conclusion": conclusion, "provisional": provisional, "answer": answer, "ask": ask,
        "approval": approvals[0] if approvals else None,
        "uncertain": uncertain, "replies": list(thread.replies),
        "pending": [pending_view(r, online=online,
                                 waits_turn=sending or is_open or concluding or r not in waiting_rows[:1])
                    for r in rows if r["kind"] == USER],
        "actions": {"conclude": not is_open and not concluding and not waiting_rows and can_conclude,
                    "continue": continue_error is None, "stop": is_open and not stopping},
        "continues_left": left}

    notices = []
    if cur.conclusion is not None:
        notices.append(Notice("conclusion", cur.conclusion["seq"], cur.conclusion["settled"],
                              cur.conclusion["member_id"], cur.conclusion["text"]))
    if ask is not None:
        notices.append(Notice("ask", ask["seq"], ask["seq"], ask["member_id"], ask["text"]))
    if state == "answer":
        notices.append(Notice("answer", answer["seq"], cur.end_seq, answer["member_id"], answer["text"]))
    if state == "no_conclusion" and refused:
        notices.append(Notice("no_conclusion", cur.end_seq, None, reason=reason, request=refused["client_id"]))
    elif state == "no_conclusion" and auto is None and not waiting_rows and not cur.scheduled and not cur.stopped:
        notices.append(Notice("no_conclusion", cur.end_seq, cur.end_seq, reason=reason))
    return Card(thread.card_id, view, in_log=True, open=is_open,
                in_flight=any(r["state"] in (SENDING, SENT) for r in rows),
                last_at=thread.last_at, question_id=question.event_id, stopped=question.stopped, auto=auto,
                continue_id=cur.event_id, continue_error=continue_error, notices=notices)


# -- the room itself ---------------------------------------------------------------------------------------------


def lead_of(room: dict, lead: str | None) -> str | None:
    """The stored lead while seated, else the first member."""
    ids = [m["member_id"] for m in room.get("members") or []]
    return lead if lead in ids else (ids[0] if ids else None)


def room_view(room: dict, *, lead: str | None, can_edit: bool, conclusion_by: str = RELAY,
              last_at: float = 0.0) -> dict:
    lead = lead_of(room, lead)
    members = []
    for m in room.get("members") or []:
        remote = (m.get("target") or {}).get("kind") == "peer"
        members.append({"member_id": m["member_id"], "profile": None if remote else m.get("profile"),
                        "handle": m.get("handle"), "name": m.get("display_name") or m.get("handle"),
                        "is_lead": m["member_id"] == lead, "remote": remote})
    return {"room_id": room["room_id"], "name": room.get("name"), "members": members, "lead_member_id": lead,
            "conclusion_by": conclusion_by, "can_edit": can_edit, "created_at": iso(room.get("created_at")),
            "updated_at": iso(max(room.get("updated_at") or 0, last_at))}


def status_view(cards: list[Card]) -> dict:
    """The one card a room list shows: an approval or uncertain work first, else the card that moved last."""
    if not cards:
        return {"state": "idle", "text": None, "member_id": None, "reason": None, "card_id": None}
    rank = {"approval": 2, "uncertain": 1}
    card = max(cards, key=lambda c: (rank.get(c.view["state"], 0), c.last_at)).view
    shown = card[card["state"]] if card["state"] in ("conclusion", "answer") else None
    asker = card["ask"] if card["state"] == "question" else card["approval"] if card["state"] == "approval" else None
    return {"state": card["state"], "text": first_sentence(shown["text"]) if shown else None,
            "member_id": asker["member_id"] if asker else None, "reason": card["reason"], "card_id": card["card_id"]}
