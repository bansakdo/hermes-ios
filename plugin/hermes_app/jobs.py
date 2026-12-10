"""Cron job view model, Korean schedule text, and the Hermes cron backend."""
from __future__ import annotations
import re
import stat
from datetime import datetime, tzinfo
from pathlib import Path
from typing import Any, Callable, Optional

_WEEKDAYS = {"0": "일", "7": "일", "1": "월", "2": "화", "3": "수", "4": "목", "5": "금", "6": "토"}
_LAST_STATUS = {
    "ok": "ok", "delivery_queued": "ok",
    "error": "failed", "blocked_config": "failed", "interrupted": "failed",
    "delivery_failed": "undelivered",
}
_ERROR_MAX = 500
_NUM = re.compile(r"^\d+$")


def _interval_text(minutes) -> Optional[str]:
    if not isinstance(minutes, int) or isinstance(minutes, bool) or minutes < 1:
        return None
    if minutes == 1440:
        return "매일"
    if minutes % 60 == 0:
        return f"{minutes // 60}시간마다"
    return f"{minutes}분마다"


def _cron_text(expr) -> Optional[str]:
    parts = str(expr or "").split()
    if len(parts) != 5:
        return None
    minute, hour, dom, month, dow = parts
    if month != "*":
        return None
    if (hour, dom, dow) == ("*", "*", "*"):
        if minute == "*":
            return "1분마다"
        m = re.fullmatch(r"\*/(\d+)", minute)
        if m and int(m.group(1)) >= 1:
            return f"{int(m.group(1))}분마다"
        if _NUM.match(minute):
            return f"매시 {int(minute)}분"
        return None
    if not (_NUM.match(minute) and _NUM.match(hour)):
        return None
    clock = f"{int(hour):02d}:{int(minute):02d}"
    if dom == "*" and dow == "*":
        return f"매일 {clock}"
    if dom == "*" and dow == "1-5":
        return f"평일 {clock}"
    if dom == "*" and dow in _WEEKDAYS:
        return f"매주 {_WEEKDAYS[dow]}요일 {clock}"
    if dow == "*" and _NUM.match(dom):
        return f"매월 {int(dom)}일 {clock}"
    return None


def humanize_schedule(schedule: Optional[dict], display: Optional[str]) -> str:
    schedule = schedule if isinstance(schedule, dict) else {}
    kind = schedule.get("kind")
    text = None
    try:
        if kind == "interval":
            text = _interval_text(schedule.get("minutes"))
        elif kind == "cron":
            text = _cron_text(schedule.get("expr"))
        elif kind == "once":
            run_at = datetime.fromisoformat(str(schedule.get("run_at")))
            text = "한 번 · " + run_at.astimezone().strftime("%Y-%m-%d %H:%M")
    except (ValueError, TypeError):
        text = None
    return text or display or str(schedule.get("expr") or "")


def classify_last_status(status: Optional[str]) -> Optional[str]:
    return _LAST_STATUS.get(status) if status else None


def job_view(job: dict, *, running: bool, redact: Callable[[str], str], directory: Optional[dict] = None) -> dict:
    """The app's view of a job. ``directory`` (core channel directory) adds ``deliver_labels``: display names of
    the delivery targets only, never the raw values or the prompt."""
    schedule = job.get("schedule") if isinstance(job.get("schedule"), dict) else {}
    raw = job.get("schedule_display") or schedule.get("expr")
    enabled = bool(job.get("enabled", True))
    last_error = job.get("last_error")
    error = redact(str(last_error)).strip()[:_ERROR_MAX] if last_error else ""
    try:
        streak = int(job.get("failure_streak") or 0)
    except (TypeError, ValueError):
        streak = 0
    return {
        "id": job.get("id"),
        "name": job.get("name") or job.get("id"),
        "schedule_text": humanize_schedule(schedule, job.get("schedule_display")),
        "schedule_raw": raw,
        "enabled": enabled,
        "state": job.get("state"),
        "next_run_at": job.get("next_run_at") if enabled else None,
        "last_run_at": job.get("last_run_at"),
        "last_result": classify_last_status(job.get("last_status")),
        "last_status": job.get("last_status"),
        "failure_streak": streak,
        "running": bool(running),
        "last_error": error or None,
        "deliver_labels": [target_label(p, directory or {}) for p in split_deliver(job.get("deliver"))],
    }


NAME_MAX = 80
PROMPT_MAX = 4000
INBOX_TARGET = "hermes-app"
INBOX_LABEL = "편지함(앱)"
# Bare core delivery values: kept readable and PATCH-able on old jobs, but never offered for a new one.
LEGACY_TARGETS = {"local": "저장만", "origin": "요청한 곳", "all": "모든 곳"}
_INTERVAL_MAX = 525600  # one year of minutes
_TIME = re.compile(r"^([01]\d|2[0-3]):([0-5]\d)$")


def _is_int(v) -> bool:
    return isinstance(v, int) and not isinstance(v, bool)


def schedule_to_core(spec) -> str:
    """The app's schedule object as a string Hermes' ``parse_schedule`` takes. Raises ValueError."""
    if not isinstance(spec, dict):
        raise ValueError("schedule must be an object")
    kind = spec.get("kind")
    if kind == "interval":
        minutes = spec.get("minutes")
        if not _is_int(minutes) or not 1 <= minutes <= _INTERVAL_MAX:
            raise ValueError("minutes out of range")
        return f"every {minutes}m"
    if kind in ("daily", "weekly"):
        m = _TIME.match(spec.get("time") if isinstance(spec.get("time"), str) else "")
        if not m:
            raise ValueError("time must be HH:MM")
        hour, minute = int(m.group(1)), int(m.group(2))
        if kind == "daily":
            return f"{minute} {hour} * * *"
        days = spec.get("days")
        if (not isinstance(days, list) or not days or not all(_is_int(d) and 0 <= d <= 6 for d in days)):
            raise ValueError("days must be 0-6")
        return f"{minute} {hour} * * " + ",".join(str(d) for d in sorted(set(days)))
    if kind == "cron":
        expr = spec.get("expr")
        if not isinstance(expr, str) or len(expr.split()) != 5:
            raise ValueError("expr must have 5 fields")
        return " ".join(expr.split())
    raise ValueError("unknown schedule kind")


def schedule_to_spec(schedule: Optional[dict]) -> Optional[dict]:
    """The app's schedule object for a stored core schedule (None for a one-shot, which the app cannot edit)."""
    schedule = schedule if isinstance(schedule, dict) else {}
    if schedule.get("kind") == "interval" and _is_int(schedule.get("minutes")):
        return {"kind": "interval", "minutes": schedule["minutes"]}
    if schedule.get("kind") != "cron":
        return None
    expr = str(schedule.get("expr") or "")
    parts = expr.split()
    if len(parts) == 5 and _NUM.match(parts[0]) and _NUM.match(parts[1]) and parts[2] == parts[3] == "*":
        clock = f"{int(parts[1]):02d}:{int(parts[0]):02d}"
        if parts[4] == "*":
            return {"kind": "daily", "time": clock}
        if re.fullmatch(r"[0-6](,[0-6])*", parts[4]):
            return {"kind": "weekly", "days": sorted({int(d) for d in parts[4].split(",")}), "time": clock}
    return {"kind": "cron", "expr": expr}


def same_schedule(a: Optional[dict], b: Optional[dict]) -> bool:
    """Whether two stored core schedules fire the same way (display text and whitespace aside)."""
    a = a if isinstance(a, dict) else {}
    b = b if isinstance(b, dict) else {}
    if not a.get("kind") or a.get("kind") != b.get("kind"):
        return False
    if a["kind"] == "interval":
        return _is_int(a.get("minutes")) and a.get("minutes") == b.get("minutes")
    if a["kind"] == "cron":
        return str(a.get("expr") or "").split() == str(b.get("expr") or "").split() != []
    return False  # one-shots are never re-sent by the app


def split_deliver(deliver) -> list[str]:
    """A stored ``deliver`` value (comma string or list) as its parts."""
    if isinstance(deliver, (list, tuple)):
        parts = [str(p).strip() for p in deliver]
    else:
        parts = str(deliver or "").split(",")
    return [p for p in (x.strip() for x in parts) if p]


def target_label(value: str, directory: dict) -> str:
    """Display name of a delivery target: 편지함(앱), the channel directory's name, else platform + last 4."""
    if value == INBOX_TARGET:
        return INBOX_LABEL
    if value in LEGACY_TARGETS:
        return LEGACY_TARGETS[value]
    platform, _, rest = value.partition(":")
    if not rest:
        return value
    chat_id = rest.split(":")[0]
    for ch in (directory.get("platforms") or {}).get(platform) or []:
        if isinstance(ch, dict) and str(ch.get("id")) == chat_id and ch.get("name"):
            name = str(ch["name"])
            return f"{platform} · {name}" + (f" ({ch['guild']})" if ch.get("guild") else "")
    return f"{platform} {chat_id[-4:]}"


RUNS_DEFAULT, RUNS_MAX = 20, 50  # the core keeps the newest 50 output files per job
OUTPUT_MAX = 20 * 1024  # bytes of a run's response returned to the app
_OUTPUT_READ_MAX = 2 * 1024 * 1024  # bytes read from an output file (the rendered prompt can be ~70KB)
_PAIR_WINDOW_S = 300
_RUN_ID = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
_FILE_STAMP = re.compile(r"^(\d{4}-\d\d-\d\d_\d\d-\d\d-\d\d)\.md$")
# Run-document frames, as written by core's cron.scheduler_prompt (read there, mirrored here).
_PROMPT_FRAME_RE = re.compile(r"(?m)^\*\*Prompt Characters:\*\* (\d+)\n## Prompt\n\n")
_RESPONSE_FRAME_RE = re.compile(r"(?m)^\*\*Response Characters:\*\* (\d+)\n## Response\n\n")
_RUN_STATUS = {"completed": "ok", "failed": "failed", "unknown": "failed"}  # claimed/running: not a finished run


def _local_naive(stamp, tz: Optional[tzinfo] = None) -> Optional[datetime]:
    """A ledger time as naive wall time in ``tz`` (core names output files by Hermes-timezone wall time,
    cron/jobs.py save_job_output); None = the machine zone."""
    try:
        return datetime.fromisoformat(str(stamp)).astimezone(tz).replace(tzinfo=None)
    except (ValueError, TypeError):
        return None


def response_section(text: str, complete: bool = True) -> str:
    """The response of a cron output file, never the rendered prompt.

    Mirrors core's reader: the ``Prompt Characters: N`` frame says where the prompt ends, so quoted
    ``## Response`` frames inside the prompt (or the answer) are never boundaries. ``complete`` is False
    when ``text`` is a cut-off read of a bigger file: the response is then taken up to its stated length
    without the whole-file length check. Prompt-less files (script / no-agent): the last ``## Response`` or
    the body after the header. Unframed files that carry a prompt fail closed (see below). Anything
    unreadable yields ''."""
    prompt = _PROMPT_FRAME_RE.search(text)
    if prompt is not None and text.find("## Prompt\n\n") == prompt.end() - len("## Prompt\n\n"):
        frame = _RESPONSE_FRAME_RE.match(text, prompt.end() + int(prompt.group(1)) + 2)
        if frame is None:
            return ""
        tail, size = text[frame.end():], int(frame.group(1))
        if complete and (len(tail) != size + 1 or not tail.endswith("\n")):
            return ""  # truncated or damaged write
        return tail[:size].strip()
    if re.search(r"(?m)^## Prompt$", text):
        # Unframed document with a prompt: no length says where the prompt ends, so a heading search could land
        # inside prompt text. Only core's FAILED shape is understood: the writer ends it with one
        # ``## Error`` fence (a traceback it redacted itself); the LAST such heading cannot lie in the prompt
        # when the document really ends with that fence. Anything else yields ''.
        if complete and text.endswith("\n```\n"):
            head, sep, body = text.rpartition("\n## Error\n\n```\n")
            if sep and "(FAILED)" in head.split("\n", 1)[0]:
                return body[:-len("\n```\n")].strip()
        return ""
    if "## Response" in text:  # legacy prompt-less document
        return text.rpartition("## Response")[2].strip()
    m = re.search(r"^\*\*Status:\*\*[^\n]*\n", text, re.M)
    return text[m.end():].strip("\n") if m else ""


def _output_files(directory: Path) -> list[tuple[datetime, Path]]:
    """(local run time, file) for the directory's ``<timestamp>.md`` files; names are the only thing parsed."""
    found = []
    try:
        entries = list(directory.iterdir())
    except OSError:
        return []
    for entry in entries:
        m = _FILE_STAMP.match(entry.name)
        if not m:
            continue
        try:
            if not stat.S_ISREG(entry.lstat().st_mode):  # no symlinks, no directories
                continue
        except OSError:
            continue
        try:
            found.append((datetime.strptime(m.group(1), "%Y-%m-%d_%H-%M-%S"), entry))
        except ValueError:
            continue
    return found


def _gap_seconds(files_time: datetime, start: datetime, end: datetime) -> float:
    if files_time < start:
        return (start - files_time).total_seconds()
    if files_time > end:
        return (files_time - end).total_seconds()
    return 0.0


def pair_outputs(executions: list[dict], files: list[tuple[datetime, Path]],
                 tz: Optional[tzinfo] = None) -> dict[str, Path]:
    """Execution id -> its output file: the unused file nearest to the run's window, within 5 minutes.
    ``tz`` is the zone the file names are written in (Hermes' configured zone)."""
    free = list(files)
    paired: dict[str, Path] = {}
    for ex in executions:  # newest first
        start = _local_naive(ex.get("started_at") or ex.get("claimed_at"), tz)
        if start is None:
            continue
        end = _local_naive(ex.get("finished_at"), tz) or start
        best = min(((_gap_seconds(t, start, max(start, end)), t, f) for t, f in free),
                   key=lambda x: x[0], default=None)
        if best and best[0] <= _PAIR_WINDOW_S:
            paired[str(ex["id"])] = best[2]
            free = [(t, f) for t, f in free if f != best[2]]
    return paired


def _duration(ex: dict) -> Optional[float]:
    try:
        begin = datetime.fromisoformat(ex.get("started_at") or ex.get("claimed_at"))
        end = datetime.fromisoformat(ex["finished_at"])
        return max(0.0, round((end - begin).total_seconds(), 1))
    except (ValueError, TypeError, KeyError):
        return None


def run_row(ex: dict, has_output: bool, status: str) -> dict:
    return {"id": ex["id"], "started_at": ex.get("started_at") or ex.get("claimed_at"), "status": status,
            "duration_s": _duration(ex), "has_output": has_output}


def read_bounded(path: Path, limit: int = _OUTPUT_READ_MAX) -> tuple[str, bool]:
    """(text, complete): at most ``limit`` bytes; complete is False when the file is longer."""
    with open(path, "rb") as fh:
        data = fh.read(limit + 1)
    return data[:limit].decode("utf-8", "replace"), len(data) <= limit


class CronBackend:
    """Thin wrapper over Hermes cron; Hermes is imported lazily inside methods."""

    def list(self) -> list:
        from cron.jobs import list_jobs
        return list_jobs(include_disabled=True)

    def get(self, job_id):
        from cron.jobs import get_job
        return get_job(job_id)

    def pause(self, job_id):
        from cron.jobs import pause_job
        return pause_job(job_id, reason="app")

    def resume(self, job_id):
        from cron.jobs import resume_job
        return resume_job(job_id)

    def trigger(self, job_id):
        from cron.jobs import trigger_job
        return trigger_job(job_id)

    def is_running(self, job_id) -> bool:
        from cron.scheduler import is_job_running
        return bool(is_job_running(job_id))

    def ticker_age(self) -> Optional[float]:
        from cron.jobs import get_ticker_heartbeat_age
        return get_ticker_heartbeat_age()

    def notify_changed(self) -> None:
        try:
            from cron.scheduler import _notify_provider_jobs_changed
            _notify_provider_jobs_changed()
        except Exception:
            pass

    def redact(self, text: str) -> str:
        from agent.redact import redact_sensitive_text
        return redact_sensitive_text(text, force=True, redact_url_credentials=True)

    def check_prompt(self, prompt: str) -> Optional[str]:
        """Core's cronjob-tool guard (injection scan, gateway-lifecycle commands): an error text, or None."""
        try:
            from cron.prompt_scan import _scan_cron_prompt  # core >= 0.23.4
        except ImportError:
            from tools.cronjob_prompt_scan import _scan_cron_prompt
        error = _scan_cron_prompt(prompt)
        if error:
            return error
        try:
            from cron.lifecycle_guard import check_gateway_lifecycle
            check_gateway_lifecycle(prompt, None)
        except ValueError as exc:
            return str(exc)
        return None

    def preview(self, schedule: str) -> tuple[dict, Optional[str]]:
        """(parsed core schedule, next run ISO time). ValueError for a schedule Hermes rejects."""
        from cron.jobs import compute_next_run, parse_schedule
        parsed = parse_schedule(schedule)
        return parsed, compute_next_run(parsed)

    def check_base_url(self, provider: Optional[str], base_url: Optional[str]) -> Optional[str]:
        """Core's provider/base_url guard (cron/job_args.py _validate_cron_base_url, run by the cronjob
        tool on every create/update): an error text, or None. Fails closed when the guard cannot be loaded."""
        if not base_url:
            return None
        try:
            try:
                from cron.job_args import _validate_cron_base_url  # core >= 0.23.4
            except ImportError:
                from tools.cronjob_job_args import _validate_cron_base_url
        except Exception:
            return "base_url override cannot be validated"
        try:
            return _validate_cron_base_url(provider, base_url)
        except Exception:
            return "base_url override cannot be validated"

    def create(self, **fields) -> dict:
        from cron.scheduler import CronSchedulerRegistrationError, create_job_with_scheduler_registration
        try:
            return create_job_with_scheduler_registration(**fields)
        except CronSchedulerRegistrationError as exc:
            return exc.job  # saved, only the external trigger failed: a retry would duplicate it

    def update(self, job_id, updates: dict):
        from cron.jobs import update_job
        return update_job(job_id, updates)

    def remove(self, job_id) -> bool:
        from cron.jobs import remove_job
        return bool(remove_job(job_id))

    # --- run history (D6): core's execution ledger + the output files it keeps per job ---

    def _executions(self, job_id, limit: int) -> list[dict]:
        from cron.executions import list_executions
        return list_executions(job_id=job_id, limit=limit)

    def _output_dir(self, job_id) -> Path:
        from cron.jobs import _job_output_dir  # rejects separators, "..", absolute paths
        return _job_output_dir(job_id)

    def _hermes_tz(self) -> Optional[tzinfo]:
        """Hermes' configured timezone (server-local when none), the zone of the output file names."""
        try:
            from hermes_time import now
            return now().tzinfo
        except Exception:
            return None

    def _validated_job(self, job_id) -> Optional[dict]:
        return self.get(job_id) if isinstance(job_id, str) and _RUN_ID.match(job_id) else None

    def _finished_runs(self, job: dict) -> tuple[list[dict], dict[str, Path]]:
        """The job's finished executions (newest first, at most 50) and their paired output files. Both
        views pair over the same set, so a run's file is the same in the list and in its detail."""
        done = [e for e in self._executions(job["id"], RUNS_MAX * 2) if e.get("status") in _RUN_STATUS][:RUNS_MAX]
        return done, pair_outputs(done, _output_files(self._output_dir(job["id"])), self._hermes_tz())

    @staticmethod
    def _run_status(ex: dict, job: dict, newest: bool) -> str:
        if ex["status"] != "completed":
            return "failed"
        if newest and job.get("last_status") == "delivery_failed":
            return "undelivered"  # the ledger has no delivery result: the job record covers its latest run
        return "ok"

    def runs(self, job_id, limit: int = RUNS_DEFAULT) -> Optional[list[dict]]:
        """Newest-first runs of a job; None when the job does not exist."""
        job = self._validated_job(job_id)
        if job is None:
            return None
        done, paired = self._finished_runs(job)
        return [run_row(ex, str(ex["id"]) in paired, self._run_status(ex, job, i == 0))
                for i, ex in enumerate(done[:max(1, min(int(limit), RUNS_MAX))])]

    def run_detail(self, job_id, run_id) -> Optional[dict]:
        """One run with its redacted, truncated response; None for an unknown job or run."""
        job = self._validated_job(job_id)
        if job is None or not isinstance(run_id, str) or not _RUN_ID.match(run_id):
            return None
        done, paired = self._finished_runs(job)
        index = next((i for i, e in enumerate(done) if str(e["id"]) == run_id), None)
        if index is None:
            return None
        ex, path = done[index], paired.get(run_id)
        output, truncated = "", False
        if path is not None:
            raw_text, complete = read_bounded(path)
            text = self.redact(response_section(raw_text, complete))  # redact all of it, then cut
            raw = text.encode("utf-8")
            truncated = len(raw) > OUTPUT_MAX
            output = raw[:OUTPUT_MAX].decode("utf-8", "ignore")
        error = self.redact(str(ex["error"])).strip()[:_ERROR_MAX] if ex.get("error") else ""
        return {**run_row(ex, path is not None, self._run_status(ex, job, index == 0)),
                "finished_at": ex.get("finished_at"), "error": error or None,
                "output": output, "output_truncated": truncated}

    def directory(self) -> dict:
        try:
            from gateway.channel_directory import load_directory
            return load_directory()
        except Exception:
            return {"platforms": {}}
