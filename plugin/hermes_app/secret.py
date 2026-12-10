"""Secret conversations: the core-session delete wrapper every conversation delete uses, the secret profile name, the
minimal tool list, and the log filter that keeps a secret turn's text out of core's log.

Core is only read and imported, never changed. Every core call sits behind a broad ``except``: a core update that
renames or moves one of these internals must not break the owner's delete, it only makes the result say
``core_deleted: false`` (and logs a warning naming the exception type, never content)."""
import logging
import os
import time
from pathlib import Path
from typing import Callable, Iterable, Optional, Sequence

logger = logging.getLogger(__name__)

PROFILE_ENV = "HERMES_APP_SECRET_PROFILE"
DEFAULT_PROFILE = "secret"
CHAT_NAME = "secret"  # the neutral chat name core sees for a secret conversation (never its first message)
REDACTED = "(시크릿)"
STALE_HOURS = 6  # a secret conversation idle this long is deleted by the sweep
SWEEP_S = 3600.0  # seconds between sweeps (one also runs at start)
PENDING_MAX_DAYS = 7  # a core purge that keeps failing is given up after this long

# The only toolsets / tools a secret turn gets: core's webhook-safe set (no memory, skills, session_search, cronjob,
# delegation, send_message, terminal or file writes). The tool allowlist backs the toolset choice up in pre_tool_call,
# since core may add MCP or plugin toolsets back on its own.
TOOLSETS = ("web", "vision", "clarify")
TOOLS = frozenset({"web_search", "web_extract", "vision_analyze", "clarify"})
BLOCK_TEXT = "시크릿 대화에서는 이 도구를 쓸 수 없음"

# Lease waits: a turn just stopped can still hold its session write guard for a moment.
GUARD_RETRIES = 20
GUARD_WAIT_S = 0.5

_KEEP_ARG_TYPES = (int, float, bool, type(None))  # numbers and flags carry no conversation text


def profile_name(raw: Optional[str]) -> str:
    """The configured secret profile name (``HERMES_APP_SECRET_PROFILE``), ``secret`` when unset or invalid."""
    from .profiles import ProfileError, validated_name
    value = (raw or "").strip()
    if not value or value == "default":
        return DEFAULT_PROFILE
    try:
        return validated_name(value, existing=True)
    except ProfileError:
        logger.warning("hermes-app: invalid %s; using %r", PROFILE_ENV, DEFAULT_PROFILE)
        return DEFAULT_PROFILE


# -- core session delete ---------------------------------------------------------------------------------------------

def _core_api():
    """The core internals the delete uses, imported late, by name (tests swap the whole dict). Raises ImportError
    when a core update moved one."""
    from gateway.session_authorities import authority_for_home
    from gateway.session_ingress_media import native_inputs_root
    from hermes_constants import get_hermes_home, reset_hermes_home_override, set_hermes_home_override
    from persistence import SessionWriteGuarded
    from persistence.conversation.sessions import SessionQuery, SessionWindow
    from session_retention import after_sessions_removed
    return {"authority_for_home": authority_for_home, "after_sessions_removed": after_sessions_removed,
            "native_inputs_root": native_inputs_root, "SessionWriteGuarded": SessionWriteGuarded,
            "SessionQuery": SessionQuery, "SessionWindow": SessionWindow,
            "set_home": set_hermes_home_override, "reset_home": reset_hermes_home_override,
            "get_home": get_hermes_home}


def _store_for(api: dict, runner, home: Path):
    """The persistence handle core keeps for ``home`` (the runner's authority for that profile home), or None."""
    if runner is None:
        return None
    authority = api["authority_for_home"](runner, home)
    return getattr(authority, "persistence", None) if authority is not None else None


class _HomeScope:
    """Core resolves media roots from the current Hermes home: bind ``home`` while a profile's sessions are deleted
    (only when it is not the current home, like core's own on_session_delete dispatch)."""

    def __init__(self, api: dict, home: Path):
        self._api, self._home, self._token = api, home, None

    def __enter__(self):
        if os.path.realpath(self._home) != os.path.realpath(self._api["get_home"]()):
            self._token = self._api["set_home"](str(self._home))
        return self

    def __exit__(self, *exc):
        if self._token is not None:
            self._api["reset_home"](self._token)
        return False


def find_core_sessions(session_keys: Iterable[str], *, runner, home: Path, store=None) -> Optional[list[str]]:
    """Every core session id stored under one of ``session_keys`` in ``home``'s store: each listed row with the ids of
    its lineage (archived, hidden and child rows included; ``delete`` takes each one's compression chain and local
    lineage along). None when the store or core's listing API is unavailable (the caller reports core_deleted false).
    Blocking: run off the loop."""
    try:
        api = _core_api()
        store = store if store is not None else _store_for(api, runner, home)
        if store is None:
            return None
        ids: list[str] = []
        for key in dict.fromkeys(k for k in session_keys if k):
            query = api["SessionQuery"](session_key=key, include_children=True, include_archived=True,
                                        include_hidden=True, include_subagents=True, project_compression_tips=False)
            for entry in store.sessions.list_sessions(query, api["SessionWindow"](limit=None)):
                ids.append(entry.session.session_id)
                ids.extend(entry.lineage_ids or ())
        return list(dict.fromkeys(ids))
    except Exception as exc:
        logger.warning("hermes-app: core sessions could not be listed (%s)", type(exc).__name__)
        return None


def delete_core_sessions(session_ids: Sequence[str], *, runner, home: Path, store=None,
                         sleep: Callable[[float], None] = time.sleep) -> bool:
    """Delete core sessions the way core's own API delete does, plus the routing clean-up that keeps them from coming
    back: ``sessions.delete(sid, refuse_guarded=True, include_compression_chain=True, media_root=...)`` (messages and
    their search index rows go with them: core's FTS triggers), then ``after_sessions_removed`` (on_session_delete
    hook, retired media, ``<id>.json[l]`` / ``request_dump_<id>_*.json`` under ``home/sessions``), then
    ``session_store.remove_by_session_id`` and ``routing.sweep_routing_entries_for_sessions`` for every removed id.
    A session under a live turn lease is retried for a while (``GUARD_RETRIES`` x ``GUARD_WAIT_S``).
    True when every id is gone; False when the core API is missing or changed, or a session stayed guarded.
    Blocking: run off the loop."""
    if not session_ids:
        return True
    try:
        api = _core_api()
        store = store if store is not None else _store_for(api, runner, home)
        if store is None:
            return False
        removed: list[str] = []
        ok = True
        with _HomeScope(api, home):
            media_root = str(api["native_inputs_root"]())
            for sid in session_ids:
                if sid in removed:  # already taken along with an earlier id's lineage or chain
                    continue
                for attempt in range(GUARD_RETRIES):
                    try:
                        removed.extend(store.sessions.delete(sid, refuse_guarded=True, include_compression_chain=True,
                                                             media_root=media_root))
                        break
                    except api["SessionWriteGuarded"]:
                        if attempt == GUARD_RETRIES - 1:
                            logger.warning("hermes-app: a core session stayed under a turn lease; not deleted")
                            ok = False
                        else:
                            sleep(GUARD_WAIT_S)
            removed = list(dict.fromkeys(removed))
            api["after_sessions_removed"](store, store.scope.profile_dir, removed, reason="delete",
                                          primary=session_ids[0], sessions_dir=Path(home) / "sessions")
        gone = list(dict.fromkeys([*removed, *session_ids])) if ok else removed
        session_store = getattr(runner, "session_store", None)
        if session_store is not None:
            for sid in gone:
                session_store.remove_by_session_id(sid)
        if gone:
            store.routing.sweep_routing_entries_for_sessions(gone)
        return ok
    except Exception as exc:
        logger.warning("hermes-app: core session delete failed (%s); only the app's copy was deleted",
                       type(exc).__name__)
        return False


# -- log filter ------------------------------------------------------------------------------------------------------

class SecretLogFilter(logging.Filter):
    """Hides conversation text in log records written during a secret turn. A turn is secret when core's per-turn
    session context names a hermes-app chat for which ``is_secret_chat`` is true. Every formatting argument but a
    number or flag becomes ``(시크릿)`` (the turn preview of agent.turn_context, web search queries, tool error
    previews, ...), and an exception keeps only its type. A message without arguments is kept as written (the
    loggers that print conversation text pass it as an argument). Never drops a record and never raises."""

    def __init__(self, is_secret_chat: Callable[[str], bool], platform: str = "hermes-app"):
        super().__init__()
        self._is_secret_chat, self._platform = is_secret_chat, platform

    def _secret_turn(self) -> bool:
        from gateway.session_context import get_session_env
        if get_session_env("HERMES_SESSION_PLATFORM") != self._platform:
            return False
        chat_id = get_session_env("HERMES_SESSION_CHAT_ID") or ""
        return bool(chat_id) and self._is_secret_chat(chat_id)

    @staticmethod
    def _hide(value):
        return value if isinstance(value, _KEEP_ARG_TYPES) else REDACTED

    def filter(self, record: logging.LogRecord) -> bool:
        try:
            if getattr(record, "_hermes_app_secret_checked", False) or not self._secret_turn():
                return True
            record._hermes_app_secret_checked = True  # several handlers see the same record
            if not isinstance(record.msg, str):  # an object logged as the message: its str() may be anything
                record.msg, record.args = REDACTED, ()
            elif isinstance(record.args, tuple):
                record.args = tuple(self._hide(a) for a in record.args)
            elif isinstance(record.args, dict):
                record.args = {k: self._hide(v) for k, v in record.args.items()}
            if record.args:
                try:  # a hidden argument under a numeric placeholder would break formatting at the handler
                    record.msg % record.args
                except Exception:
                    record.msg, record.args = REDACTED, ()
            if record.exc_info:
                exc = record.exc_info[1]
                record.exc_info, record.exc_text = None, f"{type(exc).__name__}: {REDACTED}"
        except Exception:
            pass
        return True


def _handlers() -> list:
    """Every handler on the root logger and on any logger that has its own, at this moment."""
    loggers = [logging.getLogger(), *(lg for lg in list(logging.root.manager.loggerDict.values())
                                      if isinstance(lg, logging.Logger))]
    return [h for lg in loggers for h in list(lg.handlers)]


def attach_log_filter(log_filter: logging.Filter) -> None:
    """Put the filter on the handlers, not on loggers: a logger's own filter never sees records propagated from its
    children, while a handler filter sees every record that reaches it. Core's root handler is a queue handler whose
    filter runs on the logging thread (where core's session context is still set) before the file handlers format the
    record on the queue's thread. Idempotent; called again by the hourly sweep for handlers added later."""
    for handler in _handlers():
        if log_filter not in handler.filters:
            handler.addFilter(log_filter)


def detach_log_filter(log_filter: logging.Filter) -> None:
    for handler in _handlers():
        handler.removeFilter(log_filter)


def effective_config(profile_dir: Path) -> dict:
    """The configuration core applies for the profile: core's ``load_config()`` (DEFAULT_CONFIG + the profile's
    config.yaml + the managed overlay, ``${VAR}`` expanded) read with the profile's home bound, as core binds it for
    that profile's turns. Blocking."""
    from hermes_cli.config import load_config
    from hermes_constants import get_hermes_home, reset_hermes_home_override, set_hermes_home_override
    token = None
    if os.path.realpath(profile_dir) != os.path.realpath(get_hermes_home()):
        token = set_hermes_home_override(str(profile_dir))
    try:
        return load_config()
    finally:
        if token is not None:
            reset_hermes_home_override(token)


def unsafe_reasons(profile_dir: Path) -> list[str]:
    """Why the secret profile would keep something: ``memory_provider`` (an external memory provider is set),
    ``builtin_memory`` (memory or the user profile is on), ``background_review`` (the after-turn review fork is on).
    Judged on the values core applies (``effective_config``) with core's own truthiness, defaulting the way core does
    (on unless turned off). A value still written as ``${...}`` (an unexpanded reference) counts as on, and a config
    that cannot be read is unsafe (``unreadable``)."""
    try:
        from utils.env import is_truthy_value
        cfg = effective_config(Path(profile_dir))
    except Exception as exc:
        logger.warning("hermes-app: secret profile settings unreadable (%s)", type(exc).__name__)
        return ["unreadable"]
    section = lambda value: value if isinstance(value, dict) else {}  # noqa: E731
    unresolved = lambda value: isinstance(value, str) and value.strip().startswith("${")  # noqa: E731
    on = lambda value: unresolved(value) or is_truthy_value(value, default=True)  # noqa: E731
    memory = section(cfg.get("memory"))
    reasons = []
    if str(memory.get("provider") or "").strip():
        reasons.append("memory_provider")
    if on(memory.get("memory_enabled")) or on(memory.get("user_profile_enabled")):
        reasons.append("builtin_memory")
    if on(section(section(cfg.get("auxiliary")).get("background_review")).get("enabled")):
        reasons.append("background_review")
    return reasons


def remove_cached_files(paths: Iterable[str], cache_dirs: Iterable[Path]) -> int:
    """Unlink the given files that lie inside one of ``cache_dirs`` (core's image / document caches, where the plugin
    put a copy of each upload for core); anything else is left alone. Returns how many were removed."""
    roots = [Path(d).resolve() for d in cache_dirs]
    removed = 0
    for raw in paths:
        try:
            path = Path(raw).resolve()
            if any(path.is_relative_to(root) and path != root for root in roots) and path.is_file():
                path.unlink()
                removed += 1
        except OSError:
            pass
    return removed


def core_cache_dirs() -> list[Path]:
    from gateway.platforms.base import get_document_cache_dir, get_image_cache_dir
    return [get_image_cache_dir(), get_document_cache_dir()]
