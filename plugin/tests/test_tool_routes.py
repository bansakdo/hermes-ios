"""MCP routes: auth, error shapes, stdio inbox records. FakeCoreMcp under a temp HERMES home; no real MCP process."""
import asyncio
import json
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from aiohttp.test_utils import TestClient, TestServer  # noqa: E402
from gateway.config import PlatformConfig  # noqa: E402
from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402

from hermes_app.adapter import HermesAppAdapter  # noqa: E402
from hermes_app.hub import Hub  # noqa: E402
from hermes_app.server import build_app  # noqa: E402
from hermes_app.store import Store  # noqa: E402
from hermes_app.tool_mcp import McpService  # noqa: E402
from hermes_app.tool_routes import _TOOLS_MCP  # noqa: E402
from tests.test_tool_mcp import ENV_VALUE, McpTestBase  # noqa: E402

TOKEN = "secret-token"
AUTH = {"Authorization": f"Bearer {TOKEN}"}
STDIO = {"name": "fs", "transport": "stdio", "command": "npx", "args": ["-y", "fs-mcp"],
         "env": {"API_KEY": ENV_VALUE}}
BASE = "/profiles/work/mcp"


def setUpModule():  # as test_server.py: build_app needs the platform registered, whatever ran before
    platform_registry.register(PlatformEntry(
        name="hermes-app", label="Hermes App", adapter_factory=HermesAppAdapter,
        check_fn=lambda: True, source="builtin"))


def tearDownModule():
    platform_registry.unregister("hermes-app")


class RouteBase(McpTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.store = Store(self.default / "app.db")
        self.addCleanup(self.store.close)
        self.adapter = HermesAppAdapter(PlatformConfig(enabled=True, extra={}), store=self.store, hub=Hub())
        self.adapter.load_served_profiles = lambda: frozenset({"default"})
        app = build_app(self.adapter, TOKEN)
        app[_TOOLS_MCP] = self.service  # FakeCoreMcp-backed
        self.client = TestClient(TestServer(app))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)


class RoutesTest(RouteBase):
    async def test_mcp_routes_require_auth(self):
        calls = [("GET", BASE), ("POST", BASE), ("GET", BASE + "/fs"), ("DELETE", BASE + "/fs"),
                 ("PUT", BASE + "/fs/enabled"), ("PUT", BASE + "/fs/tools"), ("POST", BASE + "/fs/test")]
        for method, path in calls:
            resp = await self.client.request(method, path, json={})
            self.assertEqual(resp.status, 401, (method, path))

    async def test_build_app_reloads_only_served_profiles(self):
        app = build_app(self.adapter, TOKEN)
        self.assertEqual(app[_TOOLS_MCP]._served, self.adapter.served_profiles)

    async def test_mcp_routes_also_under_prefix(self):
        resp = await self.client.get("/app/profiles/work/mcp", headers=AUTH)
        self.assertEqual(resp.status, 200)
        self.assertIn("servers", await resp.json())

    async def test_create_stdio_logs_inbox(self):
        ws = await self.client.ws_connect(f"/ws?token={TOKEN}")
        resp = await self.client.post(BASE, json=STDIO, headers=AUTH)
        self.assertEqual(resp.status, 201)
        data = await resp.json()
        self.assertNotIn("stdio_added", data)
        self.assertNotIn(ENV_VALUE, json.dumps(data))
        items = self.store.list_inbox()
        self.assertEqual(len(items), 1)
        self.assertEqual((items[0]["kind"], items[0]["title"]), ("notice", "명령형 MCP 추가: fs"))
        body = items[0]["body"]
        self.assertIn("API_KEY", body)
        self.assertNotIn(ENV_VALUE, body)
        self.assertIn("프로필: work", body)
        self.assertIn("명령: npx -y fs-mcp", body)
        self.assertIn("상태: 꺼짐 · 시험 통과", body)
        for _ in range(5):
            event = await asyncio.wait_for(ws.receive_json(), 2)
            if event["type"] == "inbox.created":
                break
        self.assertEqual(event["type"], "inbox.created")
        await ws.close()

    async def test_create_http_does_not_log_inbox(self):
        resp = await self.client.post(BASE, json={"name": "gh", "transport": "http", "url": "https://x.example/mcp"},
                                      headers=AUTH)
        self.assertEqual(resp.status, 201)
        self.assertEqual(self.store.list_inbox(), [])

    async def test_enable_stdio_logs_inbox_and_409_without_test(self):
        await self.client.post(BASE, json=STDIO, headers=AUTH)
        self.core.probe_result = {"ok": True, "tools": []}
        # A new fingerprint-free state: drop the test the create made.
        self.service._tests.clear()
        resp = await self.client.put(BASE + "/fs/enabled", json={"enabled": True}, headers=AUTH)
        self.assertEqual(resp.status, 409)
        self.assertEqual(await resp.json(), {"error": "test_required"})
        self.assertEqual((await self.client.post(BASE + "/fs/test", headers=AUTH)).status, 200)
        resp = await self.client.put(BASE + "/fs/enabled", json={"enabled": True}, headers=AUTH)
        self.assertEqual(resp.status, 200)
        items = self.store.list_inbox()
        self.assertEqual(items[0]["title"], "명령형 MCP 켜짐: fs")  # newest first
        self.assertIn("상태: 켜짐", items[0]["body"])
        self.assertIn("API_KEY", items[0]["body"])
        self.assertNotIn(ENV_VALUE, items[0]["body"])
        # Turning it on again while on, or off, logs nothing more.
        resp = await self.client.put(BASE + "/fs/enabled", json={"enabled": True}, headers=AUTH)
        self.assertEqual(resp.status, 200)
        self.assertNotIn("stdio_enabled", await resp.json())
        await self.client.put(BASE + "/fs/enabled", json={"enabled": False}, headers=AUTH)
        self.assertEqual(len(self.store.list_inbox()), 2)

    async def test_inbox_logged_when_detail_read_fails_after_write(self):
        def broken_status(_profile_dir):
            raise RuntimeError("status gone")

        self.core.status = broken_status
        with self.assertLogs("hermes_app.tool_mcp", level="WARNING"):
            resp = await self.client.post(BASE, json=STDIO, headers=AUTH)
        self.assertEqual(resp.status, 201)
        self.assertIsNone((await resp.json())["server"])
        with self.assertLogs("hermes_app.tool_mcp", level="WARNING"):
            resp = await self.client.put(BASE + "/fs/enabled", json={"enabled": True}, headers=AUTH)
        self.assertEqual(resp.status, 200)
        data = await resp.json()
        self.assertEqual(data, {"server": None, "reloaded": True})
        titles = [i["title"] for i in self.store.list_inbox()]
        self.assertEqual(titles, ["명령형 MCP 켜짐: fs", "명령형 MCP 추가: fs"])
        self.assertIn("명령: npx -y fs-mcp", self.store.list_inbox()[0]["body"])

    async def test_error_shapes(self):
        resp = await self.client.post(BASE, json={**STDIO, "enabled": True}, headers=AUTH)
        self.assertEqual((resp.status, (await resp.json())["error"]), (400, "stdio_must_start_disabled"))
        self.core.validate_result = ["bad command"]
        resp = await self.client.post(BASE, json=STDIO, headers=AUTH)
        data = await resp.json()
        self.assertEqual((resp.status, data["error"], data["reasons"]), (400, "rejected", ["bad command"]))
        self.core.validate_result = []
        self.core.plugin_servers = {"kb": ("kb-plugin", {"command": "kb-mcp"})}
        resp = await self.client.delete(BASE + "/kb", headers=AUTH)
        self.assertEqual((resp.status, await resp.json()), (409, {"error": "plugin_owned"}))
        resp = await self.client.get(BASE + "/nope", headers=AUTH)
        self.assertEqual((resp.status, await resp.json()), (404, {"error": "not found"}))
        self.assertEqual((await self.client.get("/profiles/ghost/mcp", headers=AUTH)).status, 404)

    async def test_unexpected_error_is_500_without_message(self):
        async def boom(*_a, **_k):
            raise RuntimeError("leak /secret/path sk-123")
        self.service.list = boom
        with self.assertLogs("hermes_app.tool_routes", level="ERROR") as logs:
            resp = await self.client.get(BASE, headers=AUTH)
        self.assertEqual((resp.status, await resp.json()), (500, {"error": "tools unavailable"}))
        text = "\n".join(logs.output)
        self.assertIn("RuntimeError", text)
        self.assertNotIn("leak", text)
        self.assertNotIn("sk-123", text)

    async def test_invalid_json_400(self):
        for method, path in (("POST", BASE), ("PUT", BASE + "/fs/enabled"), ("PUT", BASE + "/fs/tools")):
            resp = await self.client.request(method, path, data="not json", headers=AUTH)
            self.assertEqual(resp.status, 400, (method, path))
            self.assertEqual(await resp.json(), {"error": "invalid json"})

    async def test_log_tool_event_swallows_store_failure(self):
        self.store.add_inbox_item = lambda *a, **k: (_ for _ in ()).throw(RuntimeError("db"))
        with self.assertLogs("hermes_app.adapter", level="WARNING"):
            self.assertEqual(self.adapter.log_tool_event("t", "b"), {})


if __name__ == "__main__":
    unittest.main()
