"""Hermes pending memory writes (``<profile home>/pending/memory/<id>.json``) as inbox approval cards.

Every profile's pending records are mirrored as ``memory`` prompts (chat ``""``, session key
``memory:<profile>:<pending_id>``) with an inbox item; approving replays the record through core
(``apply_memory_pending`` on a fresh on-disk store, inside the profile's home scope), rejecting discards it. A
record that disappears (handled from the terminal) closes its card. A record whose pinned entry is no longer in its
target store (superseded, e.g. by an approved consolidation) can never apply: it is discarded and its card, if any,
closes as handled and read. Entry text and paths are never logged.
"""
import asyncio
import logging
import re
import threading
from datetime import datetime
from pathlib import Path
from typing import Callable, Optional

from . import memory
from .profiles import ProfileError, _core, _home_scope, _resolve
from .store import Store, public_prompt

logger = logging.getLogger(__name__)

KIND = "memory"
CHOICES = ("approve", "reject")
_TARGET_LABELS = {"user": "나에 대한 정보", "memory": "메모"}
_COUNT_LABELS = (("add", "추가"), ("replace", "수정"), ("remove", "삭제"))
_PENDING_ID = re.compile(r"[0-9a-f]{8}")  # core stage_write: uuid4().hex[:8]; anything else never reaches a path


def session_key(profile: str, pending_id: str) -> str:
    return f"memory:{profile}:{pending_id}"


def _parse_key(key: Optional[str]) -> Optional[tuple[str, str]]:
    parts = (key or "").split(":")
    ok = len(parts) == 3 and parts[0] == KIND and _PENDING_ID.fullmatch(parts[2])
    return (parts[1], parts[2]) if ok else None


def _record_exists(pending_id: str) -> bool:
    """Whether the pending file is still on disk (inside the profile's home scope). Core ``get_pending`` also
    returns None for an unreadable file, and ``discard_pending`` False for a failed unlink."""
    from tools.write_approval import MEMORY, _pending_path
    return _pending_path(MEMORY, pending_id).exists()


def _pinned(record: dict) -> bool:
    """Whether every replace/remove/patch op of a record is pinned to an entry (and there is at least one): only
    those can be superseded. A pure add, or an unpinned op (shown as stale, reject only), is never cleared."""
    from tools.memory_tool import destructive_ops
    payload = record.get("payload")
    ops = destructive_ops(payload) if isinstance(payload, dict) else []
    return bool(ops) and all(op.get("matched_entry") for op in ops)


def _live_entries() -> dict[str, list[str]]:
    """Each target's current entries in this home scope, read once the way core's write path does (strict read,
    parse, order-keeping dedupe; nothing created on disk). A target whose file cannot be read (or every target,
    for a hosted agent) is left out, so nothing is judged against an empty view."""
    from tools.hosted_tool_policy import host_feature_enabled
    from tools.memory_tool_store import MemoryStore
    if not host_feature_enabled("builtin_memory"):
        return {}
    live = {}
    for target in ("user", "memory"):
        raw, read_ok = MemoryStore._read_raw_checked(MemoryStore._path_for(target))
        if read_ok:
            live[target] = list(dict.fromkeys(MemoryStore._parse_entries(raw)))
    return live


def _superseded(payload: dict, live: dict[str, list[str]]) -> bool:
    """Whether core would refuse a pinned record because a pinned entry is gone (``stale_entry``), judged as core
    replays it. A batch walks a copy of the entries op by op (an op may be pinned to text an earlier op of the
    same batch produced); any other failure keeps the card, where approving reports it."""
    from tools.memory_tool_store import MemoryStore
    entries = live.get(payload.get("target", "memory"))
    if entries is None:
        return False
    if payload.get("action") != "batch":
        return payload["matched_entry"] not in entries
    working = list(entries)
    for i, op in enumerate(op or {} for op in payload.get("operations") or []):
        act = op.get("action")
        content, old_text = op.get("content") or op.get("new_text") or "", op.get("old_text") or ""
        if act != "patch":  # as core's _batch: whole-entry actions are stripped, a patch span is not
            content, old_text = content.strip(), old_text.strip()
        message, _previous, failure_class, _after = MemoryStore._apply_batch_op(
            working, act, content, old_text, f"Operation {i + 1}", op.get("matched_entry"))
        if message:
            return failure_class == "stale_entry"
    return False


def _line(op: dict) -> Optional[dict]:
    """One display line of a staged op: add ``text``; remove the pinned entry; patch/replace ``before`` → ``after``
    (patch folds the span into the pinned entry as core would, else shows just the new span)."""
    action = op.get("action")
    content = op.get("content") or op.get("new_text") or ""
    old = op.get("old_text") or ""
    entry = op.get("matched_entry") or old
    if action == "add":
        return {"op": "add", "text": content}
    if action == "remove":
        return {"op": "remove", "text": entry}
    if action == "replace":
        return {"op": "replace", "before": entry, "after": content}
    if action == "patch":
        after = None
        if op.get("matched_entry") and old:
            from tools.memory_tool_store import _patch_entry
            after, _message, _cls = _patch_entry(op["matched_entry"], old, str(content))
        return {"op": "replace", "before": entry, "after": after if after is not None else content}
    return None


def _ops(payload: dict) -> list[dict]:
    if payload.get("action") == "batch":
        return [op for op in payload.get("operations") or [] if isinstance(op, dict)]
    return [payload]


def _staged_at(created_at) -> Optional[str]:
    try:
        return datetime.fromtimestamp(float(created_at)).astimezone().isoformat(timespec="seconds")
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def profile_label(profile: str, display_name) -> str:
    """The profile's name as the app shows it: its display name, else ``기본`` for default, else the id."""
    label = (display_name or "").strip()
    if label:
        return label
    return "기본" if profile == "default" else profile


def card_payload(profile: str, profile_name: str, record: dict) -> dict:
    from tools.memory_tool import destructive_ops
    payload = record.get("payload") if isinstance(record.get("payload"), dict) else {}
    lines = [line for line in (_line(op) for op in _ops(payload)) if line is not None]
    return {
        "profile": profile,
        "profile_name": profile_name,
        "target": payload.get("target", "memory"),
        "origin": "background_review" if record.get("origin") == "background_review" else "foreground",
        "staged_at": _staged_at(record.get("created_at")),
        "lines": lines,
        "stale": any(not op.get("matched_entry") for op in destructive_ops(payload)),
        "error": None,
    }


def card_text(payload: dict) -> tuple[str, str]:
    """Inbox title and body: ``기억 정리 요청 · <name>`` (background review) or ``기억 저장 요청 · <name>``, and
    ``<target>: 추가 N · 수정 N · 삭제 N`` without zero counts."""
    verb = "기억 정리 요청" if payload["origin"] == "background_review" else "기억 저장 요청"
    counts = {op: sum(1 for line in payload["lines"] if line["op"] == op) for op, _ in _COUNT_LABELS}
    summary = " · ".join(f"{label} {counts[op]}" for op, label in _COUNT_LABELS if counts[op])
    label = _TARGET_LABELS.get(payload["target"], payload["target"])
    return f"{verb} · {payload['profile_name']}", f"{label}: {summary}" if summary else label


class MemoryInbox:
    """Mirror of every profile's pending memory records. ``sync`` is blocking (worker thread); ``answer`` runs on
    the event loop. Events published from a worker thread are handed to the loop that last awaited ``refresh`` or
    ``answer``."""

    def __init__(self, store: Store, hub):
        self.store = store
        self.hub = hub
        self._loop: Optional[asyncio.AbstractEventLoop] = None
        self._sync_lock = threading.Lock()  # one sync at a time: two would both create a card for a new record
        self._claim_lock = threading.Lock()  # guards _answering and sync's close of a vanished record
        self._answering: set[str] = set()  # prompt ids whose approve/reject is in flight
        self.on_created: Optional[Callable[[dict], None]] = None  # told of each new card's inbox item (push)

    # -- events ------------------------------------------------------------------------------------------------

    def _publish(self, event: dict) -> None:
        self._on_loop(self.hub.publish, event)

    def _on_loop(self, fn: Callable[[dict], None], arg: dict) -> None:
        try:
            running = asyncio.get_running_loop()
        except RuntimeError:
            running = None
        loop = self._loop
        if running is None and loop is not None and loop.is_running():
            loop.call_soon_threadsafe(fn, arg)
        else:
            fn(arg)

    def _close(self, prompt_id: str, state: str, answer: Optional[str] = None) -> Optional[dict]:
        closed = self.store.close_prompt(prompt_id, state, answer)
        if closed is not None:
            self._publish({"type": "prompt.resolved", "data": public_prompt(closed)})
        return closed

    # -- sync --------------------------------------------------------------------------------------------------

    async def refresh(self, profile: Optional[str] = None) -> int:
        """``sync`` on a worker thread, its events delivered on this loop."""
        self._loop = asyncio.get_running_loop()
        return await asyncio.to_thread(self.sync, profile)

    def sync(self, profile: Optional[str] = None) -> int:
        """Create a card for every pending record that has no prompt yet, clear superseded records (no card, or
        the open card closed as handled and read), and close open cards whose record is gone. A profile that cannot
        be read keeps its cards as they are. With *profile*, only that profile. Returns the number of cards
        created."""
        with self._sync_lock:
            from tools.write_approval import MEMORY, list_pending
            listed: dict[str, set[str]] = {}
            paths: dict[str, Path] = {}
            failed: set[str] = set()
            created = cleared = 0
            for info in _core().list_profiles(lazy_skill_count=True):
                name = info.name
                if profile is not None and name != profile:
                    continue
                paths[name] = Path(info.path)
                try:
                    with _home_scope(Path(info.path)):
                        records = list_pending(MEMORY)
                except Exception as exc:
                    logger.warning("hermes-app: pending memory unreadable for a profile (%s)", type(exc).__name__)
                    failed.add(name)
                    continue
                listed[name] = set()
                live: Optional[dict[str, list[str]]] = None  # this profile's entries, loaded at most once
                for record in records:
                    pending_id = record.get("id")
                    if not isinstance(pending_id, str) or not _PENDING_ID.fullmatch(pending_id):
                        logger.warning("hermes-app: skipped a pending memory record with an unexpected id")
                        continue
                    listed[name].add(pending_id)
                    key = session_key(name, pending_id)
                    existing = self.store.get_prompt_by_session_key(key)
                    if existing is not None and existing["state"] != "open":
                        continue
                    try:
                        pinned = _pinned(record)
                    except Exception as exc:
                        logger.warning("hermes-app: pending memory record not checked (%s)", type(exc).__name__)
                        pinned = False
                    if pinned and live is None:
                        try:
                            with _home_scope(paths[name]):
                                live = _live_entries()
                        except Exception as exc:
                            logger.warning("hermes-app: memory store unreadable for a profile (%s)",
                                           type(exc).__name__)
                            live = {}
                    if pinned:
                        try:
                            superseded = _superseded(record["payload"], live)
                        except Exception as exc:
                            logger.warning("hermes-app: pending memory record not checked (%s)", type(exc).__name__)
                            superseded = False
                        if superseded and self._clear(paths[name], pending_id, existing):
                            cleared += 1
                            continue
                    if existing is not None:
                        continue
                    try:
                        payload = card_payload(name, profile_label(name, info.display_name), record)
                    except Exception as exc:
                        logger.warning("hermes-app: pending memory record unreadable (%s)", type(exc).__name__)
                        continue
                    self._create(key, payload)
                    created += 1
            for prompt in self.store.open_prompts(""):
                parsed = _parse_key(prompt.get("session_key")) if prompt["kind"] == KIND else None
                if (parsed is None or (profile is not None and parsed[0] != profile) or parsed[0] in failed
                        or parsed[1] in listed.get(parsed[0], set())):
                    continue
                if parsed[0] in paths:  # an unreadable file is skipped by list_pending but not handled
                    try:
                        with _home_scope(paths[parsed[0]]):
                            if _record_exists(parsed[1]):
                                continue
                    except Exception as exc:
                        logger.warning("hermes-app: pending memory unreadable for a profile (%s)",
                                       type(exc).__name__)
                        continue
                with self._claim_lock:  # an approve in flight discards the file itself and closes its card
                    if prompt["id"] not in self._answering:
                        self._close(prompt["id"], "closed")
            if cleared:
                logger.info("hermes-app: cleared %d superseded pending memory requests", cleared)
            return created

    def _clear(self, home: Path, pending_id: str, prompt: Optional[dict]) -> bool:
        """Discard a superseded record and close its open card (if any) as handled and read. False, changing
        nothing in the app, when an answer in flight owns the record or the file is still there."""
        from tools.write_approval import MEMORY, discard_pending
        with self._claim_lock:
            if prompt is not None and prompt["id"] in self._answering:
                return False
            try:
                with _home_scope(home):
                    discard_pending(MEMORY, pending_id)
                    if _record_exists(pending_id):
                        return False
            except Exception as exc:
                logger.warning("hermes-app: superseded pending memory not discarded (%s)", type(exc).__name__)
                return False
            if prompt is not None and self._close(prompt["id"], "closed") is not None:
                _known, changed, _unknown, read_at = self.store.set_inbox_read(
                    self.store.inbox_ids_for_prompt(prompt["id"]), True)
                if changed:  # handled for the user: it must not count toward the unread badge
                    self._publish({"type": "inbox.read", "data": {
                        "ids": changed, "read_at": read_at, "unread": self.store.unread_count()}})
        return True

    def _create(self, key: str, payload: dict) -> None:
        prompt = self.store.add_prompt(KIND, "", payload, session_key=key)
        title, body = card_text(payload)
        item = self.store.add_inbox_item(KIND, title, body, prompt_id=prompt["id"])
        self._publish({"type": "prompt.created", "data": public_prompt(prompt)})
        self._publish({"type": "inbox.created", "data": item})
        if self.on_created is not None:
            self._on_loop(self.on_created, item)

    # -- answer ------------------------------------------------------------------------------------------------

    async def answer(self, prompt_id: str, choice: str) -> tuple[str, dict | None]:
        """``ok`` | ``closed`` | ``invalid`` | ``failed`` (| ``not_found``), with the prompt in public shape. An
        approval applies at most once; a failed one leaves the card open with ``payload.error`` set."""
        self._loop = asyncio.get_running_loop()
        prompt = self.store.get_prompt(prompt_id)
        if prompt is None or prompt["kind"] != KIND:
            return "not_found", None
        if choice not in CHOICES:
            return "invalid", public_prompt(prompt)
        with self._claim_lock:
            prompt = self.store.get_prompt(prompt_id)
            if prompt["state"] != "open" or prompt_id in self._answering:
                return "closed", public_prompt(prompt)
            self._answering.add(prompt_id)  # claimed: a concurrent answer now sees "closed"
        try:
            try:
                outcome, error = await asyncio.to_thread(self._apply, prompt, choice)
            except Exception as exc:
                logger.warning("hermes-app: pending memory %s failed (%s)", choice, type(exc).__name__)
                outcome, error = "failed", "failed"
            if outcome == "failed" or prompt["payload"].get("error") is not None:
                # failed: the card stays open with the reason; a later success clears an earlier reason
                payload = {**prompt["payload"], "error": error if outcome == "failed" else None}
                updated = self.store.update_prompt_payload(prompt_id, payload)
                if outcome == "failed":
                    return "failed", public_prompt(updated)
            closed = (self._close(prompt_id, "answered", choice) if outcome == "ok"
                      else self._close(prompt_id, "closed"))
        finally:
            with self._claim_lock:
                self._answering.discard(prompt_id)
        if closed is None or outcome != "ok":
            return "closed", public_prompt(closed or self.store.get_prompt(prompt_id))
        if choice == "approve":  # the applied change can supersede this profile's other open requests
            try:
                await self.refresh(_parse_key(prompt["session_key"])[0])
            except Exception as exc:
                logger.warning("hermes-app: pending memory sync after approve failed (%s)", type(exc).__name__)
        return "ok", public_prompt(closed)

    @staticmethod
    def _apply(prompt: dict, choice: str) -> tuple[str, Optional[str]]:
        """Blocking core call: ``("ok", None)`` | ``("gone", None)`` (record or profile no longer there; reject
        still counts as ok) | ``("failed", code)``. A record that is there but unreadable, or that could not be
        discarded, is ``failed`` with code ``failed``: the card stays open."""
        from tools.memory_tool import apply_memory_pending, load_on_disk_store
        from tools.memory_tool_store import FAILURE_CLASS
        from tools.write_approval import MEMORY, discard_pending, get_pending
        parsed = _parse_key(prompt.get("session_key"))
        if parsed is None:
            return "gone", None
        profile, pending_id = parsed
        try:
            path = _resolve(profile)
        except ProfileError:
            return ("ok" if choice == "reject" else "gone"), None
        with _home_scope(path):
            if choice == "reject":
                if not discard_pending(MEMORY, pending_id) and _record_exists(pending_id):
                    return "failed", "failed"
                return "ok", None
            record = get_pending(MEMORY, pending_id)
            if record is None or not isinstance(record.get("payload"), dict):
                return ("failed", "failed") if _record_exists(pending_id) else ("gone", None)
            token = FAILURE_CLASS.set("other")  # only this replay's refusal reason counts
            try:
                result = apply_memory_pending(record["payload"], load_on_disk_store())
                if not isinstance(result, dict) or not result.get("success"):
                    return "failed", memory.failure_code(result) or "failed"
            finally:
                FAILURE_CLASS.reset(token)
            if not discard_pending(MEMORY, pending_id) and _record_exists(pending_id):
                return "failed", "failed"
            return "ok", None
