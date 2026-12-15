"""Plugin list/enable/keys and catalog install against a throwaway HERMES root with a fake core adapter; one
round trip uses the real core plugin helpers inside a temp profile. Never the real ~/.hermes, never a real
catalog install, no network, no gateway."""
import asyncio
import json
import pathlib
import sys
import threading
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from aiohttp.test_utils import TestClient, TestServer  # noqa: E402
from gateway.config import PlatformConfig  # noqa: E402
from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402

from hermes_app.adapter import HermesAppAdapter  # noqa: E402
from hermes_app.hub import Hub  # noqa: E402
from hermes_app.profiles import ProfilesService  # noqa: E402
from hermes_app.server import build_app  # noqa: E402
from hermes_app.store import Store  # noqa: E402
from hermes_app.tool_plugins import (  # noqa: E402
    PROTECTED, CorePlugins, PluginsService, activation_of, expected_activation)
from hermes_app.tool_routes import _TOOLS_PLUGINS  # noqa: E402
from tests.test_tool_mcp import McpTestBase, _write  # noqa: E402

SECRET = "plug-SECRET-81b3"  # gitleaks:allow
ITEM_FIELDS = {"key", "name", "version", "description", "source", "status", "protected", "removable", "env"}
ENTRY_FIELDS = {"name", "title", "description", "version", "tier", "installed", "requires_env", "missing_env",
                "expected_activation"}


def setUpModule():  # as test_server.py: build_app needs the platform registered, whatever ran before
    platform_registry.register(PlatformEntry(
        name="hermes-app", label="Hermes App", adapter_factory=HermesAppAdapter,
        check_fn=lambda: True, source="builtin"))


def tearDownModule():
    platform_registry.unregister("hermes-app")


def _entry(name, description="", requires_env=(), tools=(), middleware=(), title="", version="1.0.0"):
    """A catalog entry shaped like core ``PluginCatalogEntry.to_dict()``."""
    return {"name": name, "repo": f"https://github.com/x/{name}", "sha": "a" * 40, "description": description,
            "maintainer": "x", "tier": "community", "category": "desktop", "requires_hermes": "", "subdir": "",
            "docs_url": "", "version": version, "image": "", "screenshots": [], "readme": False, "platforms": [],
            "title": title, "onboarding": False, "default": False,
            "capabilities": {"provides_tools": list(tools), "provides_hooks": [],
                             "provides_middleware": list(middleware), "requires_env": list(requires_env)},
            "known_issues": []}


def _record(catalog_name):
    """A catalog install record shaped like core ``read_catalog_sidecar``."""
    return {"catalog_name": catalog_name, "repo": f"https://github.com/x/{catalog_name}", "sha": "a" * 40,
            "tier": "community", "pin": "a" * 40}


def _lock_state(profiles):
    """(app write lock held, CONFIG_MUTATION_LOCK held by this thread)."""
    from hermes_cli.config_backend import CONFIG_MUTATION_LOCK
    return profiles._write_lock.locked(), CONFIG_MUTATION_LOCK._is_owned()


class FakeCorePlugins:
    """Stand-in for CorePlugins, shaped like real core: discovery tuples use core source labels (``git`` for a
    user install with a .git dir), statuses are core strings (``"not enabled"`` with a space), results carry
    the keys core dashboard helpers return."""

    def __init__(self):
        self.plugins: list[tuple] = []
        self.manifests: dict[str, dict] = {}
        self.records: dict[str, dict] = {}
        self.statuses: dict[str, str] = {}
        self.env: dict[str, str] = {}
        self.entries: list[dict] = []
        self.catalog_error: Exception | None = None
        self.enable_result: dict | None = None
        self.remove_result: dict | None = None
        self.install_result: dict | None = None
        self.install_gate: threading.Event | None = None
        self.install_started = threading.Event()
        self.calls: list[str] = []
        self.homes: list[pathlib.Path] = []
        self.profiles = None  # set by the test base: lock states are recorded against it
        self.locks: dict[str, tuple[bool, bool]] = {}

    def _home(self, op=None):
        from hermes_constants import get_hermes_home
        self.homes.append(get_hermes_home().resolve())
        if op and self.profiles is not None:
            self.locks[op] = _lock_state(self.profiles)

    def discover(self):
        return list(self.plugins)

    def status(self, name, key, source, dir_path):
        return self.statuses.get(key, "not enabled")

    def manifest(self, dir_path):
        return dict(self.manifests.get(str(dir_path), {}))

    def env_specs(self, manifest):
        specs = []
        for entry in manifest.get("requires_env") or []:
            spec = {"name": entry} if isinstance(entry, str) else dict(entry)
            specs.append({**spec, "set": bool(self.env.get(spec["name"]))})
        return specs

    def env_is_set(self, name):
        return bool(self.env.get(name))

    def catalog_record(self, dir_path):
        return self.records.get(str(dir_path))

    def set_enabled(self, key, enabled):
        self._home("set_enabled")
        self.calls.append(f"set_enabled:{key}:{enabled}")
        if self.enable_result is not None:
            return dict(self.enable_result)
        return {"ok": True, "name": key, "unchanged": False, "restart_required": not enabled}

    def remove(self, name):
        self._home("remove")
        self.calls.append(f"remove:{name}")
        return dict(self.remove_result or {"ok": True, "name": name})

    def install(self, catalog_name):
        self._home("install")
        self.calls.append(f"install:{catalog_name}")
        self.install_started.set()
        if self.install_gate is not None:
            self.install_gate.wait(5)
        if self.install_result is not None:
            return dict(self.install_result)
        return {"ok": True, "plugin_name": catalog_name, "missing_env": [], "gateway_reloaded": True,
                "activation": {"name": catalog_name, "key": catalog_name, "activated_now": {},
                               "deferred": {"tools": ["t"]}}, "restart_required": False}

    def catalog(self):
        if self.catalog_error is not None:
            raise self.catalog_error
        return [dict(e) for e in self.entries]

    def save_env(self, key, value):
        self._home("save_env")
        self.calls.append(f"save_env:{key}")
        self.env[key] = value


class PluginTestBase(McpTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.pcore = FakeCorePlugins()
        self.pcore.profiles = ProfilesService()
        self.plugins = PluginsService(self.pcore.profiles, core=self.pcore)

    def seed(self):
        c = self.pcore
        c.plugins = [
            ("disk-cleanup", "0.2.0", "Clean disk", "bundled", "/b/disk-cleanup", "disk-cleanup"),
            ("notion", "1.4.0", "Notion tools", "git", "/u/notion", "notion"),
            ("mine", "0.1.0", "Local", "user", "/u/mine", "tools/mine"),
            ("ep", "2.0", "Entry point", "entrypoint", "ep_mod:plugin", "ep"),
            ("hermes-app", "0.1.0", "App", "user", "/u/hermes-app", "hermes-app"),
        ]
        c.records = {"/u/notion": _record("notion")}
        c.manifests = {
            "/u/notion": {"requires_env": [{"name": "NOTION_API_KEY", "description": "Notion key",
                                            "url": "https://notion.so", "secret": True}]},
            "/u/mine": {"requires_env": ["MINE_TOKEN"]},
            "/u/hermes-app": {"requires_env": ["HERMES_APP_TOKEN"]},
        }
        c.statuses = {"notion": "enabled", "hermes-app": "enabled", "disk-cleanup": "disabled"}
        c.env = {"HERMES_APP_TOKEN": SECRET}


class ListTests(PluginTestBase):
    async def test_list_sources_and_protected(self):
        self.seed()
        out = await self.plugins.list("work")
        rows = {r["key"]: r for r in out["plugins"]}
        for row in rows.values():
            self.assertEqual(set(row), ITEM_FIELDS)
        self.assertEqual(rows["disk-cleanup"]["source"], "bundled")
        self.assertEqual(rows["notion"]["source"], "catalog")
        self.assertEqual(rows["tools/mine"]["source"], "user")
        self.assertEqual(rows["ep"]["source"], "entrypoint")
        self.assertEqual(rows["hermes-app"]["source"], "user")
        self.assertEqual((rows["hermes-app"]["protected"], rows["hermes-app"]["removable"]), (True, False))
        self.assertIs(rows["disk-cleanup"]["removable"], False)
        self.assertIs(rows["ep"]["removable"], False)
        self.assertIs(rows["notion"]["removable"], True)
        self.assertIs(rows["tools/mine"]["removable"], True)
        self.assertEqual(rows["disk-cleanup"]["status"], "disabled")
        self.assertEqual(rows["tools/mine"]["status"], "not_enabled")
        self.assertEqual(rows["notion"]["env"], [{"name": "NOTION_API_KEY", "description": "Notion key",
                                                  "url": "https://notion.so", "set": False}])
        self.assertEqual(rows["tools/mine"]["env"], [{"name": "MINE_TOKEN", "description": "", "url": "",
                                                      "set": False}])
        self.assertEqual(rows["hermes-app"]["env"][0]["set"], True)
        self.assertNotIn(SECRET, json.dumps(out))
        statuses = [r["status"] == "enabled" for r in out["plugins"]]
        self.assertEqual(statuses, sorted(statuses, reverse=True))  # enabled first
        self.assertEqual([r["name"] for r in out["plugins"][:2]], ["hermes-app", "notion"])

    async def test_unknown_profile(self):
        from hermes_app.profiles import ProfileError
        with self.assertRaises(ProfileError):
            await self.plugins.list("ghost")


class HelperTests(unittest.TestCase):
    def test_protected(self):
        self.assertIn("hermes-app", PROTECTED)

    def test_expected_activation(self):
        self.assertEqual(expected_activation(_entry("a", middleware=["m"], tools=["t"])), "restart")
        self.assertEqual(expected_activation(_entry("a", tools=["t"])), "next_chat")
        self.assertEqual(expected_activation(_entry("a")), "now")


class EnableTests(PluginTestBase):
    async def test_enable_maps_activation(self):
        self.assertEqual(activation_of({"ok": True, "unchanged": False, "restart_required": True}), "restart")
        self.assertEqual(activation_of({"ok": True, "restart_required": False, "activation": {
            "activated_now": {"gateway_commands": ["x"]}, "deferred": {"tools": ["t"]}}}), "partial")
        self.assertEqual(activation_of({"ok": True, "restart_required": False, "activation": {
            "activated_now": {}, "live_now": {"mcp_servers": ["s"]}, "deferred": {"prompt": ["p"]}}}), "partial")
        self.assertEqual(activation_of({"ok": True, "restart_required": False, "activation": {
            "activated_now": {}, "deferred": {"tools": ["t"]}}}), "next_chat")
        self.assertEqual(activation_of({"ok": True, "restart_required": False, "activation": {
            "activated_now": {"hooks": ["h"]}, "deferred": {}}}), "now")
        self.assertEqual(activation_of({"ok": True, "restart_required": False, "activation": None}), "now")
        self.assertIsNone(activation_of({"ok": True, "unchanged": True, "restart_required": False}))

        self.seed()
        self.pcore.enable_result = {"ok": True, "name": "tools/mine", "unchanged": False, "gateway_reloaded": True,
                                    "restart_required": False, "activation": {
                                        "activated_now": {"gateway_commands": ["m"]},
                                        "deferred": {"tools": ["t"]}}}
        out = await self.plugins.set_enabled("work", {"key": "tools/mine", "enabled": True})
        self.assertEqual(out["activation"], "partial")
        self.assertIs(out["unchanged"], False)
        self.assertEqual(out["plugin"]["key"], "tools/mine")
        self.assertEqual(self.pcore.calls, ["set_enabled:tools/mine:True"])
        self.assertEqual(self.pcore.homes, [self.work])

        self.pcore.enable_result = {"ok": True, "name": "notion", "unchanged": True, "restart_required": False}
        out = await self.plugins.set_enabled("work", {"key": "notion", "enabled": True})
        self.assertEqual((out["activation"], out["unchanged"]), (None, True))

        self.pcore.enable_result = {"ok": False, "error": f"refused under {self.work}/plugins api_key={SECRET}",
                                    "name": "notion", "unchanged": True, "restart_required": False}
        err = await self.assertToolError(self.plugins.set_enabled("work", {"key": "notion", "enabled": True}),
                                         422, "refused")
        self.assertNotIn(SECRET, err.extra["detail"])
        self.assertNotIn(str(self.user_home), err.extra["detail"])

    async def test_enable_validation(self):
        self.seed()
        await self.assertToolError(self.plugins.set_enabled("work", {"key": "nope", "enabled": True}),
                                   404, "not found")
        await self.assertToolError(self.plugins.set_enabled("work", {"key": "notion", "enabled": "yes"}),
                                   400, "invalid", field="enabled")
        await self.assertToolError(self.plugins.set_enabled("work", {"enabled": True}), 400, "invalid", field="key")
        self.assertEqual(self.pcore.calls, [])

    async def test_protected_refused(self):
        self.seed()
        await self.assertToolError(self.plugins.set_enabled("work", {"key": "hermes-app", "enabled": False}),
                                   409, "protected")
        await self.assertToolError(self.plugins.remove("work", {"key": "hermes-app"}), 409, "protected")
        await self.assertToolError(self.plugins.save_env("work", {"key": "hermes-app",
                                                                  "values": {"HERMES_APP_TOKEN": "x"}}),
                                   409, "protected")
        self.assertEqual(self.pcore.calls, [])


class EnvTests(PluginTestBase):
    async def test_save_env_only_required_names(self):
        self.seed()
        await self.assertToolError(self.plugins.save_env("work", {"key": "notion", "values": {"PATH": "/x"}}),
                                   400, "invalid", field="values")
        await self.assertToolError(self.plugins.save_env("work", {"key": "notion",
                                                                  "values": {"NOTION_API_KEY": ""}}),
                                   400, "invalid", field="values")
        await self.assertToolError(self.plugins.save_env("work", {"key": "notion",
                                                                  "values": {"NOTION_API_KEY": "a\nB=c"}}),
                                   400, "invalid", field="values")
        await self.assertToolError(self.plugins.save_env("work", {"key": "notion", "values": {}}),
                                   400, "invalid", field="values")
        await self.assertToolError(self.plugins.save_env("work", {"key": "nope", "values": {"X": "y"}}),
                                   404, "not found")
        self.assertEqual(self.pcore.calls, [])
        out = await self.plugins.save_env("work", {"key": "notion", "values": {"NOTION_API_KEY": SECRET}})
        self.assertEqual(self.pcore.calls, ["save_env:NOTION_API_KEY"])
        self.assertEqual(self.pcore.homes, [self.work])
        self.assertEqual(set(out), {"plugin"})
        self.assertIs(out["plugin"]["env"][0]["set"], True)
        self.assertNotIn(SECRET, json.dumps(out))


class RemoveTests(PluginTestBase):
    async def test_remove_only_user_installs(self):
        self.seed()
        await self.assertToolError(self.plugins.remove("work", {"key": "disk-cleanup"}), 409, "protected")
        await self.assertToolError(self.plugins.remove("work", {"key": "ep"}), 409, "protected")
        await self.assertToolError(self.plugins.remove("work", {"key": "nope"}), 404, "not found")
        self.assertEqual(self.pcore.calls, [])
        self.assertEqual(await self.plugins.remove("work", {"key": "tools/mine"}),
                         {"removed": True, "activation": "restart"})
        self.assertEqual(self.pcore.calls, ["remove:tools/mine"])
        self.pcore.remove_result = {"ok": False, "error": f"Could not remove under {self.work}"}
        err = await self.assertToolError(self.plugins.remove("work", {"key": "notion"}), 422, "refused")
        self.assertNotIn(str(self.user_home), err.extra["detail"])


class CatalogTests(PluginTestBase):
    async def test_catalog_search_and_counts(self):
        self.seed()
        self.pcore.entries = [
            _entry("notion", "Notion pages", requires_env=["NOTION_API_KEY"], tools=["n"]),
            _entry("notion-db", "Databases", title="Notion DB", requires_env=["NDB_KEY"], middleware=["m"]),
            _entry("slack", "Chat", requires_env=["SLACK_TOKEN"]),
        ]
        self.pcore.env["SLACK_TOKEN"] = SECRET
        out = await self.plugins.catalog("work", "NOTION", 50)
        self.assertEqual(out["total"], 3)
        self.assertEqual([e["name"] for e in out["entries"]], ["notion", "notion-db"])
        for e in out["entries"]:
            self.assertEqual(set(e), ENTRY_FIELDS)
        notion, ndb = out["entries"]
        self.assertEqual((notion["installed"], notion["expected_activation"], notion["title"]),
                         (True, "next_chat", "notion"))
        self.assertEqual((ndb["installed"], ndb["expected_activation"], ndb["title"]),
                         (False, "restart", "Notion DB"))
        self.assertEqual(notion["missing_env"], ["NOTION_API_KEY"])
        everything = await self.plugins.catalog("work", "", 2)
        self.assertEqual((everything["total"], len(everything["entries"])), (3, 2))
        slack = (await self.plugins.catalog("work", "chat", 50))["entries"][0]
        self.assertEqual((slack["requires_env"], slack["missing_env"], slack["expected_activation"]),
                         (["SLACK_TOKEN"], [], "now"))
        self.assertNotIn(SECRET, json.dumps(slack))
        for bad in (0, 101):
            await self.assertToolError(self.plugins.catalog("work", "", bad), 400, "invalid", field="limit")
        self.pcore.catalog_error = OSError("network down")
        await self.assertToolError(self.plugins.catalog("work", "", 10), 502, "catalog_unavailable")


class CatalogNameTests(PluginTestBase):
    async def test_installed_when_catalog_and_plugin_names_differ(self):
        self.pcore.plugins = [("notion-tools", "1.0.0", "N", "git", "/u/notion-tools", "notion-tools")]
        self.pcore.records = {"/u/notion-tools": _record("notion")}
        self.pcore.entries = [_entry("notion", "Notion")]
        out = await self.plugins.catalog("work", "", 10)
        self.assertIs(out["entries"][0]["installed"], True)
        rows = (await self.plugins.list("work"))["plugins"]
        self.assertEqual(rows[0]["source"], "catalog")


class LockOrderTests(PluginTestBase):
    async def test_env_writes_take_config_lock_activation_does_not(self):
        self.seed()
        self.pcore.entries = [_entry("notion", "Notion", requires_env=["NOTION_API_KEY"])]
        await self.plugins.save_env("work", {"key": "notion", "values": {"NOTION_API_KEY": SECRET}})
        self.assertEqual(self.pcore.locks["save_env"], (True, True))  # Task 1 order: write lock, scope, config lock
        self.pcore.locks.clear()
        await self.plugins.install("work", {"catalog_name": "notion", "env": {"NOTION_API_KEY": SECRET}})
        self.assertEqual(self.pcore.locks["save_env"], (True, True))
        self.assertEqual(self.pcore.locks["install"], (False, False))  # long install: scope only
        await self.plugins.set_enabled("work", {"key": "tools/mine", "enabled": True})
        self.assertEqual(self.pcore.locks["set_enabled"], (True, False))  # app lock + scope, no config lock
        await self.plugins.remove("work", {"key": "tools/mine"})
        self.assertEqual(self.pcore.locks["remove"], (True, False))
        self.assertEqual(set(self.pcore.homes), {self.work})


class InstallTests(PluginTestBase):
    def setup_catalog(self):
        self.pcore.entries = [_entry("notion", "Notion", requires_env=["NOTION_API_KEY"], tools=["n"])]

    async def test_install_saves_env_first_then_installs(self):
        self.setup_catalog()
        self.pcore.plugins = [("notion", "1.0.0", "Notion", "git", "/u/notion", "notion")]
        self.pcore.records = {"/u/notion": _record("notion")}
        out = await self.plugins.install("work", {"catalog_name": "notion", "env": {"NOTION_API_KEY": SECRET}})
        self.assertEqual(self.pcore.calls, ["save_env:NOTION_API_KEY", "install:notion"])
        self.assertEqual(set(self.pcore.homes), {self.work})
        self.assertEqual(out["activation"], "next_chat")
        self.assertEqual(out["missing_env"], [])
        self.assertEqual(out["plugin"]["source"], "catalog")
        self.assertNotIn(SECRET, json.dumps(out))
        self.assertEqual(self.plugins._installing, set())

    async def test_install_left_disabled_has_no_activation(self):
        self.setup_catalog()
        self.pcore.install_result = {"ok": True, "plugin_name": "notion", "missing_env": ["NOTION_API_KEY"],
                                     "enabled": False, "kept_disabled": True, "gateway_reloaded": False,
                                     "activation": None, "restart_required": False}
        out = await self.plugins.install("work", {"catalog_name": "notion"})
        self.assertIsNone(out["activation"])
        self.assertEqual(out["missing_env"], ["NOTION_API_KEY"])

    async def test_install_placed_but_enable_refused_is_installed(self):
        """Core shape (``_enable_placed``): ok False with ``plugin_name`` and ``enabled: False``."""
        self.setup_catalog()
        self.pcore.plugins = [("notion", "1.0.0", "Notion", "git", "/u/notion", "notion")]
        self.pcore.install_result = {"ok": False, "error": f"enable refused: blocked under {self.user_home}",
                                     "plugin_name": "notion", "enabled": False}
        out = await self.plugins.install("work", {"catalog_name": "notion", "env": {"NOTION_API_KEY": SECRET}})
        self.assertIsNone(out["activation"])
        self.assertEqual(out["plugin"]["key"], "notion")
        self.assertIn("enable refused", out["enable_refused"])
        self.assertNotIn(str(self.user_home), out["enable_refused"])
        self.assertNotIn(SECRET, json.dumps(out))
        self.assertEqual(self.plugins._installing, set())

    async def test_install_validation(self):
        self.setup_catalog()
        await self.assertToolError(self.plugins.install("work", {"catalog_name": "notion", "env": {"PATH": "/x"}}),
                                   400, "invalid", field="env")
        await self.assertToolError(self.plugins.install("work", {"catalog_name": "Bad Name!"}),
                                   400, "invalid", field="catalog_name")
        await self.assertToolError(self.plugins.install("work", {"catalog_name": "ghost"}), 404, "not found")
        self.pcore.catalog_error = OSError("down")
        await self.assertToolError(self.plugins.install("work", {"catalog_name": "notion"}),
                                   502, "catalog_unavailable")
        self.assertEqual(self.pcore.calls, [])
        self.assertEqual(self.plugins._installing, set())

    async def test_install_busy(self):
        self.setup_catalog()
        self.pcore.install_gate = threading.Event()
        first = asyncio.create_task(self.plugins.install("work", {"catalog_name": "notion"}))
        for _ in range(200):
            if self.pcore.install_started.is_set():
                break
            await asyncio.sleep(0.01)
        self.assertTrue(self.pcore.install_started.is_set())
        await self.assertToolError(self.plugins.install("work", {"catalog_name": "notion"}), 409, "busy")
        self.pcore.install_gate.set()
        out = await first
        self.assertEqual(out["plugin"], None)  # the fake did not place a tree
        self.assertEqual(self.pcore.calls.count("install:notion"), 1)
        self.assertEqual(self.plugins._installing, set())

    async def test_install_failure_redacted(self):
        self.setup_catalog()
        other = "sk-ant-api03-" + "Q" * 40
        self.pcore.install_result = {"ok": False, "error": f"clone failed at {self.work}/plugins/notion "
                                                           f"echo {SECRET} key {other} home {self.user_home}"}
        err = await self.assertToolError(
            self.plugins.install("work", {"catalog_name": "notion", "env": {"NOTION_API_KEY": SECRET}}),
            422, "install_failed")
        self.assertNotIn(str(self.user_home), err.extra["detail"])
        self.assertNotIn(SECRET, err.extra["detail"])  # the submitted key, echoed back by core
        self.assertNotIn(other, err.extra["detail"])  # generic redaction
        self.assertIn("clone failed", err.extra["detail"])
        self.assertEqual(self.plugins._installing, set())


class RouteTests(PluginTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.store = Store(self.default / "app.db")
        self.addCleanup(self.store.close)
        self.adapter = HermesAppAdapter(PlatformConfig(enabled=True, extra={}), store=self.store, hub=Hub())
        self.adapter.load_served_profiles = lambda: frozenset({"default"})
        app = build_app(self.adapter, "tok")
        app[_TOOLS_PLUGINS] = self.plugins
        self.client = TestClient(TestServer(app))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    async def test_plugin_routes_auth_and_shapes(self):
        base = "/profiles/work/plugins"
        calls = [("GET", base), ("GET", base + "/catalog"), ("POST", base + "/install"),
                 ("PUT", base + "/enabled"), ("PUT", base + "/env"), ("POST", base + "/remove")]
        for method, path in calls:
            resp = await self.client.request(method, path, json={})
            self.assertEqual(resp.status, 401, (method, path))
        self.seed()
        self.pcore.entries = [_entry("notion", "Notion", requires_env=["NOTION_API_KEY"])]
        auth = {"Authorization": "Bearer tok"}
        resp = await self.client.get(base, headers=auth)
        self.assertEqual(resp.status, 200)
        self.assertIn("plugins", await resp.json())
        resp = await self.client.get("/app" + base, headers=auth)
        self.assertEqual(resp.status, 200)
        resp = await self.client.get(base + "/catalog?q=not&limit=5", headers=auth)
        self.assertEqual((resp.status, (await resp.json())["total"]), (200, 1))
        resp = await self.client.get(base + "/catalog?limit=abc", headers=auth)
        self.assertEqual((resp.status, await resp.json()), (400, {"error": "invalid", "field": "limit"}))
        resp = await self.client.post(base + "/install", json={"catalog_name": "notion",
                                                               "env": {"NOTION_API_KEY": SECRET}}, headers=auth)
        self.assertEqual(resp.status, 201)
        self.assertEqual(set(await resp.json()), {"plugin", "activation", "missing_env"})
        resp = await self.client.put(base + "/enabled", json={"key": "tools/mine", "enabled": True}, headers=auth)
        self.assertEqual(resp.status, 200)
        self.assertEqual(set(await resp.json()), {"plugin", "activation", "unchanged"})
        resp = await self.client.put(base + "/env", json={"key": "notion", "values": {"NOTION_API_KEY": SECRET}},
                                     headers=auth)
        self.assertEqual(resp.status, 200)
        self.assertNotIn(SECRET, await resp.text())
        resp = await self.client.post(base + "/remove", json={"key": "tools/mine"}, headers=auth)
        self.assertEqual((resp.status, await resp.json()), (200, {"removed": True, "activation": "restart"}))
        resp = await self.client.post(base + "/remove", json={"key": "hermes-app"}, headers=auth)
        self.assertEqual((resp.status, await resp.json()), (409, {"error": "protected"}))
        resp = await self.client.put(base + "/enabled", data="nope", headers=auth)
        self.assertEqual((resp.status, await resp.json()), (400, {"error": "invalid json"}))
        self.assertEqual((await self.client.get("/profiles/ghost/plugins", headers=auth)).status, 404)


class RealCorePlugins(PluginTestBase):
    """The real CorePlugins in a temp profile: discovery, status, manifest env specs and the .env write. Enable,
    disable, remove and install stay on the fake: core runs a dependency admission (a uv runtime under the
    home) for those, and enable/install load plugins and nudge a gateway."""

    async def test_real_core_list_and_env(self):
        _write(self.work / "plugins" / "zz-demo" / "plugin.yaml",
               "name: zz-demo\nversion: 0.3.0\ndescription: Demo\nrequires_env:\n"
               "  - name: ZZ_DEMO_KEY\n    description: Demo key\n")
        default_before = (self.default / "config.yaml").read_bytes()
        service = PluginsService(ProfilesService(), core=CorePlugins())
        rows = {r["key"]: r for r in (await service.list("work"))["plugins"]}
        demo = rows["zz-demo"]
        self.assertEqual((demo["source"], demo["status"], demo["version"], demo["removable"]),
                         ("user", "not_enabled", "0.3.0", True))
        self.assertEqual(demo["env"], [{"name": "ZZ_DEMO_KEY", "description": "Demo key", "url": "", "set": False}])
        self.assertTrue(any(r["source"] == "bundled" for r in rows.values()))
        out = await service.save_env("work", {"key": "zz-demo", "values": {"ZZ_DEMO_KEY": SECRET}})
        self.assertIs(out["plugin"]["env"][0]["set"], True)
        self.assertNotIn(SECRET, json.dumps(out))
        self.assertIn("ZZ_DEMO_KEY", (self.work / ".env").read_text(encoding="utf-8"))
        self.assertFalse((self.default / ".env").exists())
        self.assertEqual((self.default / "config.yaml").read_bytes(), default_before)
        _write(self.work / "config.yaml", "plugins:\n  disabled:\n  - zz-demo\n")
        rows = {r["key"]: r for r in (await service.list("work"))["plugins"]}
        self.assertEqual(rows["zz-demo"]["status"], "disabled")

    async def test_real_core_catalog_record_names_installed_entry(self):
        _write(self.work / "plugins" / "zz-tools" / "plugin.yaml", "name: zz-tools\nversion: 1.0.0\n")
        _write(self.work / "plugins" / ".install-metadata.json", json.dumps({"zz-tools": {"catalog": {
            "name": "zz-cat", "repo": "https://github.com/x/zz-cat", "sha": "b" * 40, "tier": "community",
            "pin": "b" * 40}}}))
        core = CorePlugins()
        core.catalog = lambda: [_entry("zz-cat", "Catalog entry"), _entry("zz-other", "Other")]
        service = PluginsService(ProfilesService(), core=core)
        rows = {r["key"]: r for r in (await service.list("work"))["plugins"]}
        self.assertEqual(rows["zz-tools"]["source"], "catalog")
        out = {e["name"]: e for e in (await service.catalog("work", "zz-", 10))["entries"]}
        self.assertEqual((out["zz-cat"]["installed"], out["zz-other"]["installed"]), (True, False))

    async def test_real_core_in_tree_catalog_shape(self):
        from unittest import mock
        service = PluginsService(ProfilesService(), core=CorePlugins())
        with mock.patch("hermes_cli.plugin_catalog.fetch_live_catalog", return_value=None):  # no network
            out = await service.catalog("work", "", 5)
        self.assertGreater(out["total"], 0)
        self.assertLessEqual(len(out["entries"]), 5)
        for entry in out["entries"]:
            self.assertEqual(set(entry), ENTRY_FIELDS)
            self.assertIn(entry["expected_activation"], {"now", "next_chat", "restart"})


if __name__ == "__main__":
    unittest.main()
