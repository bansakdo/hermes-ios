"""MCP servers of a profile for the app: list, inspect, add, toggle, filter tools, test and delete through core
``hermes_cli.mcp_config`` (the same helpers and lock nesting as the core dashboard's MCP router).

Every core call goes through ``CoreMcp`` (swapped for a fake in tests) and runs off the event loop inside the
profile's runtime scope. Writes nest ``ProfilesService._write_lock`` -> ``profiles._runtime_scope`` ->
``CONFIG_MUTATION_LOCK``; a test or reconnect after an ``.env`` write enters a fresh scope so it sees the new value.

Secrets (bearer tokens, stdio env values, headers) live only in the profile's ``.env``: responses carry env names,
a masked url and redacted args; logs carry the exception type and the server name only.

stdio (command) servers run a command on the host, so the server enforces: never created enabled, tested right
after the disabled save, and enabled only with a passing test of the current config (``fingerprint``). Test
records are in memory: after a restart a stdio server must be tested again before it can be enabled.

A write answers without waiting out a slow reconnect: the reload gets ``RELOAD_WAIT`` seconds, then keeps running
in the background and the answer says ``reloaded: false`` (the gateway's 60 s housekeeping reconcile catches up
either way). A profile the gateway does not serve is never reloaded here: that would start its MCP servers (stdio
commands too) inside the gateway for nobody.
"""
import asyncio
import contextlib
import hashlib
import json
import logging
import re
import shlex
import time
from pathlib import Path
from typing import Awaitable, Callable, Iterable, Optional
from urllib.parse import parse_qsl, quote, urlsplit, urlunsplit

from .profiles import ProfileError, ProfilesService, _raw_config, _resolve, _runtime_scope, validated_name

logger = logging.getLogger(__name__)

SERVER_RE = re.compile(r"[A-Za-z0-9_-]{1,64}")
ENV_KEY_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]{0,63}")
URL_MAX = 2048
COMMAND_MAX = 1024
ARGS_MAX, ARG_MAX = 64, 1024
ENV_MAX, ENV_VALUE_MAX = 32, 4096
BEARER_MAX = 4096
TOOLS_MAX, TOOL_NAME_MAX = 1000, 256
TEST_ERROR_MAX = 300
_STATUSES = {"connected", "connecting", "failed", "disabled", "lazy", "configured"}
_FINGERPRINT_SKIP = ("enabled", "disabled", "tools")
_ENV_REF_RE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}")
_SECRET_FLAG_RE = re.compile(r"(?i)^--?[\w-]*(token|key|secret|passw(or)?d|auth|credential|bearer)[\w-]*$")
_APP_PLATFORM = "hermes-app"
_AUTH_ERROR_RE = re.compile(
    r"\b(401|403|unauthori[sz]ed|forbidden|oauth|auth|authentication|authorization|credentials?|"
    r"(invalid|expired|missing) (access |bearer )?token|token (invalid|expired|missing|required))\b")
_MCP_PROBE = "__hermes_app_mcp_probe__"  # stand-in enabled server: is the default MCP merge on for app turns?
RELOAD_WAIT = 5.0  # seconds a write waits for its reconnect before answering reloaded: false
# A path segment that looks like a token: long, url-safe, letters and digits mixed (``/mcp/<key>/sse``).
_TOKEN_SEGMENT_RE = re.compile(r"(?=[^/]*[0-9])(?=[^/]*[A-Za-z])[A-Za-z0-9._~+=-]{16,}")


class ToolError(Exception):
    """An API-level failure: HTTP status, short error code, and optional extra response fields (as ProfileError)."""

    def __init__(self, status: int, error: str, **extra):
        super().__init__(error)
        self.status, self.error, self.extra = status, error, extra


# -- pure helpers -------------------------------------------------------------------------------------------------

def fingerprint(cfg: dict) -> str:
    """What a stdio test vouches for: the server config minus its on/off state and tool filter."""
    body = {k: v for k, v in cfg.items() if k not in _FINGERPRINT_SKIP}
    return hashlib.sha256(json.dumps(body, sort_keys=True, default=str).encode()).hexdigest()[:32]


def classify_error(text: Optional[str]) -> Optional[str]:
    """``timeout`` | ``auth`` | ``other`` for a connect/test error text; None without one."""
    if not text:
        return None
    lowered = str(text).lower()
    if "timed out" in lowered or "timeout" in lowered or "time out" in lowered:
        return "timeout"
    if _AUTH_ERROR_RE.search(lowered):
        return "auth"
    return "other"


def _redact_text(text) -> str:
    """Generic secret redaction, forced on (``security.redact_secrets`` off must not leak to the app)."""
    try:
        from agent.redact import redact_sensitive_text
        return redact_sensitive_text(str(text), force=True)
    except Exception:
        return "***"


def _redact_probe(text) -> str:
    """Core's probe-text redaction (credential headers, bearer spans), then the generic one."""
    try:
        from hermes_cli.mcp_config import redact_mcp_probe_text
        return redact_mcp_probe_text(text)
    except Exception:
        return _redact_text(text)


def _public_path(path: str) -> str:
    """The path with every token-looking segment replaced with ``…``."""
    return "/".join("…" if _TOKEN_SEGMENT_RE.fullmatch(seg) else seg for seg in path.split("/"))


def public_url(url: str) -> str:
    """The url without userinfo or fragment, every query value and token-looking path segment replaced with ``…``."""
    try:
        parts = urlsplit(str(url))
        host = parts.hostname or ""
        if ":" in host:
            host = f"[{host}]"
        netloc = f"{host}:{parts.port}" if parts.port else host
        query = "&".join(f"{quote(k, safe='')}=…" for k, _ in parse_qsl(parts.query, keep_blank_values=True))
        return _redact_text(urlunsplit((parts.scheme, netloc, _public_path(parts.path), query, "")))
    except Exception:
        return ""


def _redact_args(args) -> list[str]:
    """Each argument redacted; the value after a secret-looking flag (``--token x``, ``--api-key=x``) masked."""
    out: list[str] = []
    mask_next = False
    for arg in args if isinstance(args, list) else []:
        arg = str(arg)
        if mask_next:
            out.append("***")
            mask_next = False
            continue
        flag, eq, _value = arg.partition("=")
        if _SECRET_FLAG_RE.match(flag):
            if eq:
                out.append(f"{flag}=***")
                continue
            mask_next = True
        out.append(_redact_text(arg))
    return out


def _command_line(cfg: dict) -> str:
    return shlex.join([_redact_text(cfg.get("command") or ""), *_redact_args(cfg.get("args") or [])])


def _enabled(cfg: dict) -> bool:
    from tools.mcp.models import mcp_server_enabled
    return mcp_server_enabled(cfg)


def _transport(cfg: dict) -> str:
    return "http" if cfg.get("url") else "stdio"


def _auth(cfg: dict) -> str:
    if cfg.get("auth") == "oauth":
        return "oauth"
    headers = cfg.get("headers")
    if isinstance(headers, dict) and any(str(k).lower() == "authorization" for k in headers):
        return "bearer"
    return "none"


def _tools_filter(cfg: dict) -> Optional[dict]:
    tools = cfg.get("tools")
    if not isinstance(tools, dict):
        return None
    if isinstance(tools.get("include"), list):
        return {"include": [str(t) for t in tools["include"]]}
    if isinstance(tools.get("exclude"), list):
        return {"exclude": [str(t) for t in tools["exclude"]]}
    return None


def _tool_rows(tools) -> list[dict]:
    return [{"name": str(t.get("name") or ""), "description": str(t.get("description") or "")}
            for t in tools or [] if isinstance(t, dict)]


def _env_refs(cfgs: Iterable) -> set[str]:
    """Every ``${VAR}`` a server config refers to (headers, env, anywhere)."""
    return {ref for cfg in cfgs for ref in _ENV_REF_RE.findall(json.dumps(cfg, default=str))}


def _env_prefix(core, server: str) -> str:
    """``MCP_<NAME>_ENV_``: the stdio env slots of a server, NAME normalized like core ``_env_key_for_server``."""
    return core.env_key(server)[: -len("API_KEY")] + "ENV_"


def _invalid(field: str) -> ToolError:
    return ToolError(400, "invalid", field=field)


def _clean_str(value, limit: int) -> Optional[str]:
    """Stripped string within ``limit`` with no NUL/CR/LF, else None."""
    if not isinstance(value, str):
        return None
    value = value.strip()
    if len(value) > limit or any(c in value for c in "\x00\r\n"):
        return None
    return value


def _absent(value) -> bool:
    return value is None or value == "" or value == [] or value == {}


def _parse_create(body) -> dict:
    """Validate a create body into ``{server, transport, enabled, url, bearer, command, args, env}``."""
    if not isinstance(body, dict):
        raise _invalid("body")
    server = body.get("name")
    if not isinstance(server, str) or not SERVER_RE.fullmatch(server):
        raise _invalid("name")
    transport = body.get("transport")
    if transport not in ("http", "stdio"):
        raise _invalid("transport")
    enabled = body.get("enabled")
    if enabled is not None and not isinstance(enabled, bool):
        raise _invalid("enabled")
    spec = {"server": server, "transport": transport, "enabled": enabled,
            "url": None, "bearer": None, "command": None, "args": [], "env": {}}
    if transport == "http":
        for key in ("command", "args", "env"):
            if not _absent(body.get(key)):
                raise _invalid(key)
        url = _clean_str(body.get("url"), URL_MAX)
        try:
            parts = urlsplit(url) if url else None
            ok = parts is not None and parts.scheme in ("http", "https") and bool(parts.hostname) \
                and not any(c.isspace() for c in url)
        except ValueError:
            ok = False
        if not ok:
            raise _invalid("url")
        spec["url"] = url
        token = body.get("bearer_token")
        if not _absent(token):
            token = _clean_str(token, BEARER_MAX)
            bare = token[7:].strip() if token and token[:7].lower() == "bearer " else token
            if not bare or bare.lower() == "bearer":
                raise _invalid("bearer_token")
            spec["bearer"] = token
        return spec
    if enabled:
        raise ToolError(400, "stdio_must_start_disabled")
    for key in ("url", "bearer_token"):
        if not _absent(body.get(key)):
            raise _invalid(key)
    command = _clean_str(body.get("command"), COMMAND_MAX)
    if not command:
        raise _invalid("command")
    spec["command"] = command
    args = body.get("args")
    if args is not None:
        if not isinstance(args, list) or len(args) > ARGS_MAX or not all(
                isinstance(a, str) and len(a) <= ARG_MAX and "\x00" not in a for a in args):
            raise _invalid("args")
        spec["args"] = list(args)
    env = body.get("env")
    if env is not None:
        if not isinstance(env, dict) or len(env) > ENV_MAX or not all(
                isinstance(k, str) and ENV_KEY_RE.fullmatch(k) and isinstance(v, str) and len(v) <= ENV_VALUE_MAX
                and "\x00" not in v for k, v in env.items()):
            raise _invalid("env")
        spec["env"] = dict(env)
    return spec


def _tool_list(body: dict, key: str) -> Optional[list]:
    value = body.get(key)
    if value is None:
        return None
    if not isinstance(value, list) or len(value) > TOOLS_MAX or not all(
            isinstance(t, str) and t.strip() and len(t) <= TOOL_NAME_MAX for t in value):
        raise _invalid(key)
    return [t.strip() for t in value]


def _label(server) -> str:
    """A server name fit for a log line (a well-formed name, else ``-``)."""
    return server if isinstance(server, str) and SERVER_RE.fullmatch(server) else "-"


@contextlib.contextmanager
def _guard(op: str, server: Optional[str]):
    """API errors pass; any other exception from core is a 500 whose log names the exception type only."""
    try:
        yield
    except (ToolError, ProfileError):
        raise
    except Exception as exc:
        logger.warning("hermes-app: MCP %s failed for server %s (%s)", op, _label(server), type(exc).__name__)
        raise ToolError(500, "tools unavailable") from None


def _core_write(field: str, fn: Callable, *args):
    """A core write with its documented exceptions mapped: KeyError 404, PermissionError 409, ValueError 400."""
    try:
        return fn(*args)
    except KeyError:
        raise ToolError(404, "not found") from None
    except PermissionError:
        raise ToolError(409, "managed") from None
    except ValueError:
        raise _invalid(field) from None


# -- core adapter -------------------------------------------------------------------------------------------------

class CoreMcp:
    """Thin seam over core MCP internals. Every method blocks; the caller holds the profile scope (and, for
    writes, the locks)."""

    def servers(self) -> tuple[dict[str, dict], dict[str, Optional[str]]]:
        """Servers as written in the profile's config.yaml (``${VAR}`` templates kept, never expanded values:
        fingerprints, details and .env cleanup all work on the template), plus plugin-provided ones."""
        from hermes_cli.config import read_raw_config
        from hermes_cli.mcp_config import _get_mcp_servers, server_configs_with_sources
        return server_configs_with_sources(_get_mcp_servers(read_raw_config()))

    def validate(self, name: str, cfg: dict) -> list[str]:
        from hermes_cli.mcp_security import validate_mcp_server_entry
        return list(validate_mcp_server_entry(name, cfg))

    def save(self, name: str, cfg: dict) -> bool:
        from hermes_cli.mcp_config import _save_mcp_server
        return bool(_save_mcp_server(name, cfg))

    def remove(self, name: str) -> bool:
        from hermes_cli.mcp_config import _remove_mcp_server
        return bool(_remove_mcp_server(name))

    def set_enabled(self, name: str, enabled: bool) -> bool:
        from hermes_cli.mcp_config import save_mcp_server_enabled
        return save_mcp_server_enabled(name, enabled)

    def set_tools(self, name: str, include: Optional[list], exclude: Optional[list]) -> Optional[dict]:
        from hermes_cli.mcp_config import save_mcp_server_tools_filter
        return save_mcp_server_tools_filter(name, include=include, exclude=exclude)

    @staticmethod
    def _require_env_writable(key: str, action: str = "set") -> None:
        from hermes_cli.config import require_env_writable
        try:
            require_env_writable(key, action)
        except ValueError:  # the .env write lock: core's own writers would skip silently
            raise PermissionError("env write refused") from None

    def save_bearer(self, name: str, token: str) -> dict:
        from hermes_cli.mcp_config import _save_bearer_auth_token
        self._require_env_writable(self.env_key(name))
        return _save_bearer_auth_token(name, token)

    def save_env(self, key: str, value: str) -> None:
        from hermes_cli.config import save_env_value
        self._require_env_writable(key)
        save_env_value(key, value)

    def remove_env(self, key: str) -> None:
        from hermes_cli.config import remove_env_value
        self._require_env_writable(key, "remove")
        remove_env_value(key)

    def env_key(self, name: str) -> str:
        from hermes_cli.mcp_config import _env_key_for_server
        return _env_key_for_server(name)

    def has_oauth_tokens(self, name: str) -> bool:
        from hermes_cli.mcp_config import _oauth_tokens_present
        return bool(_oauth_tokens_present(name))

    def probe(self, name: str, cfg: dict, refresh: bool) -> dict:
        """Core's live-or-cold probe; a failed connect is ``{ok: False, error}`` with the error redacted."""
        from hermes_cli.mcp_config import probe_or_live_mcp_server
        try:
            return probe_or_live_mcp_server(name, cfg, refresh=refresh)
        except Exception as exc:
            try:
                from hermes_cli.mcp_config import _probe_failure_reason
                error = _probe_failure_reason(exc)
            except Exception:
                error = _redact_probe(exc)
            return {"ok": False, "error": error, "tools": [], "oauth_needed": False}

    def live_tools(self, name: str) -> Optional[list[dict]]:
        """Tools of a live connected server (no connect), visible the way ``probe_or_live_mcp_server`` sees them."""
        from agent.secret_scope import is_multiplex_active
        from hermes_constants import get_process_hermes_home, hermes_home_key
        from tools.mcp.schema import get_live_mcp_server_tools
        include_runtime = is_multiplex_active() or hermes_home_key() == hermes_home_key(get_process_hermes_home())
        live = get_live_mcp_server_tools(name, include_runtime=include_runtime)
        return live["tools"] if live is not None else None

    def status(self, profile_dir: Path) -> list[dict]:
        from tools.mcp.manager import get_mcp_manager
        return get_mcp_manager(profile_dir).status()

    def reload(self, profile_dir: Path) -> bool:
        """Reconnect this profile's MCP servers now (the gateway's own reload order); False when it did not run.
        The gateway's 60 s housekeeping reconcile catches up either way."""
        try:
            from tools.mcp.auth import suppress_interactive_oauth
            from tools.mcp.manager import get_mcp_manager
            manager = get_mcp_manager(profile_dir)
            with suppress_interactive_oauth():
                manager.retry_connections_now()
                manager.reconcile()
            return True
        except Exception as exc:
            logger.warning("hermes-app: MCP reload for a profile failed (%s)", type(exc).__name__)
            return False

    def remove_oauth(self, name: str) -> None:
        from tools.mcp.auth.coordinator import get_manager
        get_manager().remove(name)

    def app_chats_use_mcp(self, profile_name: str, profile_dir: Path) -> str:
        """Do this profile's app turns get its enabled MCP servers: ``all`` | ``some`` | ``none``. The app turn's
        toolset list is ``profiles.app_turn_toolsets`` for a named profile, the saved/default
        ``platform_toolsets.hermes-app`` for the default one; core ``_get_platform_tools`` (its
        ``_merge_mcp_servers``) resolves it. A stand-in enabled server tells whether the default merge (every
        enabled server, today's and tomorrow's) applies or only listed servers do."""
        from tools.toolsets import _get_platform_tools, enabled_mcp_server_names
        from .profiles import app_turn_toolsets
        cfg = dict(_raw_config(profile_dir))
        if profile_name != "default":
            override = app_turn_toolsets(profile_dir)
            if override is not None:
                saved = cfg.get("platform_toolsets")
                cfg["platform_toolsets"] = {**(saved if isinstance(saved, dict) else {}), _APP_PLATFORM: override}
        enabled = enabled_mcp_server_names(cfg)
        servers = cfg.get("mcp_servers")
        cfg["mcp_servers"] = {**(servers if isinstance(servers, dict) else {}), _MCP_PROBE: {"command": "true"}}
        used = _get_platform_tools(cfg, _APP_PLATFORM)
        if _MCP_PROBE in used:
            return "all"
        hit = enabled & used
        if not hit:
            return "none"
        return "all" if hit == enabled else "some"


# -- service ------------------------------------------------------------------------------------------------------

class McpService:
    """The MCP API of a profile. ``core`` is swappable in tests; ``clock`` stamps test records."""

    def __init__(self, profiles: ProfilesService, core: Optional[CoreMcp] = None,
                 clock: Callable[[], float] = time.time,
                 served: Optional[Callable[[], Awaitable[Iterable[str]]]] = None, reload_wait: float = RELOAD_WAIT):
        """``served`` names the profiles the gateway serves (None: every profile counts as served)."""
        self._profiles = profiles
        self._core = core if core is not None else CoreMcp()
        self._clock = clock
        self._served = served
        self._reload_wait = reload_wait
        self._background: set[asyncio.Future] = set()  # reloads still running after their write answered
        # (profile, server) -> (fingerprint, ok, at) of the last test; its error_kind kept beside it.
        self._tests: dict[tuple[str, str], tuple[str, bool, float]] = {}
        self._test_errors: dict[tuple[str, str], Optional[str]] = {}

    # -- plumbing -------------------------------------------------------------------------------------------------

    def _locked(self, name: str, server: Optional[str], op: str, fn: Callable[[Path], object]):
        """A worker-thread callable: app write lock -> profile dir -> runtime scope -> core config mutation lock."""
        def run():
            with self._profiles._write_lock:
                path = _resolve(name)
                with _guard(op, server):
                    from hermes_cli.config_backend import CONFIG_MUTATION_LOCK
                    with _runtime_scope(path), CONFIG_MUTATION_LOCK:
                        return fn(path)
        return run

    def _scoped(self, name: str, server: Optional[str], op: str, fn: Callable[[Path], object]):
        """A worker-thread callable for reads (and probes): the profile's runtime scope only."""
        def run():
            path = _resolve(name)
            with _guard(op, server), _runtime_scope(path):
                return fn(path)
        return run

    async def _reload(self, name: str) -> bool:
        """Reconnect in a fresh scope after a write; never fails the user's action. False when the profile is not
        served, the reload failed, or it is still running after ``reload_wait`` seconds (it then finishes in the
        background)."""
        if self._served is not None:
            try:
                if name not in set(await self._served()):
                    return False
            except Exception:
                return False
        task = asyncio.ensure_future(asyncio.to_thread(self._scoped(name, None, "reload", self._core.reload)))
        task.add_done_callback(lambda t: t.cancelled() or t.exception())  # a late failure is logged, not raised
        try:
            return bool(await asyncio.wait_for(asyncio.shield(task), self._reload_wait))
        except asyncio.TimeoutError:
            self._background.add(task)
            task.add_done_callback(self._background.discard)
            return False
        except Exception:
            return False

    @staticmethod
    def _server_name(server) -> str:
        if not isinstance(server, str) or not server or len(server) > 256:
            raise ToolError(404, "not found")
        return server

    @staticmethod
    def _lookup(servers: dict, server: str) -> dict:
        cfg = servers.get(server)
        if not isinstance(cfg, dict):
            raise ToolError(404, "not found")
        return cfg

    def _summary(self, server: str, cfg: dict, plugin: Optional[str], st: Optional[dict]) -> dict:
        enabled = _enabled(cfg)
        auth = _auth(cfg)
        st = st if isinstance(st, dict) else {}
        status = st.get("status") if st.get("status") in _STATUSES else "configured"
        if not enabled:
            status = "disabled"
        error_kind = None
        if enabled and status != "connected" and (
                st.get("needs_auth") or (auth == "oauth" and not self._core.has_oauth_tokens(server))):
            status = "needs_login"
        elif status == "failed":
            error_kind = classify_error(_redact_probe(st.get("error") or "")) or "other"
        tools = st.get("tools")
        return {"name": server, "transport": _transport(cfg), "source": "plugin" if plugin else "config",
                "plugin": plugin or None, "enabled": enabled, "status": status, "error_kind": error_kind,
                "tool_count": tools if isinstance(tools, int) and not isinstance(tools, bool) else 0, "auth": auth}

    def _last_test(self, name: str, server: str, cfg: dict) -> Optional[dict]:
        record = self._tests.get((name, server))
        if record is None or record[0] != fingerprint(cfg):  # a test of another config says nothing about this one
            return None
        return {"ok": record[1], "error_kind": self._test_errors.get((name, server)), "at": record[2]}

    def _detail_in_scope(self, name: str, server: str, path: Path) -> dict:
        """McpDetail; caller holds the profile scope."""
        servers, plugins = self._core.servers()
        cfg = self._lookup(servers, server)
        statuses = {s.get("name"): s for s in self._core.status(path) if isinstance(s, dict)}
        summary = self._summary(server, cfg, plugins.get(server), statuses.get(server))
        live = self._core.live_tools(server) if summary["status"] == "connected" else None
        env = cfg.get("env") if isinstance(cfg.get("env"), dict) else {}
        return {**summary,
                "url": public_url(cfg["url"]) if cfg.get("url") else None,
                "command": _redact_text(cfg["command"]) if cfg.get("command") else None,
                "args": _redact_args(cfg.get("args") or []),
                "env_keys": sorted(str(k) for k in env),
                "tools_filter": _tools_filter(cfg),
                "tools": _tool_rows(live) if live is not None else None,
                "last_test": self._last_test(name, server, cfg)}

    def _record_test(self, name: str, server: str, cfg: dict, raw) -> dict:
        """TestResult from a probe answer (or exception), recorded against the probed config's fingerprint."""
        if isinstance(raw, BaseException) or not isinstance(raw, dict):
            raw = {"ok": False, "error": _redact_probe(raw), "tools": []}
        ok = bool(raw.get("ok"))
        needs_login = bool(raw.get("oauth_needed")) and not ok
        error = None if ok else (_redact_probe(raw.get("error") or "")[:TEST_ERROR_MAX] or None)
        error_kind = None if ok else ("auth" if needs_login else classify_error(error) or "other")
        self._tests[(name, server)] = (fingerprint(cfg), ok, self._clock())
        self._test_errors[(name, server)] = error_kind
        return {"ok": ok, "error_kind": error_kind, "error": error,
                "tools": _tool_rows(raw.get("tools")) if ok else [], "needs_login": needs_login}

    async def _probe(self, name: str, server: str, cfg: dict, refresh: bool) -> dict:
        def run(_path):
            try:
                return self._core.probe(server, cfg, refresh)
            except Exception as exc:
                logger.warning("hermes-app: MCP test failed for server %s (%s)", _label(server), type(exc).__name__)
                return exc
        return self._record_test(name, server, cfg, await asyncio.to_thread(self._scoped(name, server, "test", run)))

    async def _after_write(self, name: str, server: str) -> dict:
        """``{server, reloaded}``; the write is done, so a failed detail read is ``server: None`` (the app reads
        the detail again), never a failed answer."""
        reloaded = await self._reload(name)
        try:
            detail = await self._detail(name, server)
        except (ToolError, ProfileError):  # _guard logged a core failure already
            detail = None
        return {"server": detail, "reloaded": reloaded}

    async def _detail(self, name: str, server: str) -> dict:
        return await asyncio.to_thread(
            self._scoped(name, server, "detail", lambda path: self._detail_in_scope(name, server, path)))

    # -- reads ----------------------------------------------------------------------------------------------------

    async def list(self, name) -> dict:
        validated_name(name, existing=True)

        def read(path):
            servers, plugins = self._core.servers()
            statuses = {s.get("name"): s for s in self._core.status(path) if isinstance(s, dict)}
            rows = [self._summary(n, cfg, plugins.get(n), statuses.get(n))
                    for n, cfg in servers.items() if isinstance(cfg, dict)]
            rows.sort(key=lambda r: (not r["enabled"], r["name"]))
            return {"servers": rows, "app_chats_use_mcp": self._core.app_chats_use_mcp(name, path)}

        return await asyncio.to_thread(self._scoped(name, None, "list", read))

    async def detail(self, name, server) -> dict:
        validated_name(name, existing=True)
        server = self._server_name(server)
        return await self._detail(name, server)

    # -- writes ---------------------------------------------------------------------------------------------------

    async def create(self, name, body: dict) -> dict:
        """``{server, test, reloaded}``; a stdio add also returns ``stdio_added`` (for the route's inbox record,
        stripped from the response)."""
        validated_name(name, existing=True)
        spec = _parse_create(body)
        server, core = spec["server"], self._core

        def write(_path) -> dict:
            servers, plugins = core.servers()
            if plugins.get(server):
                raise ToolError(409, "plugin_owned")
            # Same name, or one sharing its .env slots: core folds "a-b" and "a_b" into MCP_A_B_*, and a server's
            # bearer slot MCP_<B>_API_KEY can spell another's env slot MCP_<A>_ENV_<K>.
            taken = {core.env_key(n) for n in servers} | _env_refs(servers.values())
            mine = {core.env_key(server)} | {_env_prefix(core, server) + key for key in spec["env"]}
            if server in servers or mine & taken:
                raise ToolError(409, "exists")
            if spec["transport"] == "http":
                cfg: dict = {"url": spec["url"]}
                if spec["bearer"]:
                    cfg["headers"] = {"Authorization": "Bearer ${%s}" % core.env_key(server)}
            else:
                cfg = {"command": spec["command"]}
                if spec["args"]:
                    cfg["args"] = spec["args"]
                if spec["env"]:
                    cfg["env"] = dict(spec["env"])  # real values: the validator must see what will run
            if spec["enabled"] is False or spec["transport"] == "stdio":
                cfg["enabled"] = False
            reasons = core.validate(server, cfg)
            if reasons:
                raise ToolError(400, "rejected", reasons=[str(r) for r in reasons])
            written: list[str] = []
            try:
                if spec["bearer"]:
                    cfg["headers"] = _core_write("bearer_token", core.save_bearer, server, spec["bearer"])
                    written.append(core.env_key(server))
                if spec["env"]:
                    prefix = _env_prefix(core, server)
                    for key, value in spec["env"].items():
                        _core_write("env", core.save_env, prefix + key, value)
                        written.append(prefix + key)
                    cfg["env"] = {key: "${%s}" % (prefix + key) for key in spec["env"]}
                if not core.save(server, cfg):
                    raise ToolError(400, "rejected", reasons=[])
            except BaseException:
                for key in written:  # no orphaned secrets for a server that was not added
                    with contextlib.suppress(Exception):
                        core.remove_env(key)
                raise
            return cfg

        cfg = await asyncio.to_thread(self._locked(name, server, "create", write))
        test = None
        if spec["transport"] == "stdio":
            try:  # the server is saved: a probe that cannot start is a failed test, not a failed add
                test = await self._probe(name, server, cfg, refresh=True)  # fresh scope: sees the new .env values
            except (ToolError, ProfileError):
                test = None
        out: dict = {**await self._after_write(name, server), "test": test}
        if spec["transport"] == "stdio":
            out["stdio_added"] = {"command_line": _command_line(cfg), "env_keys": sorted(spec["env"]),
                                  "test_ok": bool(test and test["ok"])}
        return out

    async def set_enabled(self, name, server, enabled) -> dict:
        """``{server, reloaded}``; turning a stdio server on from off also returns ``stdio_enabled`` (for the
        route's inbox record, stripped from the response)."""
        validated_name(name, existing=True)
        server = self._server_name(server)
        if not isinstance(enabled, bool):
            raise _invalid("enabled")

        def write(_path) -> Optional[dict]:
            servers, _plugins = self._core.servers()
            cfg = self._lookup(servers, server)
            stdio = _transport(cfg) == "stdio"
            if enabled and stdio:
                record = self._tests.get((name, server))
                if record is None or not record[1] or record[0] != fingerprint(cfg):
                    raise ToolError(409, "test_required")
            was_enabled = _enabled(cfg)
            _core_write("enabled", self._core.set_enabled, server, enabled)
            if not (enabled and stdio and not was_enabled):
                return None
            env = cfg.get("env") if isinstance(cfg.get("env"), dict) else {}
            return {"command_line": _command_line(cfg), "env_keys": sorted(str(k) for k in env)}

        turned_on = await asyncio.to_thread(self._locked(name, server, "enable", write))
        out = await self._after_write(name, server)
        if turned_on:
            out["stdio_enabled"] = turned_on
        return out

    async def set_tools(self, name, server, body: dict) -> dict:
        validated_name(name, existing=True)
        server = self._server_name(server)
        if not isinstance(body, dict):
            raise _invalid("body")
        include, exclude = _tool_list(body, "include"), _tool_list(body, "exclude")

        def write(_path):
            servers, _plugins = self._core.servers()
            self._lookup(servers, server)
            _core_write("tools", self._core.set_tools, server, include, exclude)

        await asyncio.to_thread(self._locked(name, server, "tools", write))
        return await self._after_write(name, server)

    async def test(self, name, server) -> dict:
        """TestResult. A disabled server gets a cold probe; an enabled one its live tools first."""
        validated_name(name, existing=True)
        server = self._server_name(server)

        def read(_path):
            servers, _plugins = self._core.servers()
            return self._lookup(servers, server)

        cfg = await asyncio.to_thread(self._scoped(name, server, "test", read))
        return await self._probe(name, server, cfg, refresh=not _enabled(cfg))

    async def delete(self, name, server) -> dict:
        """``{deleted, reloaded}``: also drops the .env slots this feature writes and the server's OAuth tokens."""
        validated_name(name, existing=True)
        server = self._server_name(server)
        core = self._core

        def write(_path):
            servers, plugins = core.servers()
            if plugins.get(server):
                raise ToolError(409, "plugin_owned")
            cfg = self._lookup(servers, server)
            if not core.remove(server):
                raise ToolError(404, "not found")
            if not any(core.env_key(n) == core.env_key(server) for n in servers if n != server):
                prefix = _env_prefix(core, server)
                env = cfg.get("env") if isinstance(cfg.get("env"), dict) else {}
                refs = {ref for value in env.values() for ref in _ENV_REF_RE.findall(str(value))
                        if ref.startswith(prefix)}
                for key in [core.env_key(server), *sorted(refs)]:
                    try:  # the server is gone already: a leftover slot is logged, not a failed delete
                        core.remove_env(key)
                    except Exception as exc:
                        logger.warning("hermes-app: MCP env cleanup failed for server %s (%s)",
                                       _label(server), type(exc).__name__)
            self._tests.pop((name, server), None)
            self._test_errors.pop((name, server), None)
            try:
                core.remove_oauth(server)
            except Exception as exc:
                logger.warning("hermes-app: MCP OAuth cleanup failed for server %s (%s)",
                               _label(server), type(exc).__name__)

        await asyncio.to_thread(self._locked(name, server, "delete", write))
        return {"deleted": True, "reloaded": await self._reload(name)}
