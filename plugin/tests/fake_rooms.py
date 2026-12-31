"""A pretend gateway with hosted rooms: logs written the way core writes them, calls recorded, failures scripted."""
import asyncio

from hermes_app import room_gateway
from hermes_app.room_gateway import HOST_METHODS, GatewayOffline, RpcError
from hermes_app.room_model import server_event_id

EXECUTION_METHODS = {f"groups.{name}" for name in ("send", "stop", "continue", "retry", "discard", "approve")}
T0 = 1_800_000_000.0
MEMBERS = [{"member_id": f"m-{n}", "profile": n, "handle": n, "display_name": d}
           for n, d in (("alpha", "알파"), ("beta", "베타"), ("gamma", "감마"))]


class Log:
    """One room's events. Every method returns the event it wrote (the last one when it writes two)."""

    def __init__(self, clock=lambda: T0):
        self.events = []
        self.clock = clock

    def add(self, kind, payload=None, event_id=None, actor=None):
        seq = len(self.events) + 1
        event = {"seq": seq, "event_id": event_id or f"e{seq}", "kind": kind, "payload": payload or {},
                 "actor": actor or {"kind": "gateway", "id": "gw"}, "created_at": self.clock() + seq}
        self.events.append(event)
        return event

    def user(self, text="점검?", thread="t1", client_event_id=None, actor="owner"):
        event_id = server_event_id(client_event_id) if client_event_id else None
        return self.add("message.user", {"thread_id": thread, "text": text}, event_id, {"kind": "user", "id": actor})

    @staticmethod
    def _turn(question, member, round_index, **more):
        return {"thread_id": question["payload"]["thread_id"], "discussion_event_id": question["event_id"],
                "member_id": f"m-{member}", "round_index": round_index,
                "task_id": f"{question['event_id']}:{member}:{round_index}", **more}

    def say(self, question, member, text="의견", round_index=0, settle=True):
        said = self.add("message.member", self._turn(question, member, round_index, text=text))
        if settle:
            self.settle(question, member, said, round_index)
        return said

    def settle(self, question, member, said, round_index=0):
        return self.add("turn.settled", self._turn(question, member, round_index, passed=said is None,
                                                   message_event_id=said and said["event_id"]))

    def pass_(self, question, member, round_index=0):
        return self.settle(question, member, None, round_index)

    def fail(self, question, member, reason="provider_error", round_index=0):
        return self.add("turn.failed", self._turn(question, member, round_index, error="x", reason_code=reason))

    def defer(self, question, member):
        return self.add("turn.deferred", self._turn(question, member, 0, execution_generation=1,
                                                    reason="member_unavailable"))

    def end(self, question, status="settled", reason="settled"):
        return self.add("room.activity", {"status": status, "reason_code": reason,
                                          "thread_id": question["payload"]["thread_id"],
                                          "discussion_event_id": question["event_id"]})

    def resume(self, question):
        return self.add("room.continued", {"discussion_event_id": question["event_id"],
                                           "thread_id": question["payload"]["thread_id"]})

    def stop(self):
        return self.add("room.stop_requested")

    def discuss(self, *opinions, question=None, status="settled", reason="settled", **kwargs):
        """A whole discussion: [(member, text)], then its end. Returns the question."""
        question = question or self.user(**kwargs)
        for member, text in opinions:
            self.say(question, member, text)
        self.end(question, status, reason)
        return question


def task(status="indeterminate", member="beta", task="task1", generation=1, thread="t1", peer=False):
    """One of the driver's rows for a member's turn; ``peer``: the member lives on another gateway."""
    return {"status": status, "member_id": f"m-{member}", "task_id": task, "execution_generation": generation,
            "thread_id": thread, "peer": peer}


def attempt_actions(tasks):
    """What core offers for each attempt (HostedControls._attempt_actions)."""
    actions = []
    for row in tasks:
        if row["status"] not in ("indeterminate", "deferred") or (row["status"] == "indeterminate" and row["peer"]):
            continue
        named = {k: row[k] for k in ("member_id", "task_id", "execution_generation")}
        actions.append({"kind": "discard" if row["status"] == "indeterminate" else "retry", **named})
        if row["peer"]:
            actions.append({"kind": "discard", **named})
    return actions


def driver_status(tasks=(), stalled=None, pending_actions=(), **over):
    """``groups.state``'s driver status: approvals come in ``pending_actions``, everything else follows from the
    ``tasks`` and from ``stalled`` (a room whose members could not be woken)."""
    waking = [{"kind": "retry", "member_id": "alpha, beta, gamma", "task_id": f"prepare:{stalled}",
               "execution_generation": 1}] if stalled else []
    counts = {}
    for row in tasks:
        counts[row["status"]] = counts.get(row["status"], 0) + 1
    live = [{"member_id": t["member_id"], "status": t["status"], "thread_id": t["thread_id"], "started_at": T0}
            for t in tasks if t["status"] in ("queued", "running", "stopping")]
    return {"running": True, "working": bool(live), "blocked": bool(counts.get("indeterminate")), "counts": counts,
            "pending_actions": [*waking, *pending_actions, *attempt_actions(tasks)], "member_activity": live,
            "last_error": None, "max_rounds": 3, "max_continues": 5, **over}


def approval(member="beta", task="task1", generation=1, request="r1", command="rm build"):
    return {"kind": "approval", "member_id": f"m-{member}", "task_id": task, "execution_generation": generation,
            "request_id": request, "approval": {"command": command, "description": "파일 삭제"}}


class FakeGateway:
    """The connection object the relay takes. ``fail[method]``: errors to raise instead of answering, in order;
    ``lose[method]``: the call takes effect, then the error is raised. A room's ``status`` holds the arguments of
    ``driver_status``."""

    def __init__(self, clock=lambda: T0):
        self.clock = clock
        self.rooms = {}
        self.calls = []
        self.fail, self.lose = {}, {}
        self.page = 500
        self.capabilities = {"driver": True, "authority_gateway_id": "gw", "max_log_limit": 500,
                             "seatable_profiles": ["default"]}  # one profile's connection
        self.host_seatable = ["default", "alpha", "beta", "gamma", "delta", "user", "private"]
        self.hosts = []
        self.on_changed = None
        self.closed = asyncio.Event()
        self.opened = 0

    def add_room(self, room_id="r1", members=MEMBERS, name="점검방", authority="gw"):
        self.rooms[room_id] = {
            "log": Log(self.clock), "status": {"tasks": []},
            "room": {"room_id": room_id, "name": name, "members": [dict(m) for m in members], "revision": 1,
                     "authority_gateway_id": authority, "created_at": T0, "updated_at": T0}}
        return self.rooms[room_id]["log"]

    def named(self, method):
        return [params for name, params in self.calls if name == method]

    def sent(self, room_id="r1"):
        return [(p["event_id"], p["payload"]) for p in self.named("groups.send") if p["room_id"] == room_id]

    # -- what RoomGateway offers --

    async def open(self, on_changed):
        self.opened += 1
        self.on_changed = on_changed
        self.closed = asyncio.Event()

    async def wait_closed(self):
        await self.closed.wait()

    async def close(self):
        self.closed.set()

    async def call(self, method, **params):
        self.calls.append((method, params))
        await asyncio.sleep(0)
        if self.fail.get(method):
            raise self.fail[method].pop(0)
        if not self.capabilities["driver"] and method in EXECUTION_METHODS:
            raise RpcError("runtime_coordination_required", admitted=False if method == "groups.send" else None)
        result = getattr(self, "_" + method.split(".", 1)[1].replace(".", "_"))(**params)
        if self.lose.get(method):
            raise self.lose[method].pop(0)
        return result

    # -- methods --

    def _find(self, room_id):
        if room_id not in self.rooms:
            raise RpcError("invalid_params", code=4110)
        return self.rooms[room_id]

    def _state_of(self, room_id):
        found = self._find(room_id)
        return {**found["room"], "latest_seq": len(found["log"].events)}

    def _capabilities(self):
        return dict(self.capabilities)

    def _list(self, limit, offset):
        ids = list(self.rooms)
        page = ids[offset:offset + min(limit, self.page)]
        end = offset + len(page)
        return {"rooms": [self._state_of(r) for r in page], "next_offset": end if end < len(ids) else None}

    def _state(self, room_id):
        return {"room": self._state_of(room_id), "driver_status": driver_status(**self._find(room_id)["status"]),
                "context": {}}

    def _log(self, room_id, since_seq, limit):
        events = self._find(room_id)["log"].events
        if since_seq > len(events):
            raise RpcError("invalid_params", code=4110)
        page = events[since_seq:since_seq + min(limit, self.page)]
        return {"events": page, "has_more": since_seq + len(page) < len(events)}

    def _send(self, room_id, event_id, payload):
        log = self._find(room_id)["log"]
        for event in log.events:
            if event["event_id"] == server_event_id(event_id):
                if event["payload"] != payload:
                    raise RpcError("invalid_params")
                return {"event": event}
        return {"event": log.user(payload["text"], payload["thread_id"], event_id)}

    def _create(self, room_id, name, members):
        if room_id not in self.rooms:
            self.add_room(room_id, members, name)
        return {"room": self._state_of(room_id)}

    def _context(self, **params):
        return {"context": params}

    def _rename(self, room_id, event_id, name):
        self._find(room_id)["room"]["name"] = name
        return {"room": self._state_of(room_id)}

    def _members_update(self, room_id, event_id, expected_revision, members):
        room = self._find(room_id)["room"]
        if room["revision"] != expected_revision:
            raise RpcError("room_membership_conflict")
        room["members"], room["revision"] = members, expected_revision + 1
        return {"room": self._state_of(room_id)}

    def _disband(self, room_id, cancel_id):
        self._find(room_id)
        del self.rooms[room_id]
        return {"tombstone": {}}

    def _stop(self, room_id, cancel_id):
        self._find(room_id)["log"].stop()
        return {"cancelled": 1}

    def _continue(self, room_id, discussion_event_id):
        question = next(e for e in self._find(room_id)["log"].events if e["event_id"] == discussion_event_id)
        return {"event": self._find(room_id)["log"].resume(question)}

    def _approve(self, room_id, member_id, task_id, execution_generation, request_id, choice):
        status = self._find(room_id)["status"]
        left = [a for a in status.get("pending_actions", ()) if (
            a["member_id"], a["task_id"], a["execution_generation"], a["request_id"]) != (
            member_id, task_id, execution_generation, request_id)]
        if len(left) == len(status.get("pending_actions", ())):
            raise RpcError("room approval is no longer pending")
        status["pending_actions"] = left
        return {"approved": True}

    def _control_task(self, room_id, member_id, task_id, execution_generation):
        """HostedControls._control_task: only the exact attempt, of a member still seated."""
        row = next((t for t in self._find(room_id)["status"].get("tasks", ()) if t["task_id"] == task_id), None)
        if row is None or (row["execution_generation"], row["member_id"]) != (execution_generation, member_id):
            raise RpcError("stale_generation")
        if member_id not in {m.get("member_id") for m in self._find(room_id)["room"]["members"]}:
            raise RpcError("permission_denied")
        return row

    def _retry(self, room_id, member_id, task_id, execution_generation):
        if task_id.startswith("prepare:"):
            self._find(room_id)["status"]["stalled"] = None
            return {"retried": True}
        row = self._control_task(room_id, member_id, task_id, execution_generation)
        if row["status"] != "deferred":
            raise RpcError("unknown_execution" if row["status"] == "indeterminate" else "stale_generation")
        row["status"] = "queued"
        row["execution_generation"] += 0 if row["peer"] else 1
        return {"retried": True}

    def _discard(self, room_id, member_id, task_id, execution_generation):
        row = self._control_task(room_id, member_id, task_id, execution_generation)
        if row["status"] == "cancelled":
            return {"discarded": True}
        if row["status"] != ("deferred" if row["peer"] else "indeterminate"):
            raise RpcError("unsupported_operation" if row["peer"] else "stale_generation")
        row["status"] = "cancelled"
        return {"discarded": True}


class FakeHost:
    """The host-wide connection to the same gateway. ``gateway.hosts`` keeps every one made."""

    def __init__(self, gateway):
        self.gateway = gateway
        self.state, self.methods = "new", []
        gateway.hosts.append(self)

    async def open(self, on_changed):
        self.state = "open"
        if self.gateway.fail.get("host.open"):
            raise self.gateway.fail["host.open"].pop(0)

    async def call(self, method, **params):
        assert self.state == "open" and method in HOST_METHODS, method
        self.methods.append(method)
        if method == "groups.capabilities":
            return {**self.gateway.capabilities, "seatable_profiles": self.gateway.host_seatable}
        return await self.gateway.call(method, **params)

    async def close(self):
        self.state = "closed"


def lost():
    return GatewayOffline("closed")


def late():
    """A call without an answer in time, on a connection that is still there."""
    return room_gateway.GatewayTimeout("groups")
