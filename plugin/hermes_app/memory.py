"""A profile's Hermes built-in memory (USER.md / MEMORY.md) for the app: read it and apply single writes.

Every core call runs inside the profile's home scope on a fresh on-disk ``MemoryStore`` (core
``load_on_disk_store``), so the profile's own config limits and flags apply and core's locking, security scan
and drift guard stay in charge. Synchronous: callers run it on a worker thread. Entry text and paths are never
logged.
"""
import logging
from typing import Optional

from .profiles import ProfileError, _etag, _home_scope, _resolve, validated_name

logger = logging.getLogger(__name__)

TARGETS = ("user", "memory")
OPS = ("add", "replace", "remove")
_DELIMITER_MARK = "§"
_CODES = {
    "over_budget": "over_limit",
    "scan_blocked": "blocked",
    "stale_entry": "changed",
    "ambiguous": "changed",
    "drift": "drift",
    "missing_content": "invalid",
    "missing_old_text": "invalid",
    "invalid_args": "invalid",
    "would_empty": "invalid",
    "no_match": "changed",
    "disabled": "disabled",
}


def memory_supported() -> bool:
    """True when this Hermes core has every memory name the module relies on."""
    try:
        from tools.memory_tool import apply_memory_pending, destructive_ops, load_on_disk_store  # noqa: F401
        from tools.memory_tool_store import ENTRY_DELIMITER, FAILURE_CLASS, _patch_entry  # noqa: F401
        from tools.write_approval import (MEMORY, _pending_path, discard_pending, get_pending,  # noqa: F401
                                          list_pending, pending_count, write_approval_enabled)
    except Exception:
        return False
    return True


def failure_code(result: dict) -> Optional[str]:
    """App error code for a failed core memory call, or None (success or an unmapped failure). Call it right
    after the core call, on the same thread: core records the reason in a context variable."""
    if not isinstance(result, dict) or result.get("success") is not False:
        return None
    from tools.memory_tool_store import FAILURE_CLASS
    return _CODES.get(FAILURE_CLASS.get())


def read_view(name: str) -> dict:
    """Entries, limits and flags of both targets of profile ``name`` (404 unknown profile)."""
    from tools.memory_tool import load_on_disk_store
    from tools.write_approval import MEMORY, pending_count, write_approval_enabled
    path = _resolve(validated_name(name, existing=True))
    with _home_scope(path):
        store = load_on_disk_store()
        targets = {
            target: {"enabled": bool(store.target_enabled(target)), "limit": int(store._char_limit(target)),
                     "chars": int(store._char_count(target)), "entries": list(store._entries_for(target))}
            for target in TARGETS}
        return {"profile": name, "etag": _etag(path), "write_approval": bool(write_approval_enabled(MEMORY)),
                "pending": int(pending_count(MEMORY)), "targets": targets}


def _bad_text(text: Optional[str]) -> bool:
    return (not isinstance(text, str) or not text.strip()
            or any(line.strip() == _DELIMITER_MARK for line in text.splitlines()))


def write_one(name: str, target: str, op: str, *, content: Optional[str], old: Optional[str]) -> tuple[str, str | None]:
    """Apply one add/replace/remove to profile ``name``. ``old`` must equal a whole current entry, so a partial
    match never edits another entry. Returns ``(status, error)``: applied|exists|missing|failed, and for
    ``failed`` one of over_limit|blocked|changed|drift|invalid|disabled (None when core gave no mappable reason)."""
    from tools.memory_tool import load_on_disk_store
    if target not in TARGETS or op not in OPS:
        return "failed", "invalid"
    if op != "remove" and _bad_text(content):
        return "failed", "invalid"
    if op != "add" and (not isinstance(old, str) or not old.strip()):
        return "failed", "invalid"
    path = _resolve(validated_name(name, existing=True))
    with _home_scope(path):
        store = load_on_disk_store()
        if op == "add":
            result = store.add(target, content)
        else:
            if old not in store._entries_for(target):
                return "missing", None
            result = (store.replace(target, old, content, old) if op == "replace"
                      else store.remove(target, old, old))
        if not result.get("success"):
            return "failed", failure_code(result)
    if op == "add" and "already exists" in str(result.get("message", "")):
        return "exists", None
    return "applied", None


SETTING_KEYS = ("memory_enabled", "user_profile_enabled", "write_approval")


def all_profile_names() -> list[str]:
    """Every profile the profiles list shows (default, standalone and parked included)."""
    from .profiles import _core
    return [info.name for info in _core().list_profiles(lazy_skill_count=True)]


def write_many(names: list[str], target: str, op: str, *, content: Optional[str], old: Optional[str]) -> list[dict]:
    """``write_one`` on each profile in order; one profile's exception only marks that profile ``failed``."""
    results = []
    for name in names:
        try:
            status, error = write_one(name, target, op, content=content, old=old)
        except Exception as exc:
            logger.warning("hermes-app: memory write failed (%s)", type(exc).__name__)
            status, error = "failed", None
        results.append({"profile": name, "status": status, "error": error})
    return results


def apply_settings(path, changes: dict) -> None:
    """Write the memory switches into the profile's config.yaml (comment-preserving)."""
    from utils import atomic_roundtrip_yaml_update
    for key, value in changes.items():
        atomic_roundtrip_yaml_update(path / "config.yaml", f"memory.{key}", value)
