"""Authenticated HTTP/WebSocket server for the hermes-app iOS client."""
import asyncio
import hmac
import logging
import os
import re
import sqlite3
import uuid
from contextlib import closing
from urllib.parse import unquote

from aiohttp import WSMsgType, web

from . import memory
from . import group
from . import push
from .hub import DROPPED
from .jobs import (INBOX_TARGET, LEGACY_TARGETS, NAME_MAX, PROMPT_MAX, RUNS_DEFAULT, RUNS_MAX, humanize_schedule,
                   job_view, same_schedule, schedule_to_core, schedule_to_spec, split_deliver, target_label)
from .models import public_settings
from .profiles import AVATAR_MAX_BYTES, ProfileError, ProfilesService, validated_name
from .tool_mcp import McpService
from .tool_plugins import PluginsService
from .tool_routes import _TOOLS_MCP, _TOOLS_PLUGINS, ROUTES as _TOOL_ROUTES
from .store import DISPATCH_QUEUED, MAX_ATTACHMENTS, public_attachment

logger = logging.getLogger(__name__)

_PREFIX = "/app"
_PUBLIC_PATHS = {"/health", f"{_PREFIX}/health"}
_WS_HEARTBEAT = 30.0
_DEFAULT_LIMIT = 50
_MAX_LIMIT = 200
_TITLE_MAX = 80
_INBOX_BATCH_MAX = 500  # ids per POST /inbox/batch
_INBOX_ACTIONS = ("read", "unread", "delete")
_SEARCH_DEFAULT_LIMIT, _SEARCH_MAX_LIMIT = 30, 50
_TICKER_STALE_SECONDS = 180
_HANDOFF_ID_MAX = 128
MAX_UPLOAD_BYTES = 25 * 1024 * 1024
_CLIENT_MAX_SIZE = 26 * 1024 * 1024
_DRAIN_AFTER_REJECT = 2 * MAX_UPLOAD_BYTES  # an oversized upload is read (and dropped) this far so the client sees the 413
_NAME_MAX_BYTES = 200  # UTF-8; core stores doc_<12 hex>_<name>, which must stay under the 255-byte file name limit
# Image types the app may send, by sniffed magic bytes (the filename and Content-Type are never trusted).
_IMAGE_EXT = {".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png", ".gif": "image/gif",
              ".webp": "image/webp"}
_CANON_IMAGE_EXT = {"image/jpeg": ".jpg", "image/png": ".png", "image/gif": ".gif", "image/webp": ".webp"}
_FILE_EXT = {".pdf": "application/pdf", ".txt": "text/plain", ".md": "text/markdown", ".csv": "text/csv",
             ".json": "application/json", ".log": "text/plain", ".yaml": "application/yaml",
             ".yml": "application/yaml", ".xml": "application/xml", ".html": "text/html",
             ".py": "text/plain", ".swift": "text/plain", ".js": "text/javascript", ".ts": "text/plain",
             ".sh": "text/plain", ".zip": "application/zip"}
# Executable containers (PE, ELF, Mach-O thin/fat, Java class): refused whatever the name says.
_EXECUTABLE_MAGIC = (b"MZ", b"\x7fELF", b"\xfe\xed\xfa\xce", b"\xfe\xed\xfa\xcf", b"\xce\xfa\xed\xfe",
                     b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca")
_ADAPTER = web.AppKey("adapter")
_TOKEN = web.AppKey("token", str)
_TASKS = web.AppKey("tasks", set)
_UNDO_LOCK = web.AppKey("undo_lock", asyncio.Lock)
_SOCKETS = web.AppKey("sockets", set)
_PROFILES = web.AppKey("profiles", ProfilesService)
_TTS = web.AppKey("tts")


def _unauthorized() -> web.Response:
    return web.json_response({"error": "unauthorized"}, status=401)


def _authorized(request: web.Request, token: str) -> bool:
    supplied = None
    header = request.headers.get("Authorization", "")
    if header.startswith("Bearer "):
        supplied = header[len("Bearer "):]
    elif request.path.endswith("/ws"):
        supplied = request.query.get("token")
    return bool(supplied) and hmac.compare_digest(supplied.encode(), token.encode())


@web.middleware
async def _auth_middleware(request: web.Request, handler):
    if request.path not in _PUBLIC_PATHS and not _authorized(request, request.app[_TOKEN]):
        return _unauthorized()
    return await handler(request)


def _adapter_of(request: web.Request):
    return request.app[_ADAPTER]


async def _json_body(request: web.Request) -> dict:
    try:
        body = await request.json()
    except Exception:
        raise web.HTTPBadRequest(text='{"error":"invalid json"}', content_type="application/json")
    if not isinstance(body, dict):
        raise web.HTTPBadRequest(text='{"error":"invalid json"}', content_type="application/json")
    return body


def _not_found() -> web.Response:
    return web.json_response({"error": "not found"}, status=404)


def _bad_request(msg: str) -> web.Response:
    return web.json_response({"error": msg}, status=400)


async def health(request: web.Request) -> web.Response:
    return web.json_response({"ok": True})


def _load_system():
    from . import system
    return system


async def system_status(request: web.Request) -> web.Response:
    try:  # psutil lives in the gateway venv; an install without it just lacks this route
        system = await asyncio.get_running_loop().run_in_executor(None, _load_system)  # first import off the loop
    except ImportError:
        return web.json_response({"error": "system status unavailable"}, status=501)
    return web.json_response(await system.collect_status(request.app[_ADAPTER]))


def _tts_service(request: web.Request):
    return request.app[_TTS]


async def tts_speak(request: web.Request) -> web.Response:
    from . import tts
    body = await _json_body(request)
    # "format" is accepted but ignored: the response Content-Type, taken from the file core produced, is authoritative.
    text = body.get("text")
    if not isinstance(text, str) or not text.strip():
        return _bad_request("text is required")
    if len(text) > tts.MAX_CHARS:
        return _bad_request(f"text is longer than {tts.MAX_CHARS} characters")
    try:
        data, content_type = await _tts_service(request).speak(text)
    except tts.TtsUnavailable as exc:
        return web.json_response({"error": str(exc)}, status=501)
    except tts.TtsBusy as exc:
        return web.json_response({"error": str(exc)}, status=503)
    except tts.TtsFailed as exc:
        return web.json_response({"error": str(exc)}, status=502)
    return web.Response(body=data, content_type=content_type)


async def tts_info(request: web.Request) -> web.Response:
    return web.json_response(await _tts_service(request).info())


async def tts_get_settings(request: web.Request) -> web.Response:
    return web.json_response(await _tts_service(request).get_settings())


async def tts_put_settings(request: web.Request) -> web.Response:
    from . import tts
    body = await _json_body(request)
    changes = {k: body[k] for k in ("engine", "voice") if k in body}
    if not changes:
        return _bad_request("engine or voice is required")
    try:
        return web.json_response(await _tts_service(request).put_settings(changes))
    except tts.SettingsInvalid as exc:
        return _bad_request(str(exc))
    except Exception:
        return web.json_response({"error": "settings unavailable"}, status=502)


def _public_conversation(conv: dict) -> dict:
    """A conversation row without internal columns (pending_context holds a report body)."""
    return {k: v for k, v in conv.items() if k not in ("pending_context", "title_is_manual")}


def _public_item(item: dict) -> dict:
    """An inbox item for clients: the prompt is embedded in public shape, so its id column is redundant."""
    return {k: v for k, v in item.items() if k != "prompt_id"}


def core_auto_titles(profile: str, keys: dict[str, list[str]]) -> dict[str, str]:
    """The core's summary (LLM) titles of app chats in one profile's state.db, by {chat_id: its session keys}; a chat
    without one is left out."""
    from hermes_cli.profiles import get_profile_dir

    titles: dict[str, str] = {}
    try:
        db = get_profile_dir(profile) / "state.db"
        with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True, timeout=0.2)) as conn:
            for chat_id, session_keys in keys.items():
                if not session_keys:
                    continue
                row = conn.execute(
                    f"SELECT title FROM sessions WHERE session_key IN ({','.join('?' * len(session_keys))})"
                    " AND source = 'hermes-app' AND title_source = 'llm' AND title IS NOT NULL AND title != ''"
                    " ORDER BY started_at, id LIMIT 1",
                    session_keys,
                ).fetchone()
                if row:
                    titles[chat_id] = row[0]
    except (ValueError, sqlite3.Error):
        logger.debug("hermes-app: could not read auto titles for %s", profile, exc_info=True)
    return titles


async def _load_auto_titles(adapter, convs: list[dict]) -> None:
    """Reuse core titles on refresh, without another model request or changing manual names; the titles found are
    kept in the store (still automatic). Session keys are worked out here on the loop; only the reads are threaded."""
    store = adapter.store
    by_profile: dict[str, dict[str, list[str]]] = {}
    for conv in convs:
        if not conv.get("secret") and store.accepts_auto_title(conv):
            by_profile.setdefault(conv["profile"] or "default", {})[conv["chat_id"]] = \
                adapter.title_session_keys(conv["chat_id"])
    if not by_profile:
        return

    def read() -> dict[str, str]:
        return {c: t for profile, keys in by_profile.items() for c, t in core_auto_titles(profile, keys).items()}

    titles = await asyncio.to_thread(read)
    for conv in convs:
        if conv["chat_id"] in titles:
            conv["title"] = titles[conv["chat_id"]]
    store.save_auto_titles(titles)  # pushes and later turns see them too


async def list_conversations(request: web.Request) -> web.Response:
    store = request.app[_ADAPTER].store
    archived_only = request.query.get("archived") in ("1", "true")
    convs = store.list_conversations(archived_only=archived_only)
    await _load_auto_titles(request.app[_ADAPTER], convs)
    return web.json_response({"conversations": [_public_conversation(c) for c in convs],
                              "archived_count": store.archived_count()})


async def search(request: web.Request) -> web.Response:
    q = request.query.get("q", "").strip()
    if not q:
        return _bad_request("q is required")
    try:
        limit = int(request.query.get("limit", _SEARCH_DEFAULT_LIMIT))
    except ValueError:
        return _bad_request("limit must be an integer")
    limit = max(1, min(limit, _SEARCH_MAX_LIMIT))
    result = request.app[_ADAPTER].store.search(q, limit)
    return web.json_response({"conversations": [_public_conversation(c) for c in result["conversations"]],
                              "messages": result["messages"]})


async def create_conversation(request: web.Request) -> web.Response:
    body = await _json_body(request) if request.can_read_body else {}
    title = body.get("title")
    if title is not None and not isinstance(title, str):
        return _bad_request("title must be a string")
    conv = request.app[_ADAPTER].store.create_conversation(title)
    return web.json_response(_public_conversation(conv), status=201)


async def patch_conversation(request: web.Request) -> web.Response:
    store = request.app[_ADAPTER].store
    chat_id = request.match_info["chat_id"]
    if (conv := store.get_conversation(chat_id)) is None:
        return _not_found()
    if conv["secret"]:  # never renamed, pinned or archived: it is deleted when the owner leaves it
        return _bad_request("a secret conversation cannot be changed")
    body = await _json_body(request)
    title, archived, pinned = body.get("title"), body.get("archived"), body.get("pinned")
    if title is not None:
        if not isinstance(title, str):
            return _bad_request("title must be a string")
        title = title.strip()
        if not 1 <= len(title) <= _TITLE_MAX:
            return _bad_request(f"title must be 1-{_TITLE_MAX} characters")
    if archived is not None and not isinstance(archived, bool):
        return _bad_request("archived must be a boolean")
    if pinned is not None and not isinstance(pinned, bool):
        return _bad_request("pinned must be a boolean")
    conv = store.update_conversation(chat_id, title=title, archived=archived, pinned=pinned)
    return web.json_response(_public_conversation(conv))


async def delete_conversation(request: web.Request) -> web.Response:
    """200 ``{"core_deleted": bool}``: false when core's copy of the conversation could not be deleted (the app's
    copy is gone either way; core's is retried). A conversation that is not there (already deleted, e.g. by a
    concurrent delete) answers ``{"core_deleted": true, "already_gone": true}``: whoever deleted it took core's copy
    along."""
    result = await request.app[_ADAPTER].purge_conversation(request.match_info["chat_id"])
    if result is None:
        return web.json_response({"core_deleted": True, "already_gone": True})
    return web.json_response(result)


async def delete_secret_conversations(request: web.Request) -> web.Response:
    """Delete every secret conversation (the app asks when it starts, for any left behind). Answers at once, 202
    ``{"deleted": n}`` (how many are being deleted); the deletes (each may wait for a turn to stop) run in the
    background."""
    adapter = request.app[_ADAPTER]
    chat_ids = adapter.store.secret_chat_ids()  # only these: a secret chat started after this answer is kept
    task = asyncio.create_task(adapter.purge_all_secrets(chat_ids))
    tasks = request.app[_TASKS]
    tasks.add(task)
    task.add_done_callback(tasks.discard)
    return web.json_response({"deleted": len(chat_ids)}, status=202)


async def _group_summaries(adapter):
    """({name: summary}, None), or (None, an error response) when the profile list cannot be read."""
    try:
        return await group.profile_summaries(adapter), None
    except Exception as exc:
        logger.error("hermes-app: profile list failed (%s)", type(exc).__name__)  # type only: no paths
        return None, web.json_response({"error": group.PROFILES_UNAVAILABLE}, status=500)


def _group_or_none(store, chat_id: str):
    conv = store.get_conversation(chat_id)
    return conv if conv is not None and conv.get("kind") == "group" else None


async def create_group(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    body = await _json_body(request)
    conv, error = await group.create_group(adapter, body.get("title"), body.get("facilitator"), body.get("members"),
                                           body.get("plan_confirm", True))
    if error == group.PROFILES_UNAVAILABLE:
        return web.json_response({"error": error}, status=500)
    if error:
        return _bad_request(error)
    return web.json_response(_public_conversation(conv), status=201)


async def get_group(request: web.Request) -> web.Response:
    conv = _group_or_none(request.app[_ADAPTER].store, request.match_info["chat_id"])
    return _not_found() if conv is None else web.json_response(_public_conversation(conv))


async def patch_group(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    store = adapter.store
    chat_id = request.match_info["chat_id"]
    if _group_or_none(store, chat_id) is None:
        return _not_found()
    body = await _json_body(request)
    current = store.get_group(chat_id)
    facilitator = body.get("facilitator", current["facilitator"])
    members = body.get("members", current["members"])
    plan_confirm = body.get("plan_confirm", bool(current["plan_confirm"]))
    lineup_changed = facilitator != current["facilitator"] or members != current["members"]
    error = group.check_title(body["title"]) if "title" in body else None
    if error is None and not isinstance(plan_confirm, bool):
        error = "plan_confirm must be a boolean"
    if error is None:
        summaries, failed = await _group_summaries(adapter)
        if failed is not None:
            return failed
        error = group.check_lineup(facilitator, members, summaries,
                                   skip=frozenset() if lineup_changed else frozenset([current["facilitator"], *current["members"]]))
    if error:
        return _bad_request(error)
    # Re-read after the profile-list await: a request may have started meanwhile. A line-up or plan-confirm change
    # mid-request would leave its lanes or its write block out of step with the running request.
    now = store.get_group(chat_id)
    if now is None:
        return _not_found()
    if (lineup_changed or plan_confirm != bool(now["plan_confirm"])) and now["request_state"] != "idle":
        return web.json_response({"error": "request running"}, status=409)
    if "title" in body:
        store.update_conversation(chat_id, title=body["title"].strip())
    store.update_group(chat_id, facilitator=facilitator, members=members, plan_confirm=plan_confirm)
    if lineup_changed:
        await adapter.sync_group_routes()
    return web.json_response(_public_conversation(store.get_conversation(chat_id)))


async def list_inbox(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    store = adapter.store
    if memory.memory_supported():  # pending Hermes memory writes become cards before the list is read
        try:
            await adapter.memory_inbox.refresh()
        except Exception as exc:  # the list still loads; type only: messages can carry paths
            logger.warning("hermes-app: pending memory sync failed (%s)", type(exc).__name__)
    unread_only = request.query.get("unread") in ("1", "true")
    items = [_public_item(i) for i in store.list_inbox(unread_only=unread_only)]
    return web.json_response({"items": items, "unread": store.unread_count()})


def _publish_inbox_change(adapter, action: str, ids: list[str], read_at: str | None = None) -> None:
    """Tell other clients which items changed state, with the new unread count (their tab badge): ``inbox.read``
    {ids, read_at, unread}, ``inbox.unread`` {ids, unread} or ``inbox.deleted`` {ids, unread}."""
    if not ids:
        return
    data: dict = {"ids": ids, "unread": adapter.store.unread_count()}
    if action == "read":
        data["read_at"] = read_at
    adapter.hub.publish({"type": f"inbox.{action}", "data": data})


async def read_inbox_item(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    item_id = request.match_info["item_id"]
    before = adapter.store.get_inbox_item(item_id)
    if before is None:
        return _not_found()
    item = adapter.store.mark_inbox_read(item_id)
    if before["read_at"] is None:
        _publish_inbox_change(adapter, "read", [item_id], item["read_at"])
    return web.json_response(_public_item(item))


async def unread_inbox_item(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    item_id = request.match_info["item_id"]
    before = adapter.store.get_inbox_item(item_id)
    if before is None:
        return _not_found()
    item = adapter.store.mark_inbox_unread(item_id)
    if before["read_at"] is not None:
        _publish_inbox_change(adapter, "unread", [item_id])
    return web.json_response(_public_item(item))


async def delete_inbox_item(request: web.Request) -> web.Response:
    """204; 404 unknown; 409 while the item's approval/question still waits for an answer (Hermes would hang)."""
    adapter = request.app[_ADAPTER]
    deleted, skipped, _ = adapter.store.delete_inbox_items([request.match_info["item_id"]])
    if skipped:
        return web.json_response({"error": "prompt open"}, status=409)
    if not deleted:
        return _not_found()
    _publish_inbox_change(adapter, "deleted", deleted)
    return web.Response(status=204)


async def batch_inbox(request: web.Request) -> web.Response:
    """``{ids, action: read|unread|delete}`` -> ``{action, ids, skipped, unknown, unread[, read_at]}``.
    ``ids`` are the items acted on; ``skipped`` the open-prompt items a delete left in place; ``unknown`` ids
    that matched nothing. Duplicate ids count once."""
    adapter = request.app[_ADAPTER]
    body = await _json_body(request)
    action, raw = body.get("action"), body.get("ids")
    if action not in _INBOX_ACTIONS:
        return _bad_request("action must be read, unread or delete")
    if not isinstance(raw, list) or not raw or not all(isinstance(i, str) and i for i in raw):
        return _bad_request("ids must be a non-empty list of strings")
    ids = list(dict.fromkeys(raw))
    if len(ids) > _INBOX_BATCH_MAX:
        return _bad_request(f"at most {_INBOX_BATCH_MAX} ids")
    store = adapter.store
    read_at, skipped = None, []
    if action == "delete":
        done, skipped, unknown = store.delete_inbox_items(ids)
        _publish_inbox_change(adapter, "deleted", done)
    else:
        done, changed, unknown, read_at = store.set_inbox_read(ids, action == "read")
        _publish_inbox_change(adapter, action, changed, read_at)  # only real changes: read_at is theirs
    result = {"action": action, "ids": done, "skipped": skipped, "unknown": unknown, "unread": store.unread_count()}
    if action == "read":
        result["read_at"] = read_at
    return web.json_response(result)


async def followup_inbox_item(request: web.Request) -> web.Response:
    conv = request.app[_ADAPTER].start_followup(request.match_info["item_id"])
    if conv is None:
        return _not_found()
    return web.json_response(_public_conversation(conv), status=201)


async def answer_prompt(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    prompt = adapter.store.get_prompt(request.match_info["prompt_id"])
    if prompt is None:
        return _not_found()
    body = await _json_body(request)
    if prompt["kind"] in ("approval", "memory", "group_plan", "group_proposal"):
        field = "choice"
    else:
        field = "text"
    value = body.get(field)
    if not isinstance(value, str) or (field == "text" and not value.strip()):
        return _bad_request(f"{field} is required")
    answer = {field: value}
    # group_plan revise: optional words for the facilitator; group_proposal create: an optional edited line-up (JSON)
    if prompt["kind"] in ("group_plan", "group_proposal"):
        if body.get("text") is not None and not isinstance(body.get("text"), str):
            return _bad_request("text must be a string")
        answer["text"] = body.get("text")
    status, result = await adapter.answer_prompt(prompt["id"], **answer)
    if status == "ok":
        return web.json_response(result)
    if status == "not_found":
        return _not_found()
    if status == "invalid":
        if prompt["kind"] == "group_proposal" and value == "create" and answer.get("text") is not None:
            return _bad_request("invalid text")
        return _bad_request(f"invalid {field}")
    # a memory approval core refused, a proposed group that cannot be made: the card stays open with the reason
    if status == "failed":
        return web.json_response({"error": result["payload"].get("error") or "failed", "prompt": result}, status=422)
    error = "expired" if status == "expired" else "already resolved"
    return web.json_response({"error": error, "prompt": result}, status=409)


def _jobs_unavailable(exc: Exception, job_id: str | None) -> web.Response:
    # Only the exception type and job id: exception text can carry prompts or error output.
    logger.error("hermes-app: jobs backend call failed (%s, job=%s)", type(exc).__name__, job_id)
    return web.json_response({"error": "jobs unavailable"}, status=500)


async def list_jobs(request: web.Request) -> web.Response:
    backend = request.app[_ADAPTER].jobs

    def load() -> dict:
        directory = backend.directory()
        views = [_view_of(backend, j, directory) for j in backend.list()]
        views.sort(key=lambda v: (not v["enabled"], str(v["name"]).casefold()))
        age = backend.ticker_age()
        return {"jobs": views, "ticker_stale": age is None or age > _TICKER_STALE_SECONDS}

    try:
        payload = await asyncio.to_thread(load)
    except Exception as exc:
        return _jobs_unavailable(exc, None)
    return web.json_response(payload)


_JOB_FIELDS = {"name", "prompt", "schedule", "deliver", "model", "reasoning", "enabled"}


def _delivery_targets(backend) -> list[dict]:
    """Inbox plus every target an existing job already uses, with display names (blocking)."""
    directory = backend.directory()
    values = [INBOX_TARGET]
    for job in backend.list():
        for part in split_deliver(job.get("deliver")):
            if part not in values:
                values.append(part)
    return [{"value": v, "label": target_label(v, directory), "creatable": v not in LEGACY_TARGETS}
            for v in values]


class _Invalid(Exception):
    pass


class _CatalogDown(Exception):
    """The model catalog could not be read (the original error is the cause)."""


async def _catalog(call):
    try:
        return await call
    except Exception as exc:
        raise _CatalogDown() from exc


def _text_field(body: dict, key: str, limit: int) -> str:
    raw = body[key]
    text = raw.strip() if isinstance(raw, str) else ""
    if not text or len(text) > limit:
        raise _Invalid(f"{key} must be 1-{limit} characters")
    return text


async def _job_fields(adapter, body: dict, current: dict | None) -> dict:
    """Validate an app job body into core fields (only the keys the body carries). Raises _Invalid, or the
    catalog's own exception when the model list cannot be read."""
    backend = adapter.jobs
    unknown = set(body) - _JOB_FIELDS
    if unknown:
        raise _Invalid("unknown field")
    out: dict = {}
    if "name" in body:
        out["name"] = _text_field(body, "name", NAME_MAX)
    if "prompt" in body:
        out["prompt"] = _text_field(body, "prompt", PROMPT_MAX)
        if await asyncio.to_thread(backend.check_prompt, out["prompt"]):
            raise _Invalid("prompt not allowed")
    if "schedule" in body:
        try:
            core = schedule_to_core(body["schedule"])
            parsed, _ = await asyncio.to_thread(backend.preview, core)
        except ValueError:
            raise _Invalid("invalid schedule")
        # An unchanged schedule is not re-sent: core's update_job recomputes next_run_at from now and drops a
        # pending run-now slot whenever "schedule" is in the update (cron/jobs.py _apply_schedule_update).
        if current is None or not same_schedule(parsed, current.get("schedule")):
            out["schedule"] = parsed
            out["_schedule_str"] = core
    if "deliver" in body:
        raw = body["deliver"]
        if isinstance(raw, list) and not all(isinstance(p, str) for p in raw):
            raise _Invalid("invalid deliver")
        if not isinstance(raw, (str, list)):
            raise _Invalid("invalid deliver")
        parts = list(dict.fromkeys(split_deliver(raw)))
        targets = await asyncio.to_thread(_delivery_targets, backend)
        # legacy values (local/origin/all) stay valid on an existing job only
        allowed = {t["value"] for t in targets if current is not None or t["creatable"]}
        if not parts or any(p not in allowed for p in parts):
            raise _Invalid("unknown target")
        out["deliver"] = ",".join(parts)
    if "enabled" in body:
        if not isinstance(body["enabled"], bool):
            raise _Invalid("enabled must be a boolean")
        out["enabled"] = body["enabled"]
    if "model" in body or "reasoning" in body:
        await _model_fields(adapter, body, current, out)
    return out


def _opt(value) -> str | None:
    """A stored optional text as core normalizes it (blank = unset)."""
    return value.strip() or None if isinstance(value, str) else None


async def _model_fields(adapter, body: dict, current: dict | None, out: dict) -> None:
    """Model pin and reasoning level. A value equal to the stored one is kept as is without a catalog check (a pin
    the catalog no longer lists, or a model without a provider as core allows, must survive an unrelated edit);
    only a change is validated and written."""
    cur_provider, cur_model = _opt((current or {}).get("provider")), _opt((current or {}).get("model"))
    cur_reasoning = _opt((current or {}).get("reasoning_effort"))
    provider, model = cur_provider, cur_model
    model_changed = False
    if "model" in body:
        raw = body["model"]
        if raw is None:
            provider = model = None
        elif (isinstance(raw, dict) and isinstance(raw.get("id"), str) and raw["id"].strip()
              and (raw.get("provider") is None or isinstance(raw.get("provider"), str))):
            provider, model = _opt(raw.get("provider")), raw["id"].strip()
        else:
            raise _Invalid("model must be null or {provider, id}")
        model_changed = (provider, model) != (cur_provider, cur_model)
        if model_changed and model is not None:
            if provider is None:  # core runs a provider-less pin on the default provider
                default = (await _catalog(adapter.catalog.get()))["default"]
                listed = default.get("provider") and await _catalog(adapter.catalog.find(default["provider"], model))
            else:
                listed = await _catalog(adapter.catalog.find(provider, model))
            if not listed:
                raise _Invalid("unknown model")
        if model_changed and _opt((current or {}).get("base_url")):
            # core's cronjob tool re-checks the provider/base_url pair on every edit (tools/cronjob_tools.py
            # _update_model_fields): a job with an endpoint override must not send another provider's key there
            if await asyncio.to_thread(adapter.jobs.check_base_url, provider, current["base_url"]):
                raise _Invalid("model not allowed with this job's endpoint")
        if model_changed:
            out["provider"], out["model"] = provider, model
    reasoning = body["reasoning"] if "reasoning" in body else cur_reasoning
    if reasoning is not None and not isinstance(reasoning, str):
        raise _Invalid("reasoning must be a string or null")
    reasoning_changed = reasoning != cur_reasoning
    if reasoning is not None and (model_changed or reasoning_changed):
        if provider is None and model is not None:
            default = (await _catalog(adapter.catalog.get()))["default"]
            entry = await _catalog(adapter.catalog.find(default.get("provider"), model))
        else:
            entry = await _catalog(adapter.catalog.effective_model(provider, model))
        if reasoning not in [e["value"] for e in (entry or {}).get("efforts", [])]:
            if reasoning_changed:
                raise _Invalid("reasoning not offered by this model")
            reasoning = None  # the stored level does not exist on the new model
    if reasoning != cur_reasoning:
        out["reasoning_effort"] = reasoning


def _view_of(backend, job: dict, directory: dict | None = None) -> dict:
    """job_view with the delivery labels (blocking: reads the channel directory unless given)."""
    return job_view(job, running=backend.is_running(job.get("id")), redact=backend.redact,
                    directory=directory if directory is not None else backend.directory())


def _form_of(job: dict) -> dict:
    """What the edit form needs to prefill (the list view deliberately omits prompt and delivery).
    ``editable`` is false when prompt/schedule are not the app's to edit: script / no-agent jobs and
    one-shot jobs (no schedule object the form can express)."""
    model = job.get("model")
    schedule = schedule_to_spec(job.get("schedule"))
    return {
        "editable": schedule is not None and not job.get("script") and not job.get("no_agent"),
        "name": job.get("name") or job.get("id"),
        "prompt": job.get("prompt") or "",
        "schedule": schedule,
        "deliver": split_deliver(job.get("deliver")) or [INBOX_TARGET],
        # a pin without a provider is valid in core (it runs on the default provider): shown, never dropped
        "model": {"provider": _opt(job.get("provider")), "id": _opt(model)} if _opt(model) else None,
        "reasoning": job.get("reasoning_effort"),
        "enabled": bool(job.get("enabled", True)),
    }


async def get_job(request: web.Request) -> web.Response:
    backend = request.app[_ADAPTER].jobs
    job_id = request.match_info["job_id"]

    def load():
        job = backend.get(job_id)
        return None if job is None else {"job": _view_of(backend, job), "form": _form_of(job)}

    try:
        payload = await asyncio.to_thread(load)
    except Exception as exc:
        return _jobs_unavailable(exc, job_id)
    return _not_found() if payload is None else web.json_response(payload)


async def create_job(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    backend = adapter.jobs
    body = await _json_body(request)
    try:
        for required in ("name", "prompt", "schedule"):
            if required not in body:
                raise _Invalid(f"{required} required")
        fields = await _job_fields(adapter, body, None)
    except _Invalid as exc:
        return _bad_request(str(exc))
    except _CatalogDown as exc:
        return _catalog_unavailable(exc.__cause__)
    except Exception as exc:
        return _jobs_unavailable(exc, None)
    enabled = fields.pop("enabled", True)
    kwargs = {k: v for k, v in fields.items() if k not in ("schedule", "_schedule_str")}
    kwargs.setdefault("deliver", INBOX_TARGET)
    kwargs.update(schedule=fields["_schedule_str"], origin=None, paused=not enabled,
                  paused_reason=None if enabled else "app")

    def make():
        job = backend.create(**kwargs)
        backend.notify_changed()
        return _view_of(backend, job)

    try:
        view = await asyncio.to_thread(make)
    except ValueError:
        return _bad_request("job not allowed")
    except Exception as exc:
        return _jobs_unavailable(exc, None)
    return web.json_response({"job": view}, status=201)


async def update_job_route(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    backend = adapter.jobs
    job_id = request.match_info["job_id"]
    body = await _json_body(request)
    try:
        current = await asyncio.to_thread(backend.get, job_id)
        if current is None:
            return _not_found()
        if not body:
            raise _Invalid("nothing to update")
        fields = await _job_fields(adapter, body, current)
    except _Invalid as exc:
        return _bad_request(str(exc))
    except _CatalogDown as exc:
        return _catalog_unavailable(exc.__cause__)
    except Exception as exc:
        return _jobs_unavailable(exc, job_id)
    enabled = fields.pop("enabled", None)
    updates = {k: v for k, v in fields.items() if k != "_schedule_str"}
    if "schedule" in updates:
        updates["schedule_display"] = updates["schedule"].get("display")

    def apply():
        """(error, view): the stored fields change first, then pause/resume (a running job may be edited)."""
        job = current
        if updates:
            job = backend.update(job_id, updates)
            if job is None:
                return 404, None
        if enabled is not None and enabled != bool(job.get("enabled", True)):
            try:
                job = (backend.resume if enabled else backend.pause)(job_id)
            except ValueError:
                backend.notify_changed()
                return 409, _view_of(backend, backend.get(job_id) or job)
            if job is None:
                return 404, None
        backend.notify_changed()
        return None, _view_of(backend, job)

    try:
        status, view = await asyncio.to_thread(apply)
    except ValueError:
        return _bad_request("job not allowed")
    except Exception as exc:
        return _jobs_unavailable(exc, job_id)
    if status == 404:
        return _not_found()
    if status == 409:
        return web.json_response({"error": "not resumable", "job": view}, status=409)
    return web.json_response({"job": view})


async def delete_job_route(request: web.Request) -> web.Response:
    backend = request.app[_ADAPTER].jobs
    job_id = request.match_info["job_id"]

    def remove():
        job = backend.get(job_id)
        if job is None:
            return 404
        if backend.is_running(job_id):
            return 409
        if not backend.remove(job_id):
            return 404
        backend.notify_changed()
        return 204

    try:
        status = await asyncio.to_thread(remove)
    except Exception as exc:
        return _jobs_unavailable(exc, job_id)
    if status == 404:
        return _not_found()
    if status == 409:
        return web.json_response({"error": "running"}, status=409)
    return web.Response(status=204)


def _run_limit(request: web.Request) -> int:
    raw = request.query.get("limit")
    try:
        value = int(raw) if raw is not None else RUNS_DEFAULT
    except ValueError:
        raise web.HTTPBadRequest(text='{"error":"invalid limit"}', content_type="application/json")
    return max(1, min(value, RUNS_MAX))


async def job_runs(request: web.Request) -> web.Response:
    backend = request.app[_ADAPTER].jobs
    job_id = request.match_info["job_id"]
    limit = _run_limit(request)
    try:
        runs = await asyncio.to_thread(backend.runs, job_id, limit)
    except Exception as exc:
        return _jobs_unavailable(exc, job_id)
    return _not_found() if runs is None else web.json_response(runs)


async def job_run_detail(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    job_id, run_id = request.match_info["job_id"], request.match_info["run_id"]
    try:
        run = await asyncio.to_thread(adapter.jobs.run_detail, job_id, run_id)
        if run is not None:
            run["inbox_item_id"] = await asyncio.to_thread(
                adapter.store.inbox_item_for_run, job_id, run["started_at"], run.get("finished_at"))
    except Exception as exc:
        return _jobs_unavailable(exc, job_id)
    return _not_found() if run is None else web.json_response(run)


async def job_targets(request: web.Request) -> web.Response:
    backend = request.app[_ADAPTER].jobs
    try:
        return web.json_response(await asyncio.to_thread(_delivery_targets, backend))
    except Exception as exc:
        return _jobs_unavailable(exc, None)


async def schedule_preview(request: web.Request) -> web.Response:
    backend = request.app[_ADAPTER].jobs
    body = await _json_body(request)
    try:
        core = schedule_to_core(body.get("schedule"))
        parsed, next_run = await asyncio.to_thread(backend.preview, core)
    except ValueError:
        return _bad_request("invalid schedule")
    except Exception as exc:
        return _jobs_unavailable(exc, None)
    return web.json_response({"text": humanize_schedule(parsed, parsed.get("display")), "next_run": next_run})


async def _toggle_job(request: web.Request, action: str) -> web.Response:
    backend = request.app[_ADAPTER].jobs
    job_id = request.match_info["job_id"]

    def apply():
        """(error, view) — Hermes raises ValueError for a job it refuses to toggle (e.g. completed)."""
        def view_of(job):
            return _view_of(backend, job)

        try:
            job = getattr(backend, action)(job_id)
        except ValueError:
            current = backend.get(job_id)
            return ("not resumable", view_of(current)) if current is not None else (None, None)
        if job is None:
            return None, None
        view = view_of(job)
        backend.notify_changed()
        return None, view

    try:
        error, view = await asyncio.to_thread(apply)
    except Exception as exc:
        return _jobs_unavailable(exc, job_id)
    if view is None:
        return _not_found()
    if error is not None:
        return web.json_response({"error": error, "job": view}, status=409)
    return web.json_response({"job": view})


async def pause_job(request: web.Request) -> web.Response:
    return await _toggle_job(request, "pause")


async def resume_job(request: web.Request) -> web.Response:
    return await _toggle_job(request, "resume")


async def run_job(request: web.Request) -> web.Response:
    backend = request.app[_ADAPTER].jobs
    job_id = request.match_info["job_id"]

    def run():
        """(status, error, view) — the trigger is only called for an existing, enabled job."""
        def view_of(job):
            return _view_of(backend, job)

        job = backend.get(job_id)
        if job is None:
            return 404, None, None
        if not job.get("enabled", True):
            return 409, "paused", view_of(job)
        try:
            triggered = backend.trigger(job_id)
        except ValueError:
            return 409, "not runnable", view_of(backend.get(job_id) or job)
        if triggered is None:
            return 404, None, None
        view = view_of(triggered)
        backend.notify_changed()
        return 202, None, view

    try:
        status, error, view = await asyncio.to_thread(run)
    except Exception as exc:
        return _jobs_unavailable(exc, job_id)
    if status == 404:
        return _not_found()
    if error is not None:
        return web.json_response({"error": error, "job": view}, status=status)
    return web.json_response({"job": view}, status=status)


async def list_messages(request: web.Request) -> web.Response:
    store = request.app[_ADAPTER].store
    chat_id = request.match_info["chat_id"]
    if store.get_conversation(chat_id) is None:
        return _not_found()
    try:
        limit = int(request.query.get("limit", _DEFAULT_LIMIT))
    except ValueError:
        return _bad_request("limit must be an integer")
    limit = max(1, min(limit, _MAX_LIMIT))
    since, before = request.query.get("since"), request.query.get("before")
    after, around = request.query.get("after"), request.query.get("around")
    if since is not None and (after is not None or around is not None):
        return _bad_request("since cannot be combined with after or around")
    if before is not None and after is not None:
        return _bad_request("before cannot be combined with after")
    try:
        messages = store.list_messages(chat_id, before=before, after=after, around=around, since=since, limit=limit)
    except LookupError:
        return _not_found()
    if since is not None:
        return web.json_response({"messages": messages})
    has_older, has_newer = store.window_flags(
        chat_id, messages, before=before if around is None else None, after=after if around is None else None)
    return web.json_response({"messages": messages, "has_older": has_older, "has_newer": has_newer})


def _sniff_image(data: bytes) -> str | None:
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return "image/png"
    if data[:3] == b"\xff\xd8\xff":
        return "image/jpeg"
    if data[:6] in (b"GIF87a", b"GIF89a"):
        return "image/gif"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "image/webp"
    return None


def _clean_name(raw: str) -> str:
    """Last path component (either separator), control characters dropped, length capped."""
    if "%" in raw:  # form encoders (aiohttp, URLSession wrappers) percent-encode non-ASCII filenames
        try:
            raw = unquote(raw, errors="strict")
        except UnicodeDecodeError:
            pass
    name = re.split(r"[\\/]", raw)[-1]
    name = "".join(ch for ch in name if ch.isprintable()).strip().lstrip(".")
    if len(name.encode()) > _NAME_MAX_BYTES:
        stem, ext = os.path.splitext(name)
        room = max(_NAME_MAX_BYTES - len(ext.encode()), 1)
        name = stem.encode()[:room].decode(errors="ignore") + ext
    return name


def _upload_error(status: int, error: str) -> web.Response:
    return web.json_response({"error": error}, status=status, headers={"Connection": "close"})


async def _read_upload(field) -> bytes | None:
    """The upload's bytes, or None once it passes MAX_UPLOAD_BYTES (the rest is read in small chunks and dropped)."""
    data = bytearray()
    total = 0
    while True:
        chunk = await field.read_chunk(256 * 1024)
        if not chunk:
            return None if total > MAX_UPLOAD_BYTES else bytes(data)
        total += len(chunk)
        if total > _DRAIN_AFTER_REJECT:
            return None
        if total <= MAX_UPLOAD_BYTES:
            data += chunk


async def upload_attachment(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    try:
        reader = await request.multipart()
        field = await reader.next()
        while field is not None and field.name != "file":
            field = await reader.next()
    except Exception:
        return _bad_request("multipart with a file field is required")
    if field is None or not field.filename:
        return _bad_request("file is required")
    name = _clean_name(field.filename)
    ext = os.path.splitext(name)[1].lower()
    if ext not in _IMAGE_EXT and ext not in _FILE_EXT:
        return _upload_error(415, "unsupported file type")
    data = await _read_upload(field)
    if data is None:
        return _upload_error(413, "file too large")
    if data.startswith(_EXECUTABLE_MAGIC):
        return _upload_error(415, "unsupported file type")
    if ext in _IMAGE_EXT:
        mime = _sniff_image(data)
        if mime is None:  # the bytes are not an image the app may send, whatever the name claims
            return _upload_error(415, "unsupported file type")
        kind = "image"
        name = os.path.splitext(name)[0] + _CANON_IMAGE_EXT[mime]
        cache = lambda: adapter.cache_image(data, _CANON_IMAGE_EXT[mime])  # noqa: E731
    else:
        mime, kind = _FILE_EXT[ext], "file"
        if (ext == ".pdf" and not data.startswith(b"%PDF")) or (ext == ".zip" and not data.startswith(b"PK")):
            return _upload_error(415, "unsupported file type")
        cache = lambda: adapter.cache_document(data, name)  # noqa: E731

    def save() -> dict:
        # Core's cache path is what Hermes reads at hand-off; the plugin's own copy is what GET serves later
        # (core prunes its cache after 24 h).
        return adapter.store.add_attachment(kind, name, mime, len(data), cache(), data=data)

    try:
        att = await asyncio.to_thread(save)
    except ValueError as exc:  # core refuses: over its own inbound media cap, or not an image after all
        too_large = "too large" in str(exc)
        return _upload_error(413 if too_large else 415, "file too large" if too_large else "unsupported file type")
    except OSError:
        logger.error("hermes-app: caching an upload failed", exc_info=True)
        return web.json_response({"error": "could not store file"}, status=500)
    return web.json_response(public_attachment(att), status=201)


async def get_attachment(request: web.Request) -> web.Response:
    store = request.app[_ADAPTER].store
    att = store.get_attachment(request.match_info["att_id"])
    if att is None:
        return _not_found()

    def load() -> bytes | None:
        # The plugin's copy; rows from before copies existed fall back to core's cache file.
        for path in (store.attachment_file(att["id"]), att["path"]):
            try:
                with open(path, "rb") as f:
                    return f.read()
            except OSError:
                continue
        return None

    body = await asyncio.to_thread(load)
    if body is None:
        return _not_found()
    headers = {"X-Content-Type-Options": "nosniff"}
    if att["kind"] != "image":
        headers["Content-Disposition"] = "attachment"
    return web.Response(body=body, content_type=att["mime"], headers=headers)


def _retried(app: web.Application, adapter, existing: dict) -> web.Response:
    # Behind a running reply (or waiting messages) the re-send queues too, or core would interrupt that reply.
    if adapter.store.claim_failed_dispatch(existing["id"], queued=adapter.should_queue(existing["chat_id"])):
        existing = adapter.store.get_message_by_client_msg_id(existing["client_msg_id"])
        adapter.hub.publish({"type": "message.updated", "data": existing})
        _spawn_dispatch(app, adapter, existing)
    conv = adapter.store.get_conversation(existing["chat_id"]) or {}
    payload = {"chat_id": existing["chat_id"], "message": existing, "routed": "existing",
               "secret": adapter.is_secret_chat(existing["chat_id"]),
               # The first message of an auto-routed new chat keeps "auto": a lost response still shows the pill.
               **_profile_fields(conv.get("profile"), existing.get("profile_route") or "none")}
    # An auto-routed message answers with its stored candidate, so a client that lost the first response
    # still shows the banner and undo.
    candidate = adapter.store.route_candidate(existing)
    if candidate is not None:
        payload["candidate"] = candidate
    return web.json_response(payload, status=202)


def _profile_fields(profile: str | None, route: str = "none", candidates: tuple = ()) -> dict:
    """The profile part of a POST /messages answer. ``profile``: the conversation's (None = default).
    ``profile_route``: "auto" (auto-routed, undo offered), "asked" (nothing stored: resend with one of
    ``profile_candidates``, the default last), "chosen" (the request named it) or "none" (no profile decision:
    an existing chat, nothing to judge, or the default without a match)."""
    return {"profile": profile, "profile_route": route,
            "profile_candidates": [*candidates, "default"] if candidates else []}


def _route_outcome(adapter, decision) -> tuple[str, dict | None]:
    """(routed, candidate) for a router decision; a candidate chat that vanished means "new"."""
    conv = adapter.store.get_conversation(decision.chat_id) if decision.chat_id else None
    if decision.kind in ("existing", "ask") and conv is not None:
        candidate = {"chat_id": conv["chat_id"], "title": conv["title"], "confidence": decision.confidence,
                     "profile": conv["profile"]}
        return decision.kind, candidate
    return "new", None


async def _profile_selectable(adapter, profile: str) -> bool:
    """A new conversation may start under a named profile the host serves and that allows app chat (D4)."""
    if profile not in await adapter.served_profiles():
        return False
    try:
        return await adapter.profiles.app_chat_enabled(profile)
    except Exception as exc:
        logger.warning("hermes-app: app chat state unreadable (%s)", type(exc).__name__)
        return False


def _SECRET_COMMAND_BLOCKED() -> web.Response:
    """A slash command typed in a secret conversation: core would run it in its own way (/background and /btw start
    another session or ask an auxiliary model), outside what the secret chat keeps away. The plugin's own commands
    (stop, model, reasoning) use their own routes and are not affected."""
    return web.json_response({"error": "secret_command_blocked"}, status=400)


# The first message's settings could not be checked (catalog failure): a 400 the app answers by letting the user
# choose again (or send without a model), not a 500 that a retry would repeat.
_FIRST_SETTINGS_UNCHECKED = "model settings unavailable"


async def _new_chat_settings(adapter, profile: str | None,
                             settings: tuple[dict | None, str | None] | web.Response, *,
                             strict: bool = True) -> tuple[dict | None, str | None] | web.Response | None:
    """The first message's model / reasoning checked against the catalog of the profile the new conversation is
    pinned to (None: the default catalog). None when nothing (left) to apply.
    ``strict`` (the client chose the profile): a choice the catalog does not offer is a 400. Otherwise (the routers
    picked the profile, the client chose from the default catalog) what that profile does not offer falls back to
    its default without an error: an unknown model drops the whole choice, an effort the model lacks drops only it.
    ``settings`` is _settings_body's result: a malformed body is answered here, only when a conversation is created."""
    if isinstance(settings, web.Response):
        return settings
    model, reasoning = settings
    if model is None and reasoning is None:
        return None
    try:
        catalog = adapter.catalog if profile is None else await adapter.profiles.catalog(profile)
        if not strict and model is not None and await catalog.find(model["provider"], model["id"]) is None:
            return None
        checked = await _checked_settings(catalog, model, reasoning, reasoning_given=strict)
    except ProfileError:
        return web.json_response({"error": "profile unavailable"}, status=409) if strict else None
    except Exception as exc:
        logger.warning("hermes-app: first-message settings not checked (%s)", type(exc).__name__)
        return _bad_request(_FIRST_SETTINGS_UNCHECKED) if strict else None
    if not isinstance(checked, web.Response) and checked == (None, None):
        return None
    return checked


async def post_message(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    body = await _json_body(request)
    text, chat_id, client_msg_id = body.get("text"), body.get("chat_id"), body.get("client_msg_id")
    attachment_ids = body.get("attachment_ids")
    if attachment_ids is not None and (
            not isinstance(attachment_ids, list) or len(attachment_ids) > MAX_ATTACHMENTS
            or not all(isinstance(a, str) for a in attachment_ids)):
        return _bad_request(f"attachment_ids must be a list of at most {MAX_ATTACHMENTS} ids")
    attachment_ids = attachment_ids or None
    if not isinstance(text, str) or (not text.strip() and attachment_ids is None):
        return _bad_request("text is required")
    if client_msg_id is not None and not isinstance(client_msg_id, str):
        return _bad_request("client_msg_id must be a string")
    client_msg_id = client_msg_id or f"srv_{uuid.uuid4().hex}"
    # A retried client_msg_id returns the stored message in its original chat: nothing is created or resent.
    # Exception: a message whose hand-off to Hermes failed is re-dispatched once (claim is atomic).
    existing = adapter.store.get_message_by_client_msg_id(client_msg_id)
    if existing is not None:
        return _retried(request.app, adapter, existing)
    if attachment_ids is not None and not adapter.store.check_attachments(attachment_ids):
        return _bad_request("attachment_ids are unknown or already used")
    via = body.get("via")
    if via is not None and via != "voice":
        return _bad_request('via must be "voice"')
    route = body.get("route", True)
    if not isinstance(route, bool):
        return _bad_request("route must be a boolean")
    # ``secret`` starts a secret conversation, pinned to the secret profile (no router, no profile choice).
    secret_flag = body.get("secret", False)
    if not isinstance(secret_flag, bool):
        return _bad_request("secret must be a boolean")
    if secret_flag and body.get("profile") is not None:
        return _bad_request("a secret conversation takes no profile")
    if secret_flag and text.lstrip().startswith("/"):  # see _SECRET_COMMAND_BLOCKED
        return _SECRET_COMMAND_BLOCKED()
    # ``model`` / ``reasoning`` start a NEW conversation on that model and effort (as PUT .../settings would right
    # after): checked strictly (400) against an explicitly chosen profile, leniently (fall back to the default)
    # against a profile the routers picked. Ignored when the message goes into an existing conversation (chat_id
    # given, or the router attaches it) and for a secret conversation (its profile's own settings apply).
    # A malformed choice is refused only where it would be used (_new_chat_settings).
    first_settings = _settings_body(body)
    settings_chosen = isinstance(first_settings, web.Response) or first_settings != (None, None)
    chosen_settings = None
    # ``profile`` pins a NEW conversation to a served Hermes profile ("default" = none). An existing conversation
    # keeps the profile it started with (its session key depends on it), so a different one is refused.
    profile_given = body.get("profile") is not None
    profile = None
    if profile_given:
        try:
            profile = validated_name(body["profile"], existing=True)
        except ProfileError:
            return _bad_request("invalid profile name")
        profile = None if profile == "default" else profile
    candidate = None
    created_chat = False
    profile_route = "none"
    if chat_id is None and secret_flag:
        routed = "new"
        if not await _profile_selectable(adapter, adapter.secret_profile):
            return web.json_response({"error": "secret_profile_missing"}, status=409)
        if reasons := await adapter.secret_profile_unsafe():  # its settings would keep the conversation
            return web.json_response({"error": "secret_profile_unsafe", "reasons": reasons}, status=409)
        existing = adapter.store.get_message_by_client_msg_id(client_msg_id)  # a resend that won the await
        if existing is not None:
            return _retried(request.app, adapter, existing)
        conv = adapter.create_secret_conversation()
        chat_id, profile, created_chat = conv["chat_id"], conv["profile"], True
    elif chat_id is None and profile_given:
        routed = "new"  # an explicit profile skips both routers
        profile_route = "chosen"
        if profile is not None and (profile == adapter.secret_profile  # reserved for secret conversations
                                    or not await _profile_selectable(adapter, profile)):
            return _bad_request("profile not available")
        chosen_settings = await _new_chat_settings(adapter, profile, first_settings)
        if isinstance(chosen_settings, web.Response):
            return chosen_settings
        existing = adapter.store.get_message_by_client_msg_id(client_msg_id)  # a resend that won the await
        if existing is not None:
            return _retried(request.app, adapter, existing)
        chat_id = adapter.store.create_conversation(profile=profile)["chat_id"]
        created_chat = True
    elif chat_id is None:
        routed = "new"
        # The topic router (unless route=false) and the profile judgment (D6) run side by side in the same window.
        decision, pdecision = await _judge_new_message(adapter, text, topic=route)
        if decision is not None or pdecision is not None:
            # The router await can outlast a client resend: if a concurrent request with this
            # client_msg_id stored the message meanwhile, answer with that one (nothing created or resent).
            existing = adapter.store.get_message_by_client_msg_id(client_msg_id)
            if existing is not None:
                return _retried(request.app, adapter, existing)
        if decision is not None:
            # Re-checks the picked chat after the await: one deleted meanwhile means a new conversation.
            routed, candidate = _route_outcome(adapter, decision)
            if routed == "ask":
                # Nothing is stored: the client confirms the candidate or resends with route=false.
                return web.json_response({"chat_id": None, "message": None, "routed": "ask", "candidate": candidate,
                                          **_profile_fields(None)})
            if routed == "existing":
                chat_id = candidate["chat_id"]  # an existing chat wins with its own profile
                profile = candidate["profile"]
        if chat_id is None and pdecision is not None:
            if pdecision.kind == "ask":
                # Nothing is stored: the client resends with an explicit ``profile`` (then "chosen").
                return web.json_response({"chat_id": None, "message": None, "routed": "new",
                                          **_profile_fields(None, "asked", pdecision.candidates)})
            if pdecision.kind == "auto" and await _profile_selectable(adapter, pdecision.profile):
                existing = adapter.store.get_message_by_client_msg_id(client_msg_id)  # a resend that won the await
                if existing is not None:
                    return _retried(request.app, adapter, existing)
                profile, profile_route = pdecision.profile, "auto"
        if chat_id is None:
            # The routers picked the profile: what it does not offer falls back to its default (no 400).
            chosen_settings = await _new_chat_settings(adapter, profile, first_settings, strict=False)
            if isinstance(chosen_settings, web.Response):
                return chosen_settings
            if settings_chosen:  # a resend that won the catalog await (whatever it returned)
                existing = adapter.store.get_message_by_client_msg_id(client_msg_id)
                if existing is not None:
                    return _retried(request.app, adapter, existing)
            chat_id = adapter.store.create_conversation(profile=profile)["chat_id"]
            created_chat = True
    elif not isinstance(chat_id, str):
        return _bad_request("chat_id must be a string")
    elif (conv := adapter.store.get_conversation(chat_id)) is None or conv.get("kind") == "lane":
        return _not_found()  # a group's lanes are hidden: only the group takes messages
    elif secret_flag and not conv["secret"]:
        return _bad_request("not a secret conversation")
    elif conv["secret"] and text.lstrip().startswith("/"):
        return _SECRET_COMMAND_BLOCKED()
    elif conv.get("kind") == "group":
        if attachment_ids is not None or via is not None or profile_given:
            return _bad_request("a group takes text only")
        try:
            msg = await adapter.group_runner.user_message(chat_id, text, client_msg_id)
        except KeyError:  # deleted meanwhile
            return _not_found()
        return web.json_response({"chat_id": chat_id, "message": msg, "routed": "existing", **_profile_fields(None)},
                                 status=202)
    elif profile_given and profile != conv["profile"]:
        return _bad_request("profile cannot change")
    else:
        routed = "existing"
        profile = conv["profile"]
    if created_chat and chosen_settings is not None:
        # Stored and marked for core before the message is stored: the message then queues behind /model, /reasoning.
        model, reasoning = chosen_settings
        adapter.store.set_settings(chat_id, model=model, reasoning=reasoning)
        adapter.apply_settings(chat_id, model=model is not None, reasoning=reasoning is not None or model is not None)
    # Store + publish before answering; only the Hermes hand-off runs in the background.
    try:
        msg, is_new = adapter.store_user_message(
            chat_id, text, client_msg_id, route_candidate=candidate, attachment_ids=attachment_ids,
            profile_route=profile_route if profile_route != "none" else None, via=via)
    except ValueError:  # another request claimed an attachment meanwhile
        if created_chat:
            adapter.discard_settings(chat_id)  # nothing goes to core for it
            adapter.store.delete_conversation(chat_id)  # no empty conversation left behind
        return _bad_request("attachment_ids are unknown or already used")
    if msg is None:  # the conversation was deleted meanwhile
        if routed != "existing" or candidate is None:
            return _not_found()
        # The router picked a chat that is gone now: the message starts a new (default) conversation instead.
        routed, candidate, profile = "new", None, None
        chat_id = adapter.store.create_conversation()["chat_id"]
        try:
            msg, is_new = adapter.store_user_message(chat_id, text, client_msg_id, attachment_ids=attachment_ids, via=via)
        except ValueError:
            adapter.store.delete_conversation(chat_id)
            return _bad_request("attachment_ids are unknown or already used")
    if is_new:
        _spawn_dispatch(request.app, adapter, msg)
    payload = {"chat_id": chat_id, "message": msg, "routed": routed, "secret": adapter.is_secret_chat(chat_id),
               **_profile_fields(profile, profile_route)}
    if candidate is not None:
        payload["candidate"] = candidate
    return web.json_response(payload, status=202)


async def handoff_conversation(request: web.Request) -> web.Response:
    """Continue a conversation with another profile: a new conversation pinned to ``profile``, carrying the earlier
    one (see Adapter.hand_off). 201 with the new conversation, also for a repeated ``client_handoff_id``."""
    adapter = request.app[_ADAPTER]
    store = adapter.store
    chat_id = request.match_info["chat_id"]
    body = await _json_body(request)
    client_id = body.get("client_handoff_id")
    if not isinstance(client_id, str) or not client_id.strip() or len(client_id) > _HANDOFF_ID_MAX:
        return _bad_request("client_handoff_id is required")
    done, done_source = store.conversation_by_handoff_id(client_id)
    if done is not None:  # a repeat (e.g. a lost response): the conversation made the first time
        if done_source != chat_id:  # the id of another chat's hand-off: a client bug, not a repeat
            return _bad_request("client_handoff_id already used")
        return web.json_response(_public_conversation(done), status=201)
    source = store.get_conversation(chat_id)
    if source is None or source.get("kind") == "lane":
        return _not_found()
    if source.get("kind") == "group":
        return _bad_request("a group cannot be handed off")
    if source.get("secret"):
        return _bad_request("a secret conversation cannot be handed off")
    try:
        name = validated_name(body.get("profile"), existing=True)
    except ProfileError:
        return _bad_request("invalid profile name")
    profile = None if name == "default" else name
    if profile == source["profile"]:
        return _bad_request("same profile")
    if profile is not None and (profile == adapter.secret_profile or not await _profile_selectable(adapter, profile)):
        return web.json_response({"error": "profile not available"}, status=409)
    shown = dict(source)  # the title the app shows (core's auto title when the chat has one)
    await _load_auto_titles(adapter, [shown])
    if store.get_conversation(chat_id) is None:  # deleted during the awaits
        return _not_found()
    if adapter.chat_has_work(chat_id):  # checked last, with no await before the store step
        return web.json_response({"error": "answering"}, status=409)
    try:
        conv = adapter.hand_off(source, profile, client_id, shown["title"])
    except LookupError:
        return _not_found()
    except ValueError:  # the same id was used for another chat's hand-off meanwhile
        return _bad_request("client_handoff_id already used")
    return web.json_response(_public_conversation(conv), status=201)


async def post_call(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    chat_id = request.match_info["chat_id"]
    if adapter.store.get_conversation(chat_id) is None:
        return _not_found()
    body = await _json_body(request)
    event, call_id, duration = body.get("event"), body.get("call_id"), body.get("duration_s")
    if event not in ("start", "end"):
        return _bad_request('event must be "start" or "end"')
    if not isinstance(call_id, str) or not call_id.strip() or len(call_id) > 128:
        return _bad_request("call_id is required")
    if duration is not None and (isinstance(duration, bool) or not isinstance(duration, int)
                                 or not 0 <= duration <= 86400 * 7):
        return _bad_request("duration_s must be a non-negative integer")
    marker = adapter.record_call(chat_id, event, call_id, duration)
    if marker is None:  # deleted meanwhile
        return _not_found()
    return web.json_response({"message": marker}, status=201)


async def _judge_new_message(adapter, text: str, *, topic: bool) -> tuple:
    """(topic decision, profile decision) for a new message without a chat or profile, run concurrently; each is
    None when it does not apply (route=false skips the topic router; nothing to judge without text). A profile
    judgment that fails outright counts as no decision (the default profile)."""
    if not text.strip():
        return None, None

    async def profile_judgment():
        try:
            return await adapter.route_new_profile(text)
        except Exception as exc:
            logger.warning("hermes-app: profile judgment failed (%s); using the default profile", type(exc).__name__)
            return None

    if not topic:
        return None, await profile_judgment()
    return tuple(await asyncio.gather(adapter.route_new_message(text), profile_judgment()))


async def undo_route(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    body = await _json_body(request)
    message_id, client_msg_id = body.get("message_id"), body.get("client_msg_id")
    if not isinstance(message_id, str) or not isinstance(client_msg_id, str):
        return _bad_request("message_id and client_msg_id are required")
    async with request.app[_UNDO_LOCK]:  # a duplicate waits here, then sees the first undo's result and stops nothing
        is_new = adapter.store.get_message_by_client_msg_id(client_msg_id) is None
        original = adapter.store.get_message(message_id)
        if is_new and original is not None and original["role"] == "user" and original.get("profile_route") == "auto":
            # The undo of a profile auto-route: the message ran under that profile, with its persona and tools.
            # Undo means "not that profile", so its turn is stopped before the default profile gets the message.
            await adapter.stop_handed_off(original["chat_id"])
        msg = adapter.undo_route(message_id, client_msg_id)
    if msg is None:
        return _not_found()
    if is_new:
        _spawn_dispatch(request.app, adapter, msg)
    # Also the undo of a profile auto-route: the message moves to a new default conversation.
    return web.json_response({"chat_id": msg["chat_id"], "message": msg, "routed": "new", **_profile_fields(None)},
                             status=202)


def _spawn_dispatch(app: web.Application, adapter, msg: dict) -> None:
    if msg["dispatch_state"] == DISPATCH_QUEUED:  # sent behind a running reply: the queue hands it off later
        adapter.kick_queue(msg["chat_id"])
        return
    adapter.reserve_dispatch(msg["chat_id"])  # now, not when the task runs: a send arriving meanwhile queues
    task = asyncio.create_task(adapter.dispatch_user_message(msg, reserved=True))
    tasks = app[_TASKS]
    tasks.add(task)
    task.add_done_callback(tasks.discard)
    task.add_done_callback(_log_task_error)


def _log_task_error(task: asyncio.Task) -> None:
    if not task.cancelled() and task.exception() is not None:
        logger.error("hermes-app: delivering user message to Hermes failed", exc_info=task.exception())


async def ws_handler(request: web.Request) -> web.WebSocketResponse:
    hub = request.app[_ADAPTER].hub
    ws = web.WebSocketResponse(heartbeat=_WS_HEARTBEAT)
    await ws.prepare(request)
    sockets = request.app[_SOCKETS]
    sockets.add(ws)
    queue = hub.subscribe()

    async def pump():
        while True:
            event = await queue.get()
            if event is DROPPED:
                # Fell behind: close so the client reconnects and resyncs via REST ``since``.
                await ws.close(code=1013, message=b"slow consumer")
                return
            await ws.send_json(event)

    async def drain_client():
        async for msg in ws:
            if msg.type in (WSMsgType.CLOSE, WSMsgType.ERROR):
                break

    tasks = [asyncio.create_task(pump()), asyncio.create_task(drain_client())]
    try:
        await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
    finally:
        hub.unsubscribe(queue)
        sockets.discard(ws)
        for t in tasks:
            t.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
    return ws


def _on_shutdown_tasks(app: web.Application):
    async def cancel(app):
        for t in list(app[_TASKS]):
            t.cancel()
        for ws in list(app[_SOCKETS]):
            await ws.close(code=1001, message=b"server shutdown")
    return cancel


async def delete_message(request: web.Request) -> web.Response:
    """Cancel a message that is still waiting in the queue: 204; 409 once it was handed off; 404 unknown."""
    adapter = request.app[_ADAPTER]
    msg = adapter.store.get_message(request.match_info["message_id"])
    if msg is None or msg["role"] != "user":
        return _not_found()
    if not adapter.store.cancel_queued(msg["id"]):
        return web.json_response({"error": "already sent"}, status=409)
    adapter.hub.publish({"type": "message.deleted", "data": {"id": msg["id"], "chat_id": msg["chat_id"]}})
    return web.Response(status=204)


async def stop_conversation(request: web.Request) -> web.Response:
    adapter = request.app[_ADAPTER]
    chat_id = request.match_info["chat_id"]
    if adapter.store.get_conversation(chat_id) is None:
        return _not_found()
    return web.json_response({"stopped": await adapter.stop(chat_id)})


def _catalog_unavailable(exc: Exception) -> web.Response:
    logger.error("hermes-app: model catalog failed (%s)", type(exc).__name__)  # type only: no paths or endpoints
    return web.json_response({"error": "models unavailable"}, status=500)


async def list_models(request: web.Request) -> web.Response:
    try:
        return web.json_response(await request.app[_ADAPTER].catalog.get())
    except Exception as exc:
        return _catalog_unavailable(exc)


async def get_settings(request: web.Request) -> web.Response:
    conv = request.app[_ADAPTER].store.get_conversation(request.match_info["chat_id"])
    if conv is None:
        return _not_found()
    return web.json_response(public_settings(conv))


def _settings_body(body: dict) -> tuple[dict | None, str | None] | web.Response:
    """The ``model`` / ``reasoning`` keys of a settings body, shape-checked (a missing key reads as null)."""
    raw, reasoning = body.get("model"), body.get("reasoning")
    model = None
    if raw is not None:
        if not (isinstance(raw, dict) and isinstance(raw.get("provider"), str) and isinstance(raw.get("id"), str)):
            return _bad_request("model must be null or {provider, id}")
        model = {"provider": raw["provider"], "id": raw["id"]}
    if reasoning is not None and not isinstance(reasoning, str):
        return _bad_request("reasoning must be a string or null")
    return model, reasoning


async def _checked_settings(catalog, model: dict | None, reasoning: str | None, *,
                            reasoning_given: bool) -> tuple[dict | None, str | None] | web.Response:
    """Check a model / reasoning choice against ``catalog``: an unknown model or a level the (effective) model does
    not offer is a 400. A level that was not asked for (``reasoning_given`` False) and does not fit is dropped.
    Catalog failures raise (ProfileError for a profile that is gone): the caller answers them."""
    if model is not None and await catalog.find(model["provider"], model["id"]) is None:
        return _bad_request("unknown model")
    entry = await catalog.effective_model(model and model["provider"], model and model["id"])
    offered = [e["value"] for e in (entry or {}).get("efforts", [])]
    if reasoning is not None and reasoning not in offered:
        if reasoning_given:
            return _bad_request("reasoning not offered by this model")
        reasoning = None  # the stored level does not exist on the new model
    return model, reasoning


async def put_settings(request: web.Request) -> web.Response:
    """Set the chat's model and/or reasoning effort (null = Hermes default; a missing key stays as it is). A
    model change drops a stored effort the new model does not offer."""
    adapter = request.app[_ADAPTER]
    chat_id = request.match_info["chat_id"]
    conv = adapter.store.get_conversation(chat_id)
    if conv is None:
        return _not_found()
    body = await _json_body(request)
    old = public_settings(conv)
    parsed = _settings_body(body)
    if isinstance(parsed, web.Response):
        return parsed
    model = parsed[0] if "model" in body else old["model"]
    reasoning = parsed[1] if "reasoning" in body else old["reasoning"]
    try:
        catalog = await adapter.catalog_for(chat_id)  # a pinned conversation's profile catalog (D1)
        checked = await _checked_settings(catalog, model, reasoning, reasoning_given="reasoning" in body)
    except ProfileError:  # the conversation's profile is gone (deleted or renamed)
        return web.json_response({"error": "profile unavailable"}, status=409)
    except Exception as exc:
        return _catalog_unavailable(exc)
    if isinstance(checked, web.Response):
        return checked
    model, reasoning = checked
    model_changed, reasoning_changed = model != old["model"], reasoning != old["reasoning"]
    conv = adapter.store.set_settings(chat_id, model=model, reasoning=reasoning)
    if model_changed or reasoning_changed:
        adapter.apply_settings(chat_id, model=model_changed, reasoning=reasoning_changed or model_changed,
                               previous=old)
    return web.json_response(public_settings(conv))


async def _profiles_call(call, status: int = 200) -> web.Response:
    try:
        result = await call
    except ProfileError as exc:
        return web.json_response({"error": exc.error, **exc.extra}, status=exc.status)
    except Exception as exc:
        logger.error("hermes-app: profiles call failed (%s)", type(exc).__name__)  # type only: no paths
        return web.json_response({"error": "profiles unavailable"}, status=500)
    return web.json_response(result, status=status)


async def _body_or_empty(request: web.Request) -> dict:
    return await _json_body(request) if request.can_read_body else {}


async def list_profiles(request: web.Request) -> web.Response:
    return await _profiles_call(request.app[_PROFILES].list())


async def create_profile(request: web.Request) -> web.Response:
    body = await _json_body(request)
    return await _profiles_call(request.app[_PROFILES].create(body), status=201)


async def get_profile(request: web.Request) -> web.Response:
    return await _profiles_call(request.app[_PROFILES].detail(request.match_info["name"]))


async def put_profile_meta(request: web.Request) -> web.Response:
    body = await _json_body(request)
    return await _profiles_call(request.app[_PROFILES].update_meta(request.match_info["name"], body))


async def get_profile_memory(request: web.Request) -> web.Response:
    return await _profiles_call(request.app[_PROFILES].memory(request.match_info["name"]))


async def put_profile_memory_settings(request: web.Request) -> web.Response:
    body = await _json_body(request)
    return await _profiles_call(request.app[_PROFILES].memory_settings(request.match_info["name"], body))


def _memory_write_handler(op: str):
    async def handler(request: web.Request) -> web.Response:
        body = await _json_body(request)
        return await _profiles_call(request.app[_PROFILES].memory_write(
            request.match_info["name"], request.match_info["target"], op, body))
    return handler


async def put_profile_icon(request: web.Request) -> web.Response:
    body = await _json_body(request)
    return await _profiles_call(request.app[_PROFILES].set_icon(request.match_info["name"], body))


async def put_profile_avatar(request: web.Request) -> web.Response:
    name = request.match_info["name"]
    try:
        validated_name(name, existing=True)
    except ProfileError as exc:
        return web.json_response({"error": exc.error}, status=exc.status)
    try:
        reader = await request.multipart()
        field = await reader.next()
        while field is not None and field.name != "file":
            field = await reader.next()
    except Exception:
        return _bad_request("multipart with a file field is required")
    if field is None:
        return _bad_request("file is required")
    data = bytearray()
    while True:  # stop reading as soon as the file passes the cap
        chunk = await field.read_chunk(64 * 1024)
        if not chunk:
            break
        data += chunk
        if len(data) > AVATAR_MAX_BYTES:
            return _bad_request("file too large")
    return await _profiles_call(request.app[_PROFILES].put_avatar(name, bytes(data)))


async def get_profile_avatar(request: web.Request) -> web.Response:
    try:
        data, etag = await request.app[_PROFILES].avatar(request.match_info["name"])
    except ProfileError as exc:
        return web.json_response({"error": exc.error}, status=exc.status)
    except Exception as exc:
        logger.error("hermes-app: profiles call failed (%s)", type(exc).__name__)
        return web.json_response({"error": "profiles unavailable"}, status=500)
    headers = {"ETag": f'"{etag}"', "Cache-Control": "private, no-cache"}
    offered = {t.strip().removeprefix("W/").strip('"') for t in request.headers.get("If-None-Match", "").split(",")}
    if etag in offered:
        return web.Response(status=304, headers=headers)
    return web.Response(body=data, content_type="image/png", headers=headers)


async def delete_profile_avatar(request: web.Request) -> web.Response:
    return await _profiles_call(request.app[_PROFILES].delete_avatar(request.match_info["name"]))


async def get_profile_soul(request: web.Request) -> web.Response:
    return await _profiles_call(request.app[_PROFILES].soul(request.match_info["name"]))


async def describe_profile(request: web.Request) -> web.Response:
    body = await _body_or_empty(request)
    return await _profiles_call(request.app[_PROFILES].describe(request.match_info["name"], body))


async def put_profile_soul(request: web.Request) -> web.Response:
    body = await _json_body(request)
    return await _profiles_call(request.app[_PROFILES].put_soul(request.match_info["name"], body))


async def patch_profile_config(request: web.Request) -> web.Response:
    body = await _json_body(request)
    return await _profiles_call(request.app[_PROFILES].patch_config(request.match_info["name"], body))


async def get_profile_models(request: web.Request) -> web.Response:
    return await _profiles_call(request.app[_PROFILES].models(request.match_info["name"]))


async def put_profile_app_chat(request: web.Request) -> web.Response:
    body = await _json_body(request)
    return await _profiles_call(request.app[_PROFILES].set_app_chat(request.match_info["name"], body))


async def get_profile_delete_check(request: web.Request) -> web.Response:
    return await _profiles_call(request.app[_PROFILES].delete_check(request.match_info["name"]))


async def delete_profile(request: web.Request) -> web.Response:
    body = await _body_or_empty(request)
    return await _profiles_call(request.app[_PROFILES].delete(
        request.match_info["name"], body, request.app[_ADAPTER].profile_busy_chats(request.match_info["name"])))


async def park_profile(request: web.Request) -> web.Response:
    return await _profiles_call(request.app[_PROFILES].park(
        request.match_info["name"], request.app[_ADAPTER].profile_busy_chats(request.match_info["name"])))


async def unpark_profile(request: web.Request) -> web.Response:
    return await _profiles_call(request.app[_PROFILES].unpark(request.match_info["name"]))


# APNs tokens are 64 hex characters today; leave room for longer ones without accepting junk.
_DEVICE_TOKEN = re.compile(r"^[0-9A-Fa-f]{64,200}$")


def _device_token(value) -> str | None:
    """The token in its stored form (lowercase hex), or None when it is not a plausible APNs token."""
    token = value.strip() if isinstance(value, str) else ""
    return token.lower() if _DEVICE_TOKEN.match(token) else None


async def register_device(request: web.Request) -> web.Response:
    body = await _json_body(request)
    token = _device_token(body.get("token"))
    if token is None:
        return _bad_request("invalid token")
    environment = body.get("environment")
    if environment not in push.ENVIRONMENTS:
        return _bad_request("invalid environment")
    settings = body.get("settings")
    if settings is not None and not isinstance(settings, dict):
        return _bad_request("invalid settings")
    store = request.app[_ADAPTER].store
    store.upsert_device(token, environment, settings or {})
    return web.json_response(next(d for d in store.list_devices() if d["token"] == token))


async def put_device_settings(request: web.Request) -> web.Response:
    token = _device_token(request.match_info["token"])
    if token is None:
        return _bad_request("invalid token")
    body = await _json_body(request)
    store = request.app[_ADAPTER].store
    if not store.update_device_settings(token, body):
        return _not_found()
    return web.json_response(next(d for d in store.list_devices() if d["token"] == token))


async def delete_device(request: web.Request) -> web.Response:
    token = _device_token(request.match_info["token"])
    if token is None:
        return _bad_request("invalid token")
    request.app[_ADAPTER].store.delete_device(token)
    return web.json_response({"ok": True})


async def _no_store(request: web.Request, response: web.StreamResponse) -> None:
    """Every answer carries conversation data or settings the app must not keep in its URL disk cache (messages,
    search hits, attachments, inbox bodies, secret chats): ``Cache-Control: no-store`` unless a route chose its own
    caching (the profile avatar's ETag revalidation)."""
    if "Cache-Control" not in response.headers:
        response.headers["Cache-Control"] = "no-store"


def build_app(adapter, token: str, profiles: ProfilesService | None = None) -> web.Application:
    app = web.Application(middlewares=[_auth_middleware], client_max_size=_CLIENT_MAX_SIZE)
    app[_ADAPTER] = adapter
    app[_TOKEN] = token
    app[_TASKS] = set()
    from .tts import Tts
    app[_TTS] = Tts(adapter.store.attachments_dir.parent / "tts")
    app[_UNDO_LOCK] = asyncio.Lock()
    app[_SOCKETS] = set()
    # One ProfilesService for the profile API and the adapter (pinned conversations validate their settings
    # against the profile's catalog, so a profile's model change must invalidate the same cache).
    if profiles is not None:
        adapter.profiles = profiles
    app[_PROFILES] = adapter.profiles
    app[_TOOLS_MCP] = McpService(adapter.profiles, served=adapter.served_profiles)
    app[_TOOLS_PLUGINS] = PluginsService(adapter.profiles)
    app.on_shutdown.append(_on_shutdown_tasks(app))
    app.on_response_prepare.append(_no_store)
    routes = [
        ("GET", "/health", health),
        ("GET", "/search", search),
        ("GET", "/conversations", list_conversations),
        ("POST", "/conversations", create_conversation),
        ("POST", "/groups", create_group),
        ("GET", "/groups/{chat_id}", get_group),
        ("PATCH", "/groups/{chat_id}", patch_group),
        ("DELETE", "/conversations/secret", delete_secret_conversations),  # before the {chat_id} route
        ("PATCH", "/conversations/{chat_id}", patch_conversation),
        ("DELETE", "/conversations/{chat_id}", delete_conversation),
        ("GET", "/conversations/{chat_id}/messages", list_messages),
        ("POST", "/conversations/{chat_id}/stop", stop_conversation),
        ("POST", "/conversations/{chat_id}/call", post_call),
        ("POST", "/conversations/{chat_id}/handoff", handoff_conversation),
        ("GET", "/conversations/{chat_id}/settings", get_settings),
        ("PUT", "/conversations/{chat_id}/settings", put_settings),
        ("GET", "/models", list_models),
        ("GET", "/inbox", list_inbox),
        ("POST", "/inbox/batch", batch_inbox),
        ("POST", "/inbox/{item_id}/read", read_inbox_item),
        ("POST", "/inbox/{item_id}/unread", unread_inbox_item),
        ("DELETE", "/inbox/{item_id}", delete_inbox_item),
        ("POST", "/inbox/{item_id}/followup", followup_inbox_item),
        ("POST", "/prompts/{prompt_id}/answer", answer_prompt),
        ("POST", "/messages", post_message),
        ("POST", "/attachments", upload_attachment),
        ("GET", "/attachments/{att_id}", get_attachment),
        ("DELETE", "/messages/{message_id}", delete_message),
        ("POST", "/route/undo", undo_route),
        ("GET", "/jobs", list_jobs),
        ("POST", "/jobs", create_job),
        ("GET", "/jobs/targets", job_targets),
        ("POST", "/jobs/schedule-preview", schedule_preview),
        ("GET", "/jobs/{job_id}", get_job),
        ("GET", "/jobs/{job_id}/runs", job_runs),
        ("GET", "/jobs/{job_id}/runs/{run_id}", job_run_detail),
        ("PATCH", "/jobs/{job_id}", update_job_route),
        ("DELETE", "/jobs/{job_id}", delete_job_route),
        ("POST", "/jobs/{job_id}/pause", pause_job),
        ("POST", "/jobs/{job_id}/resume", resume_job),
        ("POST", "/jobs/{job_id}/run", run_job),
        ("GET", "/profiles", list_profiles),
        ("POST", "/profiles", create_profile),
        ("GET", "/profiles/{name}", get_profile),
        ("DELETE", "/profiles/{name}", delete_profile),
        ("PUT", "/profiles/{name}/meta", put_profile_meta),
        ("PUT", "/profiles/{name}/icon", put_profile_icon),
        ("PUT", "/profiles/{name}/avatar", put_profile_avatar),
        ("GET", "/profiles/{name}/avatar", get_profile_avatar),
        ("DELETE", "/profiles/{name}/avatar", delete_profile_avatar),
        ("GET", "/profiles/{name}/soul", get_profile_soul),
        ("PUT", "/profiles/{name}/soul", put_profile_soul),
        ("PATCH", "/profiles/{name}/config", patch_profile_config),
        ("GET", "/profiles/{name}/memory", get_profile_memory),
        ("PUT", "/profiles/{name}/memory/settings", put_profile_memory_settings),
        ("POST", "/profiles/{name}/memory/{target}", _memory_write_handler("add")),
        ("PUT", "/profiles/{name}/memory/{target}", _memory_write_handler("replace")),
        ("POST", "/profiles/{name}/memory/{target}/remove", _memory_write_handler("remove")),
        ("GET", "/profiles/{name}/models", get_profile_models),
        ("PUT", "/profiles/{name}/app-chat", put_profile_app_chat),
        ("POST", "/profiles/{name}/describe", describe_profile),
        ("GET", "/profiles/{name}/delete-check", get_profile_delete_check),
        ("POST", "/profiles/{name}/park", park_profile),
        ("POST", "/profiles/{name}/unpark", unpark_profile),
        ("GET", "/system", system_status),
        ("POST", "/tts", tts_speak),
        ("GET", "/tts/info", tts_info),
        ("GET", "/tts/settings", tts_get_settings),
        ("PUT", "/tts/settings", tts_put_settings),
        ("POST", "/devices", register_device),
        ("PUT", "/devices/{token}/settings", put_device_settings),
        ("DELETE", "/devices/{token}", delete_device),
        ("GET", "/ws", ws_handler),
    ] + _TOOL_ROUTES
    for prefix in ("", _PREFIX):
        for method, path, handler in routes:
            app.router.add_route(method, prefix + path, handler)
    return app


async def start_server(app: web.Application, host: str = "127.0.0.1", port: int = 8643) -> web.AppRunner:
    # No access log: the WS URL may carry ?token= (older clients), which must never reach Hermes' logs.
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    await web.TCPSite(runner, host, port).start()
    return runner
