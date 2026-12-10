"""SQLite storage for hermes-app conversations and messages (stdlib only)."""
import json
import os
import re
import sqlite3
import threading
import uuid
from datetime import datetime, timedelta
from pathlib import Path

from .handoff import VIA_IN, VIA_OUT
from .incident import specific_title
from .push import merge_settings

_SCHEMA = """
CREATE TABLE IF NOT EXISTS conversations (
    chat_id TEXT PRIMARY KEY,
    title TEXT,
    summary TEXT,
    created_at TEXT NOT NULL,
    last_active_at TEXT NOT NULL,
    archived INTEGER NOT NULL DEFAULT 0,
    summarized_at TEXT,
    pending_context TEXT,
    pinned_at TEXT,
    model_provider TEXT,
    model_id TEXT,
    reasoning TEXT,
    profile TEXT
);
CREATE TABLE IF NOT EXISTS messages (
    id TEXT PRIMARY KEY,
    chat_id TEXT NOT NULL REFERENCES conversations(chat_id),
    role TEXT NOT NULL,
    content TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'final',
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    platform_message_id TEXT,
    client_msg_id TEXT UNIQUE,
    dispatch_state TEXT,
    route_candidate TEXT,
    prompt_id TEXT,
    tool TEXT,
    reasoning TEXT,
    reasoning_ms INTEGER,
    dispatch_error TEXT,
    profile_route TEXT,
    via TEXT,
    link_chat_id TEXT
);
CREATE INDEX IF NOT EXISTS idx_messages_chat_created ON messages(chat_id, created_at);
CREATE INDEX IF NOT EXISTS idx_messages_chat_updated ON messages(chat_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_messages_platform_id ON messages(platform_message_id);
CREATE TABLE IF NOT EXISTS inbox (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    title TEXT NOT NULL,
    body TEXT NOT NULL,
    source_job TEXT,
    chat_id TEXT,
    prompt_id TEXT,
    created_at TEXT NOT NULL,
    read_at TEXT,
    resolved_at TEXT
);
CREATE INDEX IF NOT EXISTS idx_inbox_created ON inbox(created_at);
CREATE TABLE IF NOT EXISTS prompts (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    chat_id TEXT NOT NULL,
    session_key TEXT,
    clarify_id TEXT,
    message_id TEXT,
    payload_json TEXT NOT NULL,
    state TEXT NOT NULL DEFAULT 'open',
    answer TEXT,
    created_at TEXT NOT NULL,
    resolved_at TEXT
);
CREATE TABLE IF NOT EXISTS attachments (
    id TEXT PRIMARY KEY,
    message_id TEXT,
    kind TEXT NOT NULL,
    name TEXT NOT NULL,
    mime TEXT NOT NULL,
    size INTEGER NOT NULL,
    path TEXT NOT NULL,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_attachments_message ON attachments(message_id);
CREATE INDEX IF NOT EXISTS idx_prompts_message ON prompts(message_id);
CREATE INDEX IF NOT EXISTS idx_prompts_clarify ON prompts(clarify_id);
CREATE TABLE IF NOT EXISTS groups (
    chat_id TEXT PRIMARY KEY,
    facilitator TEXT NOT NULL,
    members_json TEXT NOT NULL,
    plan_confirm INTEGER NOT NULL DEFAULT 1,
    request_id TEXT,
    request_state TEXT NOT NULL DEFAULT 'idle',
    member_turns INTEGER NOT NULL DEFAULT 0,
    facilitator_turns INTEGER NOT NULL DEFAULT 0,
    plan_json TEXT,
    plan_approved INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS core_purges (
    session_key TEXT NOT NULL,
    profile TEXT,
    created_at TEXT NOT NULL,
    PRIMARY KEY (session_key, profile)
);
CREATE TABLE IF NOT EXISTS devices (
    token TEXT PRIMARY KEY,
    environment TEXT NOT NULL,
    settings_json TEXT NOT NULL,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);
"""
KIND_GROUP, KIND_LANE = "group", "lane"  # conversations.kind (NULL = an ordinary conversation)
REQUEST_STATES = ("idle", "running", "awaiting_plan", "executing")
_GROUP_FIELDS = ("facilitator", "members", "plan_confirm", "request_id", "request_state", "member_turns",
                 "facilitator_turns", "plan_json", "plan_approved")
_NOT_LANE = "COALESCE(kind, '') != 'lane'"
_NOT_SECRET = "COALESCE(secret, 0) = 0"  # secret conversations never show in lists, search, routing or summaries

_PREVIEW_LEN = 120
# Hand-off of an owner message to Hermes: pending (in flight) -> delivered | failed. Only a failed one may be re-sent.
DISPATCH_PENDING, DISPATCH_DELIVERED, DISPATCH_FAILED = "pending", "delivered", "failed"
# Sent while a reply was running: held in the plugin until that turn ends, then handed off (FIFO per conversation).
DISPATCH_QUEUED = "queued"
STATUS_INTERRUPTED = "interrupted"  # an assistant reply the owner stopped mid-stream
STOPPED_TEXT = "답변 중단됨"  # the system line added after a stop; a newer one ends the turn for "answering"
_TITLE_LEN = 40
MAX_ATTACHMENTS = 10  # per message
_PUBLIC_ATTACHMENT_KEYS = ("id", "kind", "name", "mime", "size")
_SNIPPET_BEFORE, _SNIPPET_AFTER = 30, 60
# An unanswered owner message stops counting as "answering" after this long.
_ANSWERING_MAX_AGE = timedelta(minutes=10)


def _now() -> str:
    return datetime.now().astimezone().isoformat(timespec="microseconds")


_PUBLIC_PROMPT_KEYS = ("id", "kind", "chat_id", "state", "answer", "created_at", "resolved_at", "payload")


def public_prompt(prompt: dict) -> dict:
    """The client-facing view of an internal prompt dict (no session_key / clarify_id / message_id)."""
    return {k: prompt[k] for k in _PUBLIC_PROMPT_KEYS}


def public_attachment(attachment: dict) -> dict:
    """The client-facing view of an attachment row (no server-side path)."""
    return {k: attachment[k] for k in _PUBLIC_ATTACHMENT_KEYS}


class Store:
    def __init__(self, path: Path):
        path = Path(path)
        path.parent.mkdir(parents=True, exist_ok=True)
        # Plugin-owned copies of uploads, served by id. Core prunes its own media cache after 24 h, so the
        # cache path in ``attachments.path`` is only good for handing the file to Hermes.
        self.attachments_dir = path.parent / "attachments"
        self._lock = threading.RLock()
        self._db = sqlite3.connect(str(path), check_same_thread=False)
        self._db.row_factory = sqlite3.Row
        with self._lock:
            self._db.executescript(_SCHEMA)
            cols = {r["name"] for r in self._db.execute("PRAGMA table_info(messages)")}
            if "dispatch_state" not in cols:  # databases created before dispatch tracking
                self._db.execute("ALTER TABLE messages ADD COLUMN dispatch_state TEXT")
            if "route_candidate" not in cols:  # databases created before retries could replay an auto-route
                self._db.execute("ALTER TABLE messages ADD COLUMN route_candidate TEXT")
            conv_cols = {r["name"] for r in self._db.execute("PRAGMA table_info(conversations)")}
            if "summarized_at" not in conv_cols:  # databases created before summary bookkeeping
                self._db.execute("ALTER TABLE conversations ADD COLUMN summarized_at TEXT")
            if "pending_context" not in conv_cols:  # databases created before inbox/prompt cards
                self._db.execute("ALTER TABLE conversations ADD COLUMN pending_context TEXT")
            if "pinned_at" not in conv_cols:  # databases created before pinning
                self._db.execute("ALTER TABLE conversations ADD COLUMN pinned_at TEXT")
            for col in ("model_provider", "model_id", "reasoning"):  # databases created before per-chat settings
                if col not in conv_cols:
                    self._db.execute(f"ALTER TABLE conversations ADD COLUMN {col} TEXT")
            if "profile" not in conv_cols:  # databases created before per-conversation profiles (NULL = default)
                self._db.execute("ALTER TABLE conversations ADD COLUMN profile TEXT")
            if "title_is_manual" not in conv_cols:
                self._db.execute("ALTER TABLE conversations ADD COLUMN title_is_manual INTEGER")
            if "kind" not in conv_cols:  # databases created before group chats (NULL = ordinary)
                self._db.execute("ALTER TABLE conversations ADD COLUMN kind TEXT")
            if "parent_chat_id" not in conv_cols:  # a lane's group
                self._db.execute("ALTER TABLE conversations ADD COLUMN parent_chat_id TEXT")
            if "author_profile" not in cols:  # databases created before group chats (NULL = not a member's line)
                self._db.execute("ALTER TABLE messages ADD COLUMN author_profile TEXT")
            if "dispatch_error" not in cols:  # databases created before hand-off failure reasons
                self._db.execute("ALTER TABLE messages ADD COLUMN dispatch_error TEXT")
            if "prompt_id" not in cols:  # databases created before inbox/prompt cards
                self._db.execute("ALTER TABLE messages ADD COLUMN prompt_id TEXT")
            if "tool" not in cols:  # databases created before structured tool calls
                self._db.execute("ALTER TABLE messages ADD COLUMN tool TEXT")
            if "reasoning" not in cols:  # databases created before reasoning capture
                self._db.execute("ALTER TABLE messages ADD COLUMN reasoning TEXT")
                self._db.execute("ALTER TABLE messages ADD COLUMN reasoning_ms INTEGER")
            if "profile_route" not in cols:  # databases created before profile auto-route
                self._db.execute("ALTER TABLE messages ADD COLUMN profile_route TEXT")
            if "via" not in cols:  # databases created before voice turns (NULL = typed)
                self._db.execute("ALTER TABLE messages ADD COLUMN via TEXT")
            if "link_chat_id" not in cols:  # databases created before group proposals (NULL = no link)
                self._db.execute("ALTER TABLE messages ADD COLUMN link_chat_id TEXT")
            if "handoff_json" not in cols:  # databases created before profile hand-offs (the card's state)
                self._db.execute("ALTER TABLE messages ADD COLUMN handoff_json TEXT")
            # Profile hand-off: the links between a conversation and the one it was handed to / from, the carry block
            # of a conversation made by a hand-off, and the client's id for that hand-off (a repeat returns it).
            for col in ("continued_from_chat_id", "continued_to_chat_id", "handoff_json", "handoff_client_id"):
                if col not in conv_cols:
                    self._db.execute(f"ALTER TABLE conversations ADD COLUMN {col} TEXT")
            if "secret" not in conv_cols:  # databases created before secret conversations (NULL = ordinary)
                self._db.execute("ALTER TABLE conversations ADD COLUMN secret INTEGER")
            self._db.execute("CREATE UNIQUE INDEX IF NOT EXISTS idx_conversations_handoff_client"
                             " ON conversations(handoff_client_id) WHERE handoff_client_id IS NOT NULL")
            self._db.commit()

    def close(self) -> None:
        with self._lock:
            self._db.close()

    # --- conversations ---

    def create_conversation(self, title: str | None = None, profile: str | None = None, *,
                            secret: bool = False) -> dict:
        """``profile``: the Hermes profile the conversation's turns run under, fixed for its lifetime (None = default;
        the name "default" is never stored). ``secret``: a secret conversation (never listed, searched, routed,
        summarized or titled from its messages; deleted when the owner leaves it)."""
        chat_id = f"c_{uuid.uuid4().hex}"
        now = _now()
        with self._lock:
            self._db.execute(
                "INSERT INTO conversations(chat_id, title, summary, created_at, last_active_at, archived, profile,"
                " title_is_manual, secret) VALUES (?, ?, NULL, ?, ?, 0, ?, ?, ?)",
                (chat_id, title, now, now, profile, int(title is not None), int(secret) or None),
            )
            self._db.commit()
        return self.get_conversation(chat_id)

    def pinned_profiles(self) -> dict[str, str]:
        """{chat_id: profile} of every conversation pinned to a named profile. Group lanes are intentionally
        included: their ``hermes-app:<lane_id> -> profile`` routes come from this sync. The lane of a profile that
        left its group keeps its history but is no longer routed."""
        with self._lock:
            rows = self._db.execute(
                "SELECT chat_id, profile, kind, parent_chat_id FROM conversations WHERE profile IS NOT NULL").fetchall()
            current = {}
            for r in rows:
                if r["kind"] == KIND_LANE and r["parent_chat_id"] not in current:
                    g = self._db.execute("SELECT facilitator, members_json FROM groups WHERE chat_id = ?",
                                         (r["parent_chat_id"],)).fetchone()
                    current[r["parent_chat_id"]] = (
                        {f"{r['parent_chat_id']}~{p}" for p in [g["facilitator"], *json.loads(g["members_json"])]}
                        if g else set())
            return {r["chat_id"]: r["profile"] for r in rows
                    if r["kind"] != KIND_LANE or r["chat_id"] in current[r["parent_chat_id"]]}

    def get_conversation(self, chat_id: str) -> dict | None:
        with self._lock:
            row = self._db.execute(
                "SELECT * FROM conversations WHERE chat_id = ?", (chat_id,)
            ).fetchone()
            return self._conversation_dict(row) if row else None  # reads groups: stay inside the lock

    def accepts_auto_title(self, conv: dict) -> bool:
        if conv["title_is_manual"] is not None:
            return not conv["title_is_manual"]
        if conv["title"] is None:
            return True
        # Older rows did not record provenance. Only replace the old first-message placeholder.
        with self._lock:
            first = self._db.execute(
                "SELECT id, content FROM messages WHERE chat_id = ? AND role = 'user'"
                " ORDER BY created_at, rowid LIMIT 1", (conv["chat_id"],),
            ).fetchone()
            return first is not None and conv["title"] == (
                first["content"][:_TITLE_LEN] or self._first_attachment_name(first["id"]))

    def save_auto_titles(self, titles: dict[str, str]) -> set[str]:
        """Keep core's summary titles ({chat_id: title}) as the chats' own, still automatic (a later core title replaces
        them again), in one transaction; secret chats and ones named by hand are left alone. The chats whose stored
        title or provenance changed."""
        changed: set[str] = set()
        if not titles:
            return changed
        with self._lock, self._db:
            for chat_id, title in titles.items():
                cur = self._db.execute(
                    "UPDATE conversations SET title = ?, title_is_manual = 0 WHERE chat_id = ?"
                    f" AND (title_is_manual IS NULL OR title_is_manual = 0) AND {_NOT_SECRET}"
                    " AND (title IS NULL OR title != ? OR title_is_manual IS NULL)", (title, chat_id, title))
                if cur.rowcount > 0:
                    changed.add(chat_id)
        return changed

    def _conversation_dict(self, row) -> dict:
        d = dict(row)
        if d.get("kind") == KIND_GROUP:
            g = self._db.execute("SELECT * FROM groups WHERE chat_id = ?", (d["chat_id"],)).fetchone()
            if g:
                d["group"] = {"facilitator": g["facilitator"], "members": json.loads(g["members_json"]),
                              "plan_confirm": bool(g["plan_confirm"]), "request_state": g["request_state"]}
        d["pinned"] = d["pinned_at"] is not None
        d["secret"] = bool(d.get("secret"))
        d.pop("handoff_json", None)  # internal (read with handoff_block), like the client id
        d.pop("handoff_client_id", None)
        for key in ("continued_from", "continued_to"):  # {chat_id, profile} of the linked chat; None once it is gone
            linked = d.pop(f"{key}_chat_id", None)
            linked_row = self._db.execute("SELECT profile FROM conversations WHERE chat_id = ?",
                                          (linked,)).fetchone() if linked else None
            d[key] = {"chat_id": linked, "profile": linked_row["profile"]} if linked_row else None
        provider, model_id = d.pop("model_provider", None), d.pop("model_id", None)
        d["model"] = {"provider": provider, "id": model_id} if provider and model_id else None
        return d  # ``reasoning`` stays as the column (None = Hermes default)

    def list_conversations(self, include_archived: bool = False, archived_only: bool = False) -> list[dict]:
        """Pinned first (newest pin first), then the rest by last activity. Archived rows are left out unless
        ``include_archived`` (all) or ``archived_only`` (only those)."""
        sql = f"SELECT * FROM conversations WHERE {_NOT_LANE} AND {_NOT_SECRET}"
        if archived_only:
            sql += " AND archived = 1"
        elif not include_archived:
            sql += " AND archived = 0"
        sql += (" ORDER BY pinned_at IS NULL, pinned_at DESC, last_active_at DESC, rowid DESC")
        cutoff = (datetime.now().astimezone() - _ANSWERING_MAX_AGE).isoformat(timespec="microseconds")
        with self._lock:
            rows = [self._conversation_dict(r) for r in self._db.execute(sql).fetchall()]
            for r in rows:
                # Preview = the latest finished user/assistant text (no tool/system rows, no half-streamed reply).
                last = self._db.execute(
                    "SELECT content, created_at FROM messages WHERE chat_id = ?"
                    " AND role IN ('user', 'assistant') AND status != 'streaming'"
                    " ORDER BY created_at DESC, rowid DESC LIMIT 1",
                    (r["chat_id"],),
                ).fetchone()
                r["last_message"] = last["content"][:_PREVIEW_LEN] if last else None
                r["last_message_at"] = last["created_at"] if last else None
                r["answering"] = self._is_answering(r["chat_id"], cutoff)
        return rows

    def search(self, q: str, limit: int = 30) -> dict:
        """Case-insensitive (ASCII only, SQLite LIKE) substring search over conversation titles and final
        user/assistant message bodies. Archived conversations are included. Newest first, ``limit`` per list."""
        like = "%" + q.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%"
        pattern = re.compile(re.escape(q), re.IGNORECASE)
        with self._lock:
            ids = {r["chat_id"] for r in self._db.execute(
                f"SELECT chat_id FROM conversations WHERE {_NOT_LANE} AND {_NOT_SECRET} AND title LIKE ? ESCAPE '\\'",
                (like,))}
            rows = self._db.execute(
                "SELECT m.id, m.chat_id, m.content, m.created_at, c.title, c.archived, c.profile FROM messages m"
                " JOIN conversations c ON c.chat_id = m.chat_id"
                " WHERE COALESCE(c.kind, '') != 'lane' AND COALESCE(c.secret, 0) = 0"
                " AND m.role IN ('user', 'assistant') AND m.status = 'final'"
                " AND m.content LIKE ? ESCAPE '\\'"
                " ORDER BY m.created_at DESC, m.rowid DESC LIMIT ?", (like, limit)).fetchall()
        convs = [c for c in self.list_conversations(include_archived=True) if c["chat_id"] in ids]
        convs.sort(key=lambda c: c["last_active_at"], reverse=True)
        return {"conversations": convs[:limit], "messages": [
            {"id": r["id"], "chat_id": r["chat_id"], "title": r["title"],
             "snippet": self._snippet(r["content"], pattern), "created_at": r["created_at"],
             "archived": bool(r["archived"]), "profile": r["profile"],
             "attachments": [public_attachment(a) for a in self.attachments_for(r["id"])]} for r in rows]}

    @staticmethod
    def _snippet(content: str, pattern: "re.Pattern") -> str:
        text = content.replace("\r", " ").replace("\n", " ")
        m = pattern.search(text)
        start, end = (max(0, m.start() - _SNIPPET_BEFORE), min(len(text), m.end() + _SNIPPET_AFTER)) if m else (0, 90)
        return ("…" if start > 0 else "") + text[start:end] + ("…" if end < len(text) else "")

    def archived_count(self) -> int:
        with self._lock:
            return self._db.execute(
                f"SELECT COUNT(*) AS n FROM conversations WHERE archived = 1 AND {_NOT_LANE} AND {_NOT_SECRET}"
            ).fetchone()["n"]

    def _is_answering(self, chat_id: str, cutoff: str) -> bool:
        """A reply is being produced: the latest user/assistant row is a streaming assistant reply, or an owner
        message handed off (pending/delivered, never failed) that no assistant row has answered yet. Both cases
        only count within _ANSWERING_MAX_AGE (user: since sent; assistant: since its last chunk) so a reply that
        never comes, or a dead stream, cannot pin the conversation forever."""
        row = self._db.execute(
            "SELECT role, status, dispatch_state, created_at, updated_at FROM messages WHERE chat_id = ?"
            " AND role IN ('user', 'assistant') AND COALESCE(dispatch_state, '') != 'queued'"
            " ORDER BY created_at DESC, rowid DESC LIMIT 1",
            (chat_id,),
        ).fetchone()
        if row is None:
            return False
        if row["role"] == "assistant":
            # updated_at moves with every streamed chunk, so a silent row (dead stream) ages out.
            return row["status"] == "streaming" and row["updated_at"] >= cutoff
        if not (row["status"] != "failed" and row["dispatch_state"] in (DISPATCH_PENDING, DISPATCH_DELIVERED)
                and row["created_at"] >= cutoff):
            return False
        # Stopped before any reply text: a stop line added after this message was handed off ends the turn.
        # updated_at (not created_at): a message queued before the stop is handed off after it.
        stopped = self._db.execute(
            "SELECT 1 FROM messages WHERE chat_id = ? AND role = 'system' AND content = ? AND created_at > ?"
            " LIMIT 1", (chat_id, STOPPED_TEXT, row["updated_at"])).fetchone()
        return stopped is None

    def update_conversation(
        self, chat_id: str, *, title: str | None = None, archived: int | bool | None = None,
        pinned: bool | None = None,
    ) -> dict | None:
        """Archiving unpins; pinning an archived conversation is ignored (archived rows are never pinned)."""
        with self._lock:
            if title is not None:
                self._db.execute("UPDATE conversations SET title = ?, title_is_manual = 1 WHERE chat_id = ?",
                                 (title, chat_id))
            if archived is not None:
                self._db.execute(
                    "UPDATE conversations SET archived = ? WHERE chat_id = ?", (int(bool(archived)), chat_id)
                )
                if archived:
                    self._db.execute("UPDATE conversations SET pinned_at = NULL WHERE chat_id = ?", (chat_id,))
            if pinned is not None:
                if pinned:
                    self._db.execute(
                        "UPDATE conversations SET pinned_at = ? WHERE chat_id = ? AND archived = 0"
                        " AND pinned_at IS NULL", (_now(), chat_id))
                else:
                    self._db.execute("UPDATE conversations SET pinned_at = NULL WHERE chat_id = ?", (chat_id,))
            self._db.commit()
        return self.get_conversation(chat_id)

    def set_settings(self, chat_id: str, *, model: dict | None, reasoning: str | None) -> dict | None:
        """Store the chat's model ({provider, id} or None) and reasoning effort (None = Hermes default)."""
        with self._lock:
            self._db.execute(
                "UPDATE conversations SET model_provider = ?, model_id = ?, reasoning = ? WHERE chat_id = ?",
                (model["provider"] if model else None, model["id"] if model else None, reasoning, chat_id))
            self._db.commit()
        return self.get_conversation(chat_id)

    def delete_conversation(self, chat_id: str) -> bool:
        """Remove a conversation with its messages and prompt cards in one transaction; inbox items stay with
        ``chat_id`` cleared. False if it does not exist."""
        with self._lock:
            try:
                # A group takes its lane conversations (and their messages) with it.
                ids = [chat_id] + [r["chat_id"] for r in self._db.execute(
                    "SELECT chat_id FROM conversations WHERE parent_chat_id = ? AND kind = ?",
                    (chat_id, KIND_LANE))]
                att_ids = []
                for cid in ids:
                    att_ids += [r["id"] for r in self._db.execute(
                        "SELECT id FROM attachments WHERE message_id IN (SELECT id FROM messages WHERE chat_id = ?)",
                        (cid,))]
                    # Children first, the conversation row last (messages reference it).
                    self._db.execute(
                        "DELETE FROM attachments WHERE message_id IN (SELECT id FROM messages WHERE chat_id = ?)",
                        (cid,))
                    self._db.execute("DELETE FROM messages WHERE chat_id = ?", (cid,))
                    self._db.execute("DELETE FROM prompts WHERE chat_id = ?", (cid,))
                    self._db.execute("UPDATE inbox SET chat_id = NULL WHERE chat_id = ?", (cid,))
                self._db.execute("DELETE FROM groups WHERE chat_id = ?", (chat_id,))
                # A source whose new chat is gone is an ordinary archived chat again (sending brings it back). The
                # new chat's own ``continued_from`` stays: it still names its hand-off (shown as null once gone).
                self._db.execute("UPDATE conversations SET continued_to_chat_id = NULL WHERE continued_to_chat_id = ?",
                                 (chat_id,))
                for cid in ids[1:]:
                    self._db.execute("DELETE FROM conversations WHERE chat_id = ?", (cid,))
                cur = self._db.execute("DELETE FROM conversations WHERE chat_id = ?", (chat_id,))
                if cur.rowcount != 1:
                    self._db.rollback()
                    return False
                self._db.commit()
            except Exception:
                self._db.rollback()
                raise
        self._remove_attachment_files(att_ids)
        return True

    def attachment_paths(self, chat_ids: list[str]) -> list[str]:
        """The core cache path of every attachment sent in these conversations (the copy handed to core)."""
        with self._lock:
            return [r["path"] for cid in chat_ids for r in self._db.execute(
                "SELECT path FROM attachments WHERE message_id IN (SELECT id FROM messages WHERE chat_id = ?)",
                (cid,))]

    # --- secret conversations ---

    def secret_chat_ids(self, idle_before: datetime | None = None) -> list[str]:
        """Every secret conversation, or only those whose last activity is older than ``idle_before``."""
        sql, args = "SELECT chat_id FROM conversations WHERE secret = 1", ()
        if idle_before is not None:
            sql, args = sql + " AND last_active_at < ?", (idle_before.isoformat(timespec="microseconds"),)
        with self._lock:
            return [r["chat_id"] for r in self._db.execute(sql, args)]

    def add_core_purges(self, keys: list[tuple[str, str | None]]) -> None:
        """Remember core sessions (session key, profile; None = default) whose delete did not go through."""
        now = _now()
        with self._lock:
            self._db.executemany(
                "INSERT OR IGNORE INTO core_purges(session_key, profile, created_at) VALUES (?, ?, ?)",
                [(key, profile or "", now) for key, profile in keys])
            self._db.commit()

    def core_purges(self) -> list[dict]:
        """[{session_key, profile (None = default), created_at}], oldest first."""
        with self._lock:
            rows = self._db.execute("SELECT * FROM core_purges ORDER BY created_at, rowid").fetchall()
        return [{"session_key": r["session_key"], "profile": r["profile"] or None, "created_at": r["created_at"]}
                for r in rows]

    def remove_core_purge(self, session_key: str, profile: str | None) -> None:
        with self._lock:
            self._db.execute("DELETE FROM core_purges WHERE session_key = ? AND profile = ?",
                             (session_key, profile or ""))
            self._db.commit()

    # --- groups ---

    def create_group(self, chat_id: str, title: str, facilitator: str, members: list[str],
                     plan_confirm: bool) -> dict:
        """A group conversation plus a hidden lane conversation (``"<chat_id>~<profile>"``) for the facilitator and
        each member, in one transaction. Lanes of the default profile store ``profile`` NULL like any
        conversation. Raises (nothing stored) when ``chat_id`` is taken."""
        now = _now()
        with self._lock:
            try:
                self._db.execute(
                    "INSERT INTO conversations(chat_id, title, summary, created_at, last_active_at, archived,"
                    " title_is_manual, kind) VALUES (?, ?, NULL, ?, ?, 0, 1, ?)",
                    (chat_id, title, now, now, KIND_GROUP))
                self._db.execute(
                    "INSERT INTO groups(chat_id, facilitator, members_json, plan_confirm) VALUES (?, ?, ?, ?)",
                    (chat_id, facilitator, json.dumps(list(members), ensure_ascii=False), int(bool(plan_confirm))))
                for profile in [facilitator, *members]:
                    self._db.execute(
                        "INSERT INTO conversations(chat_id, title, summary, created_at, last_active_at, archived,"
                        " profile, kind, parent_chat_id) VALUES (?, NULL, NULL, ?, ?, 0, ?, ?, ?)",
                        (f"{chat_id}~{profile}", now, now, None if profile == "default" else profile,
                         KIND_LANE, chat_id))
                self._db.commit()
            except Exception:
                self._db.rollback()
                raise
        return self.get_conversation(chat_id)

    def get_group(self, chat_id: str) -> dict | None:
        """The group's settings and request state (``members`` a list), or None when it is not a group."""
        with self._lock:
            row = self._db.execute("SELECT * FROM groups WHERE chat_id = ?", (chat_id,)).fetchone()
        if row is None:
            return None
        d = dict(row)
        d["members"] = json.loads(d.pop("members_json"))
        return d

    def update_group(self, chat_id: str, **fields) -> dict:
        """Set any of ``facilitator, members, plan_confirm, request_id, request_state, member_turns,
        facilitator_turns, plan_json, plan_approved``. ValueError for an unknown field or request state; KeyError
        for an unknown group."""
        unknown = set(fields) - set(_GROUP_FIELDS)
        if unknown:
            raise ValueError("unknown group field")
        if "request_state" in fields and fields["request_state"] not in REQUEST_STATES:
            raise ValueError("unknown request state")
        cols, args = [], []
        for k, v in fields.items():
            if k == "members":
                cols.append("members_json = ?")
                args.append(json.dumps(list(v), ensure_ascii=False))
            else:
                cols.append(f"{k} = ?")
                args.append(v)
        with self._lock:
            if self._db.execute("SELECT 1 FROM groups WHERE chat_id = ?", (chat_id,)).fetchone() is None:
                raise KeyError(chat_id)
            if cols:
                try:
                    self._db.execute(f"UPDATE groups SET {', '.join(cols)} WHERE chat_id = ?", (*args, chat_id))
                    if "members" in fields or "facilitator" in fields:  # a new line-up gets its lanes (old ones stay)
                        g = self.get_group(chat_id)
                        now = _now()
                        for profile in [g["facilitator"], *g["members"]]:
                            self._db.execute(
                                "INSERT OR IGNORE INTO conversations(chat_id, title, summary, created_at,"
                                " last_active_at, archived, profile, kind, parent_chat_id)"
                                " VALUES (?, NULL, NULL, ?, ?, 0, ?, ?, ?)",
                                (f"{chat_id}~{profile}", now, now, None if profile == "default" else profile,
                                 KIND_LANE, chat_id))
                    self._db.commit()
                except Exception:
                    self._db.rollback()
                    raise
            return self.get_group(chat_id)

    def set_request(self, chat_id: str, **state) -> dict:
        """Update the running request's bookkeeping (same fields as ``update_group``)."""
        return self.update_group(chat_id, **state)

    def lane_chat_ids(self, chat_id: str) -> dict[str, str]:
        """{profile: lane chat_id} of a group's facilitator and members ({} when it has none)."""
        g = self.get_group(chat_id)
        if g is None:
            return {}
        return {p: f"{chat_id}~{p}" for p in [g["facilitator"], *g["members"]]
                if self.get_conversation(f"{chat_id}~{p}") is not None}

    def lane_ids(self, chat_id: str | None = None) -> list[str]:
        """Every lane conversation of a group (former members' included), or of all groups when ``chat_id`` is None."""
        sql, args = "SELECT chat_id FROM conversations WHERE kind = ?", [KIND_LANE]
        if chat_id is not None:
            sql += " AND parent_chat_id = ?"
            args.append(chat_id)
        with self._lock:
            return [r["chat_id"] for r in self._db.execute(sql + " ORDER BY rowid", args)]

    def groups_in_request(self) -> list[dict]:
        """``get_group`` of every group whose request is not idle."""
        with self._lock:
            ids = [r["chat_id"] for r in self._db.execute("SELECT chat_id FROM groups WHERE request_state != 'idle'")]
            return [self.get_group(i) for i in ids]

    def mirror_message(self, chat_id: str, source: dict, author_profile: str, *, content: str | None = None,
                       update: bool = True) -> tuple[dict | None, bool]:
        """The group copy of a lane row ``source`` (keyed by its id, so a restart keeps the pairing): created on first
        sight with ``author_profile``, then kept in step with the source's content, status, tool and thinking
        (``update=False``: never changed once made). ``content`` replaces the source text. (row, created); (None,
        False) when the group is gone or there was nothing to change."""
        key = f"g:{source['id']}"
        text = source["content"] if content is None else content
        with self._lock:
            row = self._db.execute("SELECT id FROM messages WHERE platform_message_id = ? AND chat_id = ?",
                                   (key, chat_id)).fetchone()
            if row is None:
                msg = self.add_message(chat_id, source["role"], text, status=source["status"], platform_message_id=key,
                                       prompt_id=source.get("prompt_id"), tool=source.get("tool"),
                                       author_profile=author_profile)
                if msg is not None and source.get("reasoning") is not None:
                    msg = self.update_message_reasoning(msg["id"], source["reasoning"], source.get("reasoning_ms"))
                return msg, msg is not None
            if not update:
                return None, False
            self._db.execute(
                "UPDATE messages SET content = ?, status = ?, tool = ?, reasoning = ?, reasoning_ms = ?, updated_at = ?"
                " WHERE id = ?",
                (text, source["status"], json.dumps(source["tool"], ensure_ascii=False) if source.get("tool") else None,
                 source.get("reasoning"), source.get("reasoning_ms"), _now(), row["id"]))
            self._db.commit()
            return self._get_message("id", row["id"]), False

    def group_of_lane(self, lane_id: str) -> tuple[str, str] | None:
        """(group chat_id, profile) for a lane conversation, else None."""
        conv = self.get_conversation(lane_id)
        if conv is None or conv.get("kind") != KIND_LANE or not conv.get("parent_chat_id"):
            return None
        return conv["parent_chat_id"], lane_id[len(conv["parent_chat_id"]) + 1:]

    def route_candidates(self, *, days: int = 30, limit: int = 20, now: datetime | None = None) -> list[dict]:
        """Titled, unarchived conversations active within `days`, newest first (topic-router candidates), each with
        its ``profile`` (None = default). Groups and lanes are never candidates (a message routed into one would bypass
        the group runner)."""
        cutoff = ((now or datetime.now().astimezone()) - timedelta(days=days)).isoformat(timespec="microseconds")
        with self._lock:
            rows = self._db.execute(
                "SELECT chat_id, title, summary, last_active_at, profile FROM conversations"
                f" WHERE kind IS NULL AND archived = 0 AND title IS NOT NULL AND {_NOT_SECRET} AND last_active_at >= ?"
                " ORDER BY last_active_at DESC, rowid DESC LIMIT ?",
                (cutoff, limit),
            ).fetchall()
        return [dict(r) for r in rows]

    def messages_since_summary(self, chat_id: str) -> int:
        with self._lock:
            row = self._db.execute(
                "SELECT COUNT(*) AS n FROM messages m JOIN conversations c ON c.chat_id = m.chat_id"
                " WHERE m.chat_id = ? AND m.role IN ('user', 'assistant') AND m.status = 'final'"
                " AND (c.summarized_at IS NULL OR m.created_at > c.summarized_at)",
                (chat_id,),
            ).fetchone()
        return row["n"]

    def recent_dialogue(self, chat_id: str, limit: int = 12) -> list[dict]:
        """Last `limit` finished user/assistant turns, oldest first."""
        with self._lock:
            rows = self._db.execute(
                "SELECT role, content FROM messages WHERE chat_id = ?"
                " AND role IN ('user', 'assistant') AND status = 'final'"
                " ORDER BY created_at DESC, rowid DESC LIMIT ?",
                (chat_id, limit),
            ).fetchall()
        return [dict(r) for r in reversed(rows)]

    def set_summary(self, chat_id: str, summary: str) -> dict | None:
        with self._lock:
            self._db.execute(
                "UPDATE conversations SET summary = ?, summarized_at = ? WHERE chat_id = ?",
                (summary, _now(), chat_id),
            )
            self._db.commit()
        return self.get_conversation(chat_id)

    # --- messages ---

    def _get_message(self, where: str, arg: str) -> dict | None:
        row = self._db.execute(f"SELECT * FROM messages WHERE {where} = ?", (arg,)).fetchone()
        return self._message_dict(row) if row else None

    def _message_dict(self, row) -> dict:
        """A message row plus its public ``attachments`` (always a list)."""
        d = dict(row)
        raw_tool = d.get("tool")
        d["tool"] = json.loads(raw_tool) if raw_tool else None  # structured tool call (role="tool" rows), else null
        raw_handoff = d.pop("handoff_json", None)
        d["handoff"] = json.loads(raw_handoff) if raw_handoff else None  # a hand-off card's state, else null
        d["attachments"] = [public_attachment(a) for a in self._attachment_rows(d["id"])]
        return d

    def _attachment_rows(self, message_id: str) -> list[dict]:
        return [dict(r) for r in self._db.execute(
            "SELECT * FROM attachments WHERE message_id = ? ORDER BY created_at, rowid", (message_id,))]

    def get_message_by_client_msg_id(self, client_msg_id: str) -> dict | None:
        with self._lock:
            return self._get_message("client_msg_id", client_msg_id)

    def get_message(self, msg_id: str) -> dict | None:
        with self._lock:
            return self._get_message("id", msg_id)

    def add_message(
        self,
        chat_id: str,
        role: str,
        content: str,
        *,
        status: str = "final",
        platform_message_id: str | None = None,
        client_msg_id: str | None = None,
        route_candidate: dict | None = None,
        profile_route: str | None = None,
        via: str | None = None,
        prompt_id: str | None = None,
        tool: dict | None = None,
        touch: bool = True,
        queued: bool = False,
        attachment_ids: list[str] | None = None,
        author_profile: str | None = None,
        link_chat_id: str | None = None,
    ) -> dict | None:
        """``touch=False`` leaves the conversation's ``last_active_at`` alone (a bookkeeping line, not activity).
        ``queued=True`` stores a user row as ``queued`` (held until the running turn ends) instead of ``pending``.
        ``profile_route`` ("auto" | "chosen") records how the first message of a new conversation got its profile, so
        a retry can answer with it.
        ``via`` ("voice" or None) marks a turn spoken in a call.
        ``attachment_ids`` are linked to the new row in the same transaction; ValueError (nothing stored) when one
        is unknown or already linked.
        ``author_profile``: the group member whose line this is (None = not a member's line).
        ``link_chat_id``: the conversation a line leads to (the group a proposal became), else None.
        None when the conversation does not exist (e.g. deleted meanwhile): no orphan row is stored."""
        with self._lock:
            if client_msg_id is not None:
                existing = self._get_message("client_msg_id", client_msg_id)
                if existing:
                    return existing
            if self._db.execute("SELECT 1 FROM conversations WHERE chat_id = ?", (chat_id,)).fetchone() is None:
                return None
            msg_id = f"m_{uuid.uuid4().hex}"
            now = _now()
            dispatch_state = (DISPATCH_QUEUED if queued else DISPATCH_PENDING) if role == "user" else None
            self._db.execute(
                "INSERT INTO messages(id, chat_id, role, content, status, created_at, updated_at,"
                " platform_message_id, client_msg_id, dispatch_state, route_candidate, prompt_id, tool, profile_route, via,"
                " author_profile, link_chat_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (msg_id, chat_id, role, content, status, now, now, platform_message_id, client_msg_id,
                 dispatch_state, json.dumps(route_candidate, ensure_ascii=False) if route_candidate else None, prompt_id,
                 json.dumps(tool, ensure_ascii=False) if tool else None, profile_route, via, author_profile,
                 link_chat_id),
            )
            if attachment_ids and not self._link_attachments(msg_id, attachment_ids):
                self._db.rollback()
                raise ValueError("attachments are unknown or already used")
            if role == "user":  # sending to an archived conversation brings it back, unless it was handed off
                self._db.execute("UPDATE conversations SET archived = 0 WHERE chat_id = ?"
                                 " AND continued_to_chat_id IS NULL", (chat_id,))
            if touch:
                self._db.execute(
                    "UPDATE conversations SET last_active_at = ? WHERE chat_id = ?", (now, chat_id)
                )
            if role == "user":
                self._db.execute(  # a secret conversation never takes its first message as a title
                    f"UPDATE conversations SET title = ? WHERE chat_id = ? AND title IS NULL AND {_NOT_SECRET}",
                    (content[:_TITLE_LEN] or self._first_attachment_name(msg_id) or None, chat_id),
                )
            self._db.commit()
            return self._get_message("id", msg_id)

    def _first_attachment_name(self, message_id: str) -> str | None:
        row = self._db.execute(
            "SELECT name FROM attachments WHERE message_id = ? ORDER BY created_at, rowid LIMIT 1",
            (message_id,)).fetchone()
        return row["name"][:_TITLE_LEN] if row else None

    # --- attachments ---

    def add_attachment(self, kind: str, name: str, mime: str, size: int, path: str,
                       data: bytes | None = None) -> dict:
        """Record an uploaded file (not yet linked to a message). Returns the full row, path included.
        ``data`` is also kept as the plugin's own copy (``attachment_file``, mode 0600), written before the row."""
        att_id = f"a_{uuid.uuid4().hex}"
        if data is not None:
            self._write_attachment_file(att_id, data)
        try:
            with self._lock:
                self._db.execute(
                    "INSERT INTO attachments(id, message_id, kind, name, mime, size, path, created_at)"
                    " VALUES (?, NULL, ?, ?, ?, ?, ?, ?)", (att_id, kind, name, mime, size, path, _now()))
                self._db.commit()
                return self.get_attachment(att_id)
        except Exception:
            self._remove_attachment_files([att_id])
            raise

    def attachment_file(self, att_id: str) -> Path:
        """Where the plugin keeps its own copy of an upload (it may be missing for rows from before copies)."""
        return self.attachments_dir / Path(att_id).name

    def _write_attachment_file(self, att_id: str, data: bytes) -> None:
        self.attachments_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        target = self.attachment_file(att_id)
        tmp = target.with_name(target.name + ".part")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(data)
            os.replace(tmp, target)
        except BaseException:
            tmp.unlink(missing_ok=True)
            raise

    def _remove_attachment_files(self, att_ids: list[str]) -> None:
        for att_id in att_ids:
            try:
                self.attachment_file(att_id).unlink(missing_ok=True)
            except OSError:
                pass

    def set_attachment_path(self, att_id: str, path: str) -> None:
        """Point a row at a fresh core cache file (the old one was pruned by core)."""
        with self._lock:
            self._db.execute("UPDATE attachments SET path = ? WHERE id = ?", (path, att_id))
            self._db.commit()

    def get_attachment(self, att_id: str) -> dict | None:
        with self._lock:
            row = self._db.execute("SELECT * FROM attachments WHERE id = ?", (att_id,)).fetchone()
        return dict(row) if row else None

    def check_attachments(self, ids: list[str]) -> bool:
        """True when ``ids`` is 1..MAX_ATTACHMENTS distinct, existing, not yet linked attachments."""
        with self._lock:
            return self._attachments_free(ids)

    def _attachments_free(self, ids: list[str]) -> bool:
        if not ids or len(ids) > MAX_ATTACHMENTS or len(set(ids)) != len(ids):
            return False
        marks = ",".join("?" * len(ids))
        n = self._db.execute(
            f"SELECT COUNT(*) AS n FROM attachments WHERE id IN ({marks}) AND message_id IS NULL", ids).fetchone()["n"]
        return n == len(ids)

    def _link_attachments(self, message_id: str, ids: list[str]) -> bool:
        if not self._attachments_free(ids):
            return False
        marks = ",".join("?" * len(ids))
        cur = self._db.execute(
            f"UPDATE attachments SET message_id = ? WHERE message_id IS NULL AND id IN ({marks})", [message_id, *ids])
        return cur.rowcount == len(ids)

    def attachments_for(self, message_id: str) -> list[dict]:
        """The message's attachments in upload order, full rows (path included)."""
        with self._lock:
            return self._attachment_rows(message_id)

    def move_attachments(self, from_message_id: str, to_message_id: str, *, drop_queued_source: bool = False) -> bool:
        """Re-link attachments to another message; both rows' ``updated_at`` move so ``since`` sync refetches them.
        A target conversation still without a title takes the first attachment's name (attachment-only message).
        ``drop_queued_source`` also deletes the source row in the same transaction if it is still ``queued`` (so
        the queue never hands it off); returns True when it was deleted."""
        with self._lock:
            self._db.execute(
                "UPDATE attachments SET message_id = ? WHERE message_id = ?", (to_message_id, from_message_id))
            now = _now()
            self._db.execute("UPDATE messages SET updated_at = ? WHERE id IN (?, ?)",
                             (now, from_message_id, to_message_id))
            target = self._db.execute("SELECT chat_id FROM messages WHERE id = ?", (to_message_id,)).fetchone()
            name = self._first_attachment_name(to_message_id)
            if target is not None and name:
                self._db.execute("UPDATE conversations SET title = ? WHERE chat_id = ? AND title IS NULL",
                                 (name, target["chat_id"]))
            dropped = False
            if drop_queued_source:
                dropped = self._db.execute("DELETE FROM messages WHERE id = ? AND dispatch_state = ?",
                                           (from_message_id, DISPATCH_QUEUED)).rowcount == 1
            self._db.commit()
            return dropped

    def purge_orphan_attachments(self, older_than_hours: float = 24) -> int:
        """Delete attachment rows that were never linked to a message and are older than the cutoff, with the
        plugin's copies (and stray copies without a row, e.g. from a crash mid-upload). The core cache files
        belong to Hermes core and stay. Returns the number of rows removed."""
        cutoff_dt = datetime.now().astimezone() - timedelta(hours=older_than_hours)
        cutoff = cutoff_dt.isoformat(timespec="microseconds")
        with self._lock:
            ids = [r["id"] for r in self._db.execute(
                "SELECT id FROM attachments WHERE message_id IS NULL AND created_at < ?", (cutoff,))]
            cur = self._db.execute(
                "DELETE FROM attachments WHERE message_id IS NULL AND created_at < ?", (cutoff,))
            self._db.commit()
            removed = cur.rowcount
            known = {r["id"] for r in self._db.execute("SELECT id FROM attachments")}
        self._remove_attachment_files(ids)
        try:
            strays = [p for p in self.attachments_dir.iterdir()
                      if p.name.removesuffix(".part") not in known and p.stat().st_mtime < cutoff_dt.timestamp()]
        except OSError:
            strays = []
        for p in strays:
            p.unlink(missing_ok=True)
        return removed

    @staticmethod
    def route_candidate(message: dict) -> dict | None:
        """The router candidate a user message was auto-routed with ({chat_id, title, confidence}), else None."""
        raw = message.get("route_candidate")
        return json.loads(raw) if raw else None

    def update_message_by_platform_id(
        self, platform_message_id: str, content: str, status: str
    ) -> dict | None:
        with self._lock:
            row = self._get_message("platform_message_id", platform_message_id)
            if not row:
                return None
            if row["status"] == STATUS_INTERRUPTED:  # stopped by the owner: the cancelled turn's late edits are dropped
                return row
            self._db.execute(
                "UPDATE messages SET content = ?, status = ?, updated_at = ? WHERE id = ?",
                (content, status, _now(), row["id"]),
            )
            self._db.commit()
            return self._get_message("id", row["id"])

    def update_message_tool(self, msg_id: str, tool: dict, content: str | None = None) -> dict | None:
        """Replace a tool row's structured ``tool`` (and optionally its fallback text); None when the row is gone."""
        with self._lock:
            if self._get_message("id", msg_id) is None:
                return None
            if content is None:
                self._db.execute("UPDATE messages SET tool = ?, updated_at = ? WHERE id = ?",
                                 (json.dumps(tool, ensure_ascii=False), _now(), msg_id))
            else:
                self._db.execute("UPDATE messages SET tool = ?, content = ?, updated_at = ? WHERE id = ?",
                                 (json.dumps(tool, ensure_ascii=False), content, _now(), msg_id))
            self._db.commit()
            return self._get_message("id", msg_id)

    def update_message_reasoning(self, msg_id: str, reasoning: str, reasoning_ms: int | None) -> dict | None:
        """Set a row's thinking text and duration (touches nothing else); None when the row is gone."""
        with self._lock:
            if self._get_message("id", msg_id) is None:
                return None
            self._db.execute("UPDATE messages SET reasoning = ?, reasoning_ms = ?, updated_at = ? WHERE id = ?",
                             (reasoning, reasoning_ms, _now(), msg_id))
            self._db.commit()
            return self._get_message("id", msg_id)

    def latest_streaming_assistant(self, chat_id: str, since: str) -> dict | None:
        """The newest assistant row of the chat still streaming and created at/after ``since`` (ISO), else None."""
        with self._lock:
            row = self._db.execute(
                "SELECT id FROM messages WHERE chat_id = ? AND role = 'assistant' AND status = 'streaming'"
                " AND created_at >= ? ORDER BY created_at DESC, rowid DESC LIMIT 1", (chat_id, since)).fetchone()
            return self._get_message("id", row["id"]) if row else None

    def latest_reply(self, chat_id: str, since: str | None = None) -> dict | None:
        """The newest non-empty assistant row of the chat (created at/after ``since`` when given), else None."""
        sql = "SELECT id FROM messages WHERE chat_id = ? AND role = 'assistant' AND content != ''"
        params: tuple = (chat_id,)
        if since is not None:
            sql += " AND created_at >= ?"
            params += (since,)
        with self._lock:
            row = self._db.execute(sql + " ORDER BY created_at DESC, rowid DESC LIMIT 1", params).fetchone()
            return self._get_message("id", row["id"]) if row else None

    def has_reply_before(self, chat_id: str, before: str) -> bool:
        """Whether the chat has a non-empty assistant row created before ``before``."""
        with self._lock:
            return self._db.execute(
                "SELECT 1 FROM messages WHERE chat_id = ? AND role = 'assistant' AND content != '' AND created_at < ?"
                " LIMIT 1", (chat_id, before)).fetchone() is not None

    def settle_running_tools(self, chat_id: str | None = None) -> list[dict]:
        """Mark tool cards left ``running`` as failed — all chats (a gateway restart) or one chat (its turn ended or
        was stopped before the end hook came); returns the swept rows."""
        # The LIKE only narrows the scan (the tool JSON is written by json.dumps with its default separators); the
        # parsed status decides.
        sql = "SELECT id, tool FROM messages WHERE tool IS NOT NULL AND tool LIKE '%\"status\": \"running\"%'"
        params: tuple = ()
        if chat_id is not None:
            sql += " AND chat_id = ?"
            params = (chat_id,)
        with self._lock:
            rows = self._db.execute(sql, params).fetchall()
            ids = []
            for row in rows:
                tool = json.loads(row["tool"])
                if tool.get("status") == "running":
                    tool["status"] = "failed"
                    self._db.execute("UPDATE messages SET tool = ?, updated_at = ? WHERE id = ?",
                                     (json.dumps(tool, ensure_ascii=False), _now(), row["id"]))
                    ids.append(row["id"])
            self._db.commit()
            return [self._get_message("id", i) for i in ids]

    def interrupt_streaming(self, chat_id: str) -> list[dict]:
        """Mark the chat's streaming assistant rows ``interrupted`` (the owner stopped the reply); returns them."""
        with self._lock:
            ids = [r["id"] for r in self._db.execute(
                "SELECT id FROM messages WHERE chat_id = ? AND role = 'assistant' AND status = 'streaming'",
                (chat_id,))]
            now = _now()
            for msg_id in ids:
                self._db.execute(
                    "UPDATE messages SET status = ?, updated_at = ? WHERE id = ?", (STATUS_INTERRUPTED, now, msg_id))
            self._db.commit()
            return [self._get_message("id", msg_id) for msg_id in ids]

    def finalize_streaming(self) -> list[dict]:
        """Mark rows left ``streaming`` (e.g. by a gateway restart mid-reply) as final; returns the swept rows."""
        with self._lock:
            ids = [r["id"] for r in self._db.execute("SELECT id FROM messages WHERE status = 'streaming'")]
            now = _now()
            for msg_id in ids:
                self._db.execute(
                    "UPDATE messages SET status = 'final', updated_at = ? WHERE id = ?", (now, msg_id))
            self._db.commit()
            return [self._get_message("id", msg_id) for msg_id in ids]

    def fail_stuck_dispatches(self) -> list[dict]:
        """Atomically mark every hand-off left ``pending`` (e.g. by a gateway restart) as failed; returns those rows."""
        with self._lock:
            ids = [r["id"] for r in self._db.execute(
                "SELECT id FROM messages WHERE dispatch_state = ?", (DISPATCH_PENDING,))]
            now = _now()
            for msg_id in ids:
                self._db.execute(
                    "UPDATE messages SET dispatch_state = ?, updated_at = ? WHERE id = ?",
                    (DISPATCH_FAILED, now, msg_id))
            self._db.commit()
            return [self._get_message("id", msg_id) for msg_id in ids]

    def next_queued(self, chat_id: str) -> dict | None:
        """The conversation's oldest ``queued`` message (FIFO), or None."""
        with self._lock:
            row = self._db.execute(
                "SELECT id FROM messages WHERE chat_id = ? AND dispatch_state = ?"
                " ORDER BY created_at, rowid LIMIT 1", (chat_id, DISPATCH_QUEUED)).fetchone()
            return self._get_message("id", row["id"]) if row else None

    def next_queued_after(self, chat_id: str, seen: set) -> str | None:
        """Id of a queued message of the chat that is not in ``seen``, or None."""
        with self._lock:
            for r in self._db.execute(
                    "SELECT id FROM messages WHERE chat_id = ? AND dispatch_state = ? ORDER BY created_at, rowid",
                    (chat_id, DISPATCH_QUEUED)):
                if r["id"] not in seen:
                    return r["id"]
        return None

    def chats_with_queued(self) -> list[str]:
        with self._lock:
            return [r["chat_id"] for r in self._db.execute(
                "SELECT DISTINCT chat_id FROM messages WHERE dispatch_state = ?", (DISPATCH_QUEUED,))]

    def claim_queued(self, msg_id: str) -> bool:
        """Atomically move a queued message to pending; True only for the one caller that may hand it off
        (a concurrent cancel_queued makes this False, and the reverse). created_at is restamped to the handoff
        time so the message sorts where its turn starts, after the replies to the turn it waited behind."""
        with self._lock:
            now = _now()
            cur = self._db.execute(
                "UPDATE messages SET dispatch_state = ?, created_at = ?, updated_at = ? WHERE id = ? AND dispatch_state = ?",
                (DISPATCH_PENDING, now, now, msg_id, DISPATCH_QUEUED))
            self._db.commit()
            return cur.rowcount == 1

    def cancel_queued(self, msg_id: str) -> bool:
        """Atomically delete a message that is still ``queued`` (with its attachments and their plugin copies);
        False when it was already handed off (or is gone)."""
        att_ids: list[str] = []
        with self._lock:
            cur = self._db.execute(
                "DELETE FROM messages WHERE id = ? AND dispatch_state = ?", (msg_id, DISPATCH_QUEUED))
            deleted = cur.rowcount == 1
            if deleted:
                att_ids = [r["id"] for r in self._db.execute(
                    "SELECT id FROM attachments WHERE message_id = ?", (msg_id,))]
                self._db.execute("DELETE FROM attachments WHERE message_id = ?", (msg_id,))
            self._db.commit()
        self._remove_attachment_files(att_ids)
        return deleted

    def set_dispatch_state(self, msg_id: str, state: str, error: str | None = None) -> dict | None:
        """``error``: a fixed reason code for a failed hand-off (e.g. ``profile_unavailable``); any other
        transition clears it."""
        with self._lock:
            self._db.execute(
                "UPDATE messages SET dispatch_state = ?, dispatch_error = ?, updated_at = ? WHERE id = ?",
                (state, error, _now(), msg_id))
            self._db.commit()
            return self._get_message("id", msg_id)

    def claim_failed_dispatch(self, msg_id: str, *, queued: bool = False) -> bool:
        """Atomically move a failed hand-off back to pending (or to ``queued`` when a reply is running); True only
        for the one caller that may re-send it."""
        with self._lock:
            now = _now()
            cur = self._db.execute(
                "UPDATE messages SET dispatch_state = ?, dispatch_error = NULL, created_at = ?, updated_at = ?"
                " WHERE id = ? AND dispatch_state = ?",
                (DISPATCH_QUEUED if queued else DISPATCH_PENDING, now, now, msg_id, DISPATCH_FAILED))
            self._db.commit()
            return cur.rowcount == 1

    def list_messages(
        self,
        chat_id: str,
        *,
        before: str | None = None,
        after: str | None = None,
        around: str | None = None,
        since: str | None = None,
        limit: int = 50,
    ) -> list[dict]:
        """Messages in ascending created_at order (ties by rowid).

        `since` returns messages with updated_at > since ordered by
        (updated_at, rowid) so the last row's updated_at is a safe cursor (up to
        `limit`). `after` returns the oldest `limit` messages with created_at > after.
        `around` (a message id of this chat) returns the limit//2 newest rows before it, every
        row sharing its created_at, and limit//2 after it; LookupError when the id is not in the chat.
        Otherwise returns the newest `limit` messages (optionally created before `before`).
        """
        if around is not None:
            with self._lock:
                target = self._db.execute(
                    "SELECT created_at FROM messages WHERE id = ? AND chat_id = ?", (around, chat_id)).fetchone()
                if target is None:
                    raise LookupError(around)
                t = target["created_at"]
                half = max(limit // 2, 0)
                older = self._db.execute(
                    "SELECT * FROM messages WHERE chat_id = ? AND created_at < ?"
                    " ORDER BY created_at DESC, rowid DESC LIMIT ?", (chat_id, t, half)).fetchall()
                older = self._whole_boundary_group(chat_id, older, half, desc=True)
                same = self._db.execute(
                    "SELECT * FROM messages WHERE chat_id = ? AND created_at = ? ORDER BY rowid ASC",
                    (chat_id, t)).fetchall()
                newer = self._db.execute(
                    "SELECT * FROM messages WHERE chat_id = ? AND created_at > ?"
                    " ORDER BY created_at ASC, rowid ASC LIMIT ?", (chat_id, t, half)).fetchall()
                newer = self._whole_boundary_group(chat_id, newer, half, desc=False)
                return [self._message_dict(r) for r in [*reversed(older), *same, *newer]]
        if after is not None:
            with self._lock:
                rows = self._db.execute(
                    "SELECT * FROM messages WHERE chat_id = ? AND created_at > ?"
                    " ORDER BY created_at ASC, rowid ASC LIMIT ?", (chat_id, after, limit)).fetchall()
                rows = self._whole_boundary_group(chat_id, rows, limit, desc=False)
                return [self._message_dict(r) for r in rows]
        sql = "SELECT * FROM messages WHERE chat_id = ?"
        args: list = [chat_id]
        if before is not None:
            sql += " AND created_at < ?"
            args.append(before)
        if since is not None:
            sql += " AND updated_at > ? ORDER BY updated_at ASC, rowid ASC LIMIT ?"
            args += [since, limit]
            with self._lock:
                return [self._message_dict(r) for r in self._db.execute(sql, args).fetchall()]
        sql += " ORDER BY created_at DESC, rowid DESC LIMIT ?"
        args.append(limit)
        with self._lock:
            fetched = self._whole_boundary_group(
                chat_id, self._db.execute(sql, args).fetchall(), limit, desc=True)
            rows = [self._message_dict(r) for r in fetched]
        rows.reverse()
        return rows

    def _whole_boundary_group(self, chat_id: str, rows: list, limit: int, *, desc: bool) -> list:
        """When a LIMIT cut lands inside a group of rows sharing the last row's created_at, extend the page to the
        whole group (so the next ``before=<first created_at>`` / ``after=<last created_at>`` cursor skips nothing).
        A page can therefore exceed `limit` by the rest of that group. Caller holds the lock."""
        if not rows or len(rows) < limit:
            return rows
        edge = rows[-1]["created_at"]
        group = self._db.execute(
            "SELECT * FROM messages WHERE chat_id = ? AND created_at = ?"
            f" ORDER BY rowid {'DESC' if desc else 'ASC'}", (chat_id, edge)).fetchall()
        return [r for r in rows if r["created_at"] != edge] + group

    def window_flags(
        self, chat_id: str, rows: list[dict], *, before: str | None = None, after: str | None = None,
    ) -> tuple[bool, bool]:
        """(has_older, has_newer) for a returned window: are there messages with created_at before its first row /
        after its last row (the cursors the paging parameters use). An empty window falls back to the request cursor."""
        first = rows[0]["created_at"] if rows else (after if after is not None else before)
        last = rows[-1]["created_at"] if rows else (before if before is not None else after)
        with self._lock:
            older = newer = False
            if first is not None:
                # empty `before` window: nothing is older than the cursor itself; empty `after`: the cursor row is older
                op = "<=" if (not rows and after is not None) else "<"
                older = self._db.execute(
                    f"SELECT EXISTS(SELECT 1 FROM messages WHERE chat_id = ? AND created_at {op} ?)",
                    (chat_id, first)).fetchone()[0] == 1
            if last is not None:
                op = ">=" if (not rows and before is not None) else ">"
                newer = self._db.execute(
                    f"SELECT EXISTS(SELECT 1 FROM messages WHERE chat_id = ? AND created_at {op} ?)",
                    (chat_id, last)).fetchone()[0] == 1
        return older, newer

    # --- profile hand-off ---

    def conversation_by_handoff_id(self, client_handoff_id: str) -> tuple[dict | None, str | None]:
        """(the conversation a hand-off with this client id made, the chat it was handed off from), or (None, None)."""
        with self._lock:
            row = self._db.execute("SELECT * FROM conversations WHERE handoff_client_id = ?",
                                   (client_handoff_id,)).fetchone()
            return (self._conversation_dict(row), row["continued_from_chat_id"]) if row else (None, None)

    def create_handoff(self, source_id: str, profile: str | None, client_handoff_id: str, title: str | None,
                       prepare, card, *, card_text: str, out_text: str) -> tuple[dict, dict | None, dict | None, bool]:
        """Hand ``source_id`` off to a new conversation pinned to ``profile`` (None = default), in one transaction:
        the new conversation with its carry block (``prepare(rows, prior block)``, from the source's rows as they are
        now: [{role, content, status, attachments: [names], via}]) and card message (``card(block)`` as its
        ``handoff``), the links both ways (the source's ``continued_to`` is replaced by the latest), the marker at the
        end of the source, and the source archived (and unpinned). Returns (new conversation, card, marker, True), or
        (the conversation made earlier, None, None, False) for a repeated ``client_handoff_id``. LookupError when the
        source is gone; ValueError when the id belongs to another chat's hand-off; any failure stores nothing."""
        with self._lock:
            done = self._db.execute("SELECT * FROM conversations WHERE handoff_client_id = ?",
                                    (client_handoff_id,)).fetchone()
            if done is not None:
                if done["continued_from_chat_id"] != source_id:
                    raise ValueError("client_handoff_id already used")
                return self._conversation_dict(done), None, None, False
            source = self._db.execute("SELECT * FROM conversations WHERE chat_id = ?", (source_id,)).fetchone()
            if source is None:
                raise LookupError(source_id)
            rows = [{"role": r["role"], "content": r["content"], "status": r["status"], "via": r["via"],
                     "attachments": [a["name"] for a in self._attachment_rows(r["id"])]}
                    for r in self._db.execute("SELECT * FROM messages WHERE chat_id = ? ORDER BY created_at, rowid",
                                              (source_id,))]
            block = prepare(rows, json.loads(source["handoff_json"]) if source["handoff_json"] else None)
            chat_id, card_id, out_id = f"c_{uuid.uuid4().hex}", f"m_{uuid.uuid4().hex}", f"m_{uuid.uuid4().hex}"
            block["card_id"] = card_id
            now = _now()
            try:
                self._db.execute(
                    "INSERT INTO conversations(chat_id, title, summary, created_at, last_active_at, archived, profile,"
                    " title_is_manual, continued_from_chat_id, handoff_json, handoff_client_id)"
                    " VALUES (?, ?, NULL, ?, ?, 0, ?, ?, ?, ?, ?)",
                    (chat_id, title, now, now, profile, int(title is not None), source_id,
                     json.dumps(block, ensure_ascii=False), client_handoff_id))
                for msg_id, chat, text, via, link, handoff in (
                        (card_id, chat_id, card_text, VIA_IN, source_id, json.dumps(card(block), ensure_ascii=False)),
                        (out_id, source_id, out_text, VIA_OUT, chat_id, None)):
                    self._db.execute(
                        "INSERT INTO messages(id, chat_id, role, content, status, created_at, updated_at, via,"
                        " link_chat_id, handoff_json) VALUES (?, ?, 'system', ?, 'final', ?, ?, ?, ?, ?)",
                        (msg_id, chat, text, now, now, via, link, handoff))
                self._db.execute(
                    "UPDATE conversations SET continued_to_chat_id = ?, archived = 1, pinned_at = NULL WHERE chat_id = ?",
                    (chat_id, source_id))
                self._db.commit()
            except Exception:
                self._db.rollback()
                raise
            return (self.get_conversation(chat_id), self._get_message("id", card_id), self._get_message("id", out_id),
                    True)

    def handoff_block(self, chat_id: str) -> dict | None:
        """The carry block of a conversation made by a hand-off (see handoff.py), else None."""
        with self._lock:
            row = self._db.execute("SELECT handoff_json FROM conversations WHERE chat_id = ?", (chat_id,)).fetchone()
        return json.loads(row["handoff_json"]) if row and row["handoff_json"] else None

    def update_handoff(self, chat_id: str, change) -> dict | None:
        """Apply ``change(block) -> (block, card) | None`` under the lock: the block and its card message are written
        together. Returns the updated card message, or None when nothing changed (no block, or ``change`` said no)."""
        with self._lock:
            block = self.handoff_block(chat_id)
            result = change(block) if block is not None else None
            if result is None:
                return None
            block, card = result
            self._db.execute("UPDATE conversations SET handoff_json = ? WHERE chat_id = ?",
                             (json.dumps(block, ensure_ascii=False), chat_id))
            self._db.execute("UPDATE messages SET handoff_json = ?, updated_at = ? WHERE id = ?",
                             (json.dumps(card, ensure_ascii=False), _now(), block["card_id"]))
            self._db.commit()
            return self._get_message("id", block["card_id"])

    def consume_handoff(self, chat_id: str) -> None:
        """The carry block went to core with the first message: it is never sent again (the card stays as it is)."""
        with self._lock:
            block = self.handoff_block(chat_id)
            if block is None or block.get("consumed"):
                return
            block["consumed"] = True
            self._db.execute("UPDATE conversations SET handoff_json = ? WHERE chat_id = ?",
                             (json.dumps(block, ensure_ascii=False), chat_id))
            self._db.commit()

    def handoff_chats(self, state: str) -> list[str]:
        """Conversations whose carry block is in ``state``."""
        with self._lock:
            rows = self._db.execute(
                "SELECT chat_id, handoff_json FROM conversations WHERE handoff_json IS NOT NULL").fetchall()
        return [r["chat_id"] for r in rows if json.loads(r["handoff_json"]).get("state") == state]

    # --- pending context (carried into the next dispatch of a conversation) ---

    def set_pending_context(self, chat_id: str, text: str) -> None:
        with self._lock:
            self._db.execute("UPDATE conversations SET pending_context = ? WHERE chat_id = ?", (text, chat_id))
            self._db.commit()

    def pop_pending_context(self, chat_id: str) -> str | None:
        """Read the pending context and clear it; None when there is none."""
        with self._lock:
            row = self._db.execute(
                "SELECT pending_context FROM conversations WHERE chat_id = ?", (chat_id,)).fetchone()
            if not row or row["pending_context"] is None:
                return None
            self._db.execute("UPDATE conversations SET pending_context = NULL WHERE chat_id = ?", (chat_id,))
            self._db.commit()
            return row["pending_context"]

    # --- prompts (approval / clarify cards) ---

    @staticmethod
    def _prompt_row(row) -> dict | None:
        if not row:
            return None
        d = dict(row)
        d["payload"] = json.loads(d.pop("payload_json"))
        return d

    def add_prompt(
        self,
        kind: str,
        chat_id: str,
        payload: dict,
        *,
        session_key: str | None = None,
        clarify_id: str | None = None,
        message_id: str | None = None,
    ) -> dict:
        prompt_id = f"p_{uuid.uuid4().hex}"
        with self._lock:
            self._db.execute(
                "INSERT INTO prompts(id, kind, chat_id, session_key, clarify_id, message_id, payload_json,"
                " state, answer, created_at, resolved_at) VALUES (?, ?, ?, ?, ?, ?, ?, 'open', NULL, ?, NULL)",
                (prompt_id, kind, chat_id, session_key, clarify_id, message_id,
                 json.dumps(payload, ensure_ascii=False), _now()),
            )
            self._db.commit()
        return self.get_prompt(prompt_id)

    def _get_prompt_where(self, where: str, arg: str) -> dict | None:
        with self._lock:
            row = self._db.execute(
                f"SELECT * FROM prompts WHERE {where} = ? ORDER BY rowid DESC LIMIT 1", (arg,)).fetchone()
        return self._prompt_row(row)

    def get_prompt(self, prompt_id: str) -> dict | None:
        return self._get_prompt_where("id", prompt_id)

    def get_prompt_by_message_id(self, message_id: str) -> dict | None:
        return self._get_prompt_where("message_id", message_id)

    def get_prompt_by_clarify_id(self, clarify_id: str) -> dict | None:
        return self._get_prompt_where("clarify_id", clarify_id)

    def get_prompt_by_session_key(self, session_key: str) -> dict | None:
        return self._get_prompt_where("session_key", session_key)

    def update_prompt_payload(self, prompt_id: str, payload: dict) -> dict | None:
        """Replace a prompt's payload (nothing else); None if unknown."""
        with self._lock:
            self._db.execute("UPDATE prompts SET payload_json = ? WHERE id = ?",
                             (json.dumps(payload, ensure_ascii=False), prompt_id))
            self._db.commit()
        return self.get_prompt(prompt_id)

    def open_prompts(self, chat_id: str) -> list[dict]:
        """The conversation's prompts still waiting for an answer, oldest first."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM prompts WHERE chat_id = ? AND state = 'open' ORDER BY rowid", (chat_id,)).fetchall()
        return [self._prompt_row(r) for r in rows]

    def close_prompt(self, prompt_id: str, state: str, answer: str | None = None) -> dict | None:
        """Atomically close an open prompt (and resolve its inbox items); None if unknown or already closed."""
        with self._lock:
            now = _now()
            cur = self._db.execute(
                "UPDATE prompts SET state = ?, answer = ?, resolved_at = ? WHERE id = ? AND state = 'open'",
                (state, answer, now, prompt_id))
            if cur.rowcount != 1:
                self._db.commit()
                return None
            self._db.execute(
                "UPDATE inbox SET resolved_at = ? WHERE prompt_id = ? AND resolved_at IS NULL", (now, prompt_id))
            self._db.commit()
            return self.get_prompt(prompt_id)

    def expire_open_prompts(self) -> list[dict]:
        """Atomically close every open prompt as ``expired`` (and resolve its inbox items); returns them.
        Hermes keeps pending approvals/clarifies in memory only, so after a gateway restart none can be answered.
        Memory cards stay open: their pending records are files that outlive the restart, and so do group plan cards
        (the waiting plan is kept in app.db and approving it still executes) and group proposal cards (all they need
        is their payload)."""
        with self._lock:
            now = _now()
            ids = [r["id"] for r in self._db.execute(
                "SELECT id FROM prompts WHERE state = 'open' AND kind NOT IN ('memory', 'group_plan', 'group_proposal')")]
            for prompt_id in ids:
                self._db.execute(
                    "UPDATE prompts SET state = 'expired', answer = NULL, resolved_at = ? WHERE id = ?",
                    (now, prompt_id))
                self._db.execute(
                    "UPDATE inbox SET resolved_at = ? WHERE prompt_id = ? AND resolved_at IS NULL",
                    (now, prompt_id))
            self._db.commit()
            return [self.get_prompt(prompt_id) for prompt_id in ids]

    # --- inbox ---

    def add_inbox_item(
        self,
        kind: str,
        title: str,
        body: str,
        *,
        source_job: str | None = None,
        chat_id: str | None = None,
        prompt_id: str | None = None,
    ) -> dict:
        item_id = f"i_{uuid.uuid4().hex}"
        with self._lock:
            self._db.execute(
                "INSERT INTO inbox(id, kind, title, body, source_job, chat_id, prompt_id, created_at)"
                " VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                (item_id, kind, title, body, source_job, chat_id, prompt_id, _now()),
            )
            self._db.commit()
        return self.get_inbox_item(item_id)

    def _inbox_dict(self, row) -> dict:
        d = dict(row)
        if d["kind"] == "incident":  # rows stored with the generic job name are shown with the derived title
            d["title"] = specific_title(d["title"], d["body"])
        prompt = self.get_prompt(d["prompt_id"]) if d["prompt_id"] else None
        d["prompt"] = public_prompt(prompt) if prompt else None
        return d

    def get_inbox_item(self, item_id: str) -> dict | None:
        with self._lock:
            row = self._db.execute("SELECT * FROM inbox WHERE id = ?", (item_id,)).fetchone()
            return self._inbox_dict(row) if row else None

    def resolve_inbox_for_prompt(self, prompt_id: str) -> None:
        """Resolve the inbox items of a prompt whose row is gone (its conversation was deleted mid-answer)."""
        with self._lock:
            self._db.execute("UPDATE inbox SET resolved_at = ? WHERE prompt_id = ? AND resolved_at IS NULL",
                             (_now(), prompt_id))
            self._db.commit()

    def inbox_ids_for_prompt(self, prompt_id: str) -> list[str]:
        with self._lock:
            return [r["id"] for r in self._db.execute(
                "SELECT id FROM inbox WHERE prompt_id = ? ORDER BY created_at, id", (prompt_id,))]

    def inbox_item_for_run(self, job_id: str, started_at: str | None, finished_at: str | None,
                           grace_s: float = 180.0) -> str | None:
        """Id of the inbox item a cron run delivered: from this job, created between the run's start and
        shortly after its end (nearest to the end). None when the run left none."""
        try:
            start = datetime.fromisoformat(started_at)
            end = datetime.fromisoformat(finished_at or started_at) + timedelta(seconds=grace_s)
        except (TypeError, ValueError):
            return None
        with self._lock:
            rows = self._db.execute(
                "SELECT id, created_at FROM inbox WHERE source_job = ? ORDER BY created_at DESC LIMIT 100",
                (job_id,)).fetchall()
        best = None
        for row in rows:
            try:
                created = datetime.fromisoformat(row["created_at"])
                if not start <= created <= end:
                    continue
                gap = abs((end - created).total_seconds())
            except (TypeError, ValueError):  # unparsable or naive/aware mismatch
                continue
            if best is None or gap < best[0]:
                best = (gap, row["id"])
        return best[1] if best else None

    def mark_inbox_read(self, item_id: str) -> dict | None:
        with self._lock:
            self._db.execute(
                "UPDATE inbox SET read_at = ? WHERE id = ? AND read_at IS NULL", (_now(), item_id))
            self._db.commit()
        return self.get_inbox_item(item_id)

    def mark_inbox_unread(self, item_id: str) -> dict | None:
        with self._lock:
            self._db.execute("UPDATE inbox SET read_at = NULL WHERE id = ?", (item_id,))
            self._db.commit()
        return self.get_inbox_item(item_id)

    _OPEN_PROMPT = "EXISTS (SELECT 1 FROM prompts p WHERE p.id = inbox.prompt_id AND p.state = 'open')"

    def _known_inbox_ids(self, ids: list[str]) -> set[str]:
        found: set[str] = set()
        for start in range(0, len(ids), 500):  # stay under SQLite's bound-parameter limit
            chunk = ids[start:start + 500]
            marks = ",".join("?" * len(chunk))
            found.update(r["id"] for r in self._db.execute(f"SELECT id FROM inbox WHERE id IN ({marks})", chunk))
        return found

    def set_inbox_read(self, ids: list[str], read: bool) -> tuple[list[str], list[str], list[str], str | None]:
        """Mark items read (keeping an earlier read time) or unread, in one transaction. Returns (known ids, the ids
        whose state actually changed, unknown ids — each in input order — and the read time used for newly read
        items or None for unread)."""
        now = _now() if read else None
        with self._lock:
            known = self._known_inbox_ids(ids)
            changed = []
            try:
                for item_id in (i for i in ids if i in known):
                    if read:
                        cur = self._db.execute(
                            "UPDATE inbox SET read_at = ? WHERE id = ? AND read_at IS NULL", (now, item_id))
                    else:
                        cur = self._db.execute(
                            "UPDATE inbox SET read_at = NULL WHERE id = ? AND read_at IS NOT NULL", (item_id,))
                    if cur.rowcount == 1:
                        changed.append(item_id)
                self._db.commit()
            except Exception:
                self._db.rollback()
                raise
        return [i for i in ids if i in known], changed, [i for i in ids if i not in known], now

    def delete_inbox_items(self, ids: list[str]) -> tuple[list[str], list[str], list[str]]:
        """Delete items in one transaction, except cards whose prompt is still open (Hermes waits on them).
        Returns (deleted, skipped open-prompt items, unknown ids), each in input order. The prompt rows and
        conversation messages an item points at stay: only the inbox row goes."""
        with self._lock:
            known = self._known_inbox_ids(ids)
            deleted, skipped = [], []
            try:
                for item_id in (i for i in ids if i in known):
                    cur = self._db.execute(
                        f"DELETE FROM inbox WHERE id = ? AND NOT (prompt_id IS NOT NULL AND {self._OPEN_PROMPT})",
                        (item_id,))
                    (deleted if cur.rowcount == 1 else skipped).append(item_id)
                self._db.commit()
            except Exception:
                self._db.rollback()
                raise
        return deleted, skipped, [i for i in ids if i not in known]

    def unread_count(self) -> int:
        with self._lock:
            return self._db.execute("SELECT COUNT(*) AS n FROM inbox WHERE read_at IS NULL").fetchone()["n"]

    # --- push devices ---

    def upsert_device(self, token: str, environment: str, settings: dict) -> None:
        """Register a device (or refresh its environment); ``settings`` merge into what it already had."""
        now = _now()
        with self._lock:
            row = self._db.execute("SELECT settings_json FROM devices WHERE token = ?", (token,)).fetchone()
            merged = merge_settings(json.loads(row["settings_json"]) if row else None, settings)
            self._db.execute(
                "INSERT INTO devices(token, environment, settings_json, created_at, updated_at) VALUES (?, ?, ?, ?, ?)"
                " ON CONFLICT(token) DO UPDATE SET environment = excluded.environment,"
                " settings_json = excluded.settings_json, updated_at = excluded.updated_at",
                (token, environment, json.dumps(merged), now, now))
            self._db.commit()

    def update_device_settings(self, token: str, settings: dict) -> bool:
        """Merge ``settings`` into a registered device's; False when the device is unknown."""
        with self._lock:
            row = self._db.execute("SELECT settings_json FROM devices WHERE token = ?", (token,)).fetchone()
            if row is None:
                return False
            merged = merge_settings(json.loads(row["settings_json"]), settings)
            self._db.execute("UPDATE devices SET settings_json = ?, updated_at = ? WHERE token = ?",
                             (json.dumps(merged), _now(), token))
            self._db.commit()
            return True

    def delete_device(self, token: str) -> None:
        with self._lock:
            self._db.execute("DELETE FROM devices WHERE token = ?", (token,))
            self._db.commit()

    def list_devices(self) -> list[dict]:
        """[{token, environment, settings}] with every setting filled in (defaults for keys a device lacks)."""
        with self._lock:
            rows = self._db.execute("SELECT token, environment, settings_json FROM devices ORDER BY created_at")
            return [{"token": r["token"], "environment": r["environment"],
                     "settings": merge_settings(json.loads(r["settings_json"]), None)} for r in rows.fetchall()]

    def list_inbox(self, *, unread_only: bool = False, limit: int = 100) -> list[dict]:
        """Every open-prompt item plus the `limit` most recent others, newest first."""
        unread = " AND i.read_at IS NULL" if unread_only else ""
        open_prompt = (" i.prompt_id IS NOT NULL AND EXISTS"
                       " (SELECT 1 FROM prompts p WHERE p.id = i.prompt_id AND p.state = 'open')")
        with self._lock:
            opened = self._db.execute(
                f"SELECT i.* FROM inbox i WHERE{open_prompt}{unread}").fetchall()
            rest = self._db.execute(
                f"SELECT i.* FROM inbox i WHERE NOT ({open_prompt}){unread}"
                " ORDER BY i.created_at DESC, i.rowid DESC LIMIT ?", (limit,)).fetchall()
            rows = sorted(opened + rest, key=lambda r: r["created_at"], reverse=True)
            return [self._inbox_dict(r) for r in rows]
