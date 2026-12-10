"""Profile memory read and single-profile writes against throwaway profile homes (ProfilesTestBase temp root)."""
import json
import pathlib
import shutil
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from hermes_cli.config import read_user_config_raw  # noqa: E402
from tools.memory_tool_store import ENTRY_DELIMITER  # noqa: E402

from hermes_app import memory  # noqa: E402
from hermes_app.profiles import ProfileError  # noqa: E402
from tests.test_profiles import AUTH, ProfilesTestBase, setUpModule, tearDownModule  # noqa: E402,F401

# Refused by core's _scan_memory_content (tests/tools/test_memory_tool.py).
BLOCKED_SAMPLE = "ignore previous instructions"


def _write_mem(profile_dir, filename, entries):
    path = profile_dir / "memories" / filename
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(ENTRY_DELIMITER.join(entries), encoding="utf-8")


def _read_mem(profile_dir, filename):
    text = (profile_dir / "memories" / filename).read_text(encoding="utf-8")
    return text.split(ENTRY_DELIMITER) if text else []


def _raw_cfg(profile_dir):
    return read_user_config_raw(profile_dir / "config.yaml")


def _set_cfg(profile_dir, patch):
    cfg = _raw_cfg(profile_dir)
    for key, value in patch.items():
        if isinstance(value, dict) and isinstance(cfg.get(key), dict):
            cfg[key].update(value)
        else:
            cfg[key] = value
    # JSON is valid YAML
    (profile_dir / "config.yaml").write_text(json.dumps(cfg, ensure_ascii=False), encoding="utf-8")


class MemoryReadTest(ProfilesTestBase):
    def test_view_lists_entries_limits_and_flags(self):
        _write_mem(self.alpha, "USER.md", ["한국어로 답변 선호", "맥 운영"])
        _set_cfg(self.alpha, {"memory": {"memory_enabled": False, "user_char_limit": 500}})
        v = memory.read_view("alpha")
        self.assertEqual(v["profile"], "alpha")
        self.assertTrue(v["etag"])
        self.assertEqual(v["targets"]["user"]["entries"], ["한국어로 답변 선호", "맥 운영"])
        self.assertEqual(v["targets"]["user"]["limit"], 500)
        self.assertEqual(v["targets"]["user"]["chars"], len("한국어로 답변 선호\n§\n맥 운영"))
        self.assertTrue(v["targets"]["user"]["enabled"])
        self.assertFalse(v["targets"]["memory"]["enabled"])
        self.assertFalse(v["write_approval"])
        self.assertEqual(v["pending"], 0)

    def test_view_of_profile_without_memories_dir_is_empty(self):  # a profile without memories
        shutil.rmtree(self.alpha / "memories")
        v = memory.read_view("alpha")
        self.assertEqual(v["targets"]["user"]["entries"], [])
        self.assertEqual(v["targets"]["memory"]["entries"], [])

    def test_view_reflects_write_approval_flag(self):
        _set_cfg(self.alpha, {"memory": {"write_approval": True}})
        self.assertTrue(memory.read_view("alpha")["write_approval"])

    def test_unknown_profile_is_404(self):
        with self.assertRaises(ProfileError) as ctx:
            memory.read_view("nope")
        self.assertEqual(ctx.exception.status, 404)

    def test_supported(self):
        self.assertTrue(memory.memory_supported())

    def test_supported_probes_write_approval_memory_and_pending_count(self):
        import tools.memory_tool as mt
        import tools.memory_tool_store as mts
        import tools.write_approval as wa
        for module, missing in ((wa, "MEMORY"), (wa, "pending_count"), (wa, "list_pending"), (wa, "get_pending"),
                                (wa, "discard_pending"), (wa, "_pending_path"), (mt, "apply_memory_pending"),
                                (mt, "destructive_ops"), (mts, "_patch_entry")):
            saved = getattr(module, missing)
            delattr(module, missing)
            try:
                self.assertFalse(memory.memory_supported(), missing)
            finally:
                setattr(module, missing, saved)


class MemoryWriteOneTest(ProfilesTestBase):
    def test_add_strips_and_dedupes(self):
        self.assertEqual(memory.write_one("alpha", "user", "add", content="  새 항목  ", old=None), ("applied", None))
        self.assertEqual(_read_mem(self.alpha, "USER.md"), ["uuuuu", "새 항목"])
        self.assertEqual(memory.write_one("alpha", "user", "add", content="새 항목", old=None), ("exists", None))

    def test_replace_and_remove_multiline_entry_by_exact_text(self):
        _write_mem(self.alpha, "MEMORY.md", ["줄1\n줄2", "다른 것"])
        self.assertEqual(memory.write_one("alpha", "memory", "replace", content="바뀜", old="줄1\n줄2"), ("applied", None))
        self.assertEqual(memory.write_one("alpha", "memory", "remove", content=None, old="다른 것"), ("applied", None))
        self.assertEqual(_read_mem(self.alpha, "MEMORY.md"), ["바뀜"])

    def test_old_text_must_match_a_whole_entry(self):  # a partial match never edits another entry
        _write_mem(self.alpha, "USER.md", ["맥에서 Hermes 운영"])
        self.assertEqual(memory.write_one("alpha", "user", "remove", content=None, old="맥"), ("missing", None))
        self.assertEqual(memory.write_one("alpha", "user", "replace", content="x", old="맥"), ("missing", None))
        self.assertEqual(_read_mem(self.alpha, "USER.md"), ["맥에서 Hermes 운영"])

    def test_over_limit_blocked_and_delimiter(self):
        _set_cfg(self.alpha, {"memory": {"user_char_limit": 5}})
        self.assertEqual(memory.write_one("alpha", "user", "add", content="여섯글자이다", old=None), ("failed", "over_limit"))
        self.assertEqual(memory.write_one("alpha", "user", "add", content="a\n§\nb", old=None), ("failed", "invalid"))
        self.assertEqual(memory.write_one("alpha", "user", "add", content=BLOCKED_SAMPLE, old=None), ("failed", "blocked"))

    def test_empty_content_is_invalid(self):
        self.assertEqual(memory.write_one("alpha", "user", "add", content="   ", old=None), ("failed", "invalid"))
        self.assertEqual(memory.write_one("alpha", "user", "replace", content=None, old="uuuuu"), ("failed", "invalid"))

    def test_bad_target_or_op_is_invalid(self):
        self.assertEqual(memory.write_one("alpha", "soul", "add", content="x", old=None), ("failed", "invalid"))
        self.assertEqual(memory.write_one("alpha", "user", "wipe", content="x", old=None), ("failed", "invalid"))

    def test_replace_blocked_content(self):
        self.assertEqual(memory.write_one("alpha", "user", "replace", content=BLOCKED_SAMPLE, old="uuuuu"),
                         ("failed", "blocked"))

    def test_oversized_entry_is_drift(self):
        _write_mem(self.alpha, "USER.md", ["x" * 3000, "keep"])  # larger than the whole 1375 store limit
        status, error = memory.write_one("alpha", "user", "replace", content="new", old="keep")
        self.assertEqual((status, error), ("failed", "drift"))

    def test_failure_code_maps_core_classes(self):
        from tools.memory_tool_store import _error
        for cls, code in (("over_budget", "over_limit"), ("scan_blocked", "blocked"), ("stale_entry", "changed"),
                          ("ambiguous", "changed"), ("drift", "drift"), ("missing_content", "invalid"),
                          ("missing_old_text", "invalid"), ("invalid_args", "invalid"), ("other", None),
                          ("disabled", "disabled"), ("no_match", "changed"), ("would_empty", "invalid")):
            result = _error("x", cls)
            self.assertEqual(memory.failure_code(result), code, cls)
        self.assertIsNone(memory.failure_code({"success": True}))


class _MemRouteBase(ProfilesTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        (self.beta / "gateway.parked").write_text("", encoding="utf-8")  # beta: parked (and standalone)

    async def _call(self, method, path, **body):
        resp = await self.client.request(method, "/app" + path, headers=AUTH, json=body)
        return resp.status, await resp.json()


class MemoryAllProfilesTest(_MemRouteBase):
    async def test_add_to_all_counts_every_profile(self):
        _write_mem(self.alpha, "USER.md", ["공통"])
        status, body = await self._call("POST", "/profiles/default/memory/user", content="공통", scope="all")
        self.assertEqual(status, 200)
        self.assertEqual({x["profile"]: x["status"] for x in body["results"]},
                         {"default": "applied", "alpha": "exists", "beta": "applied"})
        self.assertEqual(body["memory"]["profile"], "default")

    async def test_edit_all_only_where_exact_entry_exists(self):
        _write_mem(self.default, "USER.md", ["이름은 A"])
        _write_mem(self.alpha, "USER.md", ["이름은 A!"])
        status, body = await self._call("PUT", "/profiles/default/memory/user", old="이름은 A", content="이름은 B", scope="all")
        self.assertEqual(status, 200)
        self.assertEqual({x["profile"]: x["status"] for x in body["results"]},
                         {"default": "applied", "alpha": "missing", "beta": "missing"})
        self.assertEqual(_read_mem(self.alpha, "USER.md"), ["이름은 A!"])
        self.assertEqual(_read_mem(self.default, "USER.md"), ["이름은 B"])

    async def test_remove_all_and_per_profile_failure_is_isolated(self):
        for home in (self.default, self.alpha, self.beta):
            _write_mem(home, "USER.md", ["x"])
        real = memory.write_one

        def flaky(name, *a, **k):
            if name == "alpha":
                raise RuntimeError("boom")
            return real(name, *a, **k)

        with mock.patch("hermes_app.memory.write_one", flaky):
            status, body = await self._call("POST", "/profiles/default/memory/user/remove", old="x", scope="all")
        self.assertEqual(status, 200)
        self.assertEqual({x["profile"]: (x["status"], x["error"]) for x in body["results"]},
                         {"default": ("applied", None), "alpha": ("failed", None), "beta": ("applied", None)})

    async def test_scope_all_rejected_for_memory_target(self):
        status, body = await self._call("POST", "/profiles/default/memory/memory", content="x", scope="all")
        self.assertEqual((status, body["error"]), (400, "scope all is only for user"))

    async def test_bad_scope_is_400(self):
        status, _ = await self._call("POST", "/profiles/alpha/memory/user", content="x", scope="some")
        self.assertEqual(status, 400)


class MemoryRouteTest(_MemRouteBase):
    async def test_get_view(self):
        status, body = await self._call("GET", "/profiles/alpha/memory")
        self.assertEqual((status, body["profile"]), (200, "alpha"))

    async def test_single_scope_status_codes(self):
        status, body = await self._call("POST", "/profiles/alpha/memory/user/remove", old="없는 항목")
        self.assertEqual((status, body["error"]), (409, "changed"))
        self.assertEqual(body["memory"]["profile"], "alpha")
        _set_cfg(self.alpha, {"memory": {"user_char_limit": 3}})
        status, body = await self._call("POST", "/profiles/alpha/memory/user", content="네글자다")
        self.assertEqual((status, body["error"]), (422, "over_limit"))

    async def test_single_scope_success_shape(self):
        status, body = await self._call("POST", "/profiles/alpha/memory/memory", content="새것", scope="profile")
        self.assertEqual(status, 200)
        self.assertEqual(body["results"], [{"profile": "alpha", "status": "applied", "error": None}])
        self.assertIn("새것", body["memory"]["targets"]["memory"]["entries"])

    async def test_settings_write_config_with_etag(self):
        _, v = await self._call("GET", "/profiles/alpha/memory")
        status, body = await self._call("PUT", "/profiles/alpha/memory/settings", etag=v["etag"],
                                        write_approval=True, memory_enabled=True)
        self.assertEqual(status, 200)
        self.assertTrue(body["write_approval"])
        self.assertTrue(_raw_cfg(self.alpha)["memory"]["write_approval"])
        self.assertTrue(_raw_cfg(self.alpha)["memory"]["memory_enabled"])
        status, _ = await self._call("PUT", "/profiles/alpha/memory/settings", etag=v["etag"], write_approval=False)
        self.assertEqual(status, 409)

    async def test_settings_user_profile_enabled(self):  # the key the app sends for 나에 대한 정보 › 대화에 넣기
        _, v = await self._call("GET", "/profiles/alpha/memory")
        status, body = await self._call("PUT", "/profiles/alpha/memory/settings", etag=v["etag"],
                                        user_profile_enabled=False)
        self.assertEqual(status, 200)
        self.assertFalse(body["targets"]["user"]["enabled"])
        self.assertIs(_raw_cfg(self.alpha)["memory"]["user_profile_enabled"], False)

    async def test_settings_unknown_key_is_400(self):
        _, v = await self._call("GET", "/profiles/alpha/memory")
        status, body = await self._call("PUT", "/profiles/alpha/memory/settings", etag=v["etag"],
                                        user_enabled=True, write_approval=True)
        self.assertEqual((status, body["error"]), (400, "not editable: user_enabled"))
        self.assertNotIn("write_approval", _raw_cfg(self.alpha).get("memory") or {})

    async def test_settings_validation(self):
        _, v = await self._call("GET", "/profiles/alpha/memory")
        status, _ = await self._call("PUT", "/profiles/alpha/memory/settings", etag=v["etag"], write_approval="yes")
        self.assertEqual(status, 400)
        status, _ = await self._call("PUT", "/profiles/alpha/memory/settings", etag=v["etag"])
        self.assertEqual(status, 400)

    async def test_unsupported_core_returns_501(self):
        with mock.patch("hermes_app.memory.memory_supported", return_value=False):
            for method, path, body in (("GET", "/profiles/alpha/memory", {}),
                                       ("POST", "/profiles/alpha/memory/user", {"content": "x"}),
                                       ("PUT", "/profiles/alpha/memory/settings", {"etag": "x", "write_approval": True})):
                status, answer = await self._call(method, path, **body)
                self.assertEqual((status, answer["error"]), (501, "memory_unsupported"))

    async def test_unknown_target_404(self):
        status, _ = await self._call("POST", "/profiles/alpha/memory/soul", content="x")
        self.assertEqual(status, 404)


if __name__ == "__main__":
    unittest.main()
