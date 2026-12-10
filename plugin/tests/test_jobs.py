import pathlib
import sys
import tempfile
import unittest
from datetime import datetime

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from hermes_app.jobs import (CronBackend, OUTPUT_MAX, classify_last_status, humanize_schedule,  # noqa: E402
                             job_view, response_section, same_schedule, schedule_to_core, schedule_to_spec,
                             split_deliver)

RUN_AT = "2026-03-05T14:07:00+00:00"
RUN_AT_LOCAL = datetime.fromisoformat(RUN_AT).astimezone().strftime("%Y-%m-%d %H:%M")


def _iv(m):
    return {"kind": "interval", "minutes": m}


def _cron(e):
    return {"kind": "cron", "expr": e}


class JobsTest(unittest.TestCase):
    def test_humanize_table(self):
        rows = [
            (_iv(1), "1분마다"),
            (_iv(30), "30분마다"),
            (_iv(120), "2시간마다"),
            (_iv(1440), "매일"),
            (_iv(90), "90분마다"),
            (_cron("* * * * *"), "1분마다"),
            (_cron("*/5 * * * *"), "5분마다"),
            (_cron("7 * * * *"), "매시 7분"),
            (_cron("0 4 * * *"), "매일 04:00"),
            (_cron("30 21 * * 1-5"), "평일 21:30"),
            (_cron("0 9 * * 1"), "매주 월요일 09:00"),
            (_cron("0 9 * * 0"), "매주 일요일 09:00"),
            (_cron("0 9 * * 7"), "매주 일요일 09:00"),
            (_cron("0 9 * * 6"), "매주 토요일 09:00"),
            (_cron("0 9 1 * *"), "매월 1일 09:00"),
            ({"kind": "once", "run_at": RUN_AT}, "한 번 · " + RUN_AT_LOCAL),
            (_cron("0 9 * * 1,3"), "0 9 * * 1,3"),
        ]
        for sched, expected in rows:
            with self.subTest(sched=sched):
                self.assertEqual(humanize_schedule(sched, None), expected)

    def test_humanize_unknown_falls_back_to_display(self):
        self.assertEqual(humanize_schedule({"kind": "weird"}, "every blue moon"), "every blue moon")
        self.assertEqual(humanize_schedule(None, None), "")

    def test_classify_last_status(self):
        for s, want in [("ok", "ok"), ("delivery_queued", "ok"), ("error", "failed"),
                        ("blocked_config", "failed"), ("interrupted", "failed"),
                        ("delivery_failed", "undelivered"), ("other", None), (None, None)]:
            self.assertEqual(classify_last_status(s), want)

    def _job(self, **kw):
        j = {"id": "abc", "name": "Nightly", "schedule": _cron("0 4 * * *"),
             "schedule_display": "0 4 * * *", "enabled": True, "state": "scheduled",
             "next_run_at": "2026-03-06T04:00:00+09:00", "last_run_at": None,
             "last_status": "ok", "failure_streak": 2}
        j.update(kw)
        return j

    def test_view_shape_and_paused_hides_next_run(self):
        keys = {"id", "name", "schedule_text", "schedule_raw", "enabled", "state", "next_run_at",
                "last_run_at", "last_result", "last_status", "failure_streak", "running",
                "last_error", "deliver_labels"}
        v = job_view(self._job(), running=True, redact=lambda s: s)
        self.assertEqual(set(v), keys)
        self.assertEqual(v["next_run_at"], "2026-03-06T04:00:00+09:00")
        self.assertEqual(v["schedule_text"], "매일 04:00")
        self.assertEqual(v["schedule_raw"], "0 4 * * *")
        self.assertEqual(v["last_result"], "ok")
        self.assertEqual(v["failure_streak"], 2)
        self.assertTrue(v["running"])
        v = job_view(self._job(enabled=False, failure_streak=None), running=False, redact=lambda s: s)
        self.assertIsNone(v["next_run_at"])
        self.assertEqual(v["failure_streak"], 0)

    def test_view_redacts_and_truncates_error(self):
        red = lambda s: s.replace("sk-SECRET", "[REDACTED]")  # noqa: E731
        v = job_view(self._job(last_error="x sk-SECRET " + "y" * 2000), running=False, redact=red)
        self.assertEqual(len(v["last_error"]), 500)
        self.assertNotIn("sk-SECRET", v["last_error"])
        v = job_view(self._job(last_error="   \n "), running=False, redact=red)
        self.assertIsNone(v["last_error"])

    def test_view_deliver_labels_from_directory(self):
        directory = {"platforms": {"discord": [{"id": "1492", "name": "일반", "guild": "서버"}]}}
        v = job_view(self._job(deliver="hermes-app,discord:1492,telegram:998877"), running=False,
                     redact=lambda s: s, directory=directory)
        self.assertEqual(v["deliver_labels"], ["편지함(앱)", "discord · 일반 (서버)", "telegram 8877"])
        self.assertEqual(job_view(self._job(), running=False, redact=lambda s: s)["deliver_labels"], [])

    def test_view_never_includes_prompt_or_deliver(self):
        v = job_view(self._job(prompt="P", script="S", deliver="telegram", origin={"a": 1}),
                     running=False, redact=lambda s: s)
        for k in ("prompt", "script", "deliver", "origin"):
            self.assertNotIn(k, v)
        self.assertNotIn("P", v.values())


class ScheduleFormTest(unittest.TestCase):
    def test_spec_roundtrip(self):
        for spec in ({"kind": "interval", "minutes": 45}, {"kind": "daily", "time": "04:05"},
                     {"kind": "weekly", "days": [0, 6], "time": "23:59"}, {"kind": "cron", "expr": "*/5 * * * *"}):
            core = schedule_to_core(spec)
            stored = ({"kind": "interval", "minutes": spec["minutes"]} if spec["kind"] == "interval"
                      else {"kind": "cron", "expr": core})
            self.assertEqual(schedule_to_spec(stored), spec)

    def test_same_schedule(self):
        self.assertTrue(same_schedule(_iv(30), {"kind": "interval", "minutes": 30, "display": "every 30m"}))
        self.assertFalse(same_schedule(_iv(30), _iv(31)))
        self.assertTrue(same_schedule(_cron("0 9 * * 1-5"), {"kind": "cron", "expr": "0  9 * * 1-5", "display": "x"}))
        self.assertFalse(same_schedule(_cron("0 9 * * 1-5"), _cron("0 9 * * *")))
        self.assertFalse(same_schedule(_cron("0 9 * * *"), _iv(1440)))
        self.assertFalse(same_schedule({"kind": "once", "run_at": RUN_AT}, {"kind": "once", "run_at": RUN_AT}))
        self.assertFalse(same_schedule(None, None))

    def test_one_shot_has_no_spec_and_deliver_split(self):
        self.assertIsNone(schedule_to_spec({"kind": "once", "run_at": RUN_AT}))
        self.assertEqual(split_deliver(" discord:1, hermes-app ,"), ["discord:1", "hermes-app"])
        self.assertEqual(split_deliver(["a", " ", "b"]), ["a", "b"])
        self.assertEqual(split_deliver(None), [])


SECRET = "sk-" + "A1b2C3d4E5f6G7h8I9j0" * 2


def _ex(eid, claimed, finished, status="completed", error=None):
    return {"id": eid, "job_id": "j1", "status": status, "claimed_at": claimed, "started_at": claimed,
            "finished_at": finished, "error": error}


def _iso(h, m, s=0):  # local-offset stamps like the ledger writes
    return datetime(2026, 11, 18, h, m, s).astimezone().isoformat()


class RunBackend(CronBackend):
    def __init__(self, directory, executions, job=None, tz=None):
        self.dir, self.execs, self.tz = directory, executions, tz
        self.job = job if job is not None else {"id": "j1", "last_status": "ok"}

    def _hermes_tz(self):
        return self.tz if self.tz is not None else super()._hermes_tz()

    def get(self, job_id):
        return self.job if job_id == "j1" else None

    def _executions(self, job_id, limit):
        return [e for e in self.execs if e["job_id"] == job_id][:limit]

    def _output_dir(self, job_id):
        return self.dir


def _write(directory, stamp, body):
    path = directory / f"{stamp}.md"
    path.write_text(body, encoding="utf-8")
    return path


def _agent_file(response, prompt="PROMPT with " + SECRET):
    return ("# Cron Job: x\n\n**Job ID:** j1\n**Run Time:** 2026-11-18 09:00:05\n**Schedule:** every 30m\n\n"
            f"**Prompt Characters:** {len(prompt)}\n## Prompt\n\n{prompt}\n\n"
            f"**Response Characters:** {len(response)}\n## Response\n\n{response}\n")


class RunHistoryTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.dir = pathlib.Path(self._tmp.name)

    def backend(self, execs, **kw):
        return RunBackend(self.dir, execs, **kw)

    def test_runs_list_from_executions(self):
        execs = [_ex("e3", _iso(10, 0), _iso(10, 0, 3)), _ex("e2", _iso(9, 30), _iso(9, 31, 30), "failed", "boom"),
                 _ex("e1", _iso(9, 0), _iso(9, 0, 1), "unknown"), _ex("live", _iso(10, 30), None, "running")]
        runs = self.backend(execs).runs("j1", 20)
        self.assertEqual([(r["id"], r["status"], r["duration_s"], r["has_output"]) for r in runs],
                         [("e3", "ok", 3.0, False), ("e2", "failed", 90.0, False), ("e1", "failed", 1.0, False)])
        self.assertEqual(runs[0]["started_at"], _iso(10, 0))
        self.assertEqual(len(self.backend(execs).runs("j1", 2)), 2)
        self.assertIsNone(self.backend(execs).runs("nope", 20))

    def test_runs_latest_undelivered_when_job_says_so(self):
        execs = [_ex("e2", _iso(10, 0), _iso(10, 0, 3)), _ex("e1", _iso(9, 0), _iso(9, 0, 3))]
        runs = self.backend(execs, job={"id": "j1", "last_status": "delivery_failed"}).runs("j1", 20)
        self.assertEqual([r["status"] for r in runs], ["undelivered", "ok"])

    def test_runs_pair_output_files_by_time(self):
        _write(self.dir, "2026-11-18_10-00-04", _agent_file("near e3"))
        _write(self.dir, "2026-11-18_09-33-00", _agent_file("e2 file, 90s after its end"))
        _write(self.dir, "2026-11-18_09-10-00", _agent_file("10 minutes from anything"))
        execs = [_ex("e3", _iso(10, 0), _iso(10, 0, 3)), _ex("e2", _iso(9, 30), _iso(9, 31, 30)),
                 _ex("e1", _iso(9, 0), _iso(9, 0, 1))]
        backend = self.backend(execs)
        self.assertEqual([(r["id"], r["has_output"]) for r in backend.runs("j1", 20)],
                         [("e3", True), ("e2", True), ("e1", False)])
        self.assertEqual(backend.run_detail("j1", "e3")["output"], "near e3")
        self.assertEqual(backend.run_detail("j1", "e2")["output"], "e2 file, 90s after its end")
        self.assertEqual(backend.run_detail("j1", "e1")["output"], "")

    def test_pairing_uses_hermes_timezone_not_machine_zone(self):
        from zoneinfo import ZoneInfo
        machine = datetime.now().astimezone().utcoffset()
        zone = next(ZoneInfo(z) for z in ("Pacific/Honolulu", "Asia/Kolkata")
                    if datetime(2026, 11, 18, tzinfo=ZoneInfo(z)).utcoffset() != machine)

        def at(h, m, s=0):  # the ledger writes hermes_time.now().isoformat()
            return datetime(2026, 11, 18, h, m, s, tzinfo=zone).isoformat()

        _write(self.dir, "2026-11-18_10-00-04", _agent_file("wall time in the Hermes zone"))
        execs = [_ex("e1", at(10, 0), at(10, 0, 3))]
        backend = self.backend(execs, tz=zone)
        self.assertEqual([r["has_output"] for r in backend.runs("j1", 20)], [True])
        self.assertEqual(backend.run_detail("j1", "e1")["output"], "wall time in the Hermes zone")

    def test_hermes_tz_is_core_configured_zone(self):
        import hermes_time
        self.assertEqual(CronBackend()._hermes_tz(), hermes_time.now().tzinfo)

    def test_one_file_pairs_one_run(self):
        _write(self.dir, "2026-11-18_10-00-04", _agent_file("only"))
        execs = [_ex("b", _iso(10, 0, 30), _iso(10, 0, 31)), _ex("a", _iso(10, 0), _iso(10, 0, 3))]
        runs = self.backend(execs).runs("j1", 20)
        self.assertEqual(sorted(r["has_output"] for r in runs), [False, True])

    def test_run_output_redacted_and_response_only(self):
        _write(self.dir, "2026-11-18_10-00-04", _agent_file("키: " + SECRET + " 끝\n## Notes\nmore"))
        detail = self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3), error="fail " + SECRET)]).run_detail("j1", "e1")
        self.assertNotIn(SECRET, str(detail))
        self.assertNotIn("PROMPT", detail["output"])
        self.assertTrue(detail["output"].startswith("키: ") and detail["output"].endswith("## Notes\nmore"))
        self.assertIn("fail", detail["error"])
        self.assertFalse(detail["output_truncated"])

    def test_script_output_without_prompt_is_the_body(self):
        _write(self.dir, "2026-11-18_10-00-04", "# Cron Job: s\n\n**Job ID:** j1\n**Mode:** no_agent (script)\n"
               "**Status:** script failed\n\nTraceback boom\n")
        self.assertEqual(self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3))]).run_detail("j1", "e1")["output"],
                         "Traceback boom")

    def test_quoted_frames_in_prompt_never_leak_prompt_text(self):
        quoted = "skill doc\n**Response Characters:** 3\n## Response\n\nabc\nPROMPT-SECRET-TAIL\n## Response\nmore"
        _write(self.dir, "2026-11-18_10-00-04", _agent_file("real answer", prompt=quoted))
        detail = self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3))]).run_detail("j1", "e1")
        self.assertEqual(detail["output"], "real answer")
        # a quoted frame inside the ANSWER is not a boundary either
        _write(self.dir, "2026-11-18_10-00-04", _agent_file("a\n## Response\n\nb"))
        self.assertEqual(self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3))]).run_detail("j1", "e1")["output"],
                         "a\n## Response\n\nb")

    def test_damaged_frame_yields_nothing_and_legacy_uses_last_heading(self):
        text = _agent_file("answer")
        self.assertEqual(response_section(text[:-4]), "")  # truncated write
        self.assertEqual(response_section(text.replace("Prompt Characters:** ", "Prompt Characters:** 9")), "")
        self.assertEqual(response_section("# x\n\n**Status:** s\n## Response\nold\n## Response\nnew\n"), "new")

    def test_failed_doc_prompt_never_leaks_only_error_section(self):
        failed = ("# Cron Job: j (FAILED)\n\n**Job ID:** j1\n**Run Time:** t\n**Schedule:** s\n\n## Prompt\n\n"
                  "quote\n## Response\nPROMPT-TAIL\n## Error\n\n```\nPROMPT-QUOTED-ERROR\n\n"
                  "## Error\n\n```\nTraceback boom\n```\n")
        self.assertEqual(response_section(failed), "Traceback boom")
        no_error = failed[:failed.rindex("## Error")]
        self.assertEqual(response_section(no_error), "")  # prompt quotes the heading, no error section
        for text in ("# Cron Job: j (FAILED)\n\n## Prompt\n\nq\n## Response\nLEAK\n",
                     "# Cron Job: j\n\n## Prompt\n\nq\n## Error\n\n```\nLEAK\n```\n",  # not marked FAILED
                     failed[:-3]):  # not ending with the fence
            self.assertEqual(response_section(text), "", text)
        _write(self.dir, "2026-11-18_10-00-04", failed)
        detail = self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3), "failed")]).run_detail("j1", "e1")
        self.assertNotIn("PROMPT", detail["output"])

    def test_symlinks_and_directories_are_not_output_files(self):
        outside = self.dir.parent / "outside.md"
        outside.write_text(_agent_file("leak"))
        self.addCleanup(outside.unlink)
        (self.dir / "2026-11-18_10-00-04.md").symlink_to(outside)
        (self.dir / "2026-11-18_10-00-05.md").mkdir()
        self.assertEqual([r["has_output"] for r in self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3))]).runs("j1")],
                         [False])

    def test_agent_file_without_response_marker_has_no_output(self):
        _write(self.dir, "2026-11-18_10-00-04", "# Cron Job: x\n**Prompt Characters:** 9\n## Prompt\nSECRET PROMPT\n")
        detail = self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3))]).run_detail("j1", "e1")
        self.assertEqual((detail["output"], detail["has_output"]), ("", True))

    def test_run_output_truncated_20kb(self):
        _write(self.dir, "2026-11-18_10-00-04", _agent_file("가" * 10000))  # 30000 bytes
        detail = self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3))]).run_detail("j1", "e1")
        self.assertTrue(detail["output_truncated"])
        self.assertLessEqual(len(detail["output"].encode()), OUTPUT_MAX)
        self.assertGreater(len(detail["output"].encode()), OUTPUT_MAX - 3)

    def test_huge_file_is_read_bounded(self):
        _write(self.dir, "2026-11-18_10-00-04", _agent_file("x" * (5 * 1024 * 1024)))
        detail = self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3))]).run_detail("j1", "e1")
        self.assertTrue(detail["output_truncated"])
        self.assertLessEqual(len(detail["output"].encode()), OUTPUT_MAX)

    def test_run_unknown_none(self):
        backend = self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3)),
                                {**_ex("other", _iso(9, 0), _iso(9, 0, 3)), "job_id": "j2"},
                                _ex("live", _iso(11, 0), None, "running")])
        for job_id, run_id in (("j1", "zzz"), ("nope", "e1"), ("j1", "other"), ("j1", "live")):
            self.assertIsNone(backend.run_detail(job_id, run_id), (job_id, run_id))

    def test_run_job_id_path_traversal_rejected(self):
        backend = self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3))])
        backend.get = lambda job_id: {"id": job_id}  # even a store that "knew" the id is not trusted for paths
        for bad in ("../x", "..", "/etc", "a/b", "a\\b", "", ".", "x" * 65):
            self.assertIsNone(backend.runs(bad, 20), bad)
            self.assertIsNone(backend.run_detail(bad, "e1"), bad)
        self.assertIsNone(backend.run_detail("j1", "../e1"))

    def test_only_timestamp_named_files_are_considered(self):
        _write(self.dir, "notes", "x")
        (self.dir / "2026-11-18_10-00-04.md.bak").write_text("x")
        (self.dir / "2026-13-45_99-00-00.md").write_text("x")
        self.assertEqual([r["has_output"] for r in self.backend([_ex("e1", _iso(10, 0), _iso(10, 0, 3))]).runs("j1")],
                         [False])


if __name__ == "__main__":
    unittest.main()
