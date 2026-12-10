"""Profiles API against a throwaway HERMES root: never the real ~/.hermes, and core delete/control-socket
calls are always faked."""
import asyncio
import contextlib
import json
import os
import pathlib
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from aiohttp.test_utils import TestClient, TestServer  # noqa: E402
from gateway.config import PlatformConfig  # noqa: E402
from gateway.platform_registry import PlatformEntry, platform_registry  # noqa: E402
from hermes_cli import profiles as core_profiles  # noqa: E402

from hermes_app.adapter import HermesAppAdapter  # noqa: E402
from hermes_app.hub import Hub  # noqa: E402
from hermes_app.profiles import ProfileError, ProfilesService  # noqa: E402
from hermes_app.server import build_app  # noqa: E402
from hermes_app.store import Store  # noqa: E402

TOKEN = "secret-token"
AUTH = {"Authorization": f"Bearer {TOKEN}"}
MARKER = "SECRET-MARKER-7f3a9c"
LIST_FIELDS = {"name", "display_name", "description", "description_auto", "is_default", "model", "provider", "standalone", "parked",
               "served", "skill_count", "cron_count", "alias", "app_chat", "icon"}
DETAIL_EXTRA = {"reasoning_effort", "soul_bytes", "memory_bytes", "channels", "routed_channels", "toolsets", "toolsets_platform", "etag"}

DEFAULT_CONFIG = f"""\
model:
  default: gpt-5
  provider: openai
gateway:
  multiplex_profiles: true
  profile_routes:
  - name: a1
    platform: discord
    chat_id: '111'
    profile: alpha
  - name: a2
    platform: discord
    chat_id: '222'
    profile: alpha
  - name: o1
    platform: discord
    chat_id: '333'
    profile: other
"""
ALPHA_CONFIG = f"""\
# keep me: a user comment
model:
  default: gpt-5
  provider: openai
  base_url: https://old.example/v1
  api_mode: chat_completions
  api_key: {MARKER}
  key_env: OPENAI_ALT_KEY
agent:
  reasoning_effort: high
platform_toolsets:
  cli:
  - terminal
  - file
plugins:
  enabled:
  - moshi-hooks
timezone: Asia/Seoul
"""
BETA_CONFIG = """\
model:
  default: gpt-5
  provider: openai
gateway:
  standalone: true
platform_toolsets:
  hermes-app:
  - web
"""
ALPHA_SOUL = "너는 알파다.\n"
CATALOG = {
    "default": {"provider": "openai", "model": "gpt-5", "reasoning": "medium"},
    "providers": [{"slug": "openai", "name": "OpenAI", "models": [
        {"id": "gpt-5", "supports_reasoning": True, "reasoning_known": True,
         "efforts": [{"value": "low", "label": "Low"}, {"value": "high", "label": "High"}], "default_effort": "low"},
        {"id": "gpt-mini", "supports_reasoning": False, "reasoning_known": True, "efforts": [],
         "default_effort": None},
    ]}, {"slug": "anthropic", "name": "Anthropic", "models": [
        {"id": "claude-x", "supports_reasoning": True, "reasoning_known": True,
         "efforts": [{"value": "low", "label": "Low"}, {"value": "high", "label": "High"}], "default_effort": "low"},
        {"id": "claude-lite", "supports_reasoning": True, "reasoning_known": True,
         "efforts": [{"value": "low", "label": "Low"}], "default_effort": "low"},
    ]}],
}
# What the faked core switch_model resolves per provider: (base_url, api_mode).
ROUTES = {"openai": ("https://old.example/v1", "chat_completions"), "anthropic": ("", "anthropic_messages")}


def setUpModule():
    platform_registry.register(PlatformEntry(
        name="hermes-app", label="Hermes App", adapter_factory=HermesAppAdapter,
        check_fn=lambda: True, source="builtin"))


def tearDownModule():
    platform_registry.unregister("hermes-app")


def _write(path: pathlib.Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


class ProfilesTestBase(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        root = pathlib.Path(self._tmp.name).resolve()
        self.user_home = root / "home"
        self.default = self.user_home / ".hermes"
        self.default.mkdir(parents=True)
        for patcher in (mock.patch.object(pathlib.Path, "home", staticmethod(lambda: self.user_home)),
                        mock.patch.dict(os.environ, {"HERMES_HOME": str(self.default)}),
                        # Nothing may reach a live gateway from a test.
                        mock.patch("hermes_cli.profiles._notify_multiplexer", lambda canon: None),
                        mock.patch("hermes_cli.profiles.seed_profile_skills", self._seed),
                        mock.patch("hermes_cli.profiles.create_wrapper_script", lambda *a, **k: None),
                        mock.patch("hermes_cli.profiles.delete_profile", self._refuse_delete),
                        mock.patch("hermes_cli.gateway_multiplex_served.notify_multiplexer_profiles_changed",
                                   self._notify),
                        mock.patch("hermes_cli.model_switch.switch_model", self._fake_switch),
                        # Process/service probes never reach the real machine: own gateway PIDs per profile home.
                        mock.patch("hermes_cli.gateway.find_gateway_pids", self._fake_pids),
                        mock.patch("gateway.control_socket.request_unserve_profile", self._refuse_socket),
                        mock.patch("gateway.control_socket.request_serve_profile_hot", self._refuse_socket),
                        mock.patch("gateway.control_socket.reload_gateway_plugins", self._refuse_socket)):
            patcher.start()
            self.addCleanup(patcher.stop)
        # Safety: core must resolve every profile path inside the temp root before any test touches it.
        self.assertEqual(core_profiles._get_default_hermes_home().resolve(), self.default)
        self.assertEqual(core_profiles.get_profile_dir("alpha").resolve(), self.default / "profiles" / "alpha")
        self.seeded, self.notified, self.switch_calls = [], [], []
        self.own_pids, self.pid_probes = {}, []
        self._make_fixture()

        self.store = Store(root / "app.db")
        self.addCleanup(self.store.close)
        self.adapter = HermesAppAdapter(PlatformConfig(enabled=True, extra={}), store=self.store, hub=Hub())
        self.catalog_homes = []
        self.service = ProfilesService(core_catalog=self._fake_catalog)
        self.client = TestClient(TestServer(build_app(self.adapter, TOKEN, profiles=self.service)))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    def _seed(self, path, quiet=False):
        self.seeded.append(pathlib.Path(path).name)

    def _notify(self, name, timeout=8.0):
        self.notified.append((name, threading.current_thread() is threading.main_thread()))

    def _fake_pids(self, exclude_pids=None, all_profiles=False):
        from hermes_constants import get_hermes_home
        home = get_hermes_home().resolve()
        self.pid_probes.append((home, all_profiles))
        return list(self.own_pids.get(home, []))

    def _host(self, unserve=lambda name: {"unserved": name}, serve=lambda name: {"served": name}):
        """Fake host control socket: records (verb, host home, name, on main thread) in self.host_calls."""
        self.host_calls = []

        def record(verb, answer):
            def call(home, name, follow=False):  # follow: core >= 1.0 re-asks a pending verb for its outcome
                self.host_calls.append((verb + ("-follow" if follow else ""), pathlib.Path(home).resolve(), name,
                                        threading.current_thread() is threading.main_thread()))
                return answer(name, follow=True) if follow else answer(name)
            return call

        stack = contextlib.ExitStack()
        stack.enter_context(mock.patch("gateway.control_socket.request_unserve_profile", record("unserve", unserve)))
        stack.enter_context(mock.patch("gateway.control_socket.request_serve_profile_hot", record("serve", serve)))
        return stack

    def _fake_switch(self, raw_input, explicit_provider="", **kw):
        from hermes_cli.model_switch import ModelSwitchResult
        from hermes_constants import get_hermes_home
        self.switch_calls.append((explicit_provider, raw_input, get_hermes_home().resolve()))
        base_url, api_mode = ROUTES[explicit_provider]
        return ModelSwitchResult(success=True, new_model=raw_input, target_provider=explicit_provider,
                                 base_url=base_url, api_mode=api_mode)

    @staticmethod
    def _refuse_delete(*a, **k):
        raise AssertionError("real delete_profile must never run in tests")

    @staticmethod
    def _refuse_socket(*a, **k):
        raise AssertionError("control socket must be faked per test")

    def _fake_catalog(self):
        from hermes_constants import get_hermes_home
        self.catalog_homes.append(get_hermes_home().resolve())
        return CATALOG

    def _make_fixture(self):
        d = self.default
        _write(d / "config.yaml", DEFAULT_CONFIG)
        _write(d / ".env", f"OPENAI_API_KEY={MARKER}\nHERMES_APP_TOKEN={MARKER}\n")
        _write(d / "SOUL.md", "default soul\n")
        self.alpha = d / "profiles" / "alpha"
        _write(self.alpha / "config.yaml", ALPHA_CONFIG)
        _write(self.alpha / "profile.yaml", "display_name: 알파\ndescription: 첫 번째\n")
        _write(self.alpha / "SOUL.md", ALPHA_SOUL)
        _write(self.alpha / "memories" / "MEMORY.md", "m" * 10)
        _write(self.alpha / "memories" / "USER.md", "u" * 5)
        _write(self.alpha / ".env", f"DISCORD_BOT_TOKEN={MARKER}\nOPENAI_API_KEY={MARKER}\n")
        _write(self.alpha / "auth.json", json.dumps({"token": MARKER}))
        _write(self.alpha / "cron" / "jobs.json", json.dumps({"jobs": [{"id": "a"}, {"id": "b"}]}))
        (self.alpha / "state.db").write_bytes(b"x" * 1234)
        self.beta = d / "profiles" / "beta"
        _write(self.beta / "config.yaml", BETA_CONFIG)
        _write(self.beta / "SOUL.md", "beta soul\n")

    async def _json(self, method, path, **kw):
        resp = await self.client.request(method, path, headers=AUTH, **kw)
        return resp.status, await resp.json()

    async def _etag(self, name="alpha"):
        status, body = await self._json("GET", f"/app/profiles/{name}")
        self.assertEqual(status, 200, body)
        return body["etag"]


class ProfilesReadTest(ProfilesTestBase):
    async def test_list_profiles_fields(self):
        status, body = await self._json("GET", "/app/profiles")
        self.assertEqual(status, 200)
        rows = {p["name"]: p for p in body["profiles"]}
        self.assertEqual(list(rows), ["default", "alpha", "beta"])
        for row in rows.values():
            self.assertEqual(set(row), LIST_FIELDS)
        self.assertTrue(rows["default"]["is_default"])
        self.assertFalse(rows["default"]["standalone"])
        alpha = rows["alpha"]
        self.assertEqual((alpha["display_name"], alpha["description"]), ("알파", "첫 번째"))
        self.assertEqual((alpha["model"], alpha["provider"]), ("gpt-5", "openai"))
        self.assertEqual(alpha["cron_count"], 2)
        self.assertFalse(alpha["standalone"] or alpha["parked"] or alpha["served"])
        self.assertTrue(rows["beta"]["standalone"])
        self.assertEqual(rows["beta"]["cron_count"], 0)
        self.assertEqual(rows["default"]["app_chat"], {"enabled": True, "auto_route": False})
        self.assertEqual(alpha["app_chat"], {"enabled": False, "auto_route": False})

    async def test_detail_fields_and_404(self):
        status, alpha = await self._json("GET", "/app/profiles/alpha")
        self.assertEqual(status, 200)
        self.assertEqual(set(alpha), LIST_FIELDS | DETAIL_EXTRA)
        self.assertEqual(alpha["reasoning_effort"], "high")
        self.assertEqual(alpha["soul_bytes"], len(ALPHA_SOUL.encode()))
        self.assertEqual(alpha["memory_bytes"], 15)
        self.assertIn("discord", alpha["channels"])
        self.assertEqual(alpha["routed_channels"], 2)  # same count delete-check reports
        self.assertEqual(alpha["toolsets_platform"], "cli")
        self.assertTrue({"terminal", "file"} <= set(alpha["toolsets"]), alpha["toolsets"])
        self.assertIsInstance(alpha["etag"], str)
        self.assertTrue(alpha["etag"])
        status, beta = await self._json("GET", "/app/profiles/beta")
        self.assertEqual(beta["toolsets_platform"], "hermes-app")
        self.assertIn("web", beta["toolsets"])
        self.assertIsNone(beta["reasoning_effort"])
        self.assertEqual((beta["memory_bytes"], beta["channels"]), (0, []))
        self.assertEqual(beta["routed_channels"], 0)
        _, default = await self._json("GET", "/app/profiles/default")
        self.assertEqual(default["routed_channels"], 0)
        status, body = await self._json("GET", "/app/profiles/nope")
        self.assertEqual(status, 404)
        self.assertEqual((await self.client.get("/app/profiles/alpha")).status, 401)

    async def test_detail_never_contains_secret_values(self):
        texts = []
        for path in ("/app/profiles", "/app/profiles/default", "/app/profiles/alpha", "/app/profiles/beta",
                     "/app/profiles/alpha/soul", "/app/profiles/default/soul", "/app/profiles/alpha/models",
                     "/app/profiles/alpha/delete-check", "/app/profiles/default/delete-check"):
            resp = await self.client.get(path, headers=AUTH)
            self.assertEqual(resp.status, 200, path)
            texts.append(await resp.text())
        etag = await self._etag()
        resp = await self.client.put("/app/profiles/alpha/meta", headers=AUTH,
                                     json={"display_name": "새 알파", "etag": etag})
        texts.append(await resp.text())
        etag = (await resp.json())["etag"]
        resp = await self.client.patch("/app/profiles/alpha/config", headers=AUTH,
                                       json={"model": "claude-x", "provider": "anthropic", "etag": etag})
        self.assertEqual(resp.status, 200)
        texts.append(await resp.text())
        resp = await self.client.post("/app/profiles", headers=AUTH, json={"name": "gamma", "clone_from": "alpha"})
        self.assertEqual(resp.status, 201)
        texts.append(await resp.text())
        with mock.patch("gateway.control_socket.request_unserve_profile", lambda home, name: {"unserved": name}), \
                mock.patch("gateway.control_socket.request_serve_profile_hot", lambda home, name: {"served": name}):
            for path in ("/app/profiles/alpha/park", "/app/profiles/alpha/unpark", "/app/profiles/beta/park"):
                texts.append(await (await self.client.post(path, headers=AUTH)).text())
        errors = [self.client.get("/app/profiles/nope/delete-check", headers=AUTH),
                  self.client.delete("/app/profiles/default", headers=AUTH, json={"confirm_name": "default"}),
                  self.client.delete("/app/profiles/alpha", headers=AUTH, json={"confirm_name": "alpha"}),
                  self.client.patch("/app/profiles/alpha/config", headers=AUTH,
                                    json={"model": "gpt-5", "provider": "openai", "etag": "stale"}),
                  self.client.patch("/app/profiles/alpha/config", headers=AUTH, json={"terminal": 1, "etag": "e"}),
                  self.client.post("/app/profiles", headers=AUTH, json={"name": "alpha"})]
        for call in errors:
            resp = await call
            self.assertGreaterEqual(resp.status, 400)
            texts.append(await resp.text())
        for text in texts:
            self.assertNotIn(MARKER, text)


class ProfilesWriteTest(ProfilesTestBase):
    async def test_meta_update(self):
        etag = await self._etag()
        status, body = await self._json("PUT", "/app/profiles/alpha/meta",
                                        json={"display_name": " 새 이름 ", "description": "설명", "etag": etag})
        self.assertEqual(status, 200, body)
        self.assertEqual((body["display_name"], body["description"]), ("새 이름", "설명"))
        self.assertNotEqual(body["etag"], etag)
        meta = core_profiles.read_profile_meta(self.alpha)
        self.assertEqual((meta["display_name"], meta["description"], meta["description_auto"]),
                         ("새 이름", "설명", False))
        etag = body["etag"]
        for bad in ({"display_name": "x" * 65, "etag": etag}, {"display_name": 3, "etag": etag},
                    {"description": "d" * 1001, "etag": etag}, {"display_name": "y"}, {"etag": etag}):
            status, _ = await self._json("PUT", "/app/profiles/alpha/meta", json=bad)
            self.assertEqual(status, 400, bad)
        self.assertEqual(core_profiles.read_profile_meta(self.alpha)["display_name"], "새 이름")
        status, _ = await self._json("PUT", "/app/profiles/nope/meta", json={"display_name": "z", "etag": etag})
        self.assertEqual(status, 404)

    async def test_soul_roundtrip_and_size_limit(self):
        status, body = await self._json("GET", "/app/profiles/alpha/soul")
        self.assertEqual(status, 200)
        self.assertEqual(body["text"], ALPHA_SOUL)
        text = "새 성격\n" * 10
        status, body = await self._json("PUT", "/app/profiles/alpha/soul", json={"text": text, "etag": body["etag"]})
        self.assertEqual(status, 200, body)
        self.assertEqual((self.alpha / "SOUL.md").read_text(encoding="utf-8"), text)
        status, got = await self._json("GET", "/app/profiles/alpha/soul")
        self.assertEqual((got["text"], got["etag"]), (text, body["etag"]))
        exact = "a" * (64 * 1024)
        status, body = await self._json("PUT", "/app/profiles/alpha/soul", json={"text": exact, "etag": got["etag"]})
        self.assertEqual(status, 200)
        over = "가" * (64 * 1024 // 3 + 1)  # under 64K characters, over 64KB in UTF-8
        status, _ = await self._json("PUT", "/app/profiles/alpha/soul", json={"text": over, "etag": body["etag"]})
        self.assertEqual(status, 413)
        self.assertEqual((self.alpha / "SOUL.md").read_text(encoding="utf-8"), exact)
        status, _ = await self._json("PUT", "/app/profiles/alpha/soul", json={"text": 5, "etag": body["etag"]})
        self.assertEqual(status, 400)
        status, missing = await self._json("GET", "/app/profiles/beta/soul")
        self.assertEqual(missing["text"], "beta soul\n")

    async def test_config_patch_allowlist_model_reasoning(self):
        path = self.alpha / "config.yaml"
        etag = await self._etag()
        status, body = await self._json("PATCH", "/app/profiles/alpha/config",
                                        json={"reasoning_effort": "low", "etag": etag})
        self.assertEqual(status, 200, body)
        self.assertEqual(body["reasoning_effort"], "low")
        etag = body["etag"]
        before = path.read_bytes()
        for bad in ({"reasoning_effort": "ultra"}, {"model": "nope"}, {"model": "gpt-5", "provider": "nobody"},
                    {"model": ""}, {"model": 5}, {"provider": "openai", "model": {"default": "x"}}):
            status, _ = await self._json("PATCH", "/app/profiles/alpha/config", json={**bad, "etag": etag})
            self.assertEqual(status, 400, bad)
        self.assertEqual(path.read_bytes(), before)
        status, body = await self._json("PATCH", "/app/profiles/alpha/config",
                                        json={"model": "gpt-mini", "provider": "openai", "etag": etag})
        self.assertEqual(status, 200, body)
        self.assertEqual((body["model"], body["provider"]), ("gpt-mini", "openai"))
        written = path.read_text(encoding="utf-8")
        self.assertIn("# keep me: a user comment", written)
        self.assertIn("timezone: Asia/Seoul", written)
        self.assertIn("- terminal", written)
        # gpt-mini has no reasoning levels, so a level is refused for it.
        status, _ = await self._json("PATCH", "/app/profiles/alpha/config",
                                     json={"reasoning_effort": "low", "etag": body["etag"]})
        self.assertEqual(status, 400)
        self.assertEqual(self.catalog_homes[-1], self.alpha)

    async def test_config_patch_rejects_non_allowlisted_keys(self):
        path = self.alpha / "config.yaml"
        before = path.read_bytes()
        etag = await self._etag()
        for key in ("gateway", "terminal", "plugins", "platforms", "mcp_servers", "approvals", "security",
                    "command_allowlist", "model.default", "platform_toolsets"):
            status, body = await self._json("PATCH", "/app/profiles/alpha/config",
                                            json={key: {"x": 1}, "reasoning_effort": "low", "etag": etag})
            self.assertEqual(status, 400, key)
            self.assertIn(key, body["error"])
        status, _ = await self._json("PATCH", "/app/profiles/alpha/config", json={"etag": etag})
        self.assertEqual(status, 400)
        status, _ = await self._json("PATCH", "/app/profiles/alpha/config", json={"reasoning_effort": "low"})
        self.assertEqual(status, 400)
        self.assertEqual(path.read_bytes(), before)

    async def test_stale_etag_conflict(self):
        etag = await self._etag()
        path = self.alpha / "config.yaml"
        with path.open("a", encoding="utf-8") as f:  # the CLI edits the file after the app loaded it
            f.write("display:\n  show_reasoning: true\n")
        cli_version = path.read_bytes()
        status, body = await self._json("PATCH", "/app/profiles/alpha/config",
                                        json={"model": "gpt-mini", "provider": "openai", "etag": etag})
        self.assertEqual((status, body["error"]), (409, "stale etag"))
        self.assertEqual(path.read_bytes(), cli_version)
        status, _ = await self._json("PUT", "/app/profiles/alpha/meta", json={"display_name": "x", "etag": etag})
        self.assertEqual(status, 409)
        self.assertEqual(core_profiles.read_profile_meta(self.alpha)["display_name"], "알파")
        status, _ = await self._json("PUT", "/app/profiles/alpha/soul", json={"text": "x", "etag": etag})
        self.assertEqual(status, 409)
        self.assertEqual((self.alpha / "SOUL.md").read_text(encoding="utf-8"), ALPHA_SOUL)
        fresh = await self._etag()
        status, _ = await self._json("PATCH", "/app/profiles/alpha/config",
                                     json={"model": "gpt-mini", "provider": "openai", "etag": fresh})
        self.assertEqual(status, 200)
        self.assertIn("show_reasoning: true", path.read_text(encoding="utf-8"))

    async def test_profile_models_scoped(self):
        status, body = await self._json("GET", "/app/profiles/alpha/models")
        self.assertEqual((status, body), (200, CATALOG))
        self.assertEqual(self.catalog_homes, [self.alpha])
        status, _ = await self._json("GET", "/app/profiles/beta/models")
        self.assertEqual(self.catalog_homes, [self.alpha, self.beta])
        await self._json("GET", "/app/profiles/alpha/models")  # cached per profile
        self.assertEqual(len(self.catalog_homes), 2)
        status, _ = await self._json("GET", "/app/profiles/nope/models")
        self.assertEqual(status, 404)
        self.service._core_catalog = mock.Mock(side_effect=RuntimeError("down"))
        with self.assertLogs("hermes_app.profiles", "ERROR"):
            status, body = await self._json("GET", "/app/profiles/default/models")
        self.assertEqual((status, body), (500, {"error": "models unavailable"}))


class ProfilesModelWriteTest(ProfilesTestBase):
    def _model_block(self):
        from hermes_cli.config import read_user_config_raw
        return read_user_config_raw(self.alpha / "config.yaml").get("model")

    async def test_config_patch_model_change_syncs_route(self):
        # Same provider: core keeps the route (base_url, api_mode) and the key pointer, and drops the inline key.
        status, body = await self._json("PATCH", "/app/profiles/alpha/config",
                                        json={"model": "gpt-mini", "etag": await self._etag()})
        self.assertEqual(status, 200, body)
        block = self._model_block()
        self.assertEqual((block["default"], block["provider"]), ("gpt-mini", "openai"))
        self.assertEqual((block["base_url"], block["api_mode"], block["key_env"]),
                         ("https://old.example/v1", "chat_completions", "OPENAI_ALT_KEY"))
        self.assertNotIn("api_key", block)
        self.assertEqual(self.switch_calls, [("openai", "gpt-mini", self.alpha)])  # resolved in the profile scope
        # Provider change: the old provider's endpoint, wire protocol and key pointer must not linger (#25106).
        status, body = await self._json("PATCH", "/app/profiles/alpha/config",
                                        json={"model": "claude-x", "provider": "anthropic", "etag": body["etag"]})
        self.assertEqual(status, 200, body)
        block = self._model_block()
        self.assertEqual((block["default"], block["provider"], block["api_mode"]),
                         ("claude-x", "anthropic", "anthropic_messages"))
        for gone in ("base_url", "api_key", "key_env"):
            self.assertNotIn(gone, block)
        text = (self.alpha / "config.yaml").read_text(encoding="utf-8")
        self.assertIn("# keep me: a user comment", text)
        self.assertIn("timezone: Asia/Seoul", text)

    async def test_config_patch_switch_rejected(self):
        from hermes_cli.model_switch import ModelSwitchResult
        before = (self.alpha / "config.yaml").read_bytes()
        rejected = mock.Mock(return_value=ModelSwitchResult(success=False, error_message=f"bad {MARKER}"))
        with mock.patch("hermes_cli.model_switch.switch_model", rejected):
            status, body = await self._json("PATCH", "/app/profiles/alpha/config",
                                            json={"model": "claude-x", "provider": "anthropic",
                                                  "etag": await self._etag()})
        self.assertEqual((status, body), (400, {"error": "model switch rejected"}))
        self.assertEqual((self.alpha / "config.yaml").read_bytes(), before)

    async def test_config_patch_clears_unoffered_reasoning(self):
        from hermes_cli.config import read_user_config_raw
        # high is offered by claude-x: kept.
        status, body = await self._json("PATCH", "/app/profiles/alpha/config",
                                        json={"model": "claude-x", "provider": "anthropic", "etag": await self._etag()})
        self.assertEqual((status, body["reasoning_effort"]), (200, "high"))
        # claude-lite offers only low: the stored high is cleared, not left for a model that cannot take it.
        status, body = await self._json("PATCH", "/app/profiles/alpha/config",
                                        json={"model": "claude-lite", "etag": body["etag"]})
        self.assertEqual((status, body["reasoning_effort"]), (200, None))
        self.assertNotIn("reasoning_effort", read_user_config_raw(self.alpha / "config.yaml").get("agent") or {})
        # An explicit level in the same request wins over the clearing.
        status, body = await self._json("PATCH", "/app/profiles/alpha/config",
                                        json={"model": "claude-x", "reasoning_effort": "high", "etag": body["etag"]})
        self.assertEqual((status, body["reasoning_effort"]), (200, "high"))
        status, body = await self._json("PATCH", "/app/profiles/alpha/config",
                                        json={"model": "gpt-mini", "provider": "openai", "etag": body["etag"]})
        self.assertEqual((status, body["reasoning_effort"]), (200, None))


class ProfilesCreateTest(ProfilesTestBase):
    async def test_create_empty_and_clone(self):
        status, body = await self._json("POST", "/app/profiles",
                                        json={"name": "gamma", "display_name": "감마", "description": "빈 것"})
        self.assertEqual(status, 201, body)
        self.assertEqual((body["name"], body["display_name"], body["description"]), ("gamma", "감마", "빈 것"))
        gamma = self.default / "profiles" / "gamma"
        self.assertTrue(gamma.is_dir())
        self.assertEqual(self.seeded, ["gamma"])
        self.assertEqual(core_profiles.read_profile_meta(gamma)["display_name"], "감마")
        status, body = await self._json("POST", "/app/profiles", json={"name": "delta", "clone_from": "alpha"})
        self.assertEqual(status, 201, body)
        delta = self.default / "profiles" / "delta"
        self.assertEqual((delta / "SOUL.md").read_text(encoding="utf-8"), ALPHA_SOUL)
        self.assertEqual((body["model"], body["reasoning_effort"]), ("gpt-5", "high"))
        self.assertNotIn("discord", body["channels"])  # channels are never cloned
        self.assertEqual(self.seeded, ["gamma"])  # a clone copies skills instead of seeding
        self.assertFalse((delta / "cron" / "jobs.json").exists())
        status, listed = await self._json("GET", "/app/profiles")
        self.assertEqual([p["name"] for p in listed["profiles"]], ["default", "alpha", "beta", "delta", "gamma"])

    async def test_clone_from_standalone_runs_on_default_gateway(self):
        self.assertTrue(core_profiles.profile_is_standalone(self.beta))
        with self._host():
            status, body = await self._json("POST", "/app/profiles", json={"name": "blog-copy", "clone_from": "beta"})
        self.assertEqual(status, 201, body)
        copy = self.default / "profiles" / "blog-copy"
        self.assertFalse(body["standalone"])
        # The host never served a standalone clone, so it is only served now (no unserve first).
        self.assertEqual(self.host_calls, [("serve", self.default, "blog-copy", False)])
        self.assertTrue(body["reserve_confirmed"])
        self.assertFalse(core_profiles.profile_is_standalone(copy))
        self.assertIn("default: gpt-5", (copy / "config.yaml").read_text(encoding="utf-8"))  # the rest stays
        self.assertTrue(core_profiles.profile_is_standalone(self.beta))  # the source is untouched
        with self._host():
            status, body = await self._json("POST", "/app/profiles",
                                            json={"name": "alpha-copy", "clone_from": "alpha"})
        self.assertEqual((status, body["reserve_confirmed"]), (201, None))
        self.assertEqual(self.host_calls, [])  # a clone with nothing to fix needs no re-serve
        self.assertEqual(self.notified, [])

    async def test_clone_never_copies_app_plugin(self):
        from hermes_cli.config import read_user_config_raw
        _write(self.default / "config.yaml", "# host comment\n" + DEFAULT_CONFIG + """\
plugins:
  enabled:
  - hermes-app
  - moshi-hooks
platform_toolsets:
  cli:
  - terminal
  hermes-app:
  - web
  - terminal
display:
  show_reasoning: true
  platforms:
    hermes-app:
      tool_progress: false
""")
        manifest = (pathlib.Path(__file__).resolve().parents[1] / "hermes_app" / "plugin.yaml").read_text()
        for plugin, text in (("hermes-app", manifest), ("moshi-hooks", "name: moshi-hooks\nkind: standalone\n")):
            _write(self.default / "plugins" / plugin / "plugin.yaml", text)
            _write(self.default / "plugins" / plugin / "__init__.py", "def register(ctx):\n    pass\n")
        with self._host():
            status, body = await self._json("POST", "/app/profiles", json={"name": "copy", "clone_from": "default"})
        self.assertEqual(status, 201, body)
        # Core already served the clone with the copied config: the host unserves it, then serves the fixed one.
        self.assertEqual(self.host_calls, [("unserve", self.default, "copy", False),
                                           ("serve", self.default, "copy", False)])
        self.assertTrue(body["reserve_confirmed"])
        copy = self.default / "profiles" / "copy"
        raw = read_user_config_raw(copy / "config.yaml")
        self.assertEqual(raw["plugins"]["enabled"], ["moshi-hooks"])
        self.assertEqual(raw["platform_toolsets"], {"cli": ["terminal"]})
        self.assertEqual(raw["display"], {"show_reasoning": True, "platforms": {}})
        self.assertIn("# host comment", (copy / "config.yaml").read_text(encoding="utf-8"))
        self.assertFalse((copy / "plugins" / "hermes-app").exists())
        self.assertTrue((copy / "plugins" / "moshi-hooks" / "plugin.yaml").is_file())
        self.assertEqual(body["toolsets_platform"], "cli")
        # The source keeps its plugin, entries and tree.
        source = read_user_config_raw(self.default / "config.yaml")
        self.assertEqual(source["plugins"]["enabled"], ["hermes-app", "moshi-hooks"])
        self.assertIn("hermes-app", source["platform_toolsets"])
        self.assertTrue((self.default / "plugins" / "hermes-app" / "plugin.yaml").is_file())
        # A source without the app plugin: its plugins stay, and nothing needs a re-serve.
        with self._host():
            status, body = await self._json("POST", "/app/profiles",
                                            json={"name": "alpha-copy", "clone_from": "alpha"})
        self.assertEqual((status, body["reserve_confirmed"]), (201, None))
        self.assertEqual(self.host_calls, [])
        raw = read_user_config_raw(self.default / "profiles" / "alpha-copy" / "config.yaml")
        self.assertEqual(raw["plugins"]["enabled"], ["moshi-hooks"])
        self.assertEqual(raw["platform_toolsets"], {"cli": ["terminal", "file"]})
        self.assertEqual(self.notified, [])

    async def test_clone_settle_steps_are_independent(self):
        from hermes_cli.config import read_user_config_raw
        _write(self.default / "config.yaml", DEFAULT_CONFIG + "plugins:\n  enabled:\n  - hermes-app\n")
        _write(self.default / "plugins" / "hermes-app" / "plugin.yaml", "name: hermes-app\nkind: standalone\n")
        _write(self.default / "plugins" / "hermes-app" / "__init__.py", "def register(ctx):\n    pass\n")
        # The tree removal fails: the config is still stripped and the clone still re-served.
        with self._host(), mock.patch("hermes_app.profiles.shutil.rmtree", side_effect=OSError("busy")), \
                self.assertLogs("hermes_app.profiles", "WARNING") as logs:
            status, body = await self._json("POST", "/app/profiles", json={"name": "c1", "clone_from": "default"})
        self.assertEqual((status, body["reserve_confirmed"]), (201, True))
        self.assertEqual([c[0] for c in self.host_calls], ["unserve", "serve"])
        c1 = self.default / "profiles" / "c1"
        self.assertEqual(read_user_config_raw(c1 / "config.yaml")["plugins"]["enabled"], [])
        self.assertTrue((c1 / "plugins" / "hermes-app").is_dir())
        self.assertIn("OSError", "\n".join(logs.output))
        # The config strip fails: the standalone fix is still made and the clone served.
        with self._host(), mock.patch("hermes_app.profiles._strip_app_config", side_effect=OSError("ro")), \
                self.assertLogs("hermes_app.profiles", "ERROR"):
            status, body = await self._json("POST", "/app/profiles", json={"name": "c2", "clone_from": "beta"})
        self.assertEqual((status, body["reserve_confirmed"], body["standalone"]), (201, True, False))
        self.assertEqual([c[0] for c in self.host_calls], ["serve"])

    async def test_clone_reserve_accepts_not_yet_served(self):
        _write(self.default / "config.yaml", DEFAULT_CONFIG + "plugins:\n  enabled:\n  - hermes-app\n")
        # The host had not served the fresh clone yet: "not served" means nothing stale, so it serves it now.
        with self._host(unserve=lambda name: {"error": f"profile '{name}' is not served"}):
            status, body = await self._json("POST", "/app/profiles", json={"name": "c3", "clone_from": "default"})
        self.assertEqual((status, body["reserve_confirmed"]), (201, True))
        self.assertEqual([c[0] for c in self.host_calls], ["unserve", "serve"])
        # Its watcher served it in between: "already served" counts as served.
        with self._host(serve=lambda name: {"error": f"profile '{name}' is already served"}):
            status, body = await self._json("POST", "/app/profiles", json={"name": "c4", "clone_from": "default"})
        self.assertEqual((status, body["reserve_confirmed"]), (201, True))

    async def test_clone_reserve_follows_pending(self):
        # Core 1.0: a verb past its 5 s answer window says pending+follow; the follow-up gives the real outcome.
        _write(self.default / "config.yaml", DEFAULT_CONFIG + "plugins:\n  enabled:\n  - hermes-app\n")
        pending = {"pending": True, "follow": True}
        with self._host(unserve=lambda name, follow=False: {"unserved": name} if follow else pending,
                        serve=lambda name, follow=False: {"served": name} if follow else pending):
            status, body = await self._json("POST", "/app/profiles", json={"name": "c5", "clone_from": "default"})
        self.assertEqual((status, body["reserve_confirmed"]), (201, True))
        self.assertEqual([c[0] for c in self.host_calls], ["unserve", "unserve-follow", "serve", "serve-follow"])

    async def test_clone_reserve_not_confirmed_keeps_create(self):
        from hermes_cli.config import read_user_config_raw
        _write(self.default / "config.yaml", DEFAULT_CONFIG + "plugins:\n  enabled:\n  - hermes-app\n")
        cases = (("c1", lambda name: None, lambda name: {"served": name}, ["unserve"]),
                 ("c2", lambda name: {"unserved": name}, lambda name: {"served": name, "error": f"x {MARKER}"},
                  ["unserve", "serve"]))
        for name, unserve, serve, verbs in cases:
            with self._host(unserve=unserve, serve=serve), self.assertLogs("hermes_app.profiles", "WARNING") as logs:
                status, body = await self._json("POST", "/app/profiles", json={"name": name, "clone_from": "default"})
            self.assertEqual((status, body["reserve_confirmed"]), (201, False), name)
            self.assertEqual([c[0] for c in self.host_calls], verbs, name)
            self.assertNotIn(MARKER, "\n".join(logs.output))  # answer text is never logged
            raw = read_user_config_raw(self.default / "profiles" / name / "config.yaml")
            self.assertEqual(raw["plugins"]["enabled"], [])  # stripped whatever the host answered
            self.assertTrue((self.default / "profiles" / name).is_dir())

    async def test_create_rejects_bad_or_existing_name(self):
        for bad in ({"name": "Bad Name"}, {"name": "../x"}, {"name": "default"}, {"name": "hermes"}, {"name": ""},
                    {"name": 123}, {}, {"name": "ok", "clone_from": "nope"}, {"name": "ok", "clone_from": "../x"},
                    {"name": "ok", "display_name": "x" * 65}, {"name": "ok", "clone_from": 3}):
            status, _ = await self._json("POST", "/app/profiles", json=bad)
            self.assertEqual(status, 400, bad)
        status, body = await self._json("POST", "/app/profiles", json={"name": "alpha"})
        self.assertEqual((status, body["error"]), (409, "profile exists"))
        self.assertEqual(sorted(p.name for p in (self.default / "profiles").iterdir()), ["alpha", "beta"])

    async def test_name_validation(self):
        names = ["..", "../alpha", "/etc", "Alpha", "-x", ".deleted", "a b", "x" * 65, "alpha/../beta"]
        for name in names:
            with self.assertRaises(ProfileError) as ctx:
                await self.service.detail(name)
            self.assertEqual(ctx.exception.status, 400, name)
        for path in ("/app/profiles/%2e%2e%2falpha", "/app/profiles/...", "/app/profiles/a%2Fb",
                     "/app/profiles/%2e%2e%2falpha/soul", "/app/profiles/Alpha/delete-check"):
            resp = await self.client.get(path, headers=AUTH)
            self.assertEqual(resp.status, 400, path)
        resp = await self.client.put("/app/profiles/%2e%2e%2falpha/soul", headers=AUTH, json={"text": "x", "etag": "e"})
        self.assertEqual(resp.status, 400)
        resp = await self.client.delete("/app/profiles/%2e%2e%2falpha", headers=AUTH, json={"confirm_name": "../alpha"})
        self.assertEqual(resp.status, 400)
        self.assertEqual((self.alpha / "SOUL.md").read_text(encoding="utf-8"), ALPHA_SOUL)

    async def test_create_runs_off_loop(self):
        real_create = core_profiles.create_profile

        def slow_create(*a, **k):
            time.sleep(1.5)
            return real_create(*a, **k)

        def slow_list(*a, **k):
            time.sleep(1.5)
            return []

        for target, call in (("create_profile", lambda: self.client.post(
                "/app/profiles", headers=AUTH, json={"name": "slow"})),
                             ("list_profiles", lambda: self.client.get("/app/profiles", headers=AUTH))):
            fake = slow_create if target == "create_profile" else slow_list
            with mock.patch(f"hermes_cli.profiles.{target}", fake):
                task = asyncio.ensure_future(call())
                await asyncio.sleep(0.1)
                started = time.monotonic()
                health = await self.client.get("/app/health")
                self.assertEqual(health.status, 200)
                self.assertLess(time.monotonic() - started, 1.0, target)
                self.assertFalse(task.done(), target)
                resp = await task
                self.assertIn(resp.status, (200, 201), target)


class ProfilesDeleteTest(ProfilesTestBase):
    async def test_delete_check_reports_routes_and_counts(self):
        status, body = await self._json("GET", "/app/profiles/alpha/delete-check")
        self.assertEqual(status, 200)
        self.assertEqual(body, {"blocked_reason": "routed", "routed_channels": 2, "cron_count": 2,
                                "state_db_bytes": 1234, "standalone": False})
        status, body = await self._json("GET", "/app/profiles/beta/delete-check")
        self.assertEqual(body, {"blocked_reason": None, "routed_channels": 0, "cron_count": 0,
                                "state_db_bytes": 0, "standalone": True})
        status, body = await self._json("GET", "/app/profiles/default/delete-check")
        self.assertEqual(body["blocked_reason"], "default")
        status, _ = await self._json("GET", "/app/profiles/nope/delete-check")
        self.assertEqual(status, 404)

    async def test_delete_check_top_level_routes_win_and_bot_profile_counts(self):
        _write(self.default / "config.yaml", DEFAULT_CONFIG + """\
profile_routes:
- name: b1
  platform: discord
  chat_id: '444'
  profile: other
  bot_profile: beta
""")
        status, alpha = await self._json("GET", "/app/profiles/alpha/delete-check")
        self.assertEqual((alpha["blocked_reason"], alpha["routed_channels"]), (None, 0))  # gateway.* is shadowed
        status, beta = await self._json("GET", "/app/profiles/beta/delete-check")
        self.assertEqual((beta["blocked_reason"], beta["routed_channels"]), ("routed", 1))
        with mock.patch("hermes_cli.profiles.delete_profile", mock.Mock()) as fake:
            status, body = await self._json("DELETE", "/app/profiles/beta", json={"confirm_name": "beta"})
        self.assertEqual((status, body["blocked_reason"]), (409, "routed"))
        fake.assert_not_called()

    async def test_delete_guards(self):
        fake = mock.Mock()
        with mock.patch("hermes_cli.profiles.delete_profile", fake):
            status, body = await self._json("DELETE", "/app/profiles/default", json={"confirm_name": "default"})
            self.assertEqual((status, body["blocked_reason"]), (400, "default"))
            for bad in ({"confirm_name": "Beta"}, {"confirm_name": " beta"}, {}, {"confirm_name": 1}):
                status, _ = await self._json("DELETE", "/app/profiles/beta", json=bad)
                self.assertEqual(status, 400, bad)
            status, body = await self._json("DELETE", "/app/profiles/alpha", json={"confirm_name": "alpha"})
            self.assertEqual(status, 409)
            self.assertEqual((body["blocked_reason"], body["routed_channels"]), ("routed", 2))
            status, _ = await self._json("DELETE", "/app/profiles/nope", json={"confirm_name": "nope"})
            self.assertEqual(status, 404)
        fake.assert_not_called()
        self.assertTrue(self.alpha.is_dir() and self.beta.is_dir())

    async def test_delete_success_calls_core(self):
        calls = []

        def fake_delete(name, yes=False):
            calls.append((name, yes, threading.current_thread() is threading.main_thread()))
            return self.beta

        with mock.patch("hermes_cli.profiles.delete_profile", fake_delete):
            status, body = await self._json("DELETE", "/app/profiles/beta", json={"confirm_name": "beta"})
        self.assertEqual((status, body), (200, {"ok": True, "name": "beta", "settlement_pending": False}))
        self.assertEqual(calls, [("beta", True, False)])  # yes=True, off the event loop

        def pending(name, yes=False):
            raise core_profiles.ProfileIdentitySettlementPending(name, self.beta)

        with mock.patch("hermes_cli.profiles.delete_profile", pending):
            status, body = await self._json("DELETE", "/app/profiles/beta", json={"confirm_name": "beta"})
        self.assertEqual((status, body), (200, {"ok": True, "name": "beta", "settlement_pending": True}))

        with mock.patch("hermes_cli.profiles.delete_profile", mock.Mock(side_effect=RuntimeError(str(self.beta)))), \
                self.assertLogs("hermes_app.profiles", "ERROR") as logs:
            status, body = await self._json("DELETE", "/app/profiles/beta", json={"confirm_name": "beta"})
        self.assertEqual((status, body), (500, {"error": "delete failed"}))
        self.assertNotIn(str(self.beta), "\n".join(logs.output))  # exception text (paths) never logged


class ProfilesParkTest(ProfilesTestBase):
    async def test_park_served_multiplexed_profile_with_lock_only(self):
        # A multiplexed profile has gateway.lock (the host holds it) and no gateway.pid: not a gateway of its own.
        _write(self.alpha / "gateway.lock", "")
        with self._host(), mock.patch("hermes_cli.profiles._check_gateway_running", lambda path: True):
            status, body = await self._json("POST", "/app/profiles/alpha/park")
        self.assertEqual((status, body), (200, {"parked": True, "served": False, "confirmed": True}))
        self.assertEqual([c[0] for c in self.host_calls], ["unserve"])
        self.assertTrue((self.alpha / "gateway.parked").exists())

    async def test_park_unpark_idempotent_host_answers(self):
        not_served = lambda name: {"error": f"profile '{name}' is not served"}  # noqa: E731
        already = lambda name: {"error": f"profile '{name}' is already served"}  # noqa: E731
        with self._host(unserve=not_served, serve=already):
            status, body = await self._json("POST", "/app/profiles/alpha/park")
            self.assertEqual((status, body), (200, {"parked": True, "served": False, "confirmed": True}))
            status, body = await self._json("POST", "/app/profiles/alpha/unpark")
            self.assertEqual((status, body), (200, {"parked": False, "served": True, "confirmed": True}))
        # Other refusals stay unconfirmed: another profile's name, or a different error.
        with self._host(unserve=lambda name: {"error": "profile 'beta' is not served"},
                        serve=lambda name: {"error": f"profile '{name}' is parked (gateway.parked)"}):
            status, body = await self._json("POST", "/app/profiles/alpha/park")
            self.assertEqual(body["confirmed"], False)
            status, body = await self._json("POST", "/app/profiles/alpha/unpark")
            self.assertEqual(body["confirmed"], False)

    async def test_park_unpark_guards_and_marker(self):
        calls = []

        def unserve(home, name):
            calls.append(("unserve", pathlib.Path(home).resolve(), name,
                          threading.current_thread() is threading.main_thread()))
            return {"unserved": name}

        def serve(home, name):
            calls.append(("serve", pathlib.Path(home).resolve(), name,
                          threading.current_thread() is threading.main_thread()))
            return {"served": name}

        marker = self.alpha / "gateway.parked"
        with mock.patch("gateway.control_socket.request_unserve_profile", unserve), \
                mock.patch("gateway.control_socket.request_serve_profile_hot", serve):
            for name, reason in (("default", "default"), ("beta", "standalone")):
                status, body = await self._json("POST", f"/app/profiles/{name}/park")
                self.assertEqual((status, body["blocked_reason"]), (400, reason))
                status, body = await self._json("POST", f"/app/profiles/{name}/unpark")
                self.assertEqual((status, body["blocked_reason"]), (400, reason))
            self.assertEqual(calls, [])
            self.assertFalse((self.default / "gateway.parked").exists() or (self.beta / "gateway.parked").exists())

            status, body = await self._json("POST", "/app/profiles/alpha/park")
            self.assertEqual((status, body), (200, {"parked": True, "served": False, "confirmed": True}))
            self.assertTrue(marker.exists())
            self.assertEqual(calls, [("unserve", self.default, "alpha", False)])
            status, listed = await self._json("GET", "/app/profiles")
            self.assertTrue({p["name"]: p for p in listed["profiles"]}["alpha"]["parked"])
            status, detail = await self._json("GET", "/app/profiles/alpha")
            self.assertTrue(detail["parked"])

            status, body = await self._json("POST", "/app/profiles/alpha/unpark")
            self.assertEqual((status, body), (200, {"parked": False, "served": True, "confirmed": True}))
            self.assertFalse(marker.exists())
            self.assertEqual(calls[-1], ("serve", self.default, "alpha", False))
            status, _ = await self._json("POST", "/app/profiles/nope/park")
            self.assertEqual(status, 404)
            # A profile running its own gateway process keeps that process's lifecycle: refused, no marker.
            self.own_pids[self.alpha] = [43210]
            status, body = await self._json("POST", "/app/profiles/alpha/park")
            self.assertEqual((status, body["blocked_reason"]), (400, "profile_gateway_running"))
            self.assertFalse(marker.exists())
            self.assertEqual(len(calls), 2)
            self.assertEqual(self.pid_probes[-1], (self.alpha, False))  # probed as that profile's home
            self.own_pids.clear()

        # The host did not confirm: the marker still records the intent and the reply says so.
        with mock.patch("gateway.control_socket.request_unserve_profile", lambda home, name: None):
            status, body = await self._json("POST", "/app/profiles/alpha/park")
        self.assertEqual((status, body), (200, {"parked": True, "served": True, "confirmed": False}))
        self.assertTrue(marker.exists())
        with mock.patch("gateway.control_socket.request_serve_profile_hot",
                        lambda home, name: {"served": name, "error": "boom"}):
            status, body = await self._json("POST", "/app/profiles/alpha/unpark")
        self.assertEqual((status, body), (200, {"parked": False, "served": False, "confirmed": False}))
        self.assertFalse(marker.exists())


    async def test_park_unpark_follow_pending(self):
        pending = {"pending": True, "follow": True}
        with self._host(unserve=lambda name, follow=False: {"unserved": name} if follow else pending,
                        serve=lambda name, follow=False: {"served": name} if follow else pending):
            status, body = await self._json("POST", "/app/profiles/alpha/park")
            self.assertEqual((status, body), (200, {"parked": True, "served": False, "confirmed": True}))
            status, body = await self._json("POST", "/app/profiles/alpha/unpark")
            self.assertEqual((status, body), (200, {"parked": False, "served": True, "confirmed": True}))
        self.assertEqual([c[0] for c in self.host_calls], ["unserve", "unserve-follow", "serve", "serve-follow"])

    async def test_park_unpark_older_core_asks_once(self):
        # Core before 1.0 has no serve_profile_hot/unserve_profile helpers: one socket call, pending stays unconfirmed.
        from hermes_cli import gateway_profile_lifecycle as lifecycle
        saved = {n: getattr(lifecycle, n) for n in ("serve_profile_hot", "unserve_profile") if hasattr(lifecycle, n)}
        for n in saved:
            delattr(lifecycle, n)
        try:
            pending = {"pending": True, "follow": True}
            with self._host(unserve=lambda name: pending, serve=lambda name: {"served": name}):
                status, body = await self._json("POST", "/app/profiles/alpha/park")
                self.assertEqual((status, body), (200, {"parked": True, "served": True, "confirmed": False}))
                status, body = await self._json("POST", "/app/profiles/alpha/unpark")
                self.assertEqual((status, body), (200, {"parked": False, "served": True, "confirmed": True}))
            self.assertEqual([c[0] for c in self.host_calls], ["unserve", "serve"])
        finally:
            for n, fn in saved.items():
                setattr(lifecycle, n, fn)


class ProfilesLiveGuardTest(ProfilesTestBase):
    """Turning a profile off (park) and deleting it unserve it: refused with 409 while its turns run."""

    def _active(self, units):
        calls = []

        def query(home, verb, params=None, **kw):
            calls.append((pathlib.Path(home).resolve(), verb, params))
            return {"active_agents": len(units), "active_work": units, "profile": (params or {}).get("profile")}

        self.query_calls = calls
        return mock.patch("gateway.control_socket.query_gateway_control", query)

    async def test_park_refused_while_core_reports_live_turns(self):
        marker = self.alpha / "gateway.parked"
        unit = {"kind": "chat", "session": "agent:main:hermes-app:dm:c_1"}
        with self._host(), self._active([unit]):
            status, body = await self._json("POST", "/app/profiles/alpha/park")
        self.assertEqual(status, 409)
        self.assertEqual((body["error"], body["blocked_reason"], body["live_count"]),
                         ("conversations running", "live_sessions", 1))
        self.assertEqual(self.host_calls, [])  # never unserved
        self.assertFalse(marker.exists())  # profile stays on
        self.assertEqual(self.query_calls, [(self.default, "active-work", {"profile": "alpha"})])

    async def test_park_refused_while_app_conversation_busy_or_queued(self):
        chat = self.store.create_conversation("진행", profile="alpha")["chat_id"]
        self.adapter._dispatching[chat] = 1  # a hand-off on its way into core: core cannot see it yet
        with self._host(), self._active([]):
            status, body = await self._json("POST", "/app/profiles/alpha/park")
            self.assertEqual((status, body["error"], body["live_count"]), (409, "conversations running", 1))
            self.adapter._dispatching.clear()
            status, body = await self._json("POST", "/app/profiles/alpha/park")
            self.assertEqual(status, 200)  # idle again
        self.assertTrue((self.alpha / "gateway.parked").exists())

    async def test_park_allowed_when_idle_and_other_profiles_busy(self):
        other = self.store.create_conversation("남의 대화", profile="beta")["chat_id"]
        self.adapter._dispatching[other] = 1
        with self._host(), self._active([]):
            status, body = await self._json("POST", "/app/profiles/alpha/park")
        self.assertEqual((status, body), (200, {"parked": True, "served": False, "confirmed": True}))
        self.assertEqual([c[0] for c in self.host_calls], ["unserve"])

    async def test_unpark_is_never_guarded(self):
        unit = {"kind": "chat", "session": "x"}
        with self._host(), self._active([unit]):
            status, _ = await self._json("POST", "/app/profiles/alpha/unpark")
        self.assertEqual(status, 200)

    async def test_delete_refused_while_live_then_allowed(self):
        fake = mock.Mock(return_value=self.alpha)
        with mock.patch("hermes_cli.profiles.delete_profile", fake), \
                mock.patch.object(ProfilesService, "_delete_check", lambda self, name: {"blocked_reason": None}):
            with self._active([{"kind": "chat", "session": "x"}]):
                status, body = await self._json("DELETE", "/app/profiles/alpha", json={"confirm_name": "alpha"})
            self.assertEqual((status, body["error"], body["blocked_reason"]), (409, "conversations running", "live_sessions"))
            fake.assert_not_called()
            with self._active([]):
                status, _ = await self._json("DELETE", "/app/profiles/alpha", json={"confirm_name": "alpha"})
            self.assertEqual(status, 200)
            fake.assert_called_once()

    async def test_no_answer_from_host_counts_as_idle(self):
        with self._host(), mock.patch("gateway.control_socket.query_gateway_control", lambda *a, **k: None):
            status, _ = await self._json("POST", "/app/profiles/alpha/park")
        self.assertEqual(status, 200)


class ProfilesAppChatTest(ProfilesTestBase):
    """D4: PUT /profiles/{name}/app-chat prepares a profile for app conversations and puts it back exactly."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.installed = self.default / "plugins" / "hermes-app"
        _write(self.installed / "plugin.yaml", "name: hermes-app\n")
        # A loadable stand-in: the detail view's toolset resolve runs plugin discovery in the profile's home.
        _write(self.installed / "__init__.py", "def register(ctx):\n    pass\n")
        self.link = self.alpha / "plugins" / "hermes-app"
        self.reloads, self.reload_answer = [], {"reloaded": True}

    def _reload(self):
        def reload(home, *, profile_home=None, timeout=30.0):
            self.reloads.append((pathlib.Path(home).resolve(), pathlib.Path(profile_home).resolve(),
                                 threading.current_thread() is threading.main_thread()))
            return self.reload_answer
        return mock.patch("gateway.control_socket.reload_gateway_plugins", reload)

    def _raw(self, profile_dir=None):
        from hermes_cli.config import read_user_config_raw
        return read_user_config_raw((profile_dir or self.alpha) / "config.yaml")

    def _meta(self):
        import hermes_yaml as yaml
        return yaml.safe_load((self.alpha / "profile.yaml").read_text(encoding="utf-8"))

    async def _put(self, name="alpha", **body):
        return await self._json("PUT", f"/app/profiles/{name}/app-chat", json=body)

    async def test_enable_then_disable_puts_everything_back(self):
        raw_before = self._raw()
        with self._reload():
            status, body = await self._put(enabled=True, auto_route=True)
        self.assertEqual(status, 200, body)
        self.assertEqual((body["app_chat"], body["restart_required"]), ({"enabled": True, "auto_route": True}, False))
        self.assertEqual(body["etag"], await self._etag())  # the detail after the write
        self.assertEqual(self.reloads, [(self.default, self.alpha, False)])  # the profile's scope, off the loop
        self.assertTrue(self.link.is_symlink())
        self.assertEqual(self.link.resolve(), self.installed.resolve())
        raw = self._raw()
        self.assertEqual(raw["plugins"], {"enabled": ["moshi-hooks", "hermes-app"], "stream_reasoning_deltas": True})
        self.assertEqual(raw["display"], {"platforms": {"hermes-app": {"tool_progress": False}}})
        self.assertEqual((raw["timezone"], raw["model"]["api_key"]), ("Asia/Seoul", MARKER))  # the rest untouched
        self.assertIn("# keep me: a user comment", (self.alpha / "config.yaml").read_text(encoding="utf-8"))
        meta = self._meta()
        self.assertEqual((meta["display_name"], meta["description"]), ("알파", "첫 번째"))
        self.assertTrue(meta["ui_meta"]["hermes-app"]["auto_route"])
        self.assertEqual(meta["_ui_meta_revisions"]["hermes-app"], 2)
        status, listed = await self._json("GET", "/app/profiles")
        self.assertEqual({p["name"]: p["app_chat"] for p in listed["profiles"]}["alpha"],
                         {"enabled": True, "auto_route": True})

        with self._reload():
            status, body = await self._put(enabled=False)
        self.assertEqual((status, body["app_chat"], body["restart_required"]),
                         (200, {"enabled": False, "auto_route": False}, False))
        self.assertEqual(self._raw(), raw_before)
        # Core's comment-preserving writer keeps comments (it may re-indent lists).
        self.assertIn("# keep me: a user comment", (self.alpha / "config.yaml").read_text(encoding="utf-8"))
        self.assertFalse(self.link.is_symlink() or self.link.exists())
        self.assertTrue(self.installed.is_dir())  # only the link went, never the installed plugin
        meta = self._meta()
        self.assertNotIn("ui_meta", meta)
        self.assertEqual((meta["display_name"], meta["description"]), ("알파", "첫 번째"))
        self.assertEqual(len(self.reloads), 2)

    async def test_disable_restores_values_that_were_there_before(self):
        _write(self.alpha / "config.yaml", ALPHA_CONFIG.replace("plugins:\n  enabled:\n  - moshi-hooks\n", (
            "plugins:\n  enabled:\n  - moshi-hooks\n  stream_reasoning_deltas: true\n"
            "display:\n  tool_progress: all\n  platforms:\n    discord: {tool_progress: new}\n"
            "    hermes-app: {show_reasoning: true, tool_progress: all}\n")))
        _write(self.alpha / "profile.yaml", "display_name: 알파\nui_meta:\n  hermes-bots: {title: x}\n")
        raw_before = self._raw()
        with self._reload():
            await self._put(enabled=True)
            self.assertEqual(self._raw()["display"]["platforms"]["hermes-app"],
                             {"show_reasoning": True, "tool_progress": False})
            status, body = await self._put(enabled=True, auto_route=False)  # again: the first record is kept
            self.assertEqual((status, body["restart_required"]), (200, False))
            self.assertEqual(len(self.reloads), 1)  # nothing changed the second time: no reload
            await self._put(enabled=False)
        self.assertEqual(self._raw(), raw_before)
        self.assertEqual(self._meta()["ui_meta"], {"hermes-bots": {"title": "x"}})

    async def test_reenable_after_a_hand_edit_still_reverts_what_it_adds(self):
        raw_before = self._raw()
        with self._reload():
            await self._put(enabled=True)
            self.link.unlink()  # removed by hand; the record from the first enable stays
            status, body = await self._put(enabled=True)
            self.assertEqual((status, body["app_chat"]["enabled"]), (200, True))
            await self._put(enabled=False)
        self.assertFalse(self.link.is_symlink() or self.link.exists())
        self.assertEqual(self._raw(), raw_before)

    async def test_unconfirmed_reload_reports_restart_required(self):
        self.reload_answer = None  # no host answered (or it does not serve the profile)
        with self._reload():
            status, body = await self._put(enabled=True)
        self.assertEqual((status, body["app_chat"]["enabled"], body["restart_required"]), (200, True, True))
        self.reload_answer = {"reloaded": False, "error": "home is not served by this gateway"}
        with self._reload():
            status, body = await self._put(enabled=False)
        self.assertEqual((status, body["restart_required"]), (200, True))

    async def test_guards(self):
        with self._reload():
            for name, body, status, error in (
                    ("default", {"enabled": True}, 400, "default profile"),
                    ("default", {"enabled": False}, 400, "default profile"),
                    ("beta", {"enabled": True}, 400, "standalone profile"),
                    ("alpha", {"enabled": "yes"}, 400, "enabled must be a boolean"),
                    ("alpha", {}, 400, "enabled must be a boolean"),
                    ("alpha", {"enabled": True, "auto_route": 1}, 400, "auto_route must be a boolean"),
                    ("alpha", {"enabled": False, "auto_route": True}, 400, "auto_route needs enabled"),
                    ("nope", {"enabled": True}, 404, "not found"),
                    ("Alpha", {"enabled": True}, 400, "invalid profile name")):
                got, answer = await self._put(name, **body)
                self.assertEqual((got, answer["error"]), (status, error), (name, body))
            (self.alpha / "gateway.parked").touch()
            got, answer = await self._put(enabled=True)
            self.assertEqual((got, answer["blocked_reason"]), (400, "parked"))
            (self.alpha / "gateway.parked").unlink()
            self.link.mkdir(parents=True)  # a real directory (e.g. an old copy): never replaced
            got, answer = await self._put(enabled=True)
            self.assertEqual((got, answer["error"]), (409, "app plugin path in use"))
            self.link.rmdir()
            (self.installed / "plugin.yaml").unlink()
            got, answer = await self._put(enabled=True)
            self.assertEqual((got, answer["error"]), (409, "app plugin not installed"))
            _write(self.installed / "plugin.yaml", "name: hermes-app\n")
            _write(self.alpha / "config.yaml",
                   ALPHA_CONFIG.replace("  - moshi-hooks\n", "  - moshi-hooks\n  disabled:\n  - hermes-app\n"))
            got, answer = await self._put(enabled=True)
            self.assertEqual((got, answer["error"]), (409, "app plugin disabled"))
        self.assertEqual(self.reloads, [])
        self.assertFalse(self.link.exists() or self.link.is_symlink())
        self.assertNotIn("ui_meta", self._meta())

    async def test_enabled_means_core_would_load_the_plugin(self):
        _write(self.alpha / "config.yaml", ALPHA_CONFIG.replace("  - moshi-hooks\n", "  - moshi-hooks\n  - hermes-app\n"))
        self.assertFalse((await self.service.detail("alpha"))["app_chat"]["enabled"])  # listed, but not in plugins/
        self.assertFalse(await self.service.app_chat_enabled("alpha"))
        self.link.parent.mkdir(parents=True)
        self.link.symlink_to(self.installed)
        self.assertTrue(await self.service.app_chat_enabled("alpha"))
        self.assertTrue(await self.service.app_chat_enabled("default"))
        self.assertFalse(await self.service.app_chat_enabled("gone"))

    def _enable_by_hand(self, extra=""):
        """The spike's Option B: plugin listed, link to the installed plugin, display/stream keys set by hand."""
        _write(self.alpha / "config.yaml", ALPHA_CONFIG.replace(
            "  - moshi-hooks\n", "  - moshi-hooks\n  - hermes-app\n  stream_reasoning_deltas: true\n") + extra)
        self.link.parent.mkdir(parents=True, exist_ok=True)
        self.link.symlink_to(self.installed)

    async def test_hand_enabled_then_disabled_is_off(self):
        self._enable_by_hand()
        with self._reload():
            status, body = await self._put(enabled=False)  # no record: nothing says what the keys were before
        self.assertEqual((status, body["app_chat"]["enabled"], body["restart_required"]), (200, False, False))
        self.assertFalse(await self.service.app_chat_enabled("alpha"))
        raw = self._raw()
        self.assertEqual(raw["plugins"], {"enabled": ["moshi-hooks"], "stream_reasoning_deltas": True})
        self.assertFalse(self.link.is_symlink() or self.link.exists())
        self.assertTrue(self.installed.is_dir())
        self.assertEqual(len(self.reloads), 1)

    async def test_hand_enabled_then_enable_then_disable_is_off(self):
        self._enable_by_hand("display:\n  platforms:\n    hermes-app: {tool_progress: false}\n")
        raw_before = self._raw()
        with self._reload():
            status, body = await self._put(enabled=True, auto_route=True)  # records {listed: True, link: False}
            self.assertEqual((status, body["app_chat"]), (200, {"enabled": True, "auto_route": True}))
            status, body = await self._put(enabled=False)
        self.assertEqual((status, body["app_chat"]), (200, {"enabled": False, "auto_route": False}))
        self.assertFalse(await self.service.app_chat_enabled("alpha"))
        raw = self._raw()
        self.assertEqual(raw["plugins"]["enabled"], ["moshi-hooks"])
        # The recorded originals (here: the hand-set values) come back; only the app-chat switch itself is off.
        self.assertEqual(raw["plugins"]["stream_reasoning_deltas"], True)
        self.assertEqual(raw["display"], raw_before["display"])
        self.assertFalse(self.link.is_symlink() or self.link.exists())
        self.assertNotIn("hermes-app", (self._meta().get("ui_meta") or {}))

    async def test_corrupt_profile_yaml_reports_what_core_loads_and_toggles(self):
        corrupt = "a: [unclosed\n  b: : :\n"
        self._enable_by_hand()
        _write(self.alpha / "profile.yaml", corrupt)
        # Core's plugin discovery reads only config.yaml and the link, so app chat is on there: the list agrees.
        status, listed = await self._json("GET", "/app/profiles")
        self.assertEqual(status, 200, listed)
        self.assertEqual({p["name"]: p["app_chat"] for p in listed["profiles"]}["alpha"],
                         {"enabled": True, "auto_route": False})
        self.assertTrue(await self.service.app_chat_enabled("alpha"))
        with self._reload():
            status, body = await self._put(enabled=False)
        self.assertEqual((status, body["app_chat"]), (200, {"enabled": False, "auto_route": False}), body)
        self.assertFalse(self.link.is_symlink() or self.link.exists())
        self.assertEqual(self._raw()["plugins"]["enabled"], ["moshi-hooks"])
        with self._reload():  # and back on: profile.yaml is rewritten from defaults, as core's meta writer does
            status, body = await self._put(enabled=True, auto_route=True)
        self.assertEqual((status, body["app_chat"]), (200, {"enabled": True, "auto_route": True}), body)
        self.assertTrue(self._meta()["ui_meta"]["hermes-app"]["auto_route"])
        _write(self.alpha / "profile.yaml", corrupt)
        with self._reload():
            status, body = await self._put(enabled=True, auto_route=False)
        self.assertEqual((status, body["app_chat"]), (200, {"enabled": True, "auto_route": False}), body)

    def test_app_turn_toolsets_follow_the_profile(self):
        from hermes_app.profiles import app_turn_toolsets
        self.assertEqual(app_turn_toolsets(self.alpha), ["terminal", "file"])  # its own cli list
        self.assertIsNone(app_turn_toolsets(self.beta))  # its own hermes-app list: core applies it
        _write(self.alpha / "config.yaml", "model: gpt-5\n")
        self.assertEqual(app_turn_toolsets(self.alpha), ["hermes-cli"])  # cli unsaved: core's cli default
        _write(self.alpha / "config.yaml", "platform_toolsets:\n  cli: []\n")
        self.assertEqual(app_turn_toolsets(self.alpha), ["no_mcp"])  # explicitly none
        _write(self.alpha / "config.yaml", "platform_toolsets: [\n")
        with self.assertLogs("hermes_app.profiles", "WARNING"):
            self.assertEqual(app_turn_toolsets(self.alpha), ["no_mcp"])  # unreadable: fail closed


class ProfilesAutoRouteTest(ProfilesTestBase):
    """D6 cards (auto-route candidates, ETag-cached) and D7 POST /profiles/{name}/describe."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.installed = self.default / "plugins" / "hermes-app"
        _write(self.installed / "plugin.yaml", "name: hermes-app\n")
        _write(self.installed / "__init__.py", "def register(ctx):\n    pass\n")
        self.gamma = self._hand_enabled("gamma", "description: 서버 운영과 배포를 맡음\ndescription_auto: true\n")
        self.delta = self._hand_enabled("delta", "display_name: 델타\n")
        self._hand_enabled("eps", "description: 자동 연결 후보 아님\n", auto_route=False)
        self.reloads = []

        def reload(home, *, profile_home=None, timeout=30.0):
            self.reloads.append(pathlib.Path(profile_home).name)
            return {"reloaded": True}
        patcher = mock.patch("gateway.control_socket.reload_gateway_plugins", reload)
        patcher.start()
        self.addCleanup(patcher.stop)

    def _hand_enabled(self, name, meta, auto_route=True):
        path = self.default / "profiles" / name
        _write(path / "config.yaml", "model:\n  default: gpt-5\nplugins:\n  enabled:\n  - hermes-app\n")
        ui = "ui_meta:\n  hermes-app:\n    auto_route: true\n" if auto_route else ""
        _write(path / "profile.yaml", meta + ui)
        _write(path / "SOUL.md", f"{name} soul\n")  # a bare profile gets one seeded on first use (ETag churn)
        (path / "plugins").mkdir()
        (path / "plugins" / "hermes-app").symlink_to(self.installed)
        return path

    async def test_cards_are_the_auto_route_candidates_among_served(self):
        cards = await self.service.route_cards({"default", "alpha", "beta", "gamma", "delta", "eps", "gone"})
        # alpha: app chat off; beta: standalone, no app chat; eps: auto_route off; gone: no such profile;
        # default: the fallback, never a candidate.
        self.assertEqual(cards, [{"name": "delta", "card": "델타"},
                                 {"name": "gamma", "card": "서버 운영과 배포를 맡음\ngamma"}])
        self.assertEqual(await self.service.route_cards({"default", "gamma"}),
                         [{"name": "gamma", "card": "서버 운영과 배포를 맡음\ngamma"}])  # only served names
        self.assertEqual(await self.service.route_cards({"default"}), [])
        status, body = await self._json("PUT", "/app/profiles/alpha/app-chat",
                                        json={"enabled": True, "auto_route": True})
        self.assertEqual(status, 200, body)
        self.assertEqual(self.reloads, ["alpha"])
        cards = await self.service.route_cards({"alpha", "gamma"})
        self.assertEqual(cards[0], {"name": "alpha", "card": "첫 번째\n알파"})  # user description, then display name

    def test_card_order_and_cap(self):
        from hermes_app.profiles import route_card
        self.assertEqual(route_card("x", {"description": "사용자 설명", "description_auto": False,
                                          "display_name": "엑스"}), "사용자 설명\n엑스")
        self.assertEqual(route_card("x", {"description": "생성 설명", "description_auto": True}), "생성 설명\nx")
        self.assertEqual(route_card("x", {"display_name": " 엑스 "}), "엑스")
        self.assertEqual(route_card("x", {}), "x")
        self.assertEqual(len(route_card("x", {"description": "가" * 1000})), 300)

    async def test_card_cache_follows_the_etag(self):
        import hermes_app.profiles as profiles_mod
        built = []
        real = profiles_mod.route_card

        def counting(name, meta):
            built.append(name)
            return real(name, meta)
        with mock.patch.object(profiles_mod, "route_card", counting):
            await self.service.route_cards({"gamma", "delta"})
            await self.service.route_cards({"gamma", "delta"})
            self.assertEqual(sorted(built), ["delta", "gamma"])  # unchanged profiles are not re-read
            etag = await self._etag("delta")
            status, _ = await self._json("PUT", "/app/profiles/delta/meta",
                                         json={"etag": etag, "display_name": "새 델타"})
            self.assertEqual(status, 200)
            cards = await self.service.route_cards({"gamma", "delta"})
            self.assertEqual(cards[0], {"name": "delta", "card": "새 델타"})
            etag = await self._etag("gamma")
            status, _ = await self._json("PUT", "/app/profiles/gamma/meta",
                                         json={"etag": etag, "description": "배포 전담"})
            self.assertEqual(status, 200)
            cards = await self.service.route_cards({"gamma", "delta"})
            self.assertEqual(cards[1], {"name": "gamma", "card": "배포 전담\ngamma"})
            self.assertEqual(sorted(built), ["delta", "delta", "gamma", "gamma"])
            # Turning auto-route off (ui_meta) changes profile.yaml, so the candidate drops out at once.
            status, _ = await self._json("PUT", "/app/profiles/gamma/app-chat",
                                         json={"enabled": True, "auto_route": False})
            self.assertEqual(status, 200)
            self.assertEqual([c["name"] for c in await self.service.route_cards({"gamma", "delta"})], ["delta"])
            # Removing the plugin link by hand (no file the ETag covers changes) still invalidates.
            (self.delta / "plugins" / "hermes-app").unlink()
            self.assertEqual(await self.service.route_cards({"gamma", "delta"}), [])

    # -- describe (D7) --

    def _describer(self, description="서버 운영 전담 프로필.", ok=True, delay=0.0):
        calls = []

        def describe(name, overwrite):
            calls.append((name, overwrite, threading.current_thread() is threading.main_thread()))
            if delay:
                time.sleep(delay)
                return mock.Mock(ok=False)
            if ok:
                core_profiles.write_profile_meta(core_profiles.get_profile_dir(name), description=description,
                                                 description_auto=True)
            return mock.Mock(ok=ok, reason="failed to write profile.yaml: /secret/path", description=None)
        self.service._describer = describe
        return calls

    async def test_describe_success(self):
        calls = self._describer()
        status, body = await self._json("POST", "/app/profiles/delta/describe")
        self.assertEqual(status, 200, body)
        self.assertEqual(calls, [("delta", False, False)])  # off the loop
        self.assertEqual((body["description"], body["description_auto"]), ("서버 운영 전담 프로필.", True))
        self.assertEqual(body["etag"], await self._etag("delta"))
        self.assertEqual((await self.service.route_cards({"delta"}))[0]["card"], "서버 운영 전담 프로필.\n델타")

    async def test_describe_keeps_a_user_description_unless_overwrite(self):
        calls = self._describer()
        status, body = await self._json("POST", "/app/profiles/alpha/describe", json={})
        self.assertEqual((status, body), (409, {"error": "user description"}))
        self.assertEqual(calls, [])
        status, body = await self._json("POST", "/app/profiles/alpha/describe", json={"overwrite": True})
        self.assertEqual((status, body["description"], body["description_auto"]),
                         (200, "서버 운영 전담 프로필.", True))
        self.assertEqual(calls, [("alpha", True, False)])
        # A generated description is always replaceable.
        status, _ = await self._json("POST", "/app/profiles/gamma/describe")
        self.assertEqual(status, 200)

    async def test_describe_timeout(self):
        calls = self._describer(delay=0.5)
        self.service.describe_timeout = 0.1
        start = time.monotonic()
        with self.assertLogs("hermes_app.profiles", "WARNING"):
            status, body = await self._json("POST", "/app/profiles/delta/describe")
        self.assertEqual((status, body), (504, {"error": "describe timeout"}))
        self.assertLess(time.monotonic() - start, 0.45)
        await asyncio.sleep(0.5)  # let the worker thread finish before the temp home goes
        self.assertEqual(len(calls), 1)

    async def test_describe_failure_and_bad_requests(self):
        calls = self._describer(ok=False)
        with self.assertLogs("hermes_app.profiles", "WARNING") as logs:
            status, body = await self._json("POST", "/app/profiles/delta/describe")
        self.assertEqual((status, body), (502, {"error": "describe failed"}))
        self.assertNotIn("/secret/path", "\n".join(logs.output))
        for path, expected in (("/app/profiles/nobody/describe", (404, {"error": "not found"})),
                               ("/app/profiles/Bad!/describe", (400, {"error": "invalid profile name"})),
                               ("/app/profiles/..%2Fx/describe", (400, {"error": "invalid profile name"}))):
            status, body = await self._json("POST", path)
            self.assertEqual((status, body), expected, path)
        status, body = await self._json("POST", "/app/profiles/delta/describe", json={"overwrite": "yes"})
        self.assertEqual((status, body), (400, {"error": "overwrite must be a boolean"}))
        self.assertEqual(len(calls), 1)

    # -- describe vs. the owner's edits (fix round 1) --

    def _gated_describer(self, raise_exc=None):
        """A describer that blocks until ``self.release`` is set, then writes a generated description (or raises)."""
        self.release, self.started = threading.Event(), threading.Event()

        def describe(name, overwrite):
            self.started.set()
            assert self.release.wait(5), "test never released the describer"
            if raise_exc is not None:
                raise raise_exc
            core_profiles.write_profile_meta(core_profiles.get_profile_dir(name), description="생성된 설명",
                                             description_auto=True)
            return mock.Mock(ok=True)
        self.service._describer = describe
        self.addCleanup(self.release.set)

    async def _wait_until(self, predicate, timeout=2.0):
        deadline = time.monotonic() + timeout
        while not predicate():
            self.assertLess(time.monotonic(), deadline, "condition never became true")
            await asyncio.sleep(0.01)

    async def _save_description(self, name, text):
        return await self._json("PUT", f"/app/profiles/{name}/meta",
                                json={"etag": await self._etag(name), "description": text})

    async def test_description_save_during_a_running_describe_is_refused(self):
        self._gated_describer()
        request = asyncio.create_task(self._json("POST", "/app/profiles/delta/describe"))
        await asyncio.to_thread(self.started.wait, 2)
        status, body = await self._save_description("delta", "내가 쓴 설명")
        self.assertEqual((status, body), (409, {"error": "describe running"}))
        status, _ = await self._json("PUT", "/app/profiles/delta/meta",
                                     json={"etag": await self._etag("delta"), "display_name": "새 이름"})
        self.assertEqual(status, 409)  # its profile.yaml rewrite would drop a display name saved meanwhile
        self.release.set()
        status, body = await request
        self.assertEqual((status, body["description"], body["description_auto"]), (200, "생성된 설명", True))
        status, body = await self._save_description("delta", "내가 쓴 설명")  # once it ended: allowed, and it stays
        self.assertEqual((status, body["description"], body["description_auto"]), (200, "내가 쓴 설명", False))
        self.assertEqual(self.service._describing, set())

    async def test_describe_that_outlives_a_504_never_overwrites_a_later_user_save(self):
        self._gated_describer()
        self.service.describe_timeout = 0.1
        with self.assertLogs("hermes_app.profiles", "WARNING"):
            status, body = await self._json("POST", "/app/profiles/delta/describe")
        self.assertEqual((status, body), (504, {"error": "describe timeout"}))
        self.assertEqual(self.service._describing, {"delta"})  # the worker thread is still running
        status, body = await self._save_description("delta", "내가 쓴 설명")
        self.assertEqual((status, body), (409, {"error": "describe running"}))
        self.release.set()
        await self._wait_until(lambda: not self.service._describing)
        status, body = await self._save_description("delta", "내가 쓴 설명")
        self.assertEqual(status, 200, body)
        meta = core_profiles.read_profile_meta(self.delta)
        self.assertEqual((meta["description"], meta["description_auto"]), ("내가 쓴 설명", False))

    async def test_second_describe_while_one_runs_is_refused(self):
        self._gated_describer()
        first = asyncio.create_task(self._json("POST", "/app/profiles/delta/describe"))
        await asyncio.to_thread(self.started.wait, 2)
        status, body = await self._json("POST", "/app/profiles/delta/describe", json={"overwrite": True})
        self.assertEqual((status, body), (409, {"error": "describe running"}))
        other = asyncio.create_task(self._json("POST", "/app/profiles/gamma/describe"))  # another profile: its own
        await self._wait_until(lambda: self.service._describing == {"delta", "gamma"})
        self.release.set()
        self.assertEqual(((await first)[0], (await other)[0]), (200, 200))
        self.assertEqual(self.service._describing, set())

    async def test_guard_clears_when_the_worker_ends_even_on_exception(self):
        self._gated_describer(raise_exc=RuntimeError("model down"))
        self.release.set()
        with self.assertLogs("hermes_app.profiles", "WARNING"):
            status, body = await self._json("POST", "/app/profiles/delta/describe")
        self.assertEqual((status, body), (502, {"error": "describe failed"}))
        self.assertEqual(self.service._describing, set())
        self._describer(ok=False)  # a failed outcome also releases it
        with self.assertLogs("hermes_app.profiles", "WARNING"):
            status, _ = await self._json("POST", "/app/profiles/delta/describe")
        self.assertEqual((status, self.service._describing), (502, set()))
        status, _ = await self._json("POST", "/app/profiles/alpha/describe")  # refused before the model: released too
        self.assertEqual((status, self.service._describing), (409, set()))
        status, _ = await self._json("POST", "/app/profiles/nobody/describe")
        self.assertEqual((status, self.service._describing), (404, set()))
        self._describer()
        status, _ = await self._json("POST", "/app/profiles/delta/describe")
        self.assertEqual((status, self.service._describing), (200, set()))

    async def test_cancelled_request_keeps_the_guard_until_the_worker_ends(self):
        self._gated_describer()
        request = asyncio.create_task(self.service.describe("delta", {}))
        await asyncio.to_thread(self.started.wait, 2)
        request.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await request
        self.assertEqual(self.service._describing, {"delta"})  # the thread still runs: its write is still coming
        status, _ = await self._save_description("delta", "내가 쓴 설명")
        self.assertEqual(status, 409)
        self.release.set()
        await self._wait_until(lambda: not self.service._describing)
        self.assertEqual(core_profiles.read_profile_meta(self.delta)["description"], "생성된 설명")

    async def test_core_describer_is_called_with_the_d7_ceiling(self):
        from hermes_app.profiles import _core_describe
        with mock.patch("hermes_cli.profile_describer.describe_profile") as fake:
            _core_describe("delta", True)
        fake.assert_called_once_with("delta", overwrite=True, timeout=60)


class ProfilesStrictNameTest(ProfilesTestBase):
    PADDED = ("alpha%0A", "alpha%20", "%0Aalpha", "%20alpha", "alpha%0A%0A")

    async def test_padded_names_rejected_on_every_route(self):
        routes = (("GET", ""), ("PUT", "/meta"), ("GET", "/soul"), ("PUT", "/soul"), ("PATCH", "/config"),
                  ("GET", "/models"), ("POST", "/park"), ("POST", "/unpark"), ("GET", "/delete-check"),
                  ("DELETE", ""), ("POST", "/describe"))
        fake = mock.Mock()
        before = (self.alpha / "SOUL.md").read_text(encoding="utf-8")
        with mock.patch("hermes_cli.profiles.delete_profile", fake):
            for padded in self.PADDED:
                for method, tail in routes:
                    resp = await self.client.request(method, f"/app/profiles/{padded}{tail}", headers=AUTH,
                                                     json={"etag": "e", "text": "x", "display_name": "x",
                                                           "model": "m", "confirm_name": "alpha"})
                    self.assertEqual(resp.status, 400, (padded, method, tail))
        fake.assert_not_called()
        self.assertEqual((self.alpha / "SOUL.md").read_text(encoding="utf-8"), before)
        self.assertFalse(core_profiles.parked_marker_path(self.alpha).exists())

    async def test_delete_guard_cannot_be_bypassed_with_newline(self):
        # alpha is routed (409 when addressed correctly); "alpha\n" must not slip past the guard into core.
        fake = mock.Mock()
        with mock.patch("hermes_cli.profiles.delete_profile", fake):
            for name in ("alpha\n", "alpha "):
                status, _ = await self._json("DELETE", "/app/profiles/" + name.replace("\n", "%0A").replace(" ", "%20"),
                                             json={"confirm_name": name})
                self.assertEqual(status, 400, repr(name))
            status, _ = await self._json("DELETE", "/app/profiles/alpha%0A", json={"confirm_name": "alpha"})
            self.assertEqual(status, 400)
            status, _ = await self._json("DELETE", "/app/profiles/alpha", json={"confirm_name": "alpha"})
            self.assertEqual(status, 409)
        fake.assert_not_called()

    async def test_create_rejects_padded_names(self):
        for bad in ("x\n", " x", "x ", "\nx"):
            status, _ = await self._json("POST", "/app/profiles", json={"name": bad})
            self.assertEqual(status, 400, repr(bad))
        status, _ = await self._json("POST", "/app/profiles", json={"name": "x", "clone_from": "alpha\n"})
        self.assertEqual(status, 400)
        self.assertEqual(sorted(p.name for p in (self.default / "profiles").iterdir()), ["alpha", "beta"])

    async def test_existing_reserved_profile_is_manageable_but_not_creatable(self):
        legacy = self.default / "profiles" / "hermes"
        _write(legacy / "config.yaml", BETA_CONFIG)
        _write(legacy / "SOUL.md", "legacy soul\n")
        status, body = await self._json("GET", "/app/profiles/hermes")
        self.assertEqual((status, body["name"]), (200, "hermes"))
        status, body = await self._json("GET", "/app/profiles/hermes/soul")
        self.assertEqual((status, body["text"]), (200, "legacy soul\n"))
        status, _ = await self._json("PUT", "/app/profiles/hermes/soul", json={"text": "new\n", "etag": body["etag"]})
        self.assertEqual(status, 200)
        self.assertEqual((legacy / "SOUL.md").read_text(encoding="utf-8"), "new\n")
        status, body = await self._json("GET", "/app/profiles/hermes/delete-check")
        self.assertEqual((status, body["blocked_reason"]), (200, None))
        fake = mock.Mock()
        with mock.patch("hermes_cli.profiles.delete_profile", fake):
            status, _ = await self._json("DELETE", "/app/profiles/hermes", json={"confirm_name": "hermes"})
        self.assertEqual(status, 200)
        fake.assert_called_once_with("hermes", yes=True)
        # Creating (or cloning into) a reserved name stays refused; cloning FROM an existing one is fine to ask.
        for name in ("tmp", "hermes"):
            status, _ = await self._json("POST", "/app/profiles", json={"name": name})
            self.assertEqual(status, 400, name)
        # Unknown stays 404, malformed stays 400.
        status, _ = await self._json("GET", "/app/profiles/root")
        self.assertEqual(status, 404)


def _image(size, fmt="PNG", color=(200, 30, 30), mode="RGB"):
    import io
    from PIL import Image
    img = Image.new(mode, size, color)
    out = io.BytesIO()
    img.save(out, fmt)
    return out.getvalue()


class ProfileIconTest(ProfilesTestBase):
    """D8: emoji + #RRGGBB in ui_meta['hermes-app'], photo avatar in assets/."""

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.snapshot = {}

    def _meta(self, path=None):
        import hermes_yaml as yaml
        return yaml.safe_load(((path or self.alpha) / "profile.yaml").read_text(encoding="utf-8"))

    async def _icon(self, name="alpha", **body):
        if "etag" not in body:
            body["etag"] = await self._etag(name)
        return await self._json("PUT", f"/app/profiles/{name}/icon", json=body)

    async def _upload(self, data, name="alpha", filename="a.png", field="file", auth=True):
        import aiohttp
        form = aiohttp.FormData()
        form.add_field(field, data, filename=filename, content_type="application/octet-stream")
        resp = await self.client.put(f"/app/profiles/{name}/avatar", data=form, headers=AUTH if auth else {})
        return resp.status, (await resp.json() if resp.content_type == "application/json" else await resp.text())

    # -- color / emoji --

    async def test_color_format(self):
        for bad in ("#abc", "A1B2C3", "#A1B2C", "#A1B2C3F", "#GGGGGG", "red", 123, "", "#A1B2C3\n"):
            status, body = await self._icon(color=bad)
            self.assertEqual((status, body), (400, {"error": "invalid color"}), repr(bad))
        status, body = await self._icon(color="#A1B2C3")
        self.assertEqual((status, body["icon"]), (200, {"color": "#A1B2C3"}))
        status, body = await self._icon(color="#a1b2c3")
        self.assertEqual(body["icon"], {"color": "#a1b2c3"})

    async def test_emoji_validation(self):
        good = ["\U0001f600", "\u2764\ufe0f", "\U0001f44d\U0001f3fd", "\U0001f1f0\U0001f1f7",
                "\U0001f468\u200d\U0001f4bb", "\U0001f3f3\ufe0f\u200d\U0001f308", "1\ufe0f\u20e3", "\u2b50", "\U0001f9d1‍\U0001f680",
                "✌\U0001f3fd", "☝\U0001f3fb", "✍\U0001f3ff", "⛹\U0001f3fd‍♂️",
                "\U0001f469‍❤️‍\U0001f468", "\U0001faf1\U0001f3fb‍\U0001faf2\U0001f3ff",
                "\U0001f468‍\U0001f469‍\U0001f467‍\U0001f466",
                "\U0001f3f4\U000e0067\U000e0062\U000e0065\U000e006e\U000e0067\U000e007f"]
        for emoji in good:
            self.assertLessEqual(len(emoji.encode()), 32, repr(emoji))
            status, body = await self._icon(emoji=emoji)
            self.assertEqual((status, body["icon"]), (200, {"emoji": emoji}), repr(emoji))
        bad = ["", "a", "ab", "A", "1", "#", "한", "가나", ".", " ", "\U0001f600 ", "\U0001f600\U0001f600",
               "\U0001f468‍\U0001f469‍\U0001f467‍\U0001f466\U0001f600",
               "\U0001f468‍\U0001f469‍\U0001f467‍\U0001f466‍\U0001f468‍\U0001f469",
               "✌", "✌ ",
               "\u2764", "\u00a9", "a\U0001f600", "\U0001f600a",
               "\u200d", "\ufe0f", "\U0001f3fd", "\U0001f1f0", "\U0001f600\u200d", 7, ["\U0001f600"]]
        for emoji in bad:
            status, body = await self._icon(emoji=emoji)
            self.assertEqual((status, body), (400, {"error": "invalid emoji"}), repr(emoji))

    async def test_icon_request_shape_and_clearing(self):
        status, _ = await self._json("PUT", "/app/profiles/alpha/icon", json={"emoji": "\U0001f600"})
        self.assertEqual(status, 400)  # etag required
        status, body = await self._icon()
        self.assertEqual((status, body), (400, {"error": "emoji or color is required"}))
        status, body = await self._icon(emoji="\U0001f600", color="#112233")
        self.assertEqual((status, body["icon"]), (200, {"emoji": "\U0001f600", "color": "#112233"}))
        status, body = await self._icon(emoji=None)  # absent color stays
        self.assertEqual(body["icon"], {"color": "#112233"})
        status, body = await self._icon(color=None)
        self.assertEqual(body["icon"], {})
        self.assertNotIn("hermes-app", self._meta().get("ui_meta") or {})
        status, body = await self._icon("nobody", etag="x", color="#112233")
        self.assertEqual((status, body), (404, {"error": "not found"}))
        status, _ = await self._icon("Bad!", etag="x", color="#112233")
        self.assertEqual(status, 400)

    async def test_stale_etag(self):
        etag = await self._etag()
        status, _ = await self._icon(etag=etag, color="#112233")
        self.assertEqual(status, 200)
        status, body = await self._icon(etag=etag, color="#445566")
        self.assertEqual((status, body), (409, {"error": "stale etag"}))
        self.assertEqual(self._meta()["ui_meta"]["hermes-app"]["color"], "#112233")

    async def test_other_meta_keys_preserved(self):
        _write(self.alpha / "profile.yaml",
               "display_name: 알파\ndescription: 첫 번째\nui_meta:\n  hermes-bots: {title: x}\n"
               "  hermes-app:\n    auto_route: true\n    other: 1\n")
        status, body = await self._icon(emoji="\U0001f600", color="#112233")
        self.assertEqual(status, 200, body)
        meta = self._meta()
        self.assertEqual(meta["display_name"], "알파")
        self.assertEqual(meta["description"], "첫 번째")
        self.assertEqual(meta["ui_meta"]["hermes-bots"], {"title": "x"})
        self.assertEqual(meta["ui_meta"]["hermes-app"],
                         {"auto_route": True, "other": 1, "emoji": "\U0001f600", "color": "#112233"})
        status, _ = await self._icon(emoji=None, color=None)
        self.assertEqual(self._meta()["ui_meta"]["hermes-app"], {"auto_route": True, "other": 1})

    async def test_icon_allowed_on_default_parked_and_standalone(self):
        status, body = await self._icon("default", color="#112233")
        self.assertEqual((status, body["icon"]), (200, {"color": "#112233"}))
        status, body = await self._icon("beta", color="#112233")
        self.assertEqual(status, 200, body)

    async def test_icon_refused_while_describe_runs(self):
        release, started = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def describe(name, overwrite):
            started.set()
            assert release.wait(5)
            return mock.Mock(ok=True)
        self.service._describer = describe
        request = asyncio.create_task(self._json("POST", "/app/profiles/alpha/describe", json={"overwrite": True}))
        await asyncio.to_thread(started.wait, 2)
        before = (self.alpha / "profile.yaml").read_text(encoding="utf-8")
        status, body = await self._icon(color="#112233")
        self.assertEqual((status, body), (409, {"error": "describe running"}))
        self.assertEqual((self.alpha / "profile.yaml").read_text(encoding="utf-8"), before)
        release.set()
        await request
        status, _ = await self._icon(color="#112233")
        self.assertEqual(status, 200)

    async def test_corrupt_profile_yaml_keeps_the_list_working(self):
        await self._icon("beta", color="#112233")
        _write(self.alpha / "profile.yaml", "a: [unclosed\n  b: : :\n")
        status, body = await self._json("GET", "/app/profiles")
        self.assertEqual(status, 200, body)
        rows = {p["name"]: p for p in body["profiles"]}
        self.assertEqual(rows["alpha"]["icon"], {})
        self.assertEqual(rows["beta"]["icon"], {"color": "#112233"})
        await self._upload(_image((10, 10)))  # the avatar still shows with an unreadable profile.yaml
        status, body = await self._json("GET", "/app/profiles")
        self.assertEqual(set(next(p for p in body["profiles"] if p["name"] == "alpha")["icon"]), {"avatar_etag"})
        status, body = await self._json("GET", "/app/profiles/alpha")
        self.assertEqual(status, 200, body)

    async def test_icon_put_on_corrupt_profile_yaml_matches_meta_writer(self):
        _write(self.alpha / "profile.yaml", "a: [unclosed\n  b: : :\n")
        status, body = await self._json("PUT", "/app/profiles/alpha/meta",
                                        json={"etag": await self._etag(), "description": "x"})
        self.assertEqual(status, 200, body)  # core rewrites an unparseable profile.yaml from defaults
        _write(self.alpha / "profile.yaml", "a: [unclosed\n  b: : :\n")
        status, body = await self._icon(color="#112233")
        self.assertEqual((status, body["icon"]), (200, {"color": "#112233"}))
        self.assertEqual(self._meta()["ui_meta"]["hermes-app"]["color"], "#112233")

    async def test_list_and_detail_icon_field(self):
        status, body = await self._json("GET", "/app/profiles")
        self.assertTrue(all(p["icon"] == {} for p in body["profiles"]))
        await self._icon(emoji="\U0001f600", color="#112233")
        status, _ = await self._upload(_image((300, 100)))
        self.assertEqual(status, 200)
        status, body = await self._json("GET", "/app/profiles")
        alpha = next(p for p in body["profiles"] if p["name"] == "alpha")
        status, detail = await self._json("GET", "/app/profiles/alpha")
        self.assertEqual(alpha["icon"], detail["icon"])
        self.assertEqual(set(detail["icon"]), {"emoji", "color", "avatar_etag"})
        # A hand-edited, invalid value never reaches the app.
        _write(self.alpha / "profile.yaml", "ui_meta:\n  hermes-app:\n    emoji: abc\n    color: red\n")
        status, detail = await self._json("GET", "/app/profiles/alpha")
        self.assertEqual(set(detail["icon"]), {"avatar_etag"})

    # -- avatar --

    async def test_avatar_crop_and_resize(self):
        import io
        from PIL import Image
        left, right = (255, 0, 0), (0, 0, 255)
        img = Image.new("RGB", (400, 100), (0, 255, 0))  # wide: the center square (100x100) is green
        img.paste(Image.new("RGB", (50, 100), left), (0, 0))
        img.paste(Image.new("RGB", (50, 100), right), (350, 0))
        out = io.BytesIO()
        img.save(out, "JPEG", quality=95)
        status, body = await self._upload(out.getvalue(), filename="whatever.txt")
        self.assertEqual(status, 200, body)
        saved = self.alpha / "assets" / "avatar.png"
        result = Image.open(saved)
        self.assertEqual((result.format, result.size), ("PNG", (256, 256)))
        px = result.convert("RGB").getpixel((10, 128))
        self.assertGreater(px[1], 200)  # still green at the left edge: the red band was cropped away
        self.assertEqual(sorted(p.name for p in (self.alpha / "assets").iterdir()), ["avatar.png"])

    async def test_avatar_formats_and_small_square_and_replace_variants(self):
        from PIL import Image
        (self.alpha / "assets").mkdir()
        (self.alpha / "assets" / "avatar.jpg").write_bytes(b"old")
        (self.alpha / "assets" / "avatar.webp").write_bytes(b"old")
        for fmt, mode in (("PNG", "RGBA"), ("JPEG", "RGB"), ("WEBP", "RGB")):
            status, body = await self._upload(_image((50, 80), fmt, mode=mode), filename="x.gif")
            self.assertEqual(status, 200, (fmt, body))
            result = Image.open(self.alpha / "assets" / "avatar.png")
            self.assertEqual(result.size, (256, 256))  # upscaled to the canonical size
            self.assertEqual(sorted(p.name for p in (self.alpha / "assets").iterdir()), ["avatar.png"])

    async def test_avatar_rejections(self):
        self.assertEqual((await self._upload(b"not an image"))[0], 400)
        self.assertEqual((await self._upload(b""))[0], 400)
        self.assertEqual((await self._upload(_image((10, 10), "GIF"), filename="a.png"))[0], 400)
        self.assertEqual((await self._upload(_image((10, 10), "BMP"), filename="a.png"))[0], 400)
        self.assertEqual((await self._upload(b"<svg xmlns='http://www.w3.org/2000/svg'/>", filename="a.png"))[0], 400)
        good = _image((10, 10))
        self.assertEqual((await self._upload(good[:len(good) // 2]))[0], 400)  # truncated
        self.assertEqual((await self._upload(good, field="other"))[0], 400)
        big = _image((10, 10)) + b"\0" * (2 * 1024 * 1024)
        status, body = await self._upload(big)
        self.assertEqual((status, body), (400, {"error": "file too large"}))
        with mock.patch("hermes_app.profiles.AVATAR_MAX_PIXELS", 99):  # pixel cap checked from the header
            status, body = await self._upload(_image((10, 10)))
            self.assertEqual((status, body), (400, {"error": "image too large"}))
        self.assertFalse((self.alpha / "assets").exists())
        status, body = await self._json("GET", "/app/profiles/alpha")
        self.assertEqual(body["icon"], {})

    async def test_avatar_exactly_at_limit_is_accepted(self):
        import io
        from PIL import Image
        data = _image((64, 64))
        padded = data + b"\0" * (2 * 1024 * 1024 - len(data))  # trailing bytes after the PNG end are ignored
        self.assertEqual(len(padded), 2 * 1024 * 1024)
        status, body = await self._upload(padded)
        self.assertEqual(status, 200, body)

    async def test_get_avatar_auth_etag_and_304(self):
        status, _ = await self._upload(_image((300, 100)))
        self.assertEqual(status, 200)
        resp = await self.client.get("/app/profiles/alpha/avatar")
        self.assertEqual(resp.status, 401)
        resp = await self.client.get("/app/profiles/alpha/avatar", headers={"Authorization": "Bearer wrong"})
        self.assertEqual(resp.status, 401)
        resp = await self.client.get("/app/profiles/alpha/avatar", headers=AUTH)
        self.assertEqual((resp.status, resp.content_type), (200, "image/png"))
        etag = resp.headers["ETag"]
        body = await resp.read()
        self.assertEqual(body, (self.alpha / "assets" / "avatar.png").read_bytes())
        status, detail = await self._json("GET", "/app/profiles/alpha")
        self.assertEqual(etag, f'"{detail["icon"]["avatar_etag"]}"')
        for header in (etag, "W/" + etag, f'"zzz", {etag}'):
            resp = await self.client.get("/app/profiles/alpha/avatar", headers={**AUTH, "If-None-Match": header})
            self.assertEqual((resp.status, await resp.read()), (304, b""), header)
        resp = await self.client.get("/app/profiles/alpha/avatar", headers={**AUTH, "If-None-Match": '"stale"'})
        self.assertEqual(resp.status, 200)
        await self._upload(_image((100, 100), color=(1, 2, 3)))  # new content: new etag, old one no longer 304
        resp = await self.client.get("/app/profiles/alpha/avatar", headers={**AUTH, "If-None-Match": etag})
        self.assertEqual(resp.status, 200)
        self.assertNotEqual(resp.headers["ETag"], etag)

    async def test_get_avatar_missing_and_invalid(self):
        for name, expected in (("alpha", 404), ("nobody", 404), ("Bad!", 400)):
            resp = await self.client.get(f"/app/profiles/{name}/avatar", headers=AUTH)
            self.assertEqual(resp.status, expected, name)

    async def test_put_avatar_needs_auth_and_valid_profile(self):
        status, _ = await self._upload(_image((10, 10)), auth=False)
        self.assertEqual(status, 401)
        self.assertFalse((self.alpha / "assets").exists())
        self.assertEqual((await self._upload(_image((10, 10)), name="nobody"))[0], 404)
        self.assertEqual((await self._upload(_image((10, 10)), name="Bad!"))[0], 400)

    async def test_delete_avatar(self):
        await self._upload(_image((10, 10)))
        (self.alpha / "assets" / "avatar.jpg").write_bytes(b"x")
        (self.alpha / "assets" / "keep.txt").write_text("k")
        status, body = await self._json("DELETE", "/app/profiles/alpha/avatar")
        self.assertEqual((status, body["icon"]), (200, {}))
        self.assertEqual(sorted(p.name for p in (self.alpha / "assets").iterdir()), ["keep.txt"])
        status, _ = await self._json("DELETE", "/app/profiles/alpha/avatar")  # idempotent
        self.assertEqual(status, 200)
        resp = await self.client.delete("/app/profiles/alpha/avatar")
        self.assertEqual(resp.status, 401)
        self.assertEqual((await self.client.get("/app/profiles/alpha/avatar", headers=AUTH)).status, 404)
        status, _ = await self._json("DELETE", "/app/profiles/nobody/avatar")
        self.assertEqual(status, 404)

    async def test_avatar_path_traversal(self):
        victim = self.default / "profiles" / "victim.txt"
        victim.write_text("keep")
        for name in ("..", "../beta", "alpha/..", "..%2Fbeta", "alpha%2F..%2Fbeta", "alpha%0A", "%20alpha", "ALPHA"):
            status, _ = await self._upload(_image((10, 10)), name=name)
            self.assertIn(status, (400, 404, 405), name)
        for filename in ("../../../evil.png", "..\\..\\evil.png", "/etc/evil.png", "avatar.jpg/../../x.png"):
            status, _ = await self._upload(_image((10, 10)), filename=filename)
            self.assertEqual(status, 200, filename)
        written = {str(p.relative_to(self.default)) for p in self.default.rglob("*")
                   if p.is_file() and p.name.endswith(".png")}
        self.assertEqual(written, {"profiles/alpha/assets/avatar.png"})
        self.assertEqual(victim.read_text(), "keep")
        self.assertFalse((self.beta / "assets").exists())
        # A symlinked assets dir is never written through.
        outside = pathlib.Path(self._tmp.name) / "outside"
        outside.mkdir()
        shutil_rmtree = __import__("shutil").rmtree
        shutil_rmtree(self.alpha / "assets")
        (self.alpha / "assets").symlink_to(outside)
        status, _ = await self._upload(_image((10, 10)))
        self.assertEqual(status, 409)
        self.assertEqual(list(outside.iterdir()), [])

    async def test_avatar_leaves_profile_files_alone(self):
        before = {p: (self.alpha / p).read_bytes() for p in ("config.yaml", "profile.yaml", "SOUL.md")}
        etag = await self._etag()
        await self._upload(_image((10, 10)))
        self.assertEqual({p: (self.alpha / p).read_bytes() for p in before}, before)
        self.assertEqual(await self._etag(), etag)

    async def test_avatar_not_blocked_by_describe(self):
        service_describing = self.service._describing
        service_describing.add("alpha")
        self.addCleanup(service_describing.discard, "alpha")
        status, _ = await self._upload(_image((10, 10)))
        self.assertEqual(status, 200)
        status, _ = await self._json("DELETE", "/app/profiles/alpha/avatar")
        self.assertEqual(status, 200)


if __name__ == "__main__":
    unittest.main()
