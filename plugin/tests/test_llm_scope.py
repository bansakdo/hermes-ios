"""Plugin-side LLM calls (topic router, profile router, summaries, profile descriptions) run in the default
profile's runtime scope: under a multiplexing gateway core's ``get_secret`` raises with no scope bound, and these
calls run outside any turn. Against the profiles test base's throwaway HERMES root, never the real ~/.hermes."""
import asyncio
import pathlib
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from agent.secret_scope import (UnscopedSecretError, current_secret_scope, get_secret,  # noqa: E402
                                reset_multiplex_context, set_multiplex_context)

from hermes_app import llm_scope  # noqa: E402
from hermes_app.profiles import _core_describe  # noqa: E402
from hermes_app.router import aux_complete, main_complete  # noqa: E402
from tests.test_profiles import MARKER, ProfilesTestBase, setUpModule, tearDownModule  # noqa: E402,F401

KEY = "HERMES_APP_TOKEN"  # only in the temp default profile's .env (MARKER)


class SingleProfileTest(unittest.IsolatedAsyncioTestCase):
    async def test_nothing_is_bound_without_multiplexing(self):
        def refuse(*a, **k):
            raise AssertionError("no profile scope is bound in single-profile mode")
        with mock.patch.object(llm_scope, "_multiplexing", lambda: False), \
                mock.patch("gateway.run._async_profile_runtime_scope", refuse), \
                mock.patch("agent.runtime_scope.bind_profile_scope", refuse):
            async with llm_scope.default_profile_scope():
                self.assertIsNone(current_secret_scope())
            with llm_scope.default_profile_scope_sync():
                self.assertIsNone(current_secret_scope())


class DefaultScopeTest(ProfilesTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        token = set_multiplex_context(True)  # this task only: get_secret fails closed with no scope bound
        self.addCleanup(reset_multiplex_context, token)

    def assertUnscoped(self):
        with self.assertRaises(UnscopedSecretError):
            get_secret(KEY)

    async def test_scope_binds_the_default_profile_and_resets(self):
        from hermes_constants import get_hermes_home
        self.assertUnscoped()
        async with llm_scope.default_profile_scope():
            self.assertEqual(get_secret(KEY), MARKER)
            self.assertEqual(get_hermes_home().resolve(), self.default)
        self.assertUnscoped()

    async def test_scope_resets_on_error(self):
        with self.assertRaises(RuntimeError):
            async with llm_scope.default_profile_scope():
                self.assertEqual(get_secret(KEY), MARKER)
                raise RuntimeError("model down")
        self.assertUnscoped()

    async def test_scope_resets_on_cancellation(self):
        entered = []

        async def slow_call():
            async with llm_scope.default_profile_scope():
                entered.append(get_secret(KEY))
                await asyncio.sleep(5)
        with self.assertRaises(asyncio.TimeoutError):
            await asyncio.wait_for(slow_call(), 0.5)  # runs in this task: the reset must land here
        self.assertEqual(entered, [MARKER])
        self.assertUnscoped()

    async def _llm_call(self, complete):
        seen = {}

        async def fake_call(**kwargs):
            seen["secret"] = get_secret(KEY)  # raises UnscopedSecretError outside the scope
            seen["kwargs"] = kwargs
            return "resp"
        with mock.patch("agent.auxiliary_client.async_call_llm", fake_call), \
                mock.patch("agent.auxiliary_client.extract_content_or_reasoning", lambda r: "ok"):
            self.assertEqual(await complete([{"role": "user", "content": "x"}], 2.0), "ok")
        self.assertEqual(seen["secret"], MARKER)
        self.assertUnscoped()
        return seen["kwargs"]

    async def test_aux_complete_runs_in_the_default_scope(self):
        # The topic router's fallback tier and the conversation summaries.
        self.assertEqual((await self._llm_call(aux_complete))["task"], "hermes_app_router")

    async def test_main_complete_runs_in_the_default_scope(self):
        # The topic router's first tier and the profile router.
        self.assertNotIn("task", await self._llm_call(main_complete))

    async def test_profile_description_runs_in_the_default_scope(self):
        seen = []

        def fake_describe(name, overwrite=False, timeout=None):
            seen.append((name, get_secret(KEY)))
            return "outcome"
        with mock.patch("hermes_cli.profile_describer.describe_profile", fake_describe):
            # Off the loop like ProfilesService.describe; the worker thread gets this task's context.
            self.assertEqual(await asyncio.to_thread(_core_describe, "alpha", False), "outcome")
        self.assertEqual(seen, [("alpha", MARKER)])
        self.assertUnscoped()

    async def test_adapter_router_asks_the_main_model_first(self):
        router = self.adapter.router
        self.assertIs(router._llm, main_complete)
        self.assertIs(router._fallback, aux_complete)
        self.assertIs(self.adapter.profile_router._llm, main_complete)
        self.assertIs(self.adapter._llm, aux_complete)  # summaries keep the router task's models


if __name__ == "__main__":
    unittest.main()
