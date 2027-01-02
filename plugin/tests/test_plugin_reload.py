"""Core may load the plugin again while its server runs: the running app must go on answering with its own modules."""
import importlib
import pathlib
import sys
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from hermes_app import server, tts  # noqa: E402
from tests.test_server import AUTH, ServerTestBase, setUpModule, tearDownModule  # noqa: E402,F401


class PluginReloadTest(ServerTestBase):
    def reload_plugin(self):
        """What core's forced discovery does: drop the package with its submodules, then import it again."""
        def ours():
            return {n: m for n, m in sys.modules.items() if n == "hermes_app" or n.startswith("hermes_app.")}

        def restore(old=ours()):
            for name in ours():
                del sys.modules[name]
            sys.modules.update(old)

        self.addCleanup(restore)
        for name in ours():
            del sys.modules[name]
        self.assertIsNot(importlib.import_module("hermes_app.server"), server)

    async def status(self, method, path, body=None):
        return (await self.client.request(method, path, json=body, headers=AUTH)).status

    async def test_rooms_still_answer(self):
        self.reload_plugin()
        self.assertEqual(await self.status("GET", "/app/rooms"), 200)
        self.assertEqual(await self.status("GET", "/app/rooms/none"), 404)
        self.assertEqual(await self.status("POST", "/app/rooms", ["not an object"]), 400)

    async def test_tool_connections_still_log(self):
        self.reload_plugin()
        service = self.client.app[server._TOOLS_MCP]
        turned_on = {"stdio_enabled": {"command_line": "npx one", "env_keys": []}}
        with mock.patch.object(service, "set_enabled", mock.AsyncMock(return_value=turned_on)), \
                mock.patch.object(self.adapter, "log_tool_event") as logged:
            self.assertEqual(await self.status("PUT", "/app/profiles/alpha/mcp/one/enabled", {"enabled": True}), 200)
        logged.assert_called_once()

    async def test_speech_errors_keep_their_status(self):
        self.reload_plugin()
        service = self.client.app[server._TTS]
        with mock.patch.object(service, "speak", mock.AsyncMock(side_effect=tts.TtsBusy("busy"))):
            self.assertEqual(await self.status("POST", "/app/tts", {"text": "안녕"}), 503)

    async def test_memory_errors_keep_their_status(self):
        before = await self.status("GET", "/app/profiles/ghost/memory")
        self.reload_plugin()
        self.assertEqual((before, await self.status("GET", "/app/profiles/ghost/memory")), (404, 404))
