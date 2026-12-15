"""Agent plugins of a profile for the app: list, enable/disable, required keys, remove, and install from the
official catalog through core ``hermes_cli.plugins_cmd`` (the same dashboard helpers the core dashboard calls).

Every core call goes through ``CorePlugins`` (swapped for a fake in tests) and runs off the event loop inside
the profile's runtime scope. ``.env`` writes nest ``ProfilesService._write_lock`` -> ``profiles._runtime_scope``
-> ``CONFIG_MUTATION_LOCK`` like the MCP service. Enable and remove take the app write lock and the scope but not
``CONFIG_MUTATION_LOCK``, as the core dashboard does: core activation reloads plugins, nudges the gateway over its
control socket and waits for MCP connects (tens of seconds), and the process-wide config lock must not stall
every other config write for that long. An install can take minutes (clone, scan, dependencies), so it holds
the locks only while the keys go to ``.env``; the install itself runs in a fresh scope (it sees the new keys)
with only a per-profile ``busy`` marker.

Core ``get_plugin_manager()`` also re-points the legacy ``hermes_cli.plugins._plugin_manager`` slot at the
manager of the home it ran under. That slot is not a lookup path: every runtime caller goes through
``get_plugin_manager()``, keyed by the active home, and the gateway itself switches the slot on every
served-profile call, so a call from a profile scope here never hands another profile's manager to the gateway.

Secrets (env values) go to the profile's ``.env`` and never come back: responses carry env names and ``set``;
error details from core are redacted and stripped of home paths; logs carry the exception type only.

Inside the gateway, ``dashboard_set_agent_plugin_enabled`` / ``dashboard_install_plugin`` load the plugin in
this process and then ask the gateway (this same process) over its control socket to reload plugins too: two
forced discovery passes for one change. Both are idempotent; the answer's ``activation`` is used as is.
"""
import asyncio
import contextlib
import logging
import re
from pathlib import Path
from typing import Callable, Optional

from .profiles import ProfileError, ProfilesService, _resolve, _runtime_scope, validated_name
from .tool_mcp import ENV_KEY_RE, ENV_MAX, ENV_VALUE_MAX, ToolError, _redact_text

logger = logging.getLogger(__name__)

PROTECTED = frozenset({"hermes-app"})
CATALOG_NAME_RE = re.compile(r"[a-z0-9_-]{1,64}")
KEY_MAX = 256
QUERY_MAX = 200
LIMIT_MAX = 100
DETAIL_MAX = 300
_STATUS = {"enabled": "enabled", "disabled": "disabled", "not enabled": "not_enabled"}
_USER_SOURCES = ("user", "git")  # core labels a user install with a .git dir "git"


def _invalid(field: str) -> ToolError:
    return ToolError(400, "invalid", field=field)


def _str_list(value) -> list[str]:
    return [str(v) for v in value] if isinstance(value, (list, tuple)) else []


def _nonempty(value) -> bool:
    return isinstance(value, dict) and any(bool(v) for v in value.values())


def activation_of(result: dict) -> Optional[str]:
    """When a change takes effect: ``now`` | ``partial`` | ``next_chat`` | ``restart``; None when unchanged or
    when an install left the plugin off (``enabled: False``, e.g. a ``plugins.disabled`` entry kept)."""
    if result.get("unchanged") or result.get("enabled") is False:
        return None
    if result.get("restart_required"):
        return "restart"
    activation = result.get("activation") if isinstance(result.get("activation"), dict) else {}
    deferred = activation.get("deferred") if isinstance(activation.get("deferred"), dict) else {}
    waits = bool(deferred.get("tools") or deferred.get("prompt"))
    live = _nonempty(activation.get("activated_now")) or _nonempty(activation.get("live_now"))
    if waits:
        return "partial" if live else "next_chat"
    return "now"


def _capabilities(entry: dict) -> dict:
    caps = entry.get("capabilities")
    return caps if isinstance(caps, dict) else {}


def expected_activation(entry: dict) -> str:
    """What a catalog entry's install will need: middleware -> ``restart``, tools -> ``next_chat``, else ``now``."""
    caps = _capabilities(entry)
    if caps.get("provides_middleware"):
        return "restart"
    if caps.get("provides_tools"):
        return "next_chat"
    return "now"


def _scrub(text, paths: list[tuple[str, str]], secrets=()) -> str:
    """Redacted (and every value in ``secrets`` masked), home paths replaced by their labels (longest first),
    clipped: safe to show the app."""
    text = str(text or "")
    for secret in sorted((s for s in secrets if s), key=len, reverse=True):
        text = text.replace(secret, "***")
    text = _redact_text(text)
    for path, label in sorted((pl for pl in paths if pl[0]), key=lambda pl: len(pl[0]), reverse=True):
        text = text.replace(path, label)
    return text[:DETAIL_MAX]


def _home_paths(profile_dir: Path) -> list[tuple[str, str]]:
    """``(path, label)`` for paths a core message may carry: Hermes homes as ``…``, the user's home as ``~``.
    Call inside the profile scope."""
    hermes: list[Path] = [profile_dir]
    with contextlib.suppress(Exception):
        from hermes_constants import get_default_hermes_root, get_hermes_home
        hermes += [Path(get_hermes_home()), Path(get_default_hermes_root())]
    out: list[tuple[str, str]] = []
    for p, label in [(p, "…") for p in hermes] + [(Path.home(), "~")]:
        out += [(str(p), label), (str(p.resolve()), label)]
    return out


def _label(key) -> str:
    return key if isinstance(key, str) and re.fullmatch(r"[A-Za-z0-9_./-]{1,128}", key) else "-"


@contextlib.contextmanager
def _guard(op: str, key: Optional[str]):
    """API errors pass; any other exception from core is a 500 whose log names the exception type only."""
    try:
        yield
    except (ToolError, ProfileError):
        raise
    except Exception as exc:
        logger.warning("hermes-app: plugin %s failed for %s (%s)", op, _label(key), type(exc).__name__)
        raise ToolError(500, "tools unavailable") from None


# -- core adapter -------------------------------------------------------------------------------------------------

class CorePlugins:
    """Thin seam over core plugin internals. Every method blocks; the caller holds the profile scope (and, for
    writes, the locks)."""

    def discover(self) -> list[tuple]:
        """``(name, version, description, source, dir_path, key)``; source is bundled|user|git|entrypoint."""
        from hermes_cli.plugins_cmd import _discover_all_plugins
        return list(_discover_all_plugins())

    def status(self, name: str, key: str, source: str, dir_path) -> str:
        """Core ``enabled`` | ``disabled`` | ``not enabled`` from this profile's ``plugins.enabled/disabled``."""
        from hermes_cli.plugins_cmd import (
            _category_active_names, _get_disabled_set, _get_enabled_set, _plugin_status)
        return _plugin_status(name, _get_enabled_set(), _get_disabled_set(), key, source=source,
                              dir_path=dir_path, active=_category_active_names())

    def manifest(self, dir_path) -> dict:
        from hermes_cli.plugins_cmd import _read_manifest
        try:
            path = Path(str(dir_path))
            if not path.is_dir():  # an entry point's slot holds ``module:attr``
                return {}
        except (OSError, ValueError):
            return {}
        manifest = _read_manifest(path)
        return manifest if isinstance(manifest, dict) else {}

    def env_specs(self, manifest: dict) -> list[dict]:
        """``requires_env`` normalized as core ``_missing_env_specs`` does, each with ``set`` (truthiness only)."""
        specs = [{"name": e} if isinstance(e, str) else dict(e) for e in manifest.get("requires_env") or []
                 if isinstance(e, str) or (isinstance(e, dict) and e.get("name"))]
        return [{**s, "set": self.env_is_set(str(s["name"]))} for s in specs]

    def env_is_set(self, name: str) -> bool:
        from hermes_cli.config import get_env_value
        return bool(get_env_value(name))

    def catalog_record(self, dir_path) -> Optional[dict]:
        from hermes_cli.plugins_cmd_catalog import catalog_install_record
        try:
            if not Path(str(dir_path)).is_dir():
                return None
        except (OSError, ValueError):
            return None
        record = catalog_install_record(dir_path)
        return record if isinstance(record, dict) else None

    def set_enabled(self, key: str, enabled: bool) -> dict:
        from hermes_cli.plugins_cmd import dashboard_set_agent_plugin_enabled
        return dashboard_set_agent_plugin_enabled(key, enabled=enabled)

    def remove(self, name: str) -> dict:
        from hermes_cli.plugins_cmd_remove import dashboard_remove_user_plugin
        return dashboard_remove_user_plugin(name)

    def install(self, catalog_name: str) -> dict:
        from hermes_cli.plugins_cmd_install import dashboard_install_plugin
        return dashboard_install_plugin("", catalog_name=catalog_name, force=False, enable=True)

    def catalog(self) -> list[dict]:
        """Live (or cached, else in-tree) catalog entries as ``PluginCatalogEntry.to_dict()``."""
        from hermes_cli.plugin_catalog import load_catalog_live
        return [e.to_dict() for e in load_catalog_live()]

    def save_env(self, key: str, value: str) -> None:
        from hermes_cli.config import require_env_writable, save_env_value
        try:
            require_env_writable(key, "set")
        except ValueError:
            raise PermissionError("env write refused") from None
        save_env_value(key, value)


# -- service ------------------------------------------------------------------------------------------------------

class PluginsService:
    """The plugin API of a profile. ``core`` is swappable in tests."""

    def __init__(self, profiles: ProfilesService, core: Optional[CorePlugins] = None):
        self._profiles = profiles
        self._core = core if core is not None else CorePlugins()
        self._installing: set[str] = set()  # profiles with an install running

    # -- plumbing -------------------------------------------------------------------------------------------------

    def _locked(self, name: str, key: Optional[str], op: str, fn: Callable[[Path], object], *,
                config_lock: bool = True):
        """App write lock -> profile scope (-> ``CONFIG_MUTATION_LOCK`` when ``config_lock``)."""
        def run():
            with self._profiles._write_lock:
                path = _resolve(name)
                with _guard(op, key):
                    from hermes_cli.config_backend import CONFIG_MUTATION_LOCK
                    with _runtime_scope(path), (CONFIG_MUTATION_LOCK if config_lock else contextlib.nullcontext()):
                        return fn(path)
        return run

    def _scoped(self, name: str, key: Optional[str], op: str, fn: Callable[[Path], object]):
        def run():
            path = _resolve(name)
            with _guard(op, key), _runtime_scope(path):
                return fn(path)
        return run

    @staticmethod
    def _key(body) -> str:
        if not isinstance(body, dict):
            raise _invalid("body")
        key = body.get("key")
        if not isinstance(key, str) or not key.strip() or len(key) > KEY_MAX or "\x00" in key:
            raise _invalid("key")
        return key.strip()

    @staticmethod
    def _protected(row: tuple) -> bool:
        name, key = row[0], row[5]
        return bool({name, key, str(key).rsplit("/", 1)[-1]} & PROTECTED)

    def _find(self, key: str) -> tuple:
        """The discovered plugin for ``key`` (its canonical key, else its manifest name); 404 otherwise."""
        rows = self._core.discover()
        row = next((r for r in rows if r[5] == key), None) or next((r for r in rows if r[0] == key), None)
        if row is None:
            raise ToolError(404, "not found")
        return row

    def _item(self, row: tuple) -> dict:
        """PluginItem; caller holds the profile scope."""
        name, version, description, source, dir_path, key = row
        core = self._core
        protected = self._protected(row)
        if source in _USER_SOURCES:
            source_out = "catalog" if core.catalog_record(dir_path) else "user"
        elif source in ("bundled", "entrypoint"):
            source_out = source
        else:
            source_out = "user"
        env = [{"name": str(s.get("name") or ""), "description": str(s.get("description") or ""),
                "url": str(s.get("url") or ""), "set": bool(s.get("set"))}
               for s in core.env_specs(core.manifest(dir_path))]
        status = _STATUS.get(core.status(name, key, source, dir_path), "not_enabled")
        return {"key": str(key), "name": str(name), "version": str(version or ""),
                "description": str(description or ""), "source": source_out, "status": status,
                "protected": protected, "removable": source in _USER_SOURCES and not protected, "env": env}

    async def _plugin(self, name: str, key: str) -> Optional[dict]:
        def read(_path):
            rows = self._core.discover()
            row = next((r for r in rows if r[5] == key), None) or next((r for r in rows if r[0] == key), None)
            return self._item(row) if row is not None else None
        return await asyncio.to_thread(self._scoped(name, key, "detail", read))

    # -- reads ----------------------------------------------------------------------------------------------------

    async def list(self, name) -> dict:
        validated_name(name, existing=True)

        def read(_path):
            rows = [self._item(r) for r in self._core.discover()]
            rows.sort(key=lambda r: (r["status"] != "enabled", r["name"].lower(), r["key"]))
            return {"plugins": rows}

        return await asyncio.to_thread(self._scoped(name, None, "list", read))

    async def catalog(self, name, q: str, limit: int) -> dict:
        validated_name(name, existing=True)
        if isinstance(limit, bool) or not isinstance(limit, int) or not 1 <= limit <= LIMIT_MAX:
            raise _invalid("limit")
        if not isinstance(q, str) or len(q) > QUERY_MAX:
            raise _invalid("q")
        needle = q.strip().lower()
        core = self._core

        def read(_path):
            try:
                entries = [e for e in core.catalog() if isinstance(e, dict) and e.get("name")]
            except Exception as exc:
                logger.warning("hermes-app: plugin catalog unavailable (%s)", type(exc).__name__)
                raise ToolError(502, "catalog_unavailable") from None
            installed = set()
            for row in core.discover():
                installed |= {str(row[0]), str(row[5])}
                if row[3] in _USER_SOURCES:
                    record = core.catalog_record(row[4])
                    if record and record.get("catalog_name"):  # core ``read_catalog_sidecar`` shape
                        installed.add(str(record["catalog_name"]))
            hits = [e for e in entries if not needle or any(
                needle in str(e.get(f) or "").lower() for f in ("name", "title", "description"))]
            out = []
            for e in hits[:limit]:
                requires = _str_list(_capabilities(e).get("requires_env"))
                out.append({"name": str(e["name"]), "title": str(e.get("title") or e["name"]),
                            "description": str(e.get("description") or ""), "version": str(e.get("version") or ""),
                            "tier": str(e.get("tier") or ""), "installed": str(e["name"]) in installed,
                            "requires_env": requires, "missing_env": [n for n in requires if not core.env_is_set(n)],
                            "expected_activation": expected_activation(e)})
            return {"total": len(entries), "entries": out}

        return await asyncio.to_thread(self._scoped(name, None, "catalog", read))

    # -- writes ---------------------------------------------------------------------------------------------------

    async def set_enabled(self, name, body) -> dict:
        validated_name(name, existing=True)
        key = self._key(body)
        enabled = body.get("enabled")
        if not isinstance(enabled, bool):
            raise _invalid("enabled")

        def write(path):
            row = self._find(key)
            if self._protected(row):
                raise ToolError(409, "protected")
            result = self._core.set_enabled(row[5], enabled)
            result = result if isinstance(result, dict) else {"ok": False}
            if not result.get("ok"):
                raise ToolError(422, "refused", detail=_scrub(result.get("error") or "", _home_paths(path)))
            return row[5], result

        canonical, result = await asyncio.to_thread(self._locked(name, key, "enable", write, config_lock=False))
        canonical = str(result.get("name") or canonical)
        return {"plugin": await self._plugin(name, canonical), "activation": activation_of(result),
                "unchanged": bool(result.get("unchanged"))}

    @staticmethod
    def _env_values(values, allowed: set[str], field: str) -> dict:
        """``{NAME: value}`` limited to ``allowed`` names; each value non-empty, single line, bounded."""
        if not isinstance(values, dict) or len(values) > ENV_MAX:
            raise _invalid(field)
        for k, v in values.items():
            if not isinstance(k, str) or not ENV_KEY_RE.fullmatch(k) or k not in allowed:
                raise _invalid(field)
            if not isinstance(v, str) or not v.strip() or len(v) > ENV_VALUE_MAX or any(c in v for c in "\x00\r\n"):
                raise _invalid(field)
        return {k: v.strip() for k, v in values.items()}

    def _save_values(self, values: dict) -> None:
        for k, v in values.items():
            try:
                self._core.save_env(k, v)
            except PermissionError:
                raise ToolError(409, "managed") from None

    async def save_env(self, name, body) -> dict:
        validated_name(name, existing=True)
        key = self._key(body)
        values = body.get("values")
        if not isinstance(values, dict) or not values:
            raise _invalid("values")

        def write(_path):
            row = self._find(key)
            if self._protected(row):  # its key is the app's own login token
                raise ToolError(409, "protected")
            allowed = {str(s.get("name")) for s in self._core.env_specs(self._core.manifest(row[4]))}
            self._save_values(self._env_values(values, allowed, "values"))
            return row[5]

        canonical = await asyncio.to_thread(self._locked(name, key, "env", write))
        return {"plugin": await self._plugin(name, canonical)}  # fresh scope: sees the new values

    async def remove(self, name, body) -> dict:
        validated_name(name, existing=True)
        key = self._key(body)

        def write(path):
            row = self._find(key)
            if self._protected(row) or row[3] not in _USER_SOURCES:
                raise ToolError(409, "protected")
            result = self._core.remove(row[5])
            result = result if isinstance(result, dict) else {"ok": False}
            if not result.get("ok"):
                raise ToolError(422, "refused", detail=_scrub(result.get("error") or "", _home_paths(path)))

        await asyncio.to_thread(self._locked(name, key, "remove", write, config_lock=False))
        return {"removed": True, "activation": "restart"}

    async def install(self, name, body) -> dict:
        validated_name(name, existing=True)
        if not isinstance(body, dict):
            raise _invalid("body")
        catalog_name = body.get("catalog_name")
        if not isinstance(catalog_name, str) or not CATALOG_NAME_RE.fullmatch(catalog_name):
            raise _invalid("catalog_name")
        env = body.get("env")
        if env is None:
            env = {}
        if not isinstance(env, dict):
            raise _invalid("env")
        if name in self._installing:
            raise ToolError(409, "busy")
        self._installing.add(name)
        core = self._core
        try:
            def lookup(_path):
                try:
                    entries = core.catalog()
                except Exception as exc:
                    logger.warning("hermes-app: plugin catalog unavailable (%s)", type(exc).__name__)
                    raise ToolError(502, "catalog_unavailable") from None
                entry = next((e for e in entries if isinstance(e, dict) and e.get("name") == catalog_name), None)
                if entry is None:
                    raise ToolError(404, "not found")
                return entry

            entry = await asyncio.to_thread(self._scoped(name, catalog_name, "catalog", lookup))
            values = self._env_values(env, set(_str_list(_capabilities(entry).get("requires_env"))), "env")
            if values:
                await asyncio.to_thread(self._locked(name, catalog_name, "env", lambda _p: self._save_values(values)))

            def run(path):  # fresh scope: the install sees the keys just saved
                result = core.install(catalog_name)
                result = result if isinstance(result, dict) else {"ok": False}
                detail = _scrub(result.get("error") or "", _home_paths(path), secrets=list(values.values()))
                if result.get("ok"):
                    return result, None
                # Core placed the files but refused the enable (``plugin_name`` + ``enabled: False``): the plugin is
                # installed and off, and a second install would only hit "already installed".
                if result.get("plugin_name") and result.get("enabled") is False:
                    return result, detail
                raise ToolError(422, "install_failed", detail=detail)

            result, refused = await asyncio.to_thread(self._scoped(name, catalog_name, "install", run))
        finally:
            self._installing.discard(name)
        plugin_name = str(result.get("plugin_name") or catalog_name)
        out = {"plugin": await self._plugin(name, plugin_name), "activation": activation_of(result),
               "missing_env": _str_list(result.get("missing_env"))}
        if refused is not None:
            out["enable_refused"] = refused
        return out
