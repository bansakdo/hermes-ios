import os
import unittest
from unittest import mock

from gateway.config import PlatformConfig  # noqa: E402

import hermes_app  # noqa: E402
from hermes_app.adapter import HermesAppAdapter  # noqa: E402


class _Ctx:
    def __init__(self):
        self.calls = []
        self.aux_calls = []
        self.hooks = []

    def register_auxiliary_task(self, key, **kwargs):
        self.aux_calls.append((key, kwargs))

    def register_hook(self, name, callback):
        self.hooks.append((name, callback))

    def register_platform(self, **kwargs):
        self.calls.append(kwargs)

    def register_tool(self, **kwargs):  # the group facilitator tools (test_group_tools)
        pass


class RegisterTest(unittest.TestCase):
    def setUp(self):
        self.ctx = _Ctx()
        hermes_app.register(self.ctx)
        self.kw = self.ctx.calls[0]

    def test_registers_core_hooks(self):
        self.assertEqual([n for n, _ in self.ctx.hooks], ["pre_tool_call", "post_tool_call", "on_stream_delta"])

    def test_registers_hermes_app_platform_once(self):
        self.assertEqual(len(self.ctx.calls), 1)
        self.assertEqual(self.kw["name"], "hermes-app")
        self.assertEqual(self.kw["label"], "Hermes App")
        self.assertEqual(self.kw["required_env"], ["HERMES_APP_TOKEN"])
        self.assertEqual(self.kw["cron_deliver_env_var"], "HERMES_APP_HOME_CHANNEL")
        self.assertEqual(self.kw["allowed_users_env"], "HERMES_APP_ALLOWED_USERS")
        self.assertEqual(self.kw["max_message_length"], 100000)
        self.assertEqual(self.kw["emoji"], "📱")
        self.assertTrue(self.kw["pii_safe"])
        self.assertEqual(self.kw["platform_hint"], "You are chatting with the owner through the Hermes iOS app. "
                                                   "Markdown is rendered. Replies are streamed.")

    def test_registers_router_aux_task(self):
        self.assertEqual(len(self.ctx.aux_calls), 1)
        key, kw = self.ctx.aux_calls[0]
        self.assertEqual(key, "hermes_app_router")
        self.assertEqual(kw["defaults"]["provider"], "openrouter")
        self.assertEqual(kw["defaults"]["model"], "particle-ai/particle-1:free")
        self.assertEqual(kw["defaults"]["timeout"], 2)
        self.assertEqual(kw["defaults"]["fallback_chain"], [
            {"provider": "openrouter", "model": "baidu/ernie-5.5-flash-preview:free"},
            {"provider": "openai-codex", "model": "gpt-6-luna"}])

    def test_factory_builds_adapter(self):
        from gateway.platform_registry import PlatformEntry, platform_registry
        platform_registry.register(PlatformEntry(
            name="hermes-app", label="Hermes App", adapter_factory=HermesAppAdapter,
            check_fn=lambda: True, source="builtin"))
        self.addCleanup(platform_registry.unregister, "hermes-app")
        with mock.patch("hermes_app.adapter.Store") as store_cls:
            adapter = self.kw["adapter_factory"](PlatformConfig(enabled=True, extra={}))
        self.assertIsInstance(adapter, HermesAppAdapter)
        self.assertIs(adapter.store, store_cls.return_value)

    def test_token_gates_enablement(self):
        cfg = PlatformConfig(enabled=True, extra={})
        with mock.patch.dict(os.environ, {"HERMES_APP_TOKEN": "t"}):
            self.assertTrue(self.kw["check_fn"]())
            self.assertTrue(self.kw["validate_config"](cfg))
            self.assertTrue(self.kw["is_connected"](cfg))
            self.assertEqual(self.kw["env_enablement_fn"](), {})
        with mock.patch.dict(os.environ, {"HERMES_APP_TOKEN": "  "}):
            self.assertFalse(self.kw["check_fn"]())
            self.assertFalse(self.kw["is_connected"](cfg))
            self.assertIsNone(self.kw["env_enablement_fn"]())
