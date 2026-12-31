"""The relay between Hermes' hosted rooms and the app: it keeps a copy of every room's log, sends what the owner wrote,
asks the lead for a conclusion, and decides what to announce.

Everything to be sent is saved first with its final id and payload (``room_outbox``) and re-sent unchanged until the
gateway answers, so a crash or a lost answer never posts twice. The gateway, the clock and the sleep are injected."""
import asyncio
import hashlib
import json
import logging
import time
import uuid
from collections import OrderedDict
from contextlib import asynccontextmanager
from datetime import datetime
from typing import Any, Awaitable, Callable

from . import room_model as model
from .room_gateway import GatewayError, GatewayOffline, GatewayTimeout, GatewayUnsupported, RpcError
from .room_model import CONCLUDE, MEMBERS, QUEUED, RELAY, REFUSED, SENDING, SENT, USER, Card, Notice
from .room_store import ALL_DEVICES, RoomStore

logger = logging.getLogger(__name__)

MAX_MEMBERS, MIN_MEMBERS = 6, 2
NAME_MAX = 80
CLIENT_ID_MAX = 128
TEXT_MAX_BYTES = 60 * 1024  # core takes 64 KiB, a mention included
LOG_LIMIT = 500
SYNC_ROUNDS = 5  # re-reads while the log keeps growing under us; the next change event continues
START_DELAY_S = 2.0  # the gateway starts its adapters before it takes clients
BACKOFF_MIN_S, BACKOFF_MAX_S = 1.0, 60.0
UNSUPPORTED_RETRY_S = 300.0
SETTLE_S = 5.0  # core reports changes from its watcher's first look on, which comes just after we connect
RECHECK_S = 300.0
TICK_S = 30.0
EVENTS_KEPT = 60_000  # across the rooms' logs in memory: the largest room core allows (50,000) and some more
RESEND_MAX_S = 60.0
VIEWING_S = 60.0
OFFLINE, UNSUPPORTED = "offline", "unsupported"
PROFILES_ENV = "HERMES_APP_ROOM_PROFILES"  # comma-separated: the profiles the app may put into a room
RESERVED_HANDLES = ("user", "all", "everyone")
NO_DRIVER = "runtime_coordination_required"  # core's refusal while the part that runs rooms is not up

CONCLUDE_TEXT = ("@{handle} 지금까지 나온 의견으로 결론을 써 주세요. 첫 문장에 결론만 짧게 쓰고, 남은 반대가 있으면 이어서 써 주세요. "
                 "다른 참여자는 부르지 마세요.")
ROOM_NOTES = ("사용자에게 물을 것이 있으면 줄 맨 앞에 \"@user \"를 쓰고 이어서 질문을 한 문장으로 쓴다. 답이 없어도 토론을 이어 갈 수 "
              "있으면 계속한다. 묻는 것이 아니면 @user를 쓰지 않는다.")
NO_CONCLUSION_TEXT = {"max_rounds": "토론 한도 도달", "max_messages": "토론 한도 도달", "no_opinions": "의견 없음",
                      "lead_failed": "대장 응답 실패", "not_called": "대장 호출 없음",
                      "deferred": "보류된 답 있음", "conclude_failed": "결론 요청 실패"}


class RoomError(Exception):
    """A request the relay turns down: the HTTP status and the ``error`` word."""

    def __init__(self, status: int, error: str):
        super().__init__(error)
        self.status, self.error = status, error


def profile_list(value: Any) -> list[str]:
    """The names in a ``PROFILES_ENV`` value, in its order, each once."""
    return list(dict.fromkeys(name for part in str(value or "").split(",") if (name := part.strip())))


def _digest(*parts: Any) -> str:
    return hashlib.sha256(json.dumps(parts, ensure_ascii=False, sort_keys=True).encode("utf-8")).hexdigest()


def conclusion_event_id(discussion_id: str, attempt: int = 0) -> str:
    """The same for the same discussion and attempt, so a request can only ever be stored once."""
    event_id = f"conclude:{discussion_id}" + (f":{attempt}" if attempt else "")
    return event_id if len(event_id) <= CLIENT_ID_MAX else f"conclude:{_digest(event_id)}"


def _need(condition: Any, error: str, status: int = 400) -> None:
    if not condition:
        raise RoomError(status, error)


def _is_text(value: Any, limit: int) -> bool:
    return isinstance(value, str) and 1 <= len(value.strip()) and len(value) <= limit


async def _no_names() -> dict[str, str]:
    return {}


class RoomRelay:
    def __init__(self, store: RoomStore, gateway: Callable[[], Any], publish: Callable[[dict], None], *,
                 host_gateway: Callable[[], Any], allowed: Callable[[], list[str]] = lambda: [],
                 notify: Callable[..., asyncio.Task | None] = lambda *a, **k: None,
                 profile_names: Callable[[], Awaitable[dict[str, str]]] = _no_names,
                 excluded: Callable[[], str | None] = lambda: None,
                 clock: Callable[[], float] = time.time, sleep: Callable[[float], Awaitable] = asyncio.sleep):
        """``gateway()`` makes one unopened connection (``RoomGateway``); ``host_gateway()`` one that reaches every
        profile (``HostGateway``), used only while seating members; ``allowed()`` names the profiles the owner lets
        into rooms (none: no such connection is ever made); ``notify(title, body, room_id=, card_id=,
        claim=)`` sends a push; ``profile_names()`` gives {profile: display name}; ``excluded()`` names the profile
        that never joins a room (the secret one)."""
        self.store = store
        self._new_gateway = gateway
        self._new_host_gateway = host_gateway
        self._allowed = allowed
        self._publish = publish
        self._notify = notify
        self._profile_names = profile_names
        self._excluded = excluded
        self._clock = clock
        self._sleep = sleep
        self._gateway: Any = None
        self.available = False
        self.reason: str | None = OFFLINE
        self._capabilities: dict = {}
        self._logs: OrderedDict[str, model.RoomLog] = OrderedDict()  # the last used at the end
        self._locks: dict[str, asyncio.Lock] = {}
        self._dirty: set[str] = set()
        self._dirty_all = False
        self._retry_at: dict[str, float] = {}  # rooms that could not be read
        self._recheck_at = self._driver_at = 0.0
        self._wake = asyncio.Event()
        self._flushers: dict[str, asyncio.Task] = {}
        self._published: dict[str, str] = {}
        self._status_sent: tuple | None = None
        self._viewing: dict[str, float] = {}
        self._announcing: dict[tuple[str, str], asyncio.Task] = {}
        self._task: asyncio.Task | None = None

    # -- lifecycle ------------------------------------------------------------------------------------------------

    def start(self) -> None:
        if self._task is None or self._task.done():
            self._task = asyncio.get_running_loop().create_task(self._run())

    async def stop(self) -> None:
        task, self._task = self._task, None
        pending = [t for t in (task, *self._announcing.values()) if t is not None]
        for t in pending:
            t.cancel()
        await asyncio.gather(*pending, return_exceptions=True)

    async def _run(self) -> None:
        await self._sleep(START_DELAY_S)
        delay = BACKOFF_MIN_S
        while True:
            gateway = self._new_gateway()
            reason, was_up = OFFLINE, False
            try:
                await self.session(gateway)
            except GatewayUnsupported:
                reason = UNSUPPORTED
            except GatewayError as exc:
                logger.info("hermes-app: rooms offline (%s)", type(exc).__name__)
            except Exception as exc:  # type only: messages can carry addresses or room text
                logger.warning("hermes-app: room relay failed (%s)", type(exc).__name__)
            finally:
                was_up = self.available
                await self._disconnected(gateway, reason)
            delay = BACKOFF_MIN_S if was_up else delay
            await self._sleep(UNSUPPORTED_RETRY_S if reason == UNSUPPORTED else delay)
            delay = min(delay * 2, BACKOFF_MAX_S)

    async def _disconnected(self, gateway: Any, reason: str) -> None:
        self._gateway, self.available, self.reason = None, False, reason
        flushers = list(self._flushers.values())
        self._flushers.clear()
        for task in flushers:  # a row cut off mid-send stays "sending" and goes out again, unchanged
            task.cancel()
        await asyncio.gather(*flushers, return_exceptions=True)
        await gateway.close()
        self._publish_status()
        self._publish_rooms()

    async def session(self, gateway: Any) -> None:
        """One connection from start to end; returns only by raising."""
        await gateway.open(self._changed)
        self._gateway = gateway
        while True:
            try:
                await self.catch_up()
                break
            except GatewayTimeout:
                logger.info("hermes-app: rooms not read in time")
                await self._sleep(TICK_S)
        self.available, self.reason = True, None
        self._publish_status()
        self._publish_rooms()  # what waited for the connection waits for something else now
        self._kick_all()
        self._recheck_at = self._clock() + SETTLE_S
        closed = asyncio.create_task(gateway.wait_closed())
        try:
            while True:
                wake = asyncio.create_task(self._wake.wait())
                try:
                    await asyncio.wait({wake, closed}, return_when=asyncio.FIRST_COMPLETED,
                                       timeout=max(0.0, min(TICK_S, self._recheck_at - self._clock())))
                finally:
                    wake.cancel()
                if closed.done():
                    raise GatewayOffline("closed")
                self._wake.clear()
                try:
                    await self._look()
                except (GatewayTimeout, RpcError) as exc:  # the connection is fine: everything again a little later
                    logger.info("hermes-app: rooms not read (%s)", type(exc).__name__)
                    self._recheck_at = self._clock() + TICK_S
        finally:
            closed.cancel()

    async def _look(self) -> None:
        """One round of the session: read what changed or is due."""
        now = self._clock()
        if self._dirty_all or now >= self._recheck_at:
            await self.catch_up()
            self._publish_status()
            self._recheck_at = self._clock() + RECHECK_S
        elif not self._driver and now >= self._driver_at:
            await self._ask_capabilities()
            if self._driver:
                self._publish_status()
                self._dirty.update(self.store.room_ids())
        dirty = self._dirty | {room_id for room_id, at in self._retry_at.items() if at <= now}
        self._dirty = set()
        if dirty - set(self.store.room_ids()):  # a room this relay has not seen
            await self._refresh_list()
            dirty &= set(self.store.room_ids())
        for room_id in dirty:
            await self._sync_alone(room_id)
        for room_id in self.store.room_ids():  # a member turns "slow" without any event
            if self._active(room_id):
                self._publish_room(room_id)
        self._kick_all()

    def _active(self, room_id: str) -> bool:
        try:
            return bool(((self.store.get_room(room_id) or {}).get("status") or {}).get("member_activity"))
        except Exception:  # logged where the room is read or shown
            return False

    def _changed(self, room_ids: list[str] | None) -> None:
        if room_ids is None:
            self._dirty_all = True
        else:
            self._dirty.update(room_ids)
        self._wake.set()

    # -- reading --------------------------------------------------------------------------------------------------

    async def catch_up(self) -> None:
        """What the gateway can do, which rooms there are, and every room's log and state."""
        self._dirty_all = False
        await self._ask_capabilities()
        await self._refresh_list()
        self._dirty.clear()  # every room is read below; what changes from here on counts again
        for room_id in self.store.room_ids():
            await self._sync_alone(room_id)

    async def _ask_capabilities(self) -> None:
        self._driver_at = self._clock() + TICK_S
        try:
            self._capabilities = await self._connected().call("groups.capabilities")
        except RpcError as exc:
            raise GatewayUnsupported("groups") if exc.code == -32601 or exc.reason == "unknown_method" else exc

    @property
    def _driver(self) -> bool:
        """Something runs the rooms: messages are taken. Without it the logs can still be read."""
        return bool(self._capabilities.get("driver"))

    async def _list(self) -> dict[str, dict]:
        rooms, offset = {}, 0
        while offset is not None:
            page = await self._gateway.call("groups.list", limit=LOG_LIMIT, offset=offset)
            rooms.update({r["room_id"]: r for r in page.get("rooms") or []})
            offset = page.get("next_offset")
        return rooms

    async def _refresh_list(self) -> None:
        known = self.store.room_ids()  # one made while the list is read is not in it
        listed = await self._list()
        if not listed:  # nothing more to read
            self._note_read()
        for room_id in known:
            if room_id not in listed:
                self._forget(room_id)
        for room_id, room in listed.items():
            if self.store.get_room(room_id) is None:
                self.store.add_room(room)
                self._dirty.add(room_id)

    async def _sync_alone(self, room_id: str) -> None:
        """``_sync_or_drop`` whose failure stays with this room: only a lost connection goes further."""
        self._retry_at.pop(room_id, None)
        try:
            await self._sync_or_drop(room_id)
        except (GatewayOffline, GatewayUnsupported):
            raise
        except Exception as exc:  # type only: messages can carry room text
            logger.warning("hermes-app: a room could not be brought up to date (%s)", type(exc).__name__)
            self._retry_at[room_id] = self._clock() + TICK_S

    async def _sync_or_drop(self, room_id: str) -> None:
        try:
            await self.sync_room(room_id)
        except RpcError as exc:  # core answers for a deleted room like for any bad request: ask the list
            logger.info("hermes-app: a room could not be read (%s)", type(exc).__name__)
            await self._refresh_list()
            if self.store.get_room(room_id) is not None:  # still there: a passing trouble
                self._retry_at[room_id] = self._clock() + TICK_S

    async def sync_room(self, room_id: str) -> None:
        """Read the room's log to its end and its state, then act on what is new."""
        async with self._locks.setdefault(room_id, asyncio.Lock()):
            gateway = self._connected()
            for _ in range(SYNC_ROUNDS):
                await self._read_log(gateway, room_id)
                result = await gateway.call("groups.state", room_id=room_id)
                record = self.store.get_room(room_id)
                if record is None:  # deleted meanwhile
                    return
                latest = result["room"].get("latest_seq") or 0
                self.store.save_state(room_id, result["room"], result.get("driver_status"), latest)
                if latest <= record["cursor"]:
                    break
            self._note_read()
            self._digested(room_id)

    async def _read_log(self, gateway: Any, room_id: str) -> None:
        while (record := self.store.get_room(room_id)) is not None:
            try:
                page = await gateway.call("groups.log", room_id=room_id, since_seq=record["cursor"], limit=LOG_LIMIT)
            except RpcError:
                latest = (await gateway.call("groups.state", room_id=room_id))["room"].get("latest_seq") or 0
                if latest >= record["cursor"]:
                    raise
                self.store.reset_log(room_id)
                for key in [k for k in self._announcing if k[0] == room_id and k[1].startswith("log:")]:
                    self._announcing.pop(key).cancel()  # it would claim a place that another event takes now
                self._logs.pop(room_id, None)
                continue
            events = page.get("events") or []
            kept = self.store.commit_events(room_id, events)
            if room_id in self._logs:
                self._feed(room_id, kept)
            if not page.get("has_more"):
                return
            if not events:
                raise GatewayError("log page without events")  # this room's trouble, not the connection's

    def _digested(self, room_id: str) -> None:
        """After a full read: settle the outbox, ask for a conclusion when one is due, announce, tell the app. No
        await in here, so nothing the owner does can fall between the decision and its saving."""
        record = self.store.get_room(room_id)
        log = self._log(room_id, record)
        found = [r["id"] for r in self.store.unseen(room_id) if model.server_event_id(r["event_id"]) in log.discussions]
        if found:
            self.store.mark_seen(room_id, found)
        lead = model.lead_of(record["room"], record["lead_member_id"])
        pinned = self.store.pins(room_id)
        new = [card_id for card_id in log.threads if card_id not in pinned]
        if new and lead is not None:
            self.store.pin_cards(room_id, new, lead)
        cards = self.cards(room_id)
        if record["baseline_seq"] is None:
            self.store.set_baseline(room_id, [self._approval_key(a) for a in self._approvals(record)])
            record = self.store.get_room(room_id)
        due = [c for c in cards if c.auto is not None and c.auto[1] > record["baseline_seq"]]
        for card in due:
            self._request_conclusion(room_id, card, automatic=True)
        if due:
            cards = self.cards(room_id)
        self._announce(record, cards)
        self._publish_room(room_id, cards)
        self._kick(room_id)

    def _log(self, room_id: str, record: dict) -> model.RoomLog:
        """The room's log in memory, read from the database when it is not there or the roster is another one."""
        log = self._logs.get(room_id)
        if log is None or log.members != model.roster_of(record["room"]["members"]):
            self._logs[room_id] = model.RoomLog(record["room"]["members"])
            self._feed(room_id, self.store.events(room_id))
        self._logs.move_to_end(room_id)
        while len(self._logs) > 1 and sum(kept.size for kept in self._logs.values()) > EVENTS_KEPT:
            self._logs.popitem(last=False)
        return self._logs[room_id]

    def _feed(self, room_id: str, events: list[dict]) -> None:
        try:
            self._logs[room_id].feed(events, self.store.outbox(room_id))
        except Exception:
            del self._logs[room_id]  # half taken in: from the start next time
            raise

    def cards(self, room_id: str) -> list[Card]:
        record = self.store.get_room(room_id)
        pins = self.store.pins(room_id)
        seated = {m["member_id"] for m in record["room"].get("members") or []}
        leads = {c: p["lead_member_id"] for c, p in pins.items() if p["lead_member_id"] in seated}  # not who left
        # Without a connection "slow" is measured at the last read: silence since then says nothing about a member.
        now = self._clock() if self.available else self._synced_ts() or self._clock()
        return self._log(room_id, record).cards(
            status=record["status"], status_seq=record["status_seq"], leads=leads,
            modes={c: p["conclusion_by"] for c, p in pins.items()},
            default_lead=model.lead_of(record["room"], record["lead_member_id"]), outbox=self.store.unseen(room_id),
            online=self.available and self._driver, now=now)

    def _card(self, room_id: str, card_id: str) -> Card:
        self._known(room_id)
        card = next((c for c in self.cards(room_id) if c.card_id == card_id), None)
        _need(card is not None, "not found", 404)
        return card

    # -- sending --------------------------------------------------------------------------------------------------

    def _request_conclusion(self, room_id: str, card: Card, *, automatic: bool) -> None:
        """Save a request to the card's lead. The automatic one takes the discussion's own id, or the next free one
        after refused requests (it is only due again once there is a newer opinion), so a second is a no-op."""
        record = self.store.get_room(room_id)
        members = {m["member_id"]: m for m in record["room"].get("members") or []}
        lead = card.view["lead_member_id"]
        text = CONCLUDE_TEXT.format(handle=members[lead]["handle"])
        attempt = 0 if automatic else 1
        while True:
            event_id = conclusion_event_id(card.question_id, attempt)
            row = self.store.add_outbox(
                room_id, event_id, CONCLUDE, card.card_id, text=text, event_id=event_id,
                payload={"thread_id": card.card_id, "text": text}, created_at=self._clock(), lead_member_id=lead,
                discussion_id=card.question_id, automatic=automatic)
            if row is not None or (automatic and self.store.get_outbox(room_id, event_id)["state"] != REFUSED):
                return
            attempt += 1

    def next_row(self, room_id: str) -> dict | None:
        """The row to send now: one already started first, then the oldest whose turn has come. A reply waits for its
        card's discussion to end; a new question waits for nothing."""
        rows = self.store.unseen(room_id)
        started = next((r for r in rows if r["state"] == SENDING), None)
        if started is not None or not any(r["state"] == QUEUED for r in rows):
            return started
        cards = {c.card_id: c for c in self.cards(room_id)}
        for row in rows:
            if row["state"] != QUEUED:
                continue
            if row["new_card"]:
                return row
            card = cards.get(row["card_id"])
            if card is None or not card.in_log or card.open or card.in_flight:
                continue
            if row["kind"] == CONCLUDE and (card.question_id != row["discussion_id"]
                                            or (row["automatic"] and card.stopped)):
                self.store.drop_requests(room_id, row["card_id"])  # the discussion moved on without it
                continue
            return row
        return None

    async def flush(self, room_id: str) -> None:
        """Send this room's rows one at a time, each with the id and payload it was saved with."""
        refusals = 0
        while self._driver and (row := self.next_row(room_id)) is not None:
            if row["state"] == QUEUED and not self.store.claim(row["id"]):
                continue  # taken back just now
            self._publish_room(room_id)
            try:
                await self._connected().call("groups.send", room_id=room_id, event_id=row["event_id"],
                                             payload=row["payload"])
            except RpcError as exc:
                if exc.reason == NO_DRIVER:  # for now: ``_look`` asks when there is one again
                    self._capabilities = {**self._capabilities, "driver": False}
                    self._driver_at = self._clock() + TICK_S
                    if row["state"] == QUEUED:  # else an earlier try may have been stored
                        self.store.release(row["id"])
                    self._publish_status()
                    self._publish_rooms()
                    return
                if exc.admitted is False:
                    self.store.finish(row["id"], REFUSED)
                    if row["new_card"]:  # no card will come: what waited behind the question goes nowhere either
                        for reply in self.store.unseen(room_id):
                            if reply["card_id"] == row["card_id"]:
                                self.store.finish(reply["id"], REFUSED)
                    refusals = 0
                    self._publish_room(room_id)
                    continue
                # Nothing says whether it was stored: the log may show it, else the same row goes again later.
                await self._sync_or_drop(room_id)
                if (self.store.get_outbox(room_id, row["client_id"]) or {}).get("state") == SENDING:
                    refusals += 1
                    await self._sleep(min(RESEND_MAX_S, 5.0 * 2 ** (refusals - 1)))
                continue
            refusals = 0
            self.store.finish(row["id"], SENT)
            await self._sync_or_drop(room_id)  # shows the discussion it started before the next row is chosen

    def _kick(self, room_id: str) -> None:
        """Have ``flush`` run for a room (one at a time) while connected."""
        task = self._flushers.get(room_id)
        if not self.available or (task is not None and not task.done()):
            return
        self._flushers[room_id] = asyncio.get_running_loop().create_task(self._flush_quietly(room_id))

    def _kick_all(self) -> None:
        for room_id in self.store.rooms_to_send():
            self._kick(room_id)

    async def _flush_quietly(self, room_id: str) -> None:
        try:
            await self.flush(room_id)
        except GatewayError:  # the row stays "sending": the next connection or tick sends it again
            self._retry_at[room_id] = self._clock() + TICK_S
        except Exception as exc:
            logger.warning("hermes-app: room send failed (%s)", type(exc).__name__)

    # -- telling the app --------------------------------------------------------------------------------------------

    def _publish_room(self, room_id: str, cards: list[Card] | None = None) -> None:
        """``room.updated`` when anything the app would read of this room changed. ``cards``: as they are now, when
        the caller has them."""
        try:
            if room_id not in self.store.room_ids():
                return
            cards = self.cards(room_id) if cards is None else cards
            summary = self._summary(room_id, cards)
        except Exception as exc:
            logger.warning("hermes-app: a room could not be shown (%s)", type(exc).__name__)
            return
        for card in cards:
            card.digest = card.digest or _digest(card.view)
        digest = _digest(summary, [c.digest for c in cards])
        if self._published.get(room_id) != digest:
            self._published[room_id] = digest
            self._publish({"type": "room.updated", "data": summary})

    def _publish_rooms(self) -> None:
        for room_id in self.store.room_ids():
            self._publish_room(room_id)

    def _forget(self, room_id: str) -> None:
        if self.store.delete_room(room_id):
            self._publish({"type": "room.deleted", "data": {"room_id": room_id}})
        for cache in (self._logs, self._published, self._viewing, self._retry_at):
            cache.pop(room_id, None)

    def _publish_status(self) -> None:
        state = (self.available, self.reason, self.can_create)
        if state != self._status_sent:
            self._status_sent = state
            self._publish({"type": "rooms.status", "data": {
                "available": self.available, "reason": self.reason, "synced_at": self.synced_at,
                "can_create": self.can_create}})

    # -- notifications ----------------------------------------------------------------------------------------------

    @staticmethod
    def _approvals(record: dict) -> list[dict]:
        return [a for a in (record["status"] or {}).get("pending_actions") or [] if a.get("kind") == "approval"]

    @staticmethod
    def _approval_key(action: dict) -> str:
        return "approval:" + ":".join(str(action.get(k)) for k in (
            "member_id", "task_id", "execution_generation", "request_id"))

    def _announce(self, record: dict, cards: list[Card]) -> None:
        """Push what became true since the room's baseline: conclusions and lone answers, questions and approvals,
        and discussions without a conclusion. Each goes once per device, also across restarts."""
        room_id = record["room_id"]
        names = {m["member_id"]: m.get("display_name") or m.get("handle") for m in record["room"].get("members") or []}
        due: list[tuple[str, str, str]] = []
        for card in cards:
            due += [(n.key, card.card_id, self._words(n, names)) for n in card.notices
                    if n.since is None or n.since > record["baseline_seq"]]
            if card.view["approval"] is not None:
                due.append((self._approval_key(card.view["approval"]), card.card_id,
                            f"{names.get(card.view['approval']['member_id'], '참여자')} 실행 승인 대기"))
        done = self.store.done_notices(room_id)
        for key, card_id, body in due:
            if key in done or (room_id, key) in self._announcing:
                continue
            task = None if self.is_viewing(room_id) else self._notify(
                record["room"].get("name") or "", body, room_id=room_id, card_id=card_id,
                claim=lambda device, key=key: self.store.claim_notice(room_id, key, device))
            if task is None:  # on screen, or push is off
                self.store.claim_notice(room_id, key, ALL_DEVICES)
                continue
            self._announcing[room_id, key] = task
            task.add_done_callback(lambda t, key=key: self._announced(room_id, key, t))

    def _announced(self, room_id: str, key: str, task: asyncio.Task) -> None:
        if self._announcing.get((room_id, key)) is not task:  # given up meanwhile
            return
        del self._announcing[room_id, key]
        if not task.cancelled():  # cut off by a shutdown: the devices not reached yet get it after the restart
            self.store.claim_notice(room_id, key, ALL_DEVICES)

    @staticmethod
    def _words(notice: Notice, names: dict[str, str]) -> str:
        who = names.get(notice.member_id, "참여자")
        if notice.kind == "no_conclusion":
            return f"결론 없음: {NO_CONCLUSION_TEXT.get(notice.reason, '토론 종료')}"
        label = {"conclusion": "결론", "answer": f"{who} 답변", "ask": f"{who} 질문"}[notice.kind]
        return f"{label}: {model.first_sentence(notice.text) or ''}"

    def is_viewing(self, room_id: str) -> bool:
        return self._viewing.get(room_id, 0) > self._clock()

    def set_viewing(self, room_id: str, viewing: Any) -> None:
        self._known(room_id)
        _need(isinstance(viewing, bool), "viewing must be a boolean")
        if viewing:
            self._viewing[room_id] = self._clock() + VIEWING_S
        else:
            self._viewing.pop(room_id, None)

    # -- what the app reads -----------------------------------------------------------------------------------------

    def _note_read(self) -> None:
        self.store.set_meta("synced_at", str(self._clock()))

    def _synced_ts(self) -> float | None:
        value = self.store.get_meta("synced_at")
        return float(value) if value is not None else None

    @property
    def synced_at(self) -> str | None:
        """When a room was last read to its end."""
        return model.iso(self._synced_ts())

    @property
    def seatable(self) -> list[str]:
        """The owner's list; whether each can really take part is asked when one is seated."""
        return [p for p in self._allowed() if p != self._excluded()]

    @property
    def can_create(self) -> bool:
        return self.available and self._driver and len(self.seatable) >= MIN_MEMBERS

    def _known(self, room_id: str) -> dict:
        record = self.store.get_room(room_id)
        _need(record is not None, "not found", 404)
        return record

    def _room(self, room_id: str, cards: list[Card]) -> dict:
        record = self._known(room_id)
        gateway_id = self._capabilities.get("authority_gateway_id")
        can_edit = gateway_id is None or record["room"].get("authority_gateway_id") == gateway_id
        return model.room_view(record["room"], lead=record["lead_member_id"], can_edit=can_edit,
                               conclusion_by=record["conclusion_by"],
                               last_at=max((c.last_at for c in cards), default=0.0))

    def _summary(self, room_id: str, cards: list[Card]) -> dict:
        return {**self._room(room_id, cards), "status": model.status_view(cards)}

    def rooms_view(self) -> dict:
        rooms = []
        for room_id in self.store.room_ids():
            try:
                rooms.append(self._summary(room_id, self.cards(room_id)))
            except Exception as exc:  # the others are still there to read
                logger.warning("hermes-app: a room could not be listed (%s)", type(exc).__name__)
        rooms.sort(key=lambda r: datetime.fromisoformat(r["updated_at"]), reverse=True)
        return {"available": self.available, "reason": self.reason, "synced_at": self.synced_at,
                "can_create": self.can_create, "seatable": self.seatable, "max_members": MAX_MEMBERS, "rooms": rooms}

    def room_detail(self, room_id: str) -> dict:
        self._known(room_id)
        cards = self.cards(room_id)
        return {"room": self._room(room_id, cards), "cards": [c.view for c in cards], "stale": not self.available,
                "synced_at": self.synced_at}

    # -- what the app asks for ---------------------------------------------------------------------------------------

    def _connected(self) -> Any:
        if self._gateway is None:
            raise GatewayOffline("closed")
        return self._gateway

    async def _call(self, method: str, **params) -> dict:
        """A call made for a request: 503 without a connection or when it breaks. ``RpcError`` is the caller's."""
        _need(self.available, self.reason or OFFLINE, 503)
        try:
            return await self._connected().call(method, **params)
        except (GatewayOffline, GatewayTimeout):
            raise RoomError(503, OFFLINE) from None

    @asynccontextmanager
    async def _host(self, profiles: list[str]):
        """A connection to seat ``profiles`` with, once the gateway confirmed it can; closed however this ends."""
        gateway = self._new_host_gateway()
        try:
            await gateway.open(lambda room_ids: None)
            seatable = (await gateway.call("groups.capabilities")).get("seatable_profiles") or []
            for profile in profiles:
                _need(profile in seatable, f"profile not available: {profile}")
            yield gateway
        except (GatewayOffline, GatewayTimeout, GatewayUnsupported):
            raise RoomError(503, OFFLINE) from None
        finally:
            await gateway.close()

    async def _reread(self, room_id: str) -> None:
        """Show a control's effect right away; when that fails, the main loop reads the room again."""
        try:
            await self._sync_or_drop(room_id)
        except GatewayError:
            self._changed([room_id])

    async def _seats(self, profiles: list[str]) -> list[dict]:
        try:
            names = await self._profile_names()
        except Exception as exc:
            logger.warning("hermes-app: profile names not read (%s)", type(exc).__name__)
            names = {}
        return [{"member_id": f"m-{p}", "profile": p, "handle": f"{p}-bot" if p in RESERVED_HANDLES else p,
                 "display_name": names.get(p) or p} for p in profiles]

    def _check_profiles(self, profiles: Any, low: int, high: int) -> None:
        _need(isinstance(profiles, list) and all(isinstance(p, str) and p for p in profiles)
              and len(set(profiles)) == len(profiles), "invalid profiles")
        _need(low <= len(profiles) <= high, "invalid number of members")
        for profile in profiles:
            _need(profile in self.seatable, f"profile not available: {profile}")

    async def create_room(self, body: dict) -> dict:
        _need(self.available, self.reason or OFFLINE, 503)
        _need(self.can_create, "cannot create rooms", 403)
        client_id, profiles, lead, name = (body.get(k) for k in ("client_id", "profiles", "lead", "name"))
        mode = body.get("conclusion_by", RELAY)
        _need(mode in (RELAY, MEMBERS), "invalid conclusion_by")
        _need(_is_text(client_id, CLIENT_ID_MAX), "invalid client_id")
        _need(name is None or _is_text(name, NAME_MAX), "invalid name")
        self._check_profiles(profiles, MIN_MEMBERS, MAX_MEMBERS)
        _need(lead in profiles, "lead must be one of profiles")
        room_id = f"app-{hashlib.sha256(client_id.encode('utf-8')).hexdigest()[:40]}"  # a repeat finds its room
        known = self.store.get_room(room_id)
        if known is not None:
            _need({m.get("profile") for m in known["room"]["members"]} >= set(profiles), "client_id already used", 409)
        if known is None or self.store.get_meta(f"created:{room_id}") is None:  # else a repeat of a finished request
            try:
                async with self._host([] if known else profiles) as host:
                    if known is None:
                        seats = await self._seats(profiles)
                        room_name = (name or ", ".join(s["display_name"] for s in seats)).strip()[:NAME_MAX]
                        self.store.add_room((await host.call(
                            "groups.create", room_id=room_id, name=room_name, members=seats))["room"])
                    await host.call("groups.context", room_id=room_id, event_id=f"notes-{room_id}", purpose="",
                                    notes=ROOM_NOTES)
            except RpcError as exc:
                raise RoomError(403, "cannot create rooms") if exc.reason == "permission_denied" \
                    else RoomError(400, exc.reason) from None
            members = self._known(room_id)["room"]["members"]
            self.store.set_lead(room_id, next(m["member_id"] for m in members if m.get("profile") == lead))
            self.store.set_conclusion_by(room_id, mode)
            self.store.set_meta(f"created:{room_id}", "1")
        await self._reread(room_id)
        return self._room(room_id, self.cards(room_id))

    async def update_room(self, room_id: str, body: dict) -> dict:
        record = self._known(room_id)
        name, lead, added = body.get("name"), body.get("lead_member_id"), body.get("add_profiles")
        mode = body.get("conclusion_by")
        members = record["room"].get("members") or []
        _need(name is None or _is_text(name, NAME_MAX), "invalid name")
        _need(mode in (None, RELAY, MEMBERS), "invalid conclusion_by")
        _need(lead is None or lead in {m["member_id"] for m in members}, "invalid lead_member_id")
        if name is not None or added:
            _need(self._room(room_id, [])["can_edit"], "cannot edit this room", 403)
        try:
            if added:
                _need(self.available, self.reason or OFFLINE, 503)
                self._check_profiles(added, 1, MAX_MEMBERS - len(members))
                _need(not {m.get("profile") for m in members} & set(added), "already a member")
                _need(not any(c.open or c.in_flight for c in self.cards(room_id)), "room is busy", 409)
                roster = [{k: m[k] for k in ("member_id", "profile", "handle", "display_name", "target") if k in m}
                          for m in members]
                async with self._host(added) as host:
                    await host.call("groups.members.update", room_id=room_id, event_id=uuid.uuid4().hex,
                                    expected_revision=record["room"].get("revision"),
                                    members=roster + await self._seats(added))
            if name is not None and name.strip() != record["room"].get("name"):
                await self._call("groups.rename", room_id=room_id, event_id=uuid.uuid4().hex, name=name.strip())
        except RpcError as exc:
            if exc.reason in ("room_membership_busy", "room_membership_conflict"):
                raise RoomError(409, "room is busy") from None
            raise RoomError(403 if exc.reason == "permission_denied" else 400, exc.reason) from None
        if lead is not None:
            self.store.set_lead(room_id, lead)
        if mode is not None:
            self.store.set_conclusion_by(room_id, mode)
        if name is not None or added:
            await self._reread(room_id)
        else:
            self._publish_room(room_id)
        return self._room(room_id, self.cards(room_id))

    async def delete_room(self, room_id: str) -> None:
        self._known(room_id)
        try:
            await self._call("groups.disband", room_id=room_id, cancel_id="app-disband")
        except RpcError as exc:
            await self._reread(room_id)  # one that is gone already is dropped here
            if self.store.get_room(room_id) is not None:
                raise RoomError(403 if exc.reason == "permission_denied" else 409, exc.reason) from None
        self._forget(room_id)

    def _pending(self, room_id: str, client_id: str) -> dict:
        """The saved message as the card shows it (one already in the log: "sending", past taking back)."""
        for card in self.cards(room_id):
            for pending in card.view["pending"]:
                if pending["client_id"] == client_id:
                    return pending
        return model.pending_view(self.store.get_outbox(room_id, client_id), online=True, waits_turn=False)

    def post_message(self, room_id: str, body: dict) -> dict:
        """Save a message for sending. The same ``client_id`` again answers with the first one."""
        record = self._known(room_id)
        client_id, text, to, card_id = (body.get(k) for k in ("client_id", "text", "to", "card_id"))
        _need(_is_text(client_id, CLIENT_ID_MAX), "invalid client_id")
        _need(isinstance(text, str) and text.strip(), "text is required")
        text = text.strip()
        _need(len(text.encode("utf-8")) <= TEXT_MAX_BYTES, "text is too long")
        known = self.store.get_outbox(room_id, client_id)
        if known is not None:
            same = (known["text"], known["to_member"], None if known["new_card"] else known["card_id"])
            _need(known["kind"] == USER and same == (text, to, card_id), "client_id already used", 409)
            _need(known["state"] != model.CANCELLED, "cancelled", 409)
            return self._pending(room_id, client_id)
        handles = {m["member_id"]: m["handle"] for m in record["room"].get("members") or []}
        _need(to is None or to in handles, "invalid to")
        thread_id = card_id
        if card_id is None:
            thread_id = f"q-{_digest(room_id, client_id)[:40]}"
            self.store.pin_cards(room_id, [thread_id], model.lead_of(record["room"], record["lead_member_id"]))
        else:
            _need(any(c.card_id == card_id for c in self.cards(room_id)), "not found", 404)
            self.store.drop_requests(room_id, card_id)  # the owner's words go before a conclusion
        self.store.add_outbox(
            room_id, client_id, USER, thread_id, text=text, to_member=to, new_card=card_id is None,
            event_id=f"app:{hashlib.sha256(client_id.encode('utf-8')).hexdigest()}",
            payload={"thread_id": thread_id, "text": f"@{handles[to]} {text}" if to else text},
            created_at=self._clock())
        self._publish_room(room_id)
        self._kick(room_id)
        return self._pending(room_id, client_id)

    def cancel_message(self, room_id: str, client_id: str) -> None:
        self._known(room_id)
        row = self.store.get_outbox(room_id, client_id)
        _need(row is not None and row["kind"] == USER, "not found", 404)
        _need(self.store.cancel(room_id, client_id), "already sent", 409)
        if row["new_card"]:
            self.store.cancel_replies(room_id, row["card_id"])
        self._digest_offline(room_id)

    def _digest_offline(self, room_id: str) -> None:
        """Something local changed: what waited for it (a conclusion held back by a reply) is decided again."""
        lock = self._locks.get(room_id)
        # Only a log read to its end can tell: before the first time, or halfway, the reading decides when it is done.
        if self.available and self._known(room_id)["baseline_seq"] is not None and not (lock and lock.locked()):
            self._digested(room_id)
        else:
            self._publish_room(room_id)

    def conclude(self, room_id: str, card_id: str) -> None:
        card = self._card(room_id, card_id)
        _need(card.view["actions"]["conclude"], "cannot conclude now", 409)
        self._request_conclusion(room_id, card, automatic=False)
        self._publish_room(room_id)
        self._kick(room_id)

    async def continue_card(self, room_id: str, card_id: str) -> None:
        card = self._card(room_id, card_id)
        _need(card.continue_error is None, card.continue_error, 409)
        try:
            await self._call("groups.continue", room_id=room_id, discussion_event_id=card.continue_id)
        except RpcError:  # core only says "invalid": the room as it is now tells why
            await self._reread(room_id)
            card = self._card(room_id, card_id)
            raise RoomError(409, card.continue_error or "not_paused") from None
        await self._reread(room_id)

    async def stop_room(self, room_id: str) -> None:
        self._known(room_id)
        self.store.drop_requests(room_id)
        await self._control(room_id, "groups.stop", cancel_id=uuid.uuid4().hex)

    async def _control(self, room_id: str, method: str, refused: str | None = None, **params) -> None:
        """One control call and a fresh look at the room; a refusal is a 409 with ``refused`` (or core's reason)."""
        try:
            await self._call(method, room_id=room_id, **params)
        except RpcError as exc:
            await self._reread(room_id)
            if exc.reason == "permission_denied":
                raise RoomError(403, exc.reason) from None
            raise RoomError(409, refused or exc.reason) from None
        await self._reread(room_id)

    def _attempt(self, body: dict) -> dict:
        member_id, generation = body.get("member_id"), body.get("execution_generation")
        _need(isinstance(member_id, str) and member_id, "invalid member_id")
        _need(type(generation) is int and generation >= 1, "invalid execution_generation")
        return {"member_id": member_id, "execution_generation": generation}

    async def settle_task(self, room_id: str, task_id: str, action: str, body: dict) -> None:
        """``retry`` or ``discard`` for uncertain work."""
        self._known(room_id)
        await self._control(room_id, f"groups.{action}", "no_longer_pending", task_id=task_id, **self._attempt(body))

    async def approve(self, room_id: str, body: dict) -> None:
        self._known(room_id)
        attempt = self._attempt(body)
        for key in ("task_id", "request_id"):
            _need(isinstance(body.get(key), str) and body[key], f"invalid {key}")
            attempt[key] = body[key]
        _need(body.get("choice") in ("once", "deny"), "invalid choice")
        await self._control(room_id, "groups.approve", "no_longer_pending", choice=body["choice"], **attempt)
