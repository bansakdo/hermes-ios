"""Hermes profiles for the app: list, inspect, edit, create, park and delete through core ``hermes_cli.profiles``.

Mirrors the core dashboard router (``hermes_cli/web_routers/profiles.py``) for call order and error mapping.
Never reads or returns secret values: ``.env`` and ``auth.json`` are only ever seen by core helpers that
return platform names, and config.yaml is read raw (no ``${VAR}`` expansion). Every method that touches the
filesystem, a core helper or the host control socket runs off the event loop.
"""
import asyncio
import contextlib
import contextvars
import functools
import hashlib
import json
import io
import logging
import os
import re
import shutil
import threading
from pathlib import Path
from typing import Callable, Optional

from hermes_constants import PROFILE_ID_RE

from .llm_scope import default_profile_scope_sync
from .models import ModelCatalog, load_core_catalog
from .router import PROFILE_CARD_CHARS

logger = logging.getLogger(__name__)

SOUL_MAX_BYTES = 64 * 1024
DISPLAY_NAME_MAX = 64  # core set_profile_display_name's limit
DESCRIPTION_MAX = 1000
CONFIG_FIELDS = ("model", "provider", "reasoning_effort")
_ETAG_FILES = ("config.yaml", "profile.yaml", "SOUL.md")
_MEMORY_FILES = ("memories/MEMORY.md", "memories/USER.md")
_STATE_DB_FILES = ("state.db", "state.db-wal", "state.db-shm")
_APP_PLATFORM = "hermes-app"
_KEEP = object()  # patch_config: leave agent.reasoning_effort as it is
DESCRIBE_TIMEOUT = 60  # seconds: core profile_describer's own LLM ceiling (D7)


class ProfileError(Exception):
    """An API-level failure: HTTP status, short error code, and optional extra response fields."""

    def __init__(self, status: int, error: str, **extra):
        super().__init__(error)
        self.status, self.error, self.extra = status, error, extra


def _core():
    from hermes_cli import profiles  # resolved per call so tests can swap core functions
    return profiles


def _str_field(body: dict, key: str, limit: int, *, required: bool = False) -> Optional[str]:
    if key not in body or body[key] is None:
        if required:
            raise ProfileError(400, f"{key} is required")
        return None
    value = body[key]
    if not isinstance(value, str):
        raise ProfileError(400, f"{key} must be a string")
    value = value.strip()
    if len(value) > limit:
        raise ProfileError(400, f"{key} must be at most {limit} characters")
    return value


def _etag_field(body: dict) -> str:
    etag = body.get("etag")
    if not isinstance(etag, str) or not etag:
        raise ProfileError(400, "etag is required")
    return etag


def validated_name(name, *, existing: bool = False) -> str:
    """Strict core profile id (lowercase slug or ``default``), checked as given: core's ``$`` also matches before a
    trailing newline and core normalizes (strips) names later, so a padded name would pass here yet address
    another profile there. ``existing`` skips core's reserved-name check, for profiles that may predate the
    reserved list (core keeps resolving them); new names (create) always get the full check."""
    if not isinstance(name, str) or name != name.strip():
        raise ProfileError(400, "invalid profile name")
    if name != "default" and not re.fullmatch(PROFILE_ID_RE.pattern, name):
        raise ProfileError(400, "invalid profile name")
    if not existing:
        try:
            _core().validate_profile_name(name)
        except ValueError:
            raise ProfileError(400, "invalid profile name")
    return name


def _resolve(name) -> Path:
    """Directory of an existing profile (400 invalid name, 404 missing); same order as the dashboard's
    ``_resolve_profile_dir``."""
    core = _core()
    validated_name(name, existing=True)
    if not core.profile_exists(name):
        raise ProfileError(404, "not found")
    return core.get_profile_dir(name)


def _size(path: Path) -> int:
    try:
        return path.stat().st_size if path.is_file() else 0
    except OSError:
        return 0


def _etag(profile_dir: Path) -> str:
    """Content signature of the three files the app edits; any change to one of them changes it."""
    digest = hashlib.sha256()
    for rel in _ETAG_FILES:
        digest.update(rel.encode() + b"\0")
        try:
            digest.update(hashlib.sha256((profile_dir / rel).read_bytes()).digest())
        except FileNotFoundError:
            digest.update(b"-")
    return digest.hexdigest()[:32]


def _raw_config(profile_dir: Path) -> dict:
    from hermes_cli.config import read_user_config_raw
    return read_user_config_raw(profile_dir / "config.yaml")


def _model_of(raw: dict) -> tuple[Optional[str], Optional[str]]:
    model = raw.get("model")
    if isinstance(model, str):
        return model or None, None
    if isinstance(model, dict):
        return model.get("default") or model.get("model"), model.get("provider")
    return None, None


def _reasoning_of(raw: dict) -> Optional[str]:
    agent = raw.get("agent")
    value = agent.get("reasoning_effort") if isinstance(agent, dict) else None
    return value if isinstance(value, str) and value else None


def _cron_count(profile_dir: Path) -> int:
    try:
        data = json.loads((profile_dir / "cron" / "jobs.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return 0
    jobs = data.get("jobs") if isinstance(data, dict) else data
    return len(jobs) if isinstance(jobs, list) else 0


def _routed_channels(name: str) -> int:
    """Entries of the default profile's ``gateway.profile_routes`` that target ``name`` (as the profile or the
    bot owner). Core delete leaves them behind, and the channel then drops messages as "not served"."""
    core = _core()
    raw = _raw_config(core.get_profile_dir("default"))
    # Same lookup as the gateway (gateway/config_loader.py ``_bridge_lookup`` mode "none"): a top-level
    # ``profile_routes`` wins, ``gateway.profile_routes`` is the fallback.
    routes = raw.get("profile_routes")
    if routes is None and isinstance(raw.get("gateway"), dict):
        routes = raw["gateway"].get("profile_routes")
    count = 0
    for entry in routes if isinstance(routes, list) else []:
        if not isinstance(entry, dict):
            continue
        for key in ("profile", "bot_profile"):
            value = entry.get(key)
            try:
                if isinstance(value, str) and value.strip() and core.normalize_profile_name(value) == name:
                    count += 1
                    break
            except ValueError:
                continue
    return count


@contextlib.contextmanager
def _home_scope(profile_dir: Path):
    from hermes_constants import reset_hermes_home_override, set_hermes_home_override
    token = set_hermes_home_override(str(profile_dir))
    try:
        yield
    finally:
        reset_hermes_home_override(token)


@contextlib.contextmanager
def _runtime_scope(profile_dir: Path):
    """Config home plus the profile's own credential scope, as the multiplexer scopes a turn (gateway/run.py
    ``_profile_runtime_scope``): provider detection must see that profile's keys, never the host's. Context
    variables only, so it must be entered on the worker thread that does the reading."""
    from agent.secret_scope import build_profile_secret_scope, reset_secret_scope, set_secret_scope
    from hermes_cli.env_loader import hydrate_profile_secret_sources
    with _home_scope(profile_dir):
        hydrate_profile_secret_sources(profile_dir)
        token = set_secret_scope(build_profile_secret_scope(profile_dir), profile_home=str(profile_dir))
        try:
            yield
        finally:
            reset_secret_scope(token)


def _select_model(profile_dir: Path, provider: str, model: str):
    """Resolve a main-model pick like the dashboard's ``_write_profile_model`` /
    ``_validated_main_model_selection``: core ``switch_model`` (alias, credential and catalog validation) seeded
    with the profile's configured route, inside the profile's runtime scope. Blocking."""
    from hermes_cli import model_switch
    from hermes_cli.config import get_compatible_custom_providers, load_config
    with _runtime_scope(profile_dir):
        cfg = load_config()
        model_cfg = cfg.get("model") if isinstance(cfg.get("model"), dict) else {}
        bare_custom = provider.strip().lower() in {"custom", "local"}
        result = model_switch.switch_model(
            raw_input=model, explicit_provider=provider, is_global=True,
            current_provider=str(model_cfg.get("provider") or ""), current_model=str(model_cfg.get("default") or ""),
            current_base_url="" if bare_custom else str(model_cfg.get("base_url") or ""), current_api_key="",
            user_providers=cfg.get("providers") if isinstance(cfg.get("providers"), dict) else {},
            custom_providers=get_compatible_custom_providers(cfg))
    if not result.success:
        raise ProfileError(400, "model switch rejected")  # core's message is not passed on: it can name endpoints
    return result


def _host_done(answer, key: str, name: str) -> bool:
    """Was the host's control-socket answer a success, idempotently? Core's ``ack_confirmed`` plus the host's
    no-op refusals (gateway/run_profile_reconcile.py ``_profile_lifecycle_verb``): unserving a profile it does
    not serve and serving one it already serves both leave exactly the state that was asked for."""
    try:
        from hermes_cli.gateway_profile_lifecycle import ack_confirmed  # core >= 0.23.4
    except ImportError:
        from hermes_cli.gateway_profile_lifecycle import _confirmed as ack_confirmed
    if ack_confirmed(answer, key, name):
        return True
    noop = {"unserved": f"profile '{name}' is not served", "served": f"profile '{name}' is already served"}[key]
    return isinstance(answer, dict) and answer.get("error") == noop


def _host_serve(host: Path, name: str):
    """The host's ``serve-profile`` answer. Core >= 1.0 ``serve_profile_hot`` follows a ``pending`` answer (the
    verbs answer within 5 s and keep working after that) to the operation's own outcome; an older core has no
    such helper, so the control socket is asked once, as before."""
    try:
        from hermes_cli.gateway_profile_lifecycle import serve_profile_hot
    except ImportError:
        from gateway.control_socket import request_serve_profile_hot
        return request_serve_profile_hot(host, name)
    return serve_profile_hot(host, name)


def _host_unserve(host: Path, name: str):
    """The host's ``unserve-profile`` answer, a ``pending`` one followed to its outcome on core >= 1.0
    (``unserve_profile``); asked once on an older core."""
    try:
        from hermes_cli.gateway_profile_lifecycle import unserve_profile
    except ImportError:
        from gateway.control_socket import request_unserve_profile
        return request_unserve_profile(host, name)
    return unserve_profile(host, name)


LIVE_ERROR = "conversations running"  # 409 error code: the app shows 진행 중인 대화 있음


def _live_turns(name: str, host: Path) -> int:
    """Turns of the profile that unserving it would cut, as core's ``hermes -p <name> gateway stop|restart`` counts
    them (``refuse_while_sessions_live`` -> ``live_work(host, profile)``: the host's control-socket ``active-work``
    verb scoped to the profile: every chat turn in its session namespace, app and other platforms alike, plus its
    managed turns and cron runs). No answer (old core, no socket) counts as idle, the same as core's proceed.
    Blocking: runs on a worker thread, never the gateway loop (the verb hops onto that loop)."""
    try:
        from hermes_cli.gateway_lifecycle_guards import live_work  # core >= 0.23.4
        work = live_work(host, name)
    except Exception as exc:
        logger.warning("hermes-app: live-work check failed (%s)", type(exc).__name__)
        return 0
    if not isinstance(work, dict):
        return 0
    units = [u for u in work.get("active_work") or [] if isinstance(u, dict)]
    try:
        return max(len(units), int(work.get("active_agents") or 0))
    except (TypeError, ValueError):
        return len(units)


def _refuse_if_live(name: str, app_busy: int = 0) -> None:
    """409 ``conversations running`` while the profile has work an unserve would cut. ``app_busy``: app
    conversations the adapter holds for the profile (answering, hand-off in flight or queued; group lanes
    included), which core cannot see before the turn reaches it."""
    live = app_busy + _live_turns(name, _core().get_profile_dir("default"))
    if live:
        raise ProfileError(409, LIVE_ERROR, blocked_reason="live_sessions", live_count=live)


def _own_gateway_pids(profile_dir: Path) -> list:
    """Gateway processes of the profile's own (``gateway run --force`` or service), as core's lifecycle checks
    them: ``hermes_cli.gateway.find_gateway_pids()`` with the profile as the current home (its pid file, its
    service label, a process scan for that profile). A profile the host multiplexes has none: its
    ``gateway.lock`` is not a process of its own."""
    from hermes_cli import gateway as gw
    with _home_scope(profile_dir):
        return list(gw.find_gateway_pids())


def _strip_app_config(profile_dir: Path) -> bool:
    """Remove this plugin's entries from a fresh clone's config.yaml: ``hermes-app`` out of ``plugins.enabled``
    (other plugins stay) and the app's ``platform_toolsets`` / ``display.platforms`` entries. Core ``--clone``
    copies them, but the app adapter can only live in the default host. Comment-preserving. Returns whether
    the file changed."""
    from utils import atomic_roundtrip_yaml_update
    config_path = profile_dir / "config.yaml"
    raw = _raw_config(profile_dir)
    changed = False
    plugins = raw.get("plugins") if isinstance(raw.get("plugins"), dict) else {}
    enabled = plugins.get("enabled")
    if isinstance(enabled, list) and _APP_PLATFORM in enabled:
        atomic_roundtrip_yaml_update(config_path, "plugins.enabled", [p for p in enabled if p != _APP_PLATFORM])
        changed = True
    toolsets = raw.get("platform_toolsets")
    if isinstance(toolsets, dict) and _APP_PLATFORM in toolsets:
        atomic_roundtrip_yaml_update(config_path, f"platform_toolsets.{_APP_PLATFORM}", None)
        changed = True
    display = raw.get("display") if isinstance(raw.get("display"), dict) else {}
    if isinstance(display.get("platforms"), dict) and _APP_PLATFORM in display["platforms"]:
        atomic_roundtrip_yaml_update(config_path, f"display.platforms.{_APP_PLATFORM}", None)
        changed = True
    return changed


def _remove_app_tree(profile_dir: Path) -> None:
    """Delete the copy of this plugin that core ``_clone_plugins`` put in the clone's ``plugins/``."""
    tree = profile_dir / "plugins" / _APP_PLATFORM
    if tree.is_symlink() or tree.is_file():
        tree.unlink()
    elif tree.is_dir():
        shutil.rmtree(tree)


def _settle_clone(name: str, profile_dir: Path) -> Optional[bool]:
    """On-disk cleanup of a fresh clone (the NEW profile only), then a re-serve when its config changed.
    Blocking; each step is independent and best-effort, because the profile already exists and failing the
    create now would only make a retry hit 409.

    What keeps the host safe is core, not this cleanup: core's clone strips ``HERMES_APP_*`` from the clone's
    ``.env`` (platform credentials), and a served profile only sees its own ``.env`` through its secret scope,
    so a copied app plugin can never find a token and start a second adapter. The strip only keeps the clone's
    files from claiming a plugin that cannot run there.

    Re-serve: core's create_profile asks the host to serve the clone before it returns, so the first serve read
    the copied config. Unserve then serve-hot (core's profile restart, gateway_profile_lifecycle.py) rebuilds
    the clone's runtime config and adapters from the fixed file. It does NOT reload plugins: the host's plugin
    manager is cached per home and discovery returns early unless forced, so what a first discovery loaded
    stays until the host restarts. A clone that was standalone was never served by the host: it is only
    served. Returns None when no config changed, else whether every host call was confirmed."""
    core = _core()
    changed = False
    try:
        changed = _strip_app_config(profile_dir)
    except Exception as exc:
        logger.error("hermes-app: clone config cleanup failed (%s)", type(exc).__name__)
    try:
        _remove_app_tree(profile_dir)
    except Exception as exc:
        logger.warning("hermes-app: removing the copied plugin tree failed (%s)", type(exc).__name__)
    was_standalone = False
    try:
        was_standalone = core.profile_is_standalone(profile_dir)
        if was_standalone:
            # D6: a clone runs on the default gateway. Core copies `gateway.standalone: true` from a standalone
            # source, which would leave the clone served by nothing (no service of its own, no channels).
            from utils import atomic_roundtrip_yaml_update
            atomic_roundtrip_yaml_update(profile_dir / "config.yaml", "gateway.standalone", None)
            changed = True
    except Exception as exc:
        logger.error("hermes-app: clearing standalone on a clone failed (%s)", type(exc).__name__)
    if not changed:
        return None
    try:
        host = core.get_profile_dir("default")
        if not was_standalone:
            answer = _host_unserve(host, name)
            if not _host_done(answer, "unserved", name):  # "not served" yet: nothing stale to drop
                logger.warning("hermes-app: unserve of a cloned profile not confirmed (%s)", type(answer).__name__)
                return False
        answer = _host_serve(host, name)
        if not _host_done(answer, "served", name):
            logger.warning("hermes-app: serve of a cloned profile not confirmed (%s)", type(answer).__name__)
            return False
        return True
    except Exception as exc:
        logger.warning("hermes-app: re-serve of a cloned profile failed (%s)", type(exc).__name__)
        return False


def _channels(profile_dir: Path) -> list[str]:
    try:
        from hermes_cli.profile_channels import channel_platforms_configured
        return channel_platforms_configured(profile_dir)  # platform ids only, never values
    except Exception as exc:
        logger.warning("hermes-app: channel scan failed for a profile (%s)", type(exc).__name__)
        return []


def _toolsets(profile_dir: Path, raw: dict) -> dict:
    """Toolsets for the detail view (D2): the profile's ``hermes-app`` list when it saves one, else its ``cli``
    list, with ``toolsets_platform`` naming which. This is a display choice, not core's fallback: a turn on
    the app platform without a saved list would get core's ``_platform_default_toolset`` (``hermes-hermes-app``)."""
    saved = raw.get("platform_toolsets") if isinstance(raw.get("platform_toolsets"), dict) else {}
    platform = _APP_PLATFORM if _APP_PLATFORM in saved else "cli"
    try:
        try:  # core 1.0 owns the resolver in tools.toolsets
            from tools.toolsets import _get_platform_tools
        except ImportError:
            from hermes_cli.tools_config import _get_platform_tools
        # The profile's own credential scope too: under multiplexing a provider check inside the resolve
        # reads secrets, which fails closed (UnscopedSecretError) with only the home scope.
        with _runtime_scope(profile_dir):
            names = sorted(str(n) for n in _get_platform_tools(raw, platform))
    except Exception as exc:
        logger.warning("hermes-app: toolset resolve failed for a profile (%s)", type(exc).__name__)
        listed = saved.get(platform)
        names = sorted(str(n) for n in listed) if isinstance(listed, list) else []
    return {"toolsets": names, "toolsets_platform": platform}


def app_turn_toolsets(profile_dir: Path) -> Optional[list]:
    """Toolsets for an app turn under a named profile (``toolsets_for_source``): None when the profile saves its
    own ``platform_toolsets.hermes-app`` (core applies it as is), else the profile's own ``cli`` choice as a
    hermes-app list, so a profile never gets the app platform's default (or the default profile's) tools.
    An unsaved ``cli`` is core's cli default composite; an empty one, or a config that cannot be read, is
    ``["no_mcp"]``: core's sentinel list that resolves to no tools at all (an empty override would be ignored and
    fall back to the platform default)."""
    try:  # core 1.0 owns these in tools.toolsets; hermes_cli.tools_config's re-export goes away at v0.27
        from tools.toolsets import _coerce_platform_toolsets_value, _platform_default_toolset
    except ImportError:
        from hermes_cli.tools_config import _coerce_platform_toolsets_value, _platform_default_toolset
    try:
        raw = _raw_config(profile_dir)
        saved = raw.get("platform_toolsets") if isinstance(raw.get("platform_toolsets"), dict) else {}
        if isinstance(_coerce_platform_toolsets_value(saved.get(_APP_PLATFORM), _APP_PLATFORM), list):
            return None
        cli = _coerce_platform_toolsets_value(saved.get("cli"), "cli")
    except Exception as exc:
        logger.warning("hermes-app: toolsets of a profile unreadable; no tools for its turn (%s)", type(exc).__name__)
        return [NO_TOOLS]
    if cli is None:
        return [_platform_default_toolset("cli")]
    return [str(name) for name in cli] or [NO_TOOLS]


# -- per-profile app chat (D4) ------------------------------------------------------------------------------------
#
# Enabling app chat for a named profile makes its turns call this plugin's hooks (tool cards, reasoning): a symlink
# ``<profile>/plugins/hermes-app`` -> the default profile's installed plugin (discovery scans the profile's own
# ``plugins/``), ``hermes-app`` in its ``plugins.enabled``, and two display settings. What each setting was before is
# recorded first in ``profile.yaml`` ``ui_meta['hermes-app'].app_chat_restore``, and disabling puts exactly that
# back. The profile never connects an adapter of its own: its ``.env`` has no HERMES_APP_TOKEN (core strips
# ``HERMES_APP_*`` from clones) and the adapter refuses a second server (adapter ``_other_copy_serving``).

NO_TOOLS = "no_mcp"
_UI_META_KEY = _APP_PLATFORM
_RESTORE_KEY = "app_chat_restore"
_TOOL_PROGRESS_KEY = f"display.platforms.{_APP_PLATFORM}.tool_progress"
_REASONING_DELTAS_KEY = "plugins.stream_reasoning_deltas"


def _profile_yaml(profile_dir: Path) -> dict:
    import hermes_yaml as yaml
    try:
        data = yaml.safe_load((profile_dir / "profile.yaml").read_text(encoding="utf-8"))
    except FileNotFoundError:
        return {}
    return data if isinstance(data, dict) else {}


def app_ui_meta(profile_dir: Path) -> dict:
    """``ui_meta['hermes-app']`` of a profile ({} when absent, and when profile.yaml is unreadable or malformed:
    core falls back to defaults there and rewrites the file from them on its next meta write, so do the list and
    the app-chat toggle)."""
    try:
        ui_meta = _profile_yaml(profile_dir).get("ui_meta")
    except Exception:
        return {}
    entry = ui_meta.get(_UI_META_KEY) if isinstance(ui_meta, dict) else None
    return dict(entry) if isinstance(entry, dict) else {}


def update_app_ui_meta(profile_dir: Path, changes: dict, *, tolerant: bool = False) -> None:
    """Merge ``changes`` into ``ui_meta['hermes-app']`` (None deletes a field) and bump its revision, the shape core
    ``_configure_ui_meta`` writes (tui_gateway/methods_profiles.py): every other key of profile.yaml is kept.
    Atomic replace; like core, the file is rewritten without comments."""
    from utils import atomic_yaml_write
    try:
        data = _profile_yaml(profile_dir)
    except Exception:
        if not tolerant:
            raise
        data = {}  # like core write_profile_meta: an unparseable profile.yaml is rewritten from defaults
    ui_meta = data.get("ui_meta") if isinstance(data.get("ui_meta"), dict) else {}
    entry = dict(ui_meta.get(_UI_META_KEY)) if isinstance(ui_meta.get(_UI_META_KEY), dict) else {}
    for key, value in changes.items():
        if value is None:
            entry.pop(key, None)
        else:
            entry[key] = value
    if entry:
        ui_meta[_UI_META_KEY] = entry
    else:
        ui_meta.pop(_UI_META_KEY, None)
    if ui_meta:
        data["ui_meta"] = ui_meta
    else:
        data.pop("ui_meta", None)
    revisions = data.get("_ui_meta_revisions") if isinstance(data.get("_ui_meta_revisions"), dict) else {}
    current = revisions.get(_UI_META_KEY)
    revisions[_UI_META_KEY] = (current if isinstance(current, int) and not isinstance(current, bool) else 0) + 1
    data["_ui_meta_revisions"] = revisions
    atomic_yaml_write(profile_dir / "profile.yaml", data, sort_keys=False)


def _dig(raw: dict, dotted: str):
    node = raw
    for part in dotted.split("."):
        if not isinstance(node, dict):
            return None
        node = node.get(part)
    return node


def _plugin_lists(raw: dict) -> tuple[Optional[list], list]:
    """(``plugins.enabled`` or None when absent/malformed, ``plugins.disabled``) as core's discovery reads them."""
    plugins = raw.get("plugins") if isinstance(raw.get("plugins"), dict) else {}
    enabled, disabled = plugins.get("enabled"), plugins.get("disabled")
    return (list(enabled) if isinstance(enabled, list) else None,
            list(disabled) if isinstance(disabled, list) else [])


def _app_plugin_link(profile_dir: Path) -> Path:
    return profile_dir / "plugins" / _APP_PLATFORM


def _installed_app_plugin() -> Path:
    """The default profile's installed copy of this plugin (what ``scripts/install-plugin.sh`` syncs)."""
    return _core().get_profile_dir("default") / "plugins" / _APP_PLATFORM


def _app_chat(profile_dir: Path, raw: dict, is_default: bool) -> dict:
    """``{"enabled", "auto_route"}``. The default profile always chats in the app (and is never an auto-route
    target: it is the fallback). A named profile is enabled when core would load this plugin there: listed in
    ``plugins.enabled`` and present in its ``plugins/``."""
    if is_default:
        return {"enabled": True, "auto_route": False}
    enabled_list, _disabled = _plugin_lists(raw)
    enabled = _APP_PLATFORM in (enabled_list or []) and _app_plugin_link(profile_dir).exists()
    return {"enabled": enabled, "auto_route": enabled and app_ui_meta(profile_dir).get("auto_route") is True}


def _prune_empty(profile_dir: Path, dotted: str) -> None:
    """Remove ``dotted`` and then each parent while it is an empty mapping (as absent, everywhere core reads it)."""
    from utils import atomic_roundtrip_yaml_update
    parts = dotted.split(".")
    while parts:
        key = ".".join(parts)
        value = _dig(_raw_config(profile_dir), key)
        if not (isinstance(value, dict) and not value):
            return
        atomic_roundtrip_yaml_update(profile_dir / "config.yaml", key, None)
        parts.pop()


def _enable_app_chat(profile_dir: Path) -> None:
    """Record the originals (unless an earlier enable already did), then link, configure, and list the plugin last
    (listing is what activates it). Raises ProfileError 409 when the plugin cannot be enabled there."""
    from utils import atomic_roundtrip_yaml_update
    config_path = profile_dir / "config.yaml"
    raw = _raw_config(profile_dir)
    enabled_list, disabled = _plugin_lists(raw)
    if _APP_PLATFORM in disabled:
        raise ProfileError(409, "app plugin disabled")  # the profile's own deny-list wins
    target = _installed_app_plugin()
    if not (target / "plugin.yaml").is_file():
        raise ProfileError(409, "app plugin not installed")
    link = _app_plugin_link(profile_dir)
    link_exists = link.is_symlink() or link.exists()
    if link_exists and not (link.is_symlink() and link.resolve() == target.resolve()):
        raise ProfileError(409, "app plugin path in use")
    listed = _APP_PLATFORM in (enabled_list or [])
    previous = app_ui_meta(profile_dir).get(_RESTORE_KEY)
    restore = dict(previous) if isinstance(previous, dict) else {
        "listed": True, "link": False, "enabled_absent": enabled_list is None,
        "tool_progress": _dig(raw, _TOOL_PROGRESS_KEY),
        "stream_reasoning_deltas": _dig(raw, _REASONING_DELTAS_KEY),
    }
    # What this enable adds, disable removes (also when an earlier record predates a hand edit that removed it).
    if not listed:
        restore["listed"] = False
    if not link_exists:
        restore["link"] = True
    if restore != previous:
        update_app_ui_meta(profile_dir, {_RESTORE_KEY: restore}, tolerant=True)
    if not link_exists:
        link.parent.mkdir(parents=True, exist_ok=True)
        link.symlink_to(target, target_is_directory=True)
    atomic_roundtrip_yaml_update(config_path, _TOOL_PROGRESS_KEY, False)  # the hooks' cards replace TOOL_MARK lines
    atomic_roundtrip_yaml_update(config_path, _REASONING_DELTAS_KEY, True)
    if not listed:
        atomic_roundtrip_yaml_update(config_path, "plugins.enabled", [*(enabled_list or []), _APP_PLATFORM])


def _disable_app_chat(profile_dir: Path) -> None:
    """Always ends with app chat off, however it was enabled (by this API, or by hand as the spike did): the plugin
    is unlisted (that alone deactivates it) and a link to the installed plugin is removed. The other settings go
    back to what the enable recorded; without a record nothing says what they were, so they stay."""
    from utils import atomic_roundtrip_yaml_update
    config_path = profile_dir / "config.yaml"
    restore = app_ui_meta(profile_dir).get(_RESTORE_KEY)
    restore = restore if isinstance(restore, dict) else None
    enabled_list, _disabled = _plugin_lists(_raw_config(profile_dir))
    if enabled_list is not None and _APP_PLATFORM in enabled_list:
        remaining = [p for p in enabled_list if p != _APP_PLATFORM]
        absent = not remaining and (restore or {}).get("enabled_absent") is True
        atomic_roundtrip_yaml_update(config_path, "plugins.enabled", None if absent else remaining)
    link = _app_plugin_link(profile_dir)
    if link.is_symlink() and link.resolve() == _installed_app_plugin().resolve():
        link.unlink()
    if restore is None:
        return
    atomic_roundtrip_yaml_update(config_path, _TOOL_PROGRESS_KEY, restore.get("tool_progress"))
    atomic_roundtrip_yaml_update(config_path, _REASONING_DELTAS_KEY, restore.get("stream_reasoning_deltas"))
    _prune_empty(profile_dir, f"display.platforms.{_APP_PLATFORM}")
    _prune_empty(profile_dir, "plugins")
    update_app_ui_meta(profile_dir, {_RESTORE_KEY: None, "auto_route": None}, tolerant=True)


def _reload_plugins(profile_dir: Path) -> bool:
    """Ask the host (this plugin's own default gateway) to re-discover plugins in the profile's scope, the same
    control-socket ``reload-plugins`` verb core's ``hermes -p <name> plugins enable`` uses
    (hermes_cli/plugins_activation.py). The host runs ``discover_plugins(force=True)`` under that profile's runtime
    scope on its socket thread and refuses homes it does not serve. False when it did not confirm (not served, old
    host, no answer): the change then applies at the next host restart. Blocking."""
    try:
        from gateway import control_socket
        answer = control_socket.reload_gateway_plugins(_core().get_profile_dir("default"), profile_home=profile_dir)
    except Exception as exc:
        logger.warning("hermes-app: plugin reload for a profile failed (%s)", type(exc).__name__)
        return False
    return isinstance(answer, dict) and answer.get("reloaded") is True


# -- icons (D8) ----------------------------------------------------------------------------------------

AVATAR_MAX_BYTES = 2 * 1024 * 1024
AVATAR_SIZE = 256
AVATAR_MAX_PIXELS = 40_000_000  # decoded size cap, checked from the header before any pixel is decoded
_AVATAR_FILE = "avatar.png"  # the one canonical stored file (core also reads avatar.jpg / avatar.webp)
_AVATAR_NAMES = ("avatar.png", "avatar.jpg", "avatar.webp")
_COLOR_RE = re.compile(r"#[0-9A-Fa-f]{6}")
EMOJI_MAX_BYTES = 32

# Unicode Emoji_Presentation code points below U+1F000 (they render as emoji without U+FE0F); every other
# text-default pictograph (e.g. U+2764, U+263A) must carry U+FE0F to count as an emoji.
_EMOJI_PRESENTATION_LOW = (
    "\u231a\u231b\u23e9-\u23ec\u23f0\u23f3\u25fd\u25fe\u2614\u2615\u2648-\u2653\u267f\u2693\u26a1"
    "\u26aa\u26ab\u26bd\u26be\u26c4\u26c5\u26ce\u26d4\u26ea\u26f2\u26f3\u26f5\u26fa\u26fd\u2705"
    "\u270a\u270b\u2728\u274c\u274e\u2753-\u2755\u2757\u2795-\u2797\u27b0\u27bf\u2b1b\u2b1c\u2b50\u2b55")
_TEXT_DEFAULT_LOW = (
    "\u00a9\u00ae\u203c\u2049\u2122\u2139\u2194-\u2199\u21a9\u21aa\u2328\u23cf\u23ed-\u23ef\u23f1\u23f2"
    "\u23f8-\u23fa\u24c2\u25aa\u25ab\u25b6\u25c0\u25fb\u25fc\u2600-\u2604\u260e\u2611\u2618\u261d\u2620"
    "\u2622\u2623\u2626\u262a\u262e\u262f\u2638-\u263a\u2640\u2642\u265f\u2660\u2663\u2665\u2666\u2668"
    "\u267b\u267e\u2692\u2694-\u2697\u2699\u269b\u269c\u26a0\u26a7\u26b0\u26b1\u26c8\u26cf\u26d1\u26d3"
    "\u26e9\u26f0\u26f1\u26f4\u26f7-\u26f9\u2702\u2708\u2709\u270c\u270d\u270f\u2712\u2714\u2716\u271d"
    "\u2721\u2733\u2734\u2744\u2747\u2763\u2764\u27a1\u2934\u2935\u2b05-\u2b07\u3030\u303d\u3297\u3299")
_HIGH = "\U0001f000-\U0001f1e5\U0001f200-\U0001f3fa\U0001f400-\U0001faff"  # pictograph blocks minus regional indicators and skin tones
_SKIN = "\U0001f3fb-\U0001f3ff"
_ELEM = (f"(?:(?:[{_HIGH}]|[{_EMOJI_PRESENTATION_LOW}])\ufe0f?(?:[{_SKIN}])?"
         f"|[{_TEXT_DEFAULT_LOW}](?:\ufe0f[{_SKIN}]?|[{_SKIN}])"
         f"|[0-9#*]\ufe0f?\u20e3"
         f"|[\U0001f1e6-\U0001f1ff]{{2}}"
         f"|\U0001f3f4[\U000e0020-\U000e007e]+\U000e007f)")
_EMOJI_RE = re.compile(f"{_ELEM}(?:\u200d{_ELEM})*")


def valid_color(value) -> bool:
    return isinstance(value, str) and _COLOR_RE.fullmatch(value) is not None


def valid_emoji(value) -> bool:
    """One user-perceived emoji (ZWJ sequence, skin tone, flag, keycap included), at most 32 UTF-8 bytes; plain
    letters, digits, punctuation and several emoji are refused. Pure codepoint ranges (no new dependency): the
    ranges cover the Unicode emoji blocks, so an unassigned codepoint inside them passes."""
    if not isinstance(value, str) or not value or len(value.encode("utf-8")) > EMOJI_MAX_BYTES:
        return False
    return _EMOJI_RE.fullmatch(value) is not None


def _avatar_file(profile_dir: Path) -> Optional[Path]:
    for name in _AVATAR_NAMES:
        path = profile_dir / "assets" / name
        if path.is_file() and not path.is_symlink():
            return path
    return None


def _avatar_etag(path: Path) -> Optional[str]:
    try:
        return hashlib.sha256(path.read_bytes()).hexdigest()[:32]
    except OSError:
        return None


def _icon(profile_dir: Path) -> dict:
    meta = app_ui_meta(profile_dir)  # {} for an unreadable or malformed profile.yaml, as core falls back to defaults
    icon = {}
    if valid_emoji(meta.get("emoji")):
        icon["emoji"] = meta["emoji"]
    if valid_color(meta.get("color")):
        icon["color"] = meta["color"]
    avatar = _avatar_file(profile_dir)
    etag = _avatar_etag(avatar) if avatar else None
    if etag:
        icon["avatar_etag"] = etag
    return icon


def _process_avatar(data: bytes) -> bytes:
    """Decode (png/jpeg/webp by content only), center-square crop, resize to 256px, re-encode as PNG.
    Raises ProfileError 400 for anything else."""
    from PIL import Image, ImageOps
    try:
        with Image.open(io.BytesIO(data), formats=("PNG", "JPEG", "WEBP")) as img:
            width, height = img.size
            if width < 1 or height < 1 or width * height > AVATAR_MAX_PIXELS:
                raise ProfileError(400, "image too large")
            img.seek(0)  # an animated file contributes its first frame only
            img = ImageOps.exif_transpose(img)
            img = img.convert("RGBA" if "A" in img.getbands() or "transparency" in img.info else "RGB")
            side = min(img.size)
            left, top = (img.width - side) // 2, (img.height - side) // 2
            img = img.crop((left, top, left + side, top + side)).resize((AVATAR_SIZE, AVATAR_SIZE), Image.LANCZOS)
            out = io.BytesIO()
            img.save(out, "PNG", optimize=True)
            return out.getvalue()
    except ProfileError:
        raise
    except Exception:  # unknown format, truncated, decompression bomb, ...
        raise ProfileError(400, "unsupported image")


def _summary(info) -> dict:
    core = _core()
    path = Path(info.path)
    is_default = bool(info.is_default)
    try:
        app_chat = _app_chat(path, _raw_config(path), is_default)
    except Exception as exc:
        logger.warning("hermes-app: app chat state unreadable for a profile (%s)", type(exc).__name__)
        app_chat = {"enabled": is_default, "auto_route": False}
    return {
        "name": info.name,
        "display_name": info.display_name or "",
        "description": info.description or "",
        "description_auto": bool(info.description and info.description_auto),
        "is_default": is_default,
        "model": info.model,
        "provider": info.provider,
        "standalone": not is_default and core.profile_is_standalone(path),
        "parked": not is_default and core.profile_is_parked(path),  # core ignores a marker on the default
        "served": bool(info.gateway_running),
        "skill_count": int(info.skill_count or 0),
        "cron_count": _cron_count(path),
        "alias": info.alias_name,
        "app_chat": app_chat,
        "icon": _icon(path),
    }


def _list() -> list[dict]:
    # Lazy skill counts: a polled list must never walk skill trees (dashboard GET /api/profiles).
    return [_summary(info) for info in _core().list_profiles(lazy_skill_count=True)]


def _detail(name: str) -> dict:
    core = _core()
    path = _resolve(name)
    info = next((i for i in core.list_profiles(lazy_skill_count=True) if i.name == name), None)
    if info is None:
        raise ProfileError(404, "not found")
    etag = _etag(path)  # before reading: a change racing this read then makes a save with it stale, never lost
    raw = _raw_config(path)
    out = _summary(info)
    out["skill_count"] = core._count_skills(path)  # a detail view wants the fresh number
    out.update({
        "reasoning_effort": _reasoning_of(raw),
        "soul_bytes": _size(path / "SOUL.md"),
        "memory_bytes": sum(_size(path / rel) for rel in _MEMORY_FILES),
        "channels": _channels(path),
        "routed_channels": 0 if name == "default" else _routed_channels(name),
        **_toolsets(path, raw),
        "etag": etag,
    })
    return out


def route_card(name: str, meta: dict) -> str:
    """A profile's auto-route card (D6): the user-authored description, then a generated one
    (``description_auto``), then the display name (else the id), cut to PROFILE_CARD_CHARS. Core keeps one
    description at a time, so at most one of the first two is present."""
    description = str(meta.get("description") or "").strip()
    generated = bool(meta.get("description_auto", False))
    display = str(meta.get("display_name") or "").strip() or name
    parts = [description if not generated else "", description if generated else "", display]
    return "\n".join(p for p in parts if p)[:PROFILE_CARD_CHARS]


def _core_describe(name: str, overwrite: bool):
    """Core ``profile_describer`` (auxiliary task ``profile_describer``): writes ``description`` with
    ``description_auto: true`` on success. Blocking: runs off the loop."""
    from hermes_cli import profile_describer
    with default_profile_scope_sync():  # the default host's aux config and keys, as in a single-profile gateway
        return profile_describer.describe_profile(name, overwrite=overwrite, timeout=DESCRIBE_TIMEOUT)


class ProfilesService:
    """The profiles API. ``core_catalog`` (the M8 catalog builder) is swappable in tests; it always runs inside
    the profile's runtime scope. ``describer`` ((name, overwrite) -> core DescribeOutcome) is swappable too."""

    def __init__(self, core_catalog: Callable[[], dict] = load_core_catalog,
                 describer: Callable[[str, bool], object] = _core_describe):
        self._core_catalog = core_catalog
        self._describer = describer
        self.describe_timeout: float = DESCRIBE_TIMEOUT
        self._catalogs: dict[str, ModelCatalog] = {}
        # Auto-route cards: {name: ((etag, plugin link present), (auto_route, card))}; see route_cards.
        self._cards: dict[str, tuple] = {}
        self._describing: set[str] = set()  # profiles whose describe worker thread is running (under _write_lock)
        self._write_lock = threading.Lock()  # app writes: etag check and write are one step

    # -- reads -----------------------------------------------------------------------------------------

    async def list(self) -> dict:
        return {"profiles": await asyncio.to_thread(_list)}

    async def detail(self, name) -> dict:
        validated_name(name, existing=True)
        return await asyncio.to_thread(_detail, name)

    async def soul(self, name) -> dict:
        validated_name(name, existing=True)

        def read():
            path = _resolve(name)
            etag = _etag(path)  # before the read, as in _detail
            try:
                text = (path / "SOUL.md").read_text(encoding="utf-8-sig")
            except FileNotFoundError:
                text = ""
            return {"text": text, "etag": etag}

        return await asyncio.to_thread(read)

    def _catalog(self, name: str, path: Path) -> ModelCatalog:
        catalog = self._catalogs.get(name)
        if catalog is None:
            def load():
                with _runtime_scope(path):
                    return self._core_catalog()
            catalog = self._catalogs[name] = ModelCatalog(loader=load)
        return catalog

    async def models(self, name) -> dict:
        try:
            return await (await self.catalog(name)).get()
        except ProfileError:
            raise
        except Exception as exc:
            logger.error("hermes-app: profile model catalog failed (%s)", type(exc).__name__)
            raise ProfileError(500, "models unavailable")

    async def catalog(self, name) -> ModelCatalog:
        """The profile's model catalog (cached per profile, loaded in its runtime scope): what ``/profiles/{name}/
        models`` serves and what a conversation pinned to the profile validates its settings against."""
        validated_name(name, existing=True)
        path = await asyncio.to_thread(_resolve, name)
        return self._catalog(name, path)

    async def app_chat_enabled(self, name) -> bool:
        """Whether new app conversations may start under the profile (False for a missing one)."""
        validated_name(name, existing=True)

        def read() -> bool:
            core = _core()
            if name == "default":
                return True
            if not core.profile_exists(name):
                return False
            path = core.get_profile_dir(name)
            return _app_chat(path, _raw_config(path), False)["enabled"]

        return await asyncio.to_thread(read)

    async def route_cards(self, names) -> list[dict]:
        """``[{name, card}]`` of the auto-route candidates among ``names`` (the served profiles; never the default,
        the fallback): app chat enabled and ``auto_route`` on (D6). Each profile's (auto_route, card) is cached by its
        ETag plus the plugin link (which app chat depends on and the ETag does not cover), so an edit of the
        description, display name or app chat settings is picked up on the next judgment."""
        return await asyncio.to_thread(self._route_cards, sorted(set(names) - {"default"}))

    def _route_cards(self, names: list) -> list[dict]:
        core = _core()
        out = []
        for name in names:
            try:
                validated_name(name, existing=True)
                if not core.profile_exists(name):
                    self._cards.pop(name, None)
                    continue
                path = core.get_profile_dir(name)
                key = (_etag(path), _app_plugin_link(path).exists())  # before reading, as in _detail
                cached = self._cards.get(name)
                if cached is None or cached[0] != key:
                    entry = (_app_chat(path, _raw_config(path), False)["auto_route"],
                             route_card(name, _profile_yaml(path)))
                    cached = self._cards[name] = (key, entry)
            except Exception as exc:  # one unreadable profile is just not a candidate
                logger.warning("hermes-app: profile card unreadable (%s)", type(exc).__name__)
                continue
            auto_route, card = cached[1]
            if auto_route:
                out.append({"name": name, "card": card})
        return out

    async def delete_check(self, name) -> dict:
        validated_name(name, existing=True)
        return await asyncio.to_thread(self._delete_check, name)

    def _delete_check(self, name: str) -> dict:
        path = _resolve(name)
        routed = 0 if name == "default" else _routed_channels(name)
        blocked = "default" if name == "default" else ("routed" if routed else None)
        return {
            "blocked_reason": blocked,
            "routed_channels": routed,
            "cron_count": _cron_count(path),
            "state_db_bytes": sum(_size(path / rel) for rel in _STATE_DB_FILES),
            "standalone": name != "default" and _core().profile_is_standalone(path),
        }

    # -- writes ----------------------------------------------------------------------------------------

    def _write(self, name: str, etag: str, apply: Callable[[Path], None],
               result: Optional[Callable[[Path], dict]] = None) -> dict:
        """ETag check, write and the post-write view under one lock, so the returned etag is the one this
        write produced (another app write cannot slip in between)."""
        with self._write_lock:
            path = _resolve(name)
            if _etag(path) != etag:
                raise ProfileError(409, "stale etag")
            apply(path)
            return result(path) if result is not None else _detail(name)

    async def update_meta(self, name, body: dict) -> dict:
        validated_name(name, existing=True)
        etag = _etag_field(body)
        display_name = _str_field(body, "display_name", DISPLAY_NAME_MAX)
        description = _str_field(body, "description", DESCRIPTION_MAX)
        if display_name is None and description is None:
            raise ProfileError(400, "display_name or description is required")

        def apply(path):
            # A describe still running would write over this edit (core does not re-check before writing), and its
            # profile.yaml rewrite could drop a display name saved meanwhile: refused until it ends (see describe).
            if name in self._describing:
                raise ProfileError(409, "describe running")
            # A user-typed description is user-authored, so the auto-describer must not overwrite it.
            _core().write_profile_meta(path, display_name=display_name, description=description,
                                       description_auto=False if description is not None else None)

        return await asyncio.to_thread(self._write, name, etag, apply)

    async def set_icon(self, name, body: dict) -> dict:
        """``{etag, emoji?, color?}``: a key set to null clears that field, an absent key stays as it is. Like
        every profile.yaml write it refuses (409 ``describe running``) while a describe worker may rewrite the file."""
        validated_name(name, existing=True)
        etag = _etag_field(body)
        changes = {}
        for key, check in (("emoji", valid_emoji), ("color", valid_color)):
            if key not in body:
                continue
            value = body[key]
            if value is not None and not check(value):
                raise ProfileError(400, f"invalid {key}")
            changes[key] = value
        if not changes:
            raise ProfileError(400, "emoji or color is required")

        def apply(path):
            if name in self._describing:
                raise ProfileError(409, "describe running")
            update_app_ui_meta(path, changes, tolerant=True)

        return await asyncio.to_thread(self._write, name, etag, apply)

    async def put_avatar(self, name, data: bytes) -> dict:
        validated_name(name, existing=True)
        png = await asyncio.to_thread(_process_avatar, data)

        def write() -> dict:
            with self._write_lock:
                path = _resolve(name)
                assets = path / "assets"
                if assets.is_symlink():
                    raise ProfileError(409, "assets not writable")
                assets.mkdir(exist_ok=True)
                tmp = assets / f".avatar.{os.getpid()}.{threading.get_ident()}.tmp"
                try:
                    tmp.write_bytes(png)
                    os.replace(tmp, assets / _AVATAR_FILE)
                finally:
                    tmp.unlink(missing_ok=True)
                for other in _AVATAR_NAMES:
                    if other != _AVATAR_FILE:
                        (assets / other).unlink(missing_ok=True)
                return _detail(name)

        return await asyncio.to_thread(write)

    async def avatar(self, name) -> tuple[bytes, str]:
        """(PNG bytes, etag) of the stored photo; 404 when there is none."""
        validated_name(name, existing=True)

        def read():
            path = _resolve(name)
            file = _avatar_file(path)
            if file is None:
                raise ProfileError(404, "not found")
            try:
                data = file.read_bytes()
            except OSError:
                raise ProfileError(404, "not found")
            return data, hashlib.sha256(data).hexdigest()[:32]

        return await asyncio.to_thread(read)

    async def delete_avatar(self, name) -> dict:
        validated_name(name, existing=True)

        def run() -> dict:
            with self._write_lock:
                path = _resolve(name)
                for other in _AVATAR_NAMES:
                    file = path / "assets" / other
                    if file.is_symlink() or file.is_file():
                        file.unlink(missing_ok=True)
                return _detail(name)

        return await asyncio.to_thread(run)

    async def set_app_chat(self, name, body: dict) -> dict:
        """``{enabled, auto_route?}``: allow (or stop) new app conversations under a named profile (D4). Enabling is
        refused for the default (always allowed), a standalone and a parked profile; ``auto_route`` (an auto-route
        candidate) needs ``enabled`` and is stored in ``ui_meta['hermes-app']``. No etag: the toggle owns its own
        keys, and the returned detail carries the new etag. ``restart_required``: the host did not confirm a plugin
        re-discovery in the profile's scope, so its turns pick the change up at the next host restart."""
        validated_name(name, existing=True)
        enabled, auto_route = body.get("enabled"), body.get("auto_route")
        if not isinstance(enabled, bool):
            raise ProfileError(400, "enabled must be a boolean")
        if auto_route is not None and not isinstance(auto_route, bool):
            raise ProfileError(400, "auto_route must be a boolean")
        if auto_route and not enabled:
            raise ProfileError(400, "auto_route needs enabled")
        return await asyncio.to_thread(self._set_app_chat, name, enabled, auto_route)

    def _set_app_chat(self, name: str, enabled: bool, auto_route: Optional[bool]) -> dict:
        core = _core()

        def plugin_state(path: Path) -> tuple:  # what the host's plugin discovery reads for the profile
            try:
                config = (path / "config.yaml").read_bytes()
            except FileNotFoundError:
                config = b""
            link = _app_plugin_link(path)
            return config, link.is_symlink() or link.exists()

        with self._write_lock:
            path = _resolve(name)
            if name == "default":
                raise ProfileError(400, "default profile", blocked_reason="default")
            before = plugin_state(path)
            if enabled:
                if core.profile_is_standalone(path):
                    raise ProfileError(400, "standalone profile", blocked_reason="standalone")
                if core.profile_is_parked(path):
                    raise ProfileError(400, "parked profile", blocked_reason="parked")
                _enable_app_chat(path)
                if auto_route is not None:
                    update_app_ui_meta(path, {"auto_route": auto_route}, tolerant=True)
            else:
                _disable_app_chat(path)
            changed = plugin_state(path) != before
        # Outside the lock: the host answers within its own timeout. Nothing to reload when nothing changed.
        restart_required = changed and not _reload_plugins(path)
        return {**_detail(name), "restart_required": restart_required}

    async def describe(self, name, body: dict) -> dict:
        """``{overwrite?}``: generate the profile's description with core ``profile_describer`` (D7), off the loop and
        for at most ``describe_timeout`` seconds; returns the detail. A user-authored description is replaced only
        with ``overwrite: true`` (409 ``user description`` otherwise). 409 ``describe running`` while an earlier
        describe of the profile is still running; 504 ``describe timeout``; 502 ``describe failed`` when the model
        gave nothing usable (the description is left as it was).

        Core checks for a user description before its model call and writes afterwards without checking again, and
        its thread outlives a 504. So the profile is marked "describing" from before that check until the worker
        thread itself ends (claimed and released inside the thread, under the write lock), and ``update_meta`` refuses
        while it is marked: a description the owner types can never be replaced by a describe that started earlier."""
        validated_name(name, existing=True)
        overwrite = body.get("overwrite", False)
        if not isinstance(overwrite, bool):
            raise ProfileError(400, "overwrite must be a boolean")

        def run():
            with self._write_lock:  # atomic with update_meta's check-and-write
                if name in self._describing:
                    raise ProfileError(409, "describe running")
                self._describing.add(name)
            try:
                meta = _core().read_profile_meta(_resolve(name))
                if meta.get("description") and not meta.get("description_auto") and not overwrite:
                    raise ProfileError(409, "user description")
                return self._describer(name, overwrite)
            finally:
                with self._write_lock:
                    self._describing.discard(name)

        loop = asyncio.get_running_loop()
        # Submitted now (no await in between) and shielded: neither the timeout nor a cancelled request can cancel
        # the work before it starts, and the claim is only ever released by the thread that made it.
        future = loop.run_in_executor(None, functools.partial(contextvars.copy_context().run, run))
        future.add_done_callback(lambda f: f.cancelled() or f.exception())  # an abandoned result is still retrieved
        try:
            outcome = await asyncio.wait_for(asyncio.shield(future), self.describe_timeout)
        except asyncio.TimeoutError:
            logger.warning("hermes-app: profile description timed out")
            raise ProfileError(504, "describe timeout")
        except ProfileError:
            raise
        except Exception as exc:
            logger.warning("hermes-app: profile description failed (%s)", type(exc).__name__)
            raise ProfileError(502, "describe failed")
        if not getattr(outcome, "ok", False):
            logger.warning("hermes-app: profile description failed")  # core's reason may carry paths: not logged
            raise ProfileError(502, "describe failed")
        return await asyncio.to_thread(_detail, name)

    async def put_soul(self, name, body: dict) -> dict:
        validated_name(name, existing=True)
        etag = _etag_field(body)
        text = body.get("text")
        if not isinstance(text, str):
            raise ProfileError(400, "text must be a string")
        if len(text.encode("utf-8")) > SOUL_MAX_BYTES:
            raise ProfileError(413, "soul too large")

        def apply(path):
            from utils import atomic_write_text
            # Same writer as the dashboard: temp file + fsync + replace, keeping the file's mode.
            atomic_write_text(path / "SOUL.md", text, preserve_mode=True, create_mode=0o644)

        return await asyncio.to_thread(self._write, name, etag, apply,
                                       lambda path: {"text": text, "etag": _etag(path)})

    # -- long-term memory ------------------------------------------------------------------------------

    @staticmethod
    def _memory_ready():
        if not memory.memory_supported():
            raise ProfileError(501, "memory_unsupported")
        return memory

    async def memory(self, name) -> dict:
        mem = self._memory_ready()
        validated_name(name, existing=True)
        return await asyncio.to_thread(mem.read_view, name)

    async def memory_write(self, name, target, op, body: dict) -> dict:
        """``op`` is add|replace|remove. ``scope`` "all" (user target only) applies to every profile."""
        mem = self._memory_ready()
        validated_name(name, existing=True)
        if target not in mem.TARGETS:
            raise ProfileError(404, "not found")
        scope = body.get("scope", "profile")
        if scope not in ("profile", "all"):
            raise ProfileError(400, "invalid scope")
        if scope == "all" and target != "user":
            raise ProfileError(400, "scope all is only for user")
        content, old = body.get("content"), body.get("old")

        def run() -> dict:
            names = mem.all_profile_names() if scope == "all" else [name]
            results = mem.write_many(names, target, op, content=content, old=old)
            view = mem.read_view(name)
            if scope == "profile":
                status, error = results[0]["status"], results[0]["error"]
                if status == "missing":
                    raise ProfileError(409, "changed", memory=view)
                if status == "failed":
                    raise ProfileError(422, error or "failed")
            return {"memory": view, "results": results}

        return await asyncio.to_thread(run)

    async def memory_settings(self, name, body: dict) -> dict:
        mem = self._memory_ready()
        validated_name(name, existing=True)
        extra = sorted(k for k in body if k not in mem.SETTING_KEYS and k != "etag")
        if extra:
            raise ProfileError(400, f"not editable: {', '.join(extra)}")
        etag = _etag_field(body)
        changes = {}
        for key in mem.SETTING_KEYS:
            if key in body:
                if not isinstance(body[key], bool):
                    raise ProfileError(400, f"{key} must be a boolean")
                changes[key] = body[key]
        if not changes:
            raise ProfileError(400, "nothing to change")
        return await asyncio.to_thread(
            self._write, name, etag, lambda path: mem.apply_settings(path, changes),
            lambda path: mem.read_view(name))

    async def patch_config(self, name, body: dict) -> dict:
        validated_name(name, existing=True)
        extra = sorted(k for k in body if k not in CONFIG_FIELDS and k != "etag")
        if extra:
            raise ProfileError(400, f"not editable: {', '.join(extra)}")
        etag = _etag_field(body)
        changes = {}
        for key in CONFIG_FIELDS:
            if key in body:
                value = body[key]
                if not isinstance(value, str) or not value.strip():
                    raise ProfileError(400, f"{key} must be a non-empty string")
                changes[key] = value.strip()
        if not changes:
            raise ProfileError(400, "nothing to change")

        path = await asyncio.to_thread(_resolve, name)
        raw = await asyncio.to_thread(_raw_config, path)
        current_model, current_provider = _model_of(raw)
        model_change = "model" in changes or "provider" in changes
        model = changes.get("model", current_model)
        provider = changes.get("provider", current_provider)
        catalog = self._catalog(name, path)
        try:
            entry = await catalog.find(provider, model) if model and provider else None
        except Exception as exc:
            logger.error("hermes-app: profile model catalog failed (%s)", type(exc).__name__)
            raise ProfileError(500, "models unavailable")
        if model_change and entry is None:
            raise ProfileError(400, "unknown model")
        offered = [e["value"] for e in (entry or {}).get("efforts", [])]
        reasoning = _KEEP
        if "reasoning_effort" in changes:
            if changes["reasoning_effort"] not in offered:
                raise ProfileError(400, "reasoning not offered by this model")
            reasoning = changes["reasoning_effort"]
        elif model_change and _reasoning_of(raw) is not None and _reasoning_of(raw) not in offered:
            reasoning = None  # the stored level does not exist on the new model (as M8 put_settings)
        result = await asyncio.to_thread(self._patch_config, name, etag,
                                         (provider, model) if model_change else None, reasoning)
        self._catalogs.pop(name, None)  # the catalog's default follows the profile's model
        return result

    def _patch_config(self, name: str, etag: str, pick, reasoning) -> dict:
        path = _resolve(name)
        if _etag(path) != etag:  # cheap early refusal before the (possibly slow) route resolution
            raise ProfileError(409, "stale etag")
        selection = _select_model(path, *pick) if pick else None

        def apply(path):
            from hermes_cli.model_switch import persist_model_selection
            from utils import atomic_roundtrip_yaml_update
            config_path = path / "config.yaml"
            if selection is not None:
                legacy = _raw_config(path).get("model")
                if isinstance(legacy, str) and legacy:  # `model: <name>` form: make it a block first
                    atomic_roundtrip_yaml_update(config_path, "model", {"default": legacy})
                # Core's one selection shape: syncs base_url/api_mode to the new route and drops the old
                # provider's inline key, key pointer and context pin (#25106), comment-preserving.
                persist_model_selection(selection, config_path)
            if reasoning is not _KEEP:
                atomic_roundtrip_yaml_update(config_path, "agent.reasoning_effort", reasoning)  # None removes

        return self._write(name, etag, apply)

    async def create(self, body: dict) -> dict:
        name = body.get("name")
        if not isinstance(name, str) or name == "default":
            raise ProfileError(400, "invalid profile name")
        validated_name(name)
        display_name = _str_field(body, "display_name", DISPLAY_NAME_MAX)
        description = _str_field(body, "description", DESCRIPTION_MAX)
        clone_from = body.get("clone_from")
        if clone_from is not None:
            if not isinstance(clone_from, str):
                raise ProfileError(400, "invalid clone_from")
            validated_name(clone_from, existing=True)
        return await asyncio.to_thread(self._create, name, display_name, description, clone_from)

    def _create(self, name: str, display_name, description, clone_from) -> dict:
        core = _core()
        if clone_from is not None and not core.profile_exists(clone_from):
            raise ProfileError(400, "clone source not found")
        try:
            # Core `--clone-from`: config, SOUL, skills and memories; messaging channels are stripped and cron is
            # never copied. The dashboard maps the same exceptions (exists -> here 409, bad input -> 400).
            path = core.create_profile(name=name, clone_from=clone_from, clone_config=clone_from is not None)
        except FileExistsError:
            raise ProfileError(409, "profile exists")
        except (ValueError, FileNotFoundError):
            raise ProfileError(400, "invalid profile")
        reserve_confirmed = _settle_clone(name, path) if clone_from is not None else None
        # Best-effort like the dashboard: the profile exists now, so a hiccup here must not fail the create.
        with contextlib.suppress(Exception):
            if clone_from is None:
                core.seed_profile_skills(path, quiet=True)
            if not core.check_alias_collision(name):
                core.create_wrapper_script(name)
        if display_name or description:
            try:
                core.write_profile_meta(path, display_name=display_name or None, description=description or None,
                                        description_auto=False if description else None)
            except Exception as exc:
                logger.warning("hermes-app: profile meta write after create failed (%s)", type(exc).__name__)
        # null: no re-serve was needed; false: the host did not confirm it (it serves the fixed config at its
        # next serve of the profile).
        return {**_detail(name), "reserve_confirmed": reserve_confirmed}

    async def delete(self, name, body: dict, app_busy: int = 0) -> dict:
        validated_name(name, existing=True)
        confirm = body.get("confirm_name")
        if not isinstance(confirm, str) or confirm != name:
            raise ProfileError(400, "confirm_name does not match")
        if name == "default":
            raise ProfileError(400, "default profile", blocked_reason="default")
        check = await asyncio.to_thread(self._delete_check, name)
        if check["blocked_reason"] == "routed":
            raise ProfileError(409, "profile routed", blocked_reason="routed",
                               routed_channels=check["routed_channels"])
        core = _core()
        if name != "default":  # delete unserves the profile: refused while its turns run (as park)
            await asyncio.to_thread(_refuse_if_live, name, app_busy)
        try:
            # Off the loop: delete stops gateways (polling up to 10 s), asks this host's control socket to unserve
            # the profile, and removes the tree.
            await asyncio.to_thread(core.delete_profile, name, yes=True)
        except core.ProfileIdentitySettlementPending:
            # Dashboard semantics: the directory is gone, only identity settlement is pending -> still ok.
            self._catalogs.pop(name, None)
            return {"ok": True, "name": name, "settlement_pending": True}
        except FileNotFoundError:
            raise ProfileError(404, "not found")
        except ValueError:
            raise ProfileError(400, "cannot delete")
        except Exception as exc:
            logger.error("hermes-app: profile delete failed (%s)", type(exc).__name__)  # type only: no paths
            raise ProfileError(500, "delete failed")
        self._catalogs.pop(name, None)
        return {"ok": True, "name": name, "settlement_pending": False}

    # -- park / unpark (core `hermes -p <name> gateway stop|start` for a multiplexed profile) --------------

    async def park(self, name, app_busy: int = 0) -> dict:
        validated_name(name, existing=True)
        return await asyncio.to_thread(self._lifecycle, name, True, app_busy)

    async def unpark(self, name) -> dict:
        validated_name(name, existing=True)
        return await asyncio.to_thread(self._lifecycle, name, False)

    def _lifecycle(self, name: str, park: bool, app_busy: int = 0) -> dict:
        """Mirrors ``hermes_cli/gateway_profile_lifecycle.py``: the ``gateway.parked`` marker carries the intent
        (written before the unserve so the periodic rescan cannot re-add it, removed before the serve), and
        the host's answer is judged like its ``ack_confirmed``, with the host's "not served" / "already served"
        no-ops counted as done so both verbs are idempotent. The host is this plugin's own default gateway;
        control-socket calls block on it, so they run on a worker thread.

        Guard, as core's stop: a profile with a gateway process of its own (``find_gateway_pids``) keeps that
        process's lifecycle and is refused. Unlike core's CLI (which falls back to a plain stop), a profile the
        host does not serve right now is still parked: the marker keeps the host from serving it later."""
        core = _core()
        path = _resolve(name)
        if name == "default":
            raise ProfileError(400, "default profile", blocked_reason="default")
        if core.profile_is_standalone(path):
            raise ProfileError(400, "standalone profile", blocked_reason="standalone")
        marker = core.parked_marker_path(path)
        host = core.get_profile_dir("default")
        if park and _own_gateway_pids(path):
            raise ProfileError(400, "profile gateway running", blocked_reason="profile_gateway_running")
        if park:
            _refuse_if_live(name, app_busy)  # as core's stop: never cut running turns (the marker stays untouched)
            marker.touch()
            confirmed = _host_done(_host_unserve(host, name), "unserved", name)
            return {"parked": True, "served": not confirmed, "confirmed": confirmed}
        marker.unlink(missing_ok=True)
        confirmed = _host_done(_host_serve(host, name), "served", name)
        return {"parked": False, "served": confirmed, "confirmed": confirmed}


from . import memory  # noqa: E402 -- last: memory imports this module; not in the handler, see http_common
