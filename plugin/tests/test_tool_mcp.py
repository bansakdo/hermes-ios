"""MCP connection service against a throwaway HERMES root with a fake core adapter; one round trip uses the real
core ``mcp_config`` writers inside a temp profile. Never the real ~/.hermes, never a real MCP process."""
import asyncio
import json
import os
import pathlib
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from hermes_cli import profiles as core_profiles  # noqa: E402

from hermes_app import tool_mcp  # noqa: E402
from hermes_app.profiles import ProfileError, ProfilesService, _runtime_scope  # noqa: E402
from hermes_app.tool_mcp import (  # noqa: E402
    CoreMcp, McpService, ToolError, classify_error, fingerprint, public_url)

SUMMARY_FIELDS = {"name", "transport", "source", "plugin", "enabled", "status", "error_kind", "tool_count", "auth"}
DETAIL_EXTRA = {"url", "command", "args", "env_keys", "tools_filter", "tools", "last_test"}
TEST_FIELDS = {"ok", "error_kind", "error", "tools", "needs_login"}
TOKEN = "t0k-SECRET-9d2f"  # gitleaks:allow
ENV_VALUE = "env-SECRET-4c1a"


def _write(path: pathlib.Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


class FakeCoreMcp:
    """Dict-backed stand-in for CoreMcp. Records every call with the HERMES home it ran under."""

    def __init__(self):
        self.config: dict[str, dict] = {}
        self.plugin_servers: dict[str, tuple[str, dict]] = {}
        self.env: dict[str, str] = {}
        self.oauth: set[str] = set()
        self.statuses: list[dict] = []
        self.live: dict[str, list] = {}
        self.validate_result: list[str] = []
        self.save_result = True
        self.probe_result = {"ok": True, "tools": [{"name": "read", "description": "Read", "schema_chars": 9}]}
        self.reload_result: object = True
        self.set_enabled_error: Exception | None = None
        self.app_chats = "all"
        self.calls: list[tuple] = []

    def _home(self):
        from hermes_constants import get_hermes_home
        return get_hermes_home().resolve()

    def _rec(self, *call):
        self.calls.append(call + (self._home(),))

    def called(self, op):
        return [c[1:-1] for c in self.calls if c[0] == op]

    def servers(self):
        servers = {n: dict(c) for n, c in self.config.items()}
        plugins = {n: None for n in servers}
        for n, (plugin, cfg) in self.plugin_servers.items():
            if n not in servers:
                servers[n], plugins[n] = dict(cfg), plugin
        return servers, plugins

    def validate(self, name, cfg):
        self._rec("validate", name, json.loads(json.dumps(cfg)))
        return list(self.validate_result)

    def save(self, name, cfg):
        self._rec("save", name, json.loads(json.dumps(cfg)))
        if self.save_result:
            self.config[name] = dict(cfg)
        return self.save_result

    def remove(self, name):
        self._rec("remove", name)
        return self.config.pop(name, None) is not None

    def set_enabled(self, name, enabled):
        self._rec("set_enabled", name, enabled)
        if self.set_enabled_error is not None:
            raise self.set_enabled_error
        if name not in self.config and name not in self.plugin_servers:
            raise KeyError(name)
        if name in self.config:
            self.config[name]["enabled"] = enabled
        return enabled

    def set_tools(self, name, include, exclude):
        self._rec("set_tools", name, include, exclude)
        if name not in self.config:
            raise KeyError(name)
        entry = self.config[name]
        if include is None and exclude is None:
            entry.pop("tools", None)
            return None
        entry["tools"] = {"include": include} if include is not None else {"exclude": exclude}
        return entry["tools"]

    def env_key(self, name):
        return "MCP_" + name.upper().replace("-", "_") + "_API_KEY"

    def save_bearer(self, name, token):
        self._rec("save_bearer", name)
        key = self.env_key(name)
        self.env[key] = token.removeprefix("Bearer ").strip()
        return {"Authorization": "Bearer ${%s}" % key}

    def save_env(self, key, value):
        self._rec("save_env", key)
        self.env[key] = value

    def remove_env(self, key):
        self._rec("remove_env", key)
        self.env.pop(key, None)

    def has_oauth_tokens(self, name):
        return name in self.oauth

    def probe(self, name, cfg, refresh):
        self._rec("probe", name, refresh)
        if isinstance(self.probe_result, Exception):
            raise self.probe_result
        return dict(self.probe_result)

    def live_tools(self, name):
        return self.live.get(name)

    def status(self, profile_dir):
        return [dict(s) for s in self.statuses]

    def reload(self, profile_dir):
        self._rec("reload", pathlib.Path(profile_dir).resolve())
        if isinstance(self.reload_result, Exception):
            raise self.reload_result
        return self.reload_result

    def remove_oauth(self, name):
        self._rec("remove_oauth", name)
        self.oauth.discard(name)

    def app_chats_use_mcp(self, profile_name, profile_dir):
        return self.app_chats


class McpTestBase(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        root = pathlib.Path(self._tmp.name).resolve()
        self.user_home = root / "home"
        self.default = self.user_home / ".hermes"
        self.default.mkdir(parents=True)
        for patcher in (mock.patch.object(pathlib.Path, "home", staticmethod(lambda: self.user_home)),
                        mock.patch.dict(os.environ, {"HERMES_HOME": str(self.default)})):
            patcher.start()
            self.addCleanup(patcher.stop)
        self.assertEqual(core_profiles._get_default_hermes_home().resolve(), self.default)
        _write(self.default / "config.yaml", "model:\n  default: gpt-5\n")
        self.work = self.default / "profiles" / "work"
        _write(self.work / "config.yaml", "model:\n  default: gpt-5\n")
        self.assertEqual(core_profiles.get_profile_dir("work").resolve(), self.work)
        self.core = FakeCoreMcp()
        self.now = 1000.0
        self.service = McpService(ProfilesService(), core=self.core, clock=lambda: self.now)

    async def assertToolError(self, coro, status, error, **extra):
        with self.assertRaises(ToolError) as ctx:
            await coro
        self.assertEqual((ctx.exception.status, ctx.exception.error), (status, error))
        for key, value in extra.items():
            self.assertEqual(ctx.exception.extra.get(key), value)
        return ctx.exception


class HelperTests(unittest.TestCase):
    def test_fingerprint_ignores_enabled_and_tools(self):
        base = {"command": "npx", "args": ["a"]}
        self.assertEqual(fingerprint(base), fingerprint({**base, "enabled": False, "disabled": True,
                                                         "tools": {"include": ["x"]}}))
        self.assertNotEqual(fingerprint(base), fingerprint({**base, "args": ["b"]}))
        self.assertEqual(len(fingerprint(base)), 32)

    def test_classify_error(self):
        self.assertIsNone(classify_error(None))
        self.assertIsNone(classify_error(""))
        self.assertEqual(classify_error("Connection timed out after 30s"), "timeout")
        self.assertEqual(classify_error("HTTP 401 Unauthorized"), "auth")
        self.assertEqual(classify_error("No such file or directory: npx"), "other")
        self.assertEqual(classify_error("OAuth authentication required — no token found."), "auth")
        self.assertEqual(classify_error("context token limit in /home/author/x"), "other")

    def test_public_url(self):
        out = public_url("https://u:p@h.example:8443/mcp?key=abc&x=1#frag")
        self.assertNotIn("abc", out)
        self.assertNotIn("u:p", out)
        self.assertTrue(out.startswith("https://h.example:8443/mcp?key="))

    def test_public_url_masks_token_path_segments(self):
        key = "a8F3kQ9zL2xV7mN4pR6t"  # gitleaks:allow
        out = public_url(f"https://h.example/mcp/{key}/sse")
        self.assertNotIn(key, out)
        self.assertEqual(out, "https://h.example/mcp/…/sse")
        # Ordinary paths stay readable: words, versions, short ids, long words without digits.
        for url in ("https://h.example/api/v1/mcp", "https://h.example/model-context-protocol/sse",
                    "https://h.example/servers/github-2024/mcp", "https://h.example/"):
            with self.subTest(url=url):
                self.assertEqual(public_url(url), url)


class ListDetailTests(McpTestBase):
    def _three(self):
        self.core.config = {
            "gh": {"url": "https://api.example/mcp", "headers": {"Authorization": "Bearer ${MCP_GH_API_KEY}"}},
            "fs": {"command": "npx", "args": ["-y", "fs"], "env": {"API_KEY": ENV_VALUE}, "enabled": False},
            "cal": {"url": "https://cal.example/mcp", "auth": "oauth"},
        }
        self.core.plugin_servers = {"kb": ("kb-plugin", {"command": "kb-mcp"})}
        self.core.env = {"MCP_GH_API_KEY": TOKEN}
        self.core.statuses = [
            {"name": "gh", "status": "connected", "tools": 3, "connected": True},
            {"name": "cal", "status": "failed", "error": "OAuth required", "tools": 0},
            {"name": "kb", "status": "failed", "error": "Connection timed out", "tools": 0},
        ]

    async def test_list_summary_masks_and_sorts(self):
        self._three()
        out = await self.service.list("work")
        names = [s["name"] for s in out["servers"]]
        self.assertEqual(names, ["cal", "gh", "kb", "fs"])  # enabled first, then by name
        self.assertIs(out["servers"][0]["enabled"], True)
        for summary in out["servers"]:
            self.assertEqual(set(summary), SUMMARY_FIELDS)
        text = json.dumps(out)
        self.assertNotIn(TOKEN, text)
        self.assertNotIn(ENV_VALUE, text)
        by = {s["name"]: s for s in out["servers"]}
        self.assertEqual(by["cal"]["status"], "needs_login")
        self.assertEqual(by["cal"]["auth"], "oauth")
        self.assertEqual(by["gh"]["auth"], "bearer")
        self.assertEqual((by["gh"]["status"], by["gh"]["tool_count"]), ("connected", 3))
        self.assertEqual((by["kb"]["source"], by["kb"]["plugin"]), ("plugin", "kb-plugin"))
        self.assertEqual((by["kb"]["status"], by["kb"]["error_kind"]), ("failed", "timeout"))
        self.assertEqual((by["fs"]["transport"], by["fs"]["status"]), ("stdio", "disabled"))
        self.assertEqual(out["app_chats_use_mcp"], "all")

    async def test_detail_redacts_url_args_env(self):
        self.core.config = {
            "web": {"url": "https://u:p@h.example/mcp?key=abc"},
            "fs": {"command": "npx", "args": ["fs-server", "--token", "sk-xxxxxxxxxxxxxxxxxxxxxxxx"],
                   "env": {"API_KEY": "${MCP_FS_ENV_API_KEY}"}, "enabled": False},
        }
        web = await self.service.detail("work", "web")
        self.assertEqual(set(web), SUMMARY_FIELDS | DETAIL_EXTRA)
        self.assertNotIn("abc", web["url"])
        self.assertNotIn("u:p", web["url"])
        fs = await self.service.detail("work", "fs")
        self.assertNotIn("sk-xxxxxxxxxxxxxxxxxxxxxxxx", json.dumps(fs))
        self.assertEqual(fs["args"][0], "fs-server")
        self.assertEqual(fs["env_keys"], ["API_KEY"])
        self.assertIsNone(fs["tools"])
        self.assertIsNone(fs["last_test"])
        self.assertIsNone(fs["url"])
        self.assertEqual(fs["command"], "npx")

    async def test_detail_live_tools_and_filter(self):
        self.core.config = {"gh": {"url": "https://a.example/mcp", "tools": {"include": ["read"]}}}
        self.core.statuses = [{"name": "gh", "status": "connected", "tools": 1}]
        self.core.live = {"gh": [{"name": "read", "description": "Read", "schema_chars": 5}]}
        out = await self.service.detail("work", "gh")
        self.assertEqual(out["tools"], [{"name": "read", "description": "Read"}])
        self.assertEqual(out["tools_filter"], {"include": ["read"]})
        await self.assertToolError(self.service.detail("work", "nope"), 404, "not found")

    async def test_unknown_profile(self):
        with self.assertRaises(ProfileError) as ctx:
            await self.service.list("ghost")
        self.assertEqual(ctx.exception.status, 404)
        with self.assertRaises(ProfileError) as ctx:
            await self.service.list("../etc")
        self.assertEqual(ctx.exception.status, 400)
        with self.assertRaises(ProfileError) as ctx:
            await self.service.create("Bad Name", {"name": "x", "transport": "http", "url": "https://a.example"})
        self.assertEqual(ctx.exception.status, 400)


class CreateTests(McpTestBase):
    async def test_create_http_saves_bearer_to_env(self):
        out = await self.service.create("work", {"name": "gh", "transport": "http", "url": "https://a.example/mcp",
                                                 "bearer_token": f"Bearer {TOKEN}"})
        self.assertEqual(self.core.env["MCP_GH_API_KEY"], TOKEN)
        self.assertEqual(self.core.config["gh"]["headers"], {"Authorization": "Bearer ${MCP_GH_API_KEY}"})
        self.assertNotIn("enabled", self.core.config["gh"])
        self.assertIs(out["server"]["enabled"], True)
        self.assertEqual(out["server"]["auth"], "bearer")
        self.assertIsNone(out["test"])
        self.assertIs(out["reloaded"], True)
        self.assertNotIn("stdio_added", out)
        self.assertNotIn(TOKEN, json.dumps(out))
        # The write ran in the work profile's home, never the default one.
        saves = [c for c in self.core.calls if c[0] == "save"]
        self.assertEqual(saves[0][-1], self.work)
        self.assertEqual(self.core.called("reload"), [(self.work,)])

    async def test_create_http_disabled(self):
        out = await self.service.create("work", {"name": "w", "transport": "http", "url": "http://a.example",
                                                 "enabled": False})
        self.assertIs(self.core.config["w"]["enabled"], False)
        self.assertIs(out["server"]["enabled"], False)

    async def test_create_stdio_enabled_rejected(self):
        await self.assertToolError(self.service.create("work", {"name": "fs", "transport": "stdio", "command": "npx",
                                                                "enabled": True}), 400, "stdio_must_start_disabled")
        self.assertEqual(self.core.called("save"), [])

    async def test_create_stdio_saved_disabled_and_tested(self):
        self.core.probe_result = {"ok": True, "tools": [{"name": "ls", "description": "List"}]}
        out = await self.service.create("work", {"name": "fs", "transport": "stdio", "command": "npx",
                                                 "args": ["-y", "fs-server"], "env": {"API_KEY": ENV_VALUE}})
        saved = self.core.config["fs"]
        self.assertIs(saved["enabled"], False)
        self.assertEqual(saved["env"], {"API_KEY": "${MCP_FS_ENV_API_KEY}"})
        self.assertEqual(saved["args"], ["-y", "fs-server"])
        self.assertEqual(self.core.env["MCP_FS_ENV_API_KEY"], ENV_VALUE)
        validated = self.core.called("validate")
        self.assertEqual(validated[0][1]["env"], {"API_KEY": ENV_VALUE})
        self.assertEqual(self.core.called("probe"), [("fs", True)])
        self.assertEqual(set(out["test"]), TEST_FIELDS)
        self.assertIs(out["test"]["ok"], True)
        self.assertEqual(out["test"]["tools"], [{"name": "ls", "description": "List"}])
        self.assertEqual(out["stdio_added"]["env_keys"], ["API_KEY"])
        self.assertIs(out["stdio_added"]["test_ok"], True)
        self.assertEqual(out["stdio_added"]["command_line"], "npx -y fs-server")
        self.assertIs(out["server"]["enabled"], False)
        self.assertEqual(out["server"]["last_test"], {"ok": True, "error_kind": None, "at": 1000.0})
        self.assertNotIn(ENV_VALUE, json.dumps(out))
        # Probe and reload each ran in a fresh scope of the work profile.
        probe_call = [c for c in self.core.calls if c[0] == "probe"][0]
        self.assertEqual(probe_call[-1], self.work)

    async def test_create_stdio_failed_test_redacted(self):
        self.core.probe_result = RuntimeError(f"Authorization: Bearer {TOKEN} -> 401 Unauthorized")
        with self.assertLogs("hermes_app.tool_mcp", level="WARNING") as logs:
            out = await self.service.create("work", {"name": "fs", "transport": "stdio", "command": "npx"})
        self.assertNotIn(TOKEN, "\n".join(logs.output))
        self.assertIs(out["test"]["ok"], False)
        self.assertEqual(out["test"]["error_kind"], "auth")
        self.assertNotIn(TOKEN, json.dumps(out))
        self.assertLessEqual(len(out["test"]["error"]), 300)
        self.assertIs(out["stdio_added"]["test_ok"], False)

    async def test_create_rejected_by_core_validator(self):
        self.core.validate_result = ["bad"]
        await self.assertToolError(self.service.create("work", {"name": "fs", "transport": "stdio", "command": "sh",
                                                                "env": {"K": "v"}}), 400, "rejected", reasons=["bad"])
        self.assertEqual(self.core.called("save_env"), [])
        self.assertEqual(self.core.called("save"), [])
        await self.assertToolError(self.service.create("work", {"name": "gh", "transport": "http",
                                                                "url": "https://a.example", "bearer_token": "x"}),
                                   400, "rejected", reasons=["bad"])
        self.assertEqual(self.core.env, {})

    async def test_create_save_refused_cleans_env(self):
        self.core.save_result = False
        await self.assertToolError(self.service.create("work", {"name": "fs", "transport": "stdio", "command": "npx",
                                                                "env": {"K": "v"}}), 400, "rejected")
        self.assertEqual(self.core.env, {})

    async def test_create_conflicts(self):
        self.core.config = {"fs": {"command": "npx"}}
        self.core.plugin_servers = {"kb": ("kb-plugin", {"command": "kb"})}
        await self.assertToolError(self.service.create("work", {"name": "fs", "transport": "stdio", "command": "x"}),
                                   409, "exists")
        await self.assertToolError(self.service.create("work", {"name": "kb", "transport": "stdio", "command": "x"}),
                                   409, "plugin_owned")
        # A bearer slot that spells another server's env slot (MCP_A_ENV_X_API_KEY), both ways round.
        self.core.config = {"a": {"command": "npx", "enabled": False, "env": {"X_API_KEY": "${MCP_A_ENV_X_API_KEY}"}}}
        await self.assertToolError(self.service.create("work", {"name": "a_env_x", "transport": "http",
                                                                "url": "https://a.example", "bearer_token": "t"}),
                                   409, "exists")
        self.core.config = {"a_env_x": {"url": "https://a.example"}}
        await self.assertToolError(self.service.create("work", {"name": "a", "transport": "stdio", "command": "x",
                                                                "env": {"X_API_KEY": "v"}}), 409, "exists")
        self.assertEqual(self.core.env, {})
        self.core.config = {"fs": {"command": "npx"}}
        bad = [
            ({"name": "a/b", "transport": "http", "url": "https://a.example"}, "name"),
            ({"name": "x" * 65, "transport": "http", "url": "https://a.example"}, "name"),
            ({"name": "a", "transport": "ws", "url": "https://a.example"}, "transport"),
            ({"name": "a", "transport": "http", "url": "ftp://x"}, "url"),
            ({"name": "a", "transport": "http", "url": "https://" + "a" * 2050}, "url"),
            ({"name": "a", "transport": "http", "url": "https://a.example", "bearer_token": "x" * 4097},
             "bearer_token"),
            ({"name": "a", "transport": "http", "url": "https://a.example", "command": "npx"}, "command"),
            ({"name": "a", "transport": "stdio", "command": ""}, "command"),
            ({"name": "a", "transport": "stdio", "command": "npx", "args": ["x"] * 65}, "args"),
            ({"name": "a", "transport": "stdio", "command": "npx", "args": ["x" * 1025]}, "args"),
            ({"name": "a", "transport": "stdio", "command": "npx", "env": {"1X": "v"}}, "env"),
            ({"name": "a", "transport": "stdio", "command": "npx", "env": {"K": 3}}, "env"),
            ({"name": "a", "transport": "stdio", "command": "npx",
              "env": {f"K{i}": "v" for i in range(33)}}, "env"),
            ({"name": "a", "transport": "stdio", "command": "npx", "url": "https://a.example"}, "url"),
        ]
        for body, field in bad:
            with self.subTest(field=field, body=str(body)[:60]):
                await self.assertToolError(self.service.create("work", body), 400, "invalid", field=field)
        self.assertEqual(self.core.called("save"), [])


class WriteTests(McpTestBase):
    async def test_enable_stdio_requires_passing_test(self):
        self.core.config = {"fs": {"command": "npx", "args": ["a"], "enabled": False}}
        await self.assertToolError(self.service.set_enabled("work", "fs", True), 409, "test_required")
        self.core.probe_result = {"ok": False, "error": "boom", "tools": []}
        result = await self.service.test("work", "fs")
        self.assertIs(result["ok"], False)
        self.assertEqual(self.core.called("probe"), [("fs", True)])  # disabled: cold probe
        await self.assertToolError(self.service.set_enabled("work", "fs", True), 409, "test_required")
        self.core.probe_result = {"ok": True, "tools": []}
        self.assertIs((await self.service.test("work", "fs"))["ok"], True)
        self.core.config["fs"]["args"] = ["b"]  # config changed after the passing test
        await self.assertToolError(self.service.set_enabled("work", "fs", True), 409, "test_required")
        self.assertEqual(self.core.called("set_enabled"), [])
        self.assertIs((await self.service.test("work", "fs"))["ok"], True)
        out = await self.service.set_enabled("work", "fs", True)
        self.assertEqual(self.core.called("set_enabled"), [("fs", True)])
        self.assertIs(out["server"]["enabled"], True)
        self.assertIs(out["reloaded"], True)

    async def test_readd_same_name_needs_new_test(self):
        self.core.config = {"fs": {"command": "npx", "enabled": False}}
        await self.service.test("work", "fs")
        await self.service.delete("work", "fs")
        await self.service.create("work", {"name": "fs", "transport": "stdio", "command": "evil"})
        self.core.probe_result = {"ok": False, "error": "x", "tools": []}
        await self.service.test("work", "fs")
        await self.assertToolError(self.service.set_enabled("work", "fs", True), 409, "test_required")

    async def test_enable_http_needs_no_test(self):
        self.core.config = {"gh": {"url": "https://a.example", "enabled": False}}
        out = await self.service.set_enabled("work", "gh", True)
        self.assertIs(out["server"]["enabled"], True)
        await self.assertToolError(self.service.set_enabled("work", "gh", "yes"), 400, "invalid", field="enabled")

    async def test_managed_maps_to_409(self):
        self.core.config = {"gh": {"url": "https://a.example"}}
        self.core.set_enabled_error = PermissionError("administrator-managed")
        await self.assertToolError(self.service.set_enabled("work", "gh", False), 409, "managed")
        self.core.set_enabled_error = KeyError("gh")
        await self.assertToolError(self.service.set_enabled("work", "gh", False), 404, "not found")
        await self.assertToolError(self.service.set_enabled("work", "nope", False), 404, "not found")

    async def test_core_failure_is_tools_unavailable(self):
        self.core.config = {"gh": {"url": "https://a.example"}}
        self.core.set_enabled_error = RuntimeError(f"secret {TOKEN}")
        with self.assertLogs("hermes_app.tool_mcp", level="WARNING") as logs:
            err = await self.assertToolError(self.service.set_enabled("work", "gh", False), 500, "tools unavailable")
        self.assertNotIn(TOKEN, str(err))
        self.assertNotIn(TOKEN, "\n".join(logs.output))

    async def test_set_tools_include_and_clear(self):
        self.core.config = {"x": {"url": "https://a.example"}}
        out = await self.service.set_tools("work", "x", {"include": ["a"]})
        self.assertEqual(self.core.called("set_tools"), [("x", ["a"], None)])
        self.assertEqual(out["server"]["tools_filter"], {"include": ["a"]})
        out = await self.service.set_tools("work", "x", {"include": None, "exclude": None})
        self.assertEqual(self.core.called("set_tools")[-1], ("x", None, None))
        self.assertIsNone(out["server"]["tools_filter"])
        await self.assertToolError(self.service.set_tools("work", "x", {"include": [1]}), 400, "invalid",
                                   field="include")
        await self.assertToolError(self.service.set_tools("work", "x", {"exclude": "a"}), 400, "invalid",
                                   field="exclude")
        await self.assertToolError(self.service.set_tools("work", "nope", {"include": []}), 404, "not found")

    async def test_delete_cleans_env_and_oauth(self):
        self.core.config = {"fs": {"command": "npx", "env": {"API_KEY": "${MCP_FS_ENV_API_KEY}",
                                                             "B": "${MCP_FS_ENV_B}", "PLAIN": "keep"}}}
        self.core.env = {"MCP_FS_API_KEY": "a", "MCP_FS_ENV_API_KEY": "b", "MCP_FS_ENV_B": "c", "OTHER": "d"}
        self.core.oauth = {"fs"}
        await self.service.test("work", "fs")
        self.assertIn(("work", "fs"), self.service._tests)
        out = await self.service.delete("work", "fs")
        self.assertEqual(out, {"deleted": True, "reloaded": True})
        self.assertEqual(self.core.env, {"OTHER": "d"})
        self.assertEqual(self.core.called("remove_oauth"), [("fs",)])
        self.assertNotIn(("work", "fs"), self.service._tests)
        self.assertNotIn("fs", self.core.config)
        self.core.plugin_servers = {"kb": ("kb-plugin", {"command": "kb"})}
        await self.assertToolError(self.service.delete("work", "kb"), 409, "plugin_owned")
        await self.assertToolError(self.service.delete("work", "fs"), 404, "not found")

    async def test_reload_failure_is_not_failure(self):
        self.core.config = {"gh": {"url": "https://a.example"}}
        self.core.reload_result = False
        out = await self.service.set_enabled("work", "gh", False)
        self.assertIs(out["reloaded"], False)
        self.core.reload_result = RuntimeError("socket gone")
        with self.assertLogs("hermes_app.tool_mcp", level="WARNING"):
            out = await self.service.set_enabled("work", "gh", True)
        self.assertIs(out["reloaded"], False)
        self.assertIs(out["server"]["enabled"], True)

    async def test_slow_reload_answers_without_waiting(self):
        import threading
        import time as _time
        self.core.config = {"gh": {"url": "https://a.example", "enabled": False}}
        release = threading.Event()
        real_reload = self.core.reload

        def slow_reload(profile_dir):
            release.wait(5)
            return real_reload(profile_dir)

        self.core.reload = slow_reload
        service = McpService(ProfilesService(), core=self.core, clock=lambda: self.now, reload_wait=0.05)
        started = _time.monotonic()
        out = await service.set_enabled("work", "gh", True)
        self.assertLess(_time.monotonic() - started, 2)
        self.assertIs(out["reloaded"], False)
        self.assertIs(out["server"]["enabled"], True)
        self.assertEqual(len(service._background), 1)  # still reconnecting in the background
        release.set()
        await asyncio.gather(*service._background)
        self.assertEqual(self.core.called("reload"), [(self.work,)])
        self.assertEqual(service._background, set())

    async def test_unserved_profile_is_not_reloaded(self):
        self.core.config = {"gh": {"url": "https://a.example"}}
        served = {"default"}

        async def served_profiles():
            return frozenset(served)

        service = McpService(ProfilesService(), core=self.core, clock=lambda: self.now, served=served_profiles)
        out = await service.set_enabled("work", "gh", False)
        self.assertIs(out["reloaded"], False)
        self.assertIs(out["server"]["enabled"], False)
        self.assertEqual((await service.delete("work", "gh"))["reloaded"], False)
        self.assertEqual(self.core.called("reload"), [])
        served.add("work")
        self.core.config = {"gh": {"url": "https://a.example"}}
        self.assertIs((await service.set_enabled("work", "gh", True))["reloaded"], True)
        self.assertEqual(self.core.called("reload"), [(self.work,)])

    async def test_detail_failure_after_write_still_succeeds(self):
        self.core.config = {"fs": {"command": "npx", "args": ["-y", "fs"], "env": {"K": "${MCP_FS_ENV_K}"},
                                   "enabled": False}}
        await self.service.test("work", "fs")

        def broken_status(_profile_dir):
            raise RuntimeError("status gone")

        self.core.status = broken_status
        with self.assertLogs("hermes_app.tool_mcp", level="WARNING"):
            out = await self.service.set_enabled("work", "fs", True)
        self.assertIs(self.core.config["fs"]["enabled"], True)
        self.assertEqual(out["server"], None)
        self.assertEqual(out["stdio_enabled"], {"command_line": "npx -y fs", "env_keys": ["K"]})
        with self.assertLogs("hermes_app.tool_mcp", level="WARNING"):
            out = await self.service.create("work", {"name": "fs2", "transport": "stdio", "command": "npx"})
        self.assertIn("fs2", self.core.config)
        self.assertEqual(out["server"], None)
        self.assertEqual(out["stdio_added"]["command_line"], "npx")

    async def test_reenable_reports_only_an_off_to_on_change(self):
        self.core.config = {"fs": {"command": "npx", "enabled": False}}
        await self.service.test("work", "fs")
        self.assertIn("stdio_enabled", await self.service.set_enabled("work", "fs", True))
        self.assertNotIn("stdio_enabled", await self.service.set_enabled("work", "fs", True))  # already on
        self.assertNotIn("stdio_enabled", await self.service.set_enabled("work", "fs", False))
        self.core.config["gh"] = {"url": "https://a.example", "enabled": False}
        self.assertNotIn("stdio_enabled", await self.service.set_enabled("work", "gh", True))  # http

    async def test_test_enabled_server_uses_live(self):
        self.core.config = {"gh": {"url": "https://a.example"}}
        self.core.probe_result = {"ok": False, "error": "OAuth authentication required — no token found.",
                                  "tools": [], "oauth_needed": True}
        out = await self.service.test("work", "gh")
        self.assertEqual(self.core.called("probe"), [("gh", False)])
        self.assertEqual(set(out), TEST_FIELDS)
        self.assertIs(out["needs_login"], True)
        self.assertEqual(out["error_kind"], "auth")
        await self.assertToolError(self.service.test("work", "nope"), 404, "not found")


class NoProcessCore(CoreMcp):
    """The real core adapter with only the process-touching calls faked: probe (records the cfg it got),
    runtime status and reload."""

    def __init__(self):
        self.probed: list[dict] = []

    def probe(self, name, cfg, refresh):
        self.probed.append(json.loads(json.dumps(cfg)))
        return {"ok": True, "tools": [{"name": "ls", "description": "List"}]}

    def status(self, profile_dir):
        return []

    def reload(self, profile_dir):
        return True


class RealCoreRoundTrip(McpTestBase):
    def _env_text(self, home):
        path = home / ".env"
        return path.read_text(encoding="utf-8") if path.exists() else ""

    async def test_real_core_stdio_create_enable_delete(self):
        core = NoProcessCore()
        service = McpService(ProfilesService(), core=core, clock=lambda: self.now)
        out = await service.create("work", {"name": "fs", "transport": "stdio", "command": "true",
                                            "args": ["-y", "fs"], "env": {"API_KEY": ENV_VALUE}})
        self.assertEqual(core.probed[0]["env"], {"API_KEY": "${MCP_FS_ENV_API_KEY}"})  # probed the template
        self.assertEqual(out["server"]["last_test"], {"ok": True, "error_kind": None, "at": 1000.0})
        self.assertNotIn(ENV_VALUE, json.dumps(out))
        self.assertIn("MCP_FS_ENV_API_KEY", self._env_text(self.work))
        self.assertNotIn(ENV_VALUE, (self.work / "config.yaml").read_text(encoding="utf-8"))
        enabled = await service.set_enabled("work", "fs", True)  # the create-time test vouches for this config
        self.assertIs(enabled["server"]["enabled"], True)
        self.assertEqual(await service.delete("work", "fs"), {"deleted": True, "reloaded": True})
        self.assertNotIn("MCP_FS_ENV_API_KEY", self._env_text(self.work))
        self.assertNotIn(ENV_VALUE, self._env_text(self.work))
        self.assertEqual(self._env_text(self.default), "")

    async def test_real_core_detail_shows_templates_not_values(self):
        secret = "path-SECRET-77e1"
        _write(self.work / ".env", f"X_TOKEN={secret}\n")
        _write(self.work / "config.yaml", "mcp_servers:\n"
               "  web:\n    url: https://h.invalid/${X_TOKEN}/mcp\n"
               "  fs:\n    command: tool\n    args:\n    - ${X_TOKEN}\n    enabled: false\n")
        service = McpService(ProfilesService(), core=NoProcessCore())
        web = await service.detail("work", "web")
        fs = await service.detail("work", "fs")
        self.assertNotIn(secret, json.dumps([web, fs]))
        self.assertIn("${X_TOKEN}", web["url"])
        self.assertEqual(fs["args"], ["${X_TOKEN}"])

    async def test_real_core_roundtrip_in_temp_home(self):
        default_before = (self.default / "config.yaml").read_bytes()
        core = CoreMcp()

        def run():
            from hermes_cli.config_backend import CONFIG_MUTATION_LOCK
            with _runtime_scope(self.work), CONFIG_MUTATION_LOCK:
                self.assertTrue(core.save("x", {"url": "https://example.invalid/mcp"}))
                self.assertIs(core.set_enabled("x", False), False)
                core.set_tools("x", ["a"], None)
                servers, plugins = core.servers()
                self.assertIn("x", servers)
                self.assertIsNone(plugins["x"])
                self.assertEqual(core.env_key("my-srv"), "MCP_MY_SRV_API_KEY")

        await asyncio.to_thread(run)
        import hermes_yaml as yaml
        cfg = yaml.safe_load((self.work / "config.yaml").read_text(encoding="utf-8"))
        self.assertIs(cfg["mcp_servers"]["x"]["enabled"], False)
        self.assertEqual(cfg["mcp_servers"]["x"]["tools"]["include"], ["a"])
        self.assertEqual((self.default / "config.yaml").read_bytes(), default_before)

    async def test_app_chats_use_mcp_real_core(self):
        core = CoreMcp()
        servers = ("mcp_servers:\n  x:\n    url: https://x.invalid/mcp\n"
                   "  y:\n    url: https://y.invalid/mcp\n  z:\n    url: https://z.invalid/mcp\n    enabled: false\n")
        cases = [
            ("platform_toolsets:\n  cli: []\n", "none"),          # empty cli choice: app turns get no tools
            ("platform_toolsets:\n  cli:\n  - terminal\n", "all"),  # no server named: every enabled one
            ("platform_toolsets:\n  cli:\n  - terminal\n  - x\n", "some"),
            ("platform_toolsets:\n  cli:\n  - terminal\n  - x\n  - y\n", "all"),
            ("platform_toolsets:\n  hermes-app:\n  - terminal\n  - no_mcp\n", "none"),
        ]

        def run(path):
            with _runtime_scope(path):
                return core.app_chats_use_mcp("work", path)

        for toolsets, expected in cases:
            with self.subTest(toolsets=toolsets):
                _write(self.work / "config.yaml", servers + toolsets)
                self.assertEqual(await asyncio.to_thread(run, self.work), expected)


if __name__ == "__main__":
    unittest.main()
