"""SQLite tables of the hosted-room relay, in the plugin's own app.db (``Store``'s connection and lock)."""
import json

from .room_model import CANCELLED, CONCLUDE, QUEUED, REFUSED, SENDING, SENT, USER

_SCHEMA = """
CREATE TABLE IF NOT EXISTS rooms (
    room_id TEXT PRIMARY KEY,
    room_json TEXT NOT NULL,
    status_json TEXT,
    status_seq INTEGER NOT NULL DEFAULT 0,
    cursor INTEGER NOT NULL DEFAULT 0,
    baseline_seq INTEGER,
    lead_member_id TEXT,
    conclusion_by TEXT NOT NULL DEFAULT 'relay'
);
CREATE TABLE IF NOT EXISTS room_events (
    room_id TEXT NOT NULL,
    seq INTEGER NOT NULL,
    event_json TEXT NOT NULL,
    PRIMARY KEY (room_id, seq)
);
CREATE TABLE IF NOT EXISTS room_cards (
    room_id TEXT NOT NULL,
    card_id TEXT NOT NULL,
    lead_member_id TEXT NOT NULL,
    conclusion_by TEXT NOT NULL,
    PRIMARY KEY (room_id, card_id)
);
CREATE TABLE IF NOT EXISTS room_outbox (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    room_id TEXT NOT NULL,
    client_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    card_id TEXT NOT NULL,
    new_card INTEGER NOT NULL DEFAULT 0,
    text TEXT NOT NULL,
    to_member TEXT,
    event_id TEXT NOT NULL,
    payload_json TEXT NOT NULL,
    state TEXT NOT NULL,
    seen INTEGER NOT NULL DEFAULT 0,
    lead_member_id TEXT,
    discussion_id TEXT,
    automatic INTEGER NOT NULL DEFAULT 0,
    after_seq INTEGER NOT NULL DEFAULT 0,
    created_at REAL NOT NULL,
    UNIQUE (room_id, client_id)
);
CREATE TABLE IF NOT EXISTS room_notices (
    room_id TEXT NOT NULL,
    notice_key TEXT NOT NULL,
    device TEXT NOT NULL,
    PRIMARY KEY (room_id, notice_key, device)
);
CREATE TABLE IF NOT EXISTS room_meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
"""
_TABLES = ("rooms", "room_events", "room_cards", "room_outbox", "room_notices")
_EVENT_KEYS = ("seq", "event_id", "kind", "actor", "payload", "created_at")
_SKIPPED_KINDS = ("turn.tools",)  # display-only tool records: large, and no card shows them
ALL_DEVICES = ""  # a notice row for this "device": the notice is done, also for devices registered later


def _members(room: dict) -> list[dict]:
    """The roster with every member's id and handle: core names one without an id by its profile."""
    members = []
    for m in room.get("members") or []:
        member_id = m.get("member_id") or m.get("profile")
        if member_id:
            members.append({**m, "member_id": member_id, "handle": m.get("handle") or member_id})
    return members


class RoomStore:
    def __init__(self, store):
        self._db = store._db
        self._lock = store._lock
        with self._lock:
            self._db.executescript(_SCHEMA)
            self._db.commit()

    def _write(self, sql: str, args: tuple = ()) -> int:
        with self._lock:
            count = self._db.execute(sql, args).rowcount
            self._db.commit()
            return count

    def _rows(self, sql: str, args: tuple = ()) -> list[dict]:
        with self._lock:
            return [dict(r) for r in self._db.execute(sql, args).fetchall()]

    # -- rooms and their log --

    def room_ids(self) -> list[str]:
        return [r["room_id"] for r in self._rows("SELECT room_id FROM rooms ORDER BY rowid")]

    def get_room(self, room_id: str) -> dict | None:
        """{room_id, room, status, status_seq, cursor, baseline_seq (None until its first full read), lead_member_id,
        conclusion_by}."""
        rows = self._rows("SELECT * FROM rooms WHERE room_id = ?", (room_id,))
        if not rows:
            return None
        row = rows[0]
        room = json.loads(row.pop("room_json"))
        return {**row, "room": {**room, "members": _members(room)},
                "status": json.loads(row.pop("status_json") or "null")}

    def add_room(self, room: dict) -> None:
        """Remember a room; a known one keeps everything it has."""
        self._write("INSERT OR IGNORE INTO rooms(room_id, room_json) VALUES (?, ?)",
                    (room["room_id"], json.dumps(room, ensure_ascii=False)))

    def commit_events(self, room_id: str, events: list[dict]) -> list[dict]:
        """One page of the log and the cursor after it, together: a crash never leaves the cursor past a lost event.
        Returns what was kept of it, as ``events`` would."""
        kept = [{k: e.get(k) for k in _EVENT_KEYS} for e in events if e["kind"] not in _SKIPPED_KINDS]
        if not events:
            return kept
        with self._lock:
            with self._db:
                self._db.executemany(
                    "INSERT OR IGNORE INTO room_events(room_id, seq, event_json) VALUES (?, ?, ?)",
                    [(room_id, e["seq"], json.dumps(e, ensure_ascii=False)) for e in kept])
                self._db.execute("UPDATE rooms SET cursor = MAX(cursor, ?) WHERE room_id = ?",
                                 (max(e["seq"] for e in events), room_id))
        return kept

    def events(self, room_id: str) -> list[dict]:
        return [json.loads(r["event_json"]) for r in self._rows(
            "SELECT event_json FROM room_events WHERE room_id = ? ORDER BY seq", (room_id,))]

    def save_state(self, room_id: str, room: dict, status: dict | None, status_seq: int) -> None:
        self._write("UPDATE rooms SET room_json = ?, status_json = ?, status_seq = ? WHERE room_id = ?",
                    (json.dumps(room, ensure_ascii=False), json.dumps(status, ensure_ascii=False), status_seq, room_id))

    def set_baseline(self, room_id: str, notice_keys: list[str]) -> None:
        """The first full read is done: nothing up to here is announced or concluded."""
        with self._lock:
            with self._db:
                self._db.execute("UPDATE rooms SET baseline_seq = cursor WHERE room_id = ?", (room_id,))
                self._db.executemany("INSERT OR IGNORE INTO room_notices VALUES (?, ?, ?)",
                                     [(room_id, key, ALL_DEVICES) for key in notice_keys])

    def reset_log(self, room_id: str) -> None:
        """The gateway's log is shorter than ours (restored from a backup): read it again as if for the first time.
        What was sent may be missing from it now: until ``mark_seen`` finds it there, the owner's words count as
        refused (kept, never sent again by themselves) and a conclusion request as taken back. Notices named after a
        place in the old log are forgotten: other events take those places, and the new baseline covers the old ones."""
        with self._lock:
            with self._db:
                self._db.execute("DELETE FROM room_events WHERE room_id = ?", (room_id,))
                self._db.execute("UPDATE rooms SET cursor = 0, baseline_seq = NULL WHERE room_id = ?", (room_id,))
                self._db.execute("DELETE FROM room_notices WHERE room_id = ? AND notice_key LIKE 'log:%'", (room_id,))
                self._db.execute("UPDATE room_outbox SET seen = 0, after_seq = 0 WHERE room_id = ?", (room_id,))
                self._db.execute(
                    "UPDATE room_outbox SET state = CASE kind WHEN ? THEN ? ELSE ? END WHERE room_id = ? AND state = ?",
                    (USER, REFUSED, CANCELLED, room_id, SENT))

    def delete_room(self, room_id: str) -> bool:
        with self._lock:
            with self._db:
                known = self._db.execute("SELECT 1 FROM rooms WHERE room_id = ?", (room_id,)).fetchone() is not None
                for table in _TABLES:
                    self._db.execute(f"DELETE FROM {table} WHERE room_id = ?", (room_id,))
                return known

    # -- leads and who writes the conclusion --

    def set_lead(self, room_id: str, member_id: str) -> None:
        self._write("UPDATE rooms SET lead_member_id = ? WHERE room_id = ?", (member_id, room_id))

    def set_conclusion_by(self, room_id: str, mode: str) -> None:
        self._write("UPDATE rooms SET conclusion_by = ? WHERE room_id = ?", (mode, room_id))

    def pin_cards(self, room_id: str, card_ids: list[str], member_id: str) -> None:
        """Cards seen for the first time keep ``member_id`` as their lead and the room's present way to a conclusion;
        a pinned one does not change."""
        with self._lock:
            self._db.executemany(
                "INSERT OR IGNORE INTO room_cards SELECT room_id, ?, ?, conclusion_by FROM rooms WHERE room_id = ?",
                [(card_id, member_id, room_id) for card_id in card_ids])
            self._db.commit()

    def pins(self, room_id: str) -> dict[str, dict]:
        """{card id: {lead_member_id, conclusion_by}}"""
        return {r["card_id"]: r for r in self._rows(
            "SELECT card_id, lead_member_id, conclusion_by FROM room_cards WHERE room_id = ?", (room_id,))}

    # -- outbox --

    def add_outbox(self, room_id: str, client_id: str, kind: str, card_id: str, *, text: str, event_id: str,
                   payload: dict, created_at: float, new_card: bool = False, to_member: str | None = None,
                   lead_member_id: str | None = None, discussion_id: str | None = None,
                   automatic: bool = False) -> dict | None:
        """Save something to send with its final id and payload, after the log as it is now (``after_seq``); None when
        ``client_id`` is taken."""
        added = self._write(
            "INSERT OR IGNORE INTO room_outbox(room_id, client_id, kind, card_id, new_card, text, to_member, event_id,"
            " payload_json, state, lead_member_id, discussion_id, automatic, created_at, after_seq)"
            " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,"
            " COALESCE((SELECT cursor FROM rooms WHERE room_id = ?), 0))",
            (room_id, client_id, kind, card_id, int(new_card), text, to_member, event_id,
             json.dumps(payload, ensure_ascii=False), QUEUED, lead_member_id, discussion_id, int(automatic), created_at,
             room_id))
        return self.get_outbox(room_id, client_id) if added else None

    @staticmethod
    def _outbox_row(row: dict) -> dict:
        return {**row, "payload": json.loads(row.pop("payload_json"))}

    def get_outbox(self, room_id: str, client_id: str) -> dict | None:
        rows = self._rows("SELECT * FROM room_outbox WHERE room_id = ? AND client_id = ?", (room_id, client_id))
        return self._outbox_row(rows[0]) if rows else None

    def outbox(self, room_id: str) -> list[dict]:
        """Every row of the room, oldest first."""
        return [self._outbox_row(r) for r in self._rows(
            "SELECT * FROM room_outbox WHERE room_id = ? ORDER BY id", (room_id,))]

    def unseen(self, room_id: str) -> list[dict]:
        """The rows whose event has not been found in the log, oldest first."""
        return [self._outbox_row(r) for r in self._rows(
            "SELECT * FROM room_outbox WHERE room_id = ? AND seen = 0 ORDER BY id", (room_id,))]

    def rooms_to_send(self) -> list[str]:
        return [r["room_id"] for r in self._rows(
            "SELECT DISTINCT room_id FROM room_outbox WHERE state IN (?, ?)", (QUEUED, SENDING))]

    def claim(self, row_id: int) -> bool:
        """Start sending a waiting row; False when it was taken back first. After this it cannot be cancelled."""
        return self._write("UPDATE room_outbox SET state = ? WHERE id = ? AND state = ?", (SENDING, row_id, QUEUED)) == 1

    def release(self, row_id: int) -> None:
        """A row claimed for nothing: nobody was there to take it. It waits again."""
        self._write("UPDATE room_outbox SET state = ? WHERE id = ? AND state = ?", (QUEUED, row_id, SENDING))

    def finish(self, row_id: int, state: str) -> None:
        self._write("UPDATE room_outbox SET state = ? WHERE id = ? AND state IN (?, ?)", (state, row_id, QUEUED, SENDING))

    def cancel(self, room_id: str, client_id: str) -> bool:
        """Take back a message that waits or was refused. The row stays, so a repeated POST cannot revive it."""
        return self._write(
            "UPDATE room_outbox SET state = ? WHERE room_id = ? AND client_id = ? AND kind = ? AND state IN (?, ?, ?)",
            (CANCELLED, room_id, client_id, USER, QUEUED, REFUSED, CANCELLED)) == 1

    def cancel_replies(self, room_id: str, card_id: str) -> None:
        """The question was taken back before it was sent: so is what waited behind it."""
        self._write("UPDATE room_outbox SET state = ? WHERE room_id = ? AND card_id = ? AND state = ?",
                    (CANCELLED, room_id, card_id, QUEUED))

    def drop_requests(self, room_id: str, card_id: str | None = None) -> None:
        """Forget conclusion requests that were not sent yet (one card's, or the whole room's)."""
        self._write("DELETE FROM room_outbox WHERE room_id = ? AND (? IS NULL OR card_id = ?) AND kind = ? AND state = ?",
                    (room_id, card_id, card_id, CONCLUDE, QUEUED))

    def mark_seen(self, room_id: str, row_ids: list[int]) -> None:
        """These rows' events are in the log: accepted, whether or not the answer arrived."""
        with self._lock:
            self._db.executemany("UPDATE room_outbox SET state = ?, seen = 1 WHERE room_id = ? AND id = ?",
                                 [(SENT, room_id, row_id) for row_id in row_ids])
            self._db.commit()

    # -- sent notifications --

    def claim_notice(self, room_id: str, key: str, device: str) -> bool:
        """Record a notice for one device (``ALL_DEVICES``: done for all); False when it was there already."""
        return self._write("INSERT OR IGNORE INTO room_notices VALUES (?, ?, ?)", (room_id, key, device)) == 1

    def done_notices(self, room_id: str) -> set[str]:
        return {r["notice_key"] for r in self._rows(
            "SELECT notice_key FROM room_notices WHERE room_id = ? AND device = ?", (room_id, ALL_DEVICES))}

    # -- small values --

    def get_meta(self, key: str) -> str | None:
        rows = self._rows("SELECT value FROM room_meta WHERE key = ?", (key,))
        return rows[0]["value"] if rows else None

    def set_meta(self, key: str, value: str) -> None:
        self._write("INSERT INTO room_meta VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    (key, value))
