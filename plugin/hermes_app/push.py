"""APNs push notifications: device settings, payloads, and sending through the system curl/openssl.

Hermes' Python has no HTTP/2 client or crypto library, so the JWT is signed with ``/usr/bin/openssl`` (ES256, the
key passed by path only, never read here) and the request goes through ``/usr/bin/curl --http2``. Every failure is
logged and swallowed: a push must never break the event (inbox item, reply) that triggered it."""
from __future__ import annotations

import asyncio
import base64
import json
import logging
import os
import re
import time
from dataclasses import dataclass
from typing import Any, Awaitable, Callable, Optional

logger = logging.getLogger(__name__)

TOPIC = "com.bansakdo.hermes"
HOSTS = {"production": "api.push.apple.com", "sandbox": "api.sandbox.push.apple.com"}
ENVIRONMENTS = tuple(HOSTS)
JWT_TTL_S = 50 * 60  # APNs accepts a provider token for an hour; refresh well before
ENV_KEY_PATH, ENV_KEY_ID, ENV_TEAM_ID = "HERMES_APP_APNS_KEY_PATH", "HERMES_APP_APNS_KEY_ID", "HERMES_APP_APNS_TEAM_ID"
OPENSSL, CURL = "/usr/bin/openssl", "/usr/bin/curl"
PROCESS_TIMEOUT_S = 20.0
JOBS_CHOICES = ("all", "failures", "off")
DEFAULT_SETTINGS = {"replies": True, "inbox": True, "jobs": "all", "preview": True, "badge": True}
# APNs answers that mean the token will never work again: forget the device.
_GONE_REASONS = ("BadDeviceToken", "Unregistered")
_JWT_REASONS = ("ExpiredProviderToken", "InvalidProviderToken")


def token_tag(token: str) -> str:
    """The only part of a device token that may reach a log."""
    return (token or "")[:8]


def merge_settings(current: Optional[dict], update: Any) -> dict:
    """``current`` (defaults filled in) with the known, well-typed keys of ``update``; unknown keys are ignored."""
    merged = dict(DEFAULT_SETTINGS)
    for source in (current or {}, update if isinstance(update, dict) else {}):
        for key, default in DEFAULT_SETTINGS.items():
            value = source.get(key)
            if isinstance(default, bool) and isinstance(value, bool):
                merged[key] = value
            elif key == "jobs" and value in JOBS_CHOICES:
                merged[key] = value
    return merged


@dataclass(frozen=True)
class ApnsConfig:
    key_path: str
    key_id: str
    team_id: str
    topic: str = TOPIC

    @classmethod
    def from_env(cls, get: Callable[[str], Any]) -> "ApnsConfig | None":
        """From ``HERMES_APP_APNS_*`` read through ``get`` (name -> value); None (push off) when any is missing or
        the key file does not exist. The file is only checked for existence, never opened."""
        values = []
        for name in (ENV_KEY_PATH, ENV_KEY_ID, ENV_TEAM_ID):
            try:
                value = get(name)
            except Exception:
                value = None
            values.append(str(value).strip() if value else "")
        key_path, key_id, team_id = values
        if not all(values):
            return None
        key_path = os.path.expanduser(key_path)
        if not os.path.isfile(key_path):
            logger.warning("hermes-app: APNs key file not found; push notifications are off")
            return None
        return cls(key_path=key_path, key_id=key_id, team_id=team_id)


def build_payload(title: str, body: Optional[str], *, badge: Optional[int], thread_id: str, extra: dict) -> dict:
    """``aps`` (alert, sound, optional badge, thread-id) plus the app's own keys. No ``body`` key when body is
    None; no ``badge`` key when badge is None."""
    alert = {"title": title}
    if body is not None:
        alert["body"] = body
    aps: dict[str, Any] = {"alert": alert, "sound": "default", "thread-id": thread_id}
    if badge is not None:
        aps["badge"] = badge
    payload = {k: v for k, v in extra.items() if v is not None}
    payload["aps"] = aps
    return payload


# -- process plumbing -------------------------------------------------------------------------------------------

Runner = Callable[[list[str], bytes], Awaitable[tuple[int, bytes, bytes]]]


async def run_process(argv: list[str], data: bytes, timeout: float = PROCESS_TIMEOUT_S) -> tuple[int, bytes, bytes]:
    """(returncode, stdout, stderr) of ``argv`` fed ``data`` on stdin, without blocking the loop."""
    proc = await asyncio.create_subprocess_exec(
        *argv, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    try:
        out, err = await asyncio.wait_for(proc.communicate(data), timeout)
    except BaseException:
        if proc.returncode is None:
            proc.kill()
            await proc.wait()
        raise
    return proc.returncode or 0, out, err


def _b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def der_to_raw_signature(der: bytes, size: int = 32) -> bytes:
    """An ECDSA DER signature (SEQUENCE of INTEGER r, s) as JOSE's fixed-width r||s."""
    def read_len(i: int) -> tuple[int, int]:
        first = der[i]
        if first < 0x80:
            return first, i + 1
        n = first & 0x7F
        return int.from_bytes(der[i + 1:i + 1 + n], "big"), i + 1 + n

    if not der or der[0] != 0x30:
        raise ValueError("not a DER sequence")
    _, i = read_len(1)
    parts = []
    for _ in range(2):
        if der[i] != 0x02:
            raise ValueError("not a DER integer")
        length, i = read_len(i + 1)
        value = der[i:i + length].lstrip(b"\x00")
        if len(value) > size:
            raise ValueError("integer too long")
        parts.append(value.rjust(size, b"\x00"))
        i += length
    return parts[0] + parts[1]


def _curl_quote(value: str) -> str:
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


class ApnsClient:
    """The default sender: ``await client(environment, token, payload) -> (status, reason)``. The JWT is cached for
    50 minutes; secrets go to curl on stdin (``--config -``), never in argv."""

    def __init__(self, config: ApnsConfig, runner: Runner = run_process, clock: Callable[[], float] = time.time):
        self.config = config
        self._runner = runner
        self._clock = clock
        self._jwt: Optional[tuple[float, str]] = None  # (issued at, token)
        # One signer at a time: concurrent sends must share one token (APNs answers 429
        # TooManyProviderTokenUpdates when a team swaps tokens too often).
        self._jwt_lock = asyncio.Lock()

    def _cached_jwt(self, now: float) -> Optional[str]:
        if self._jwt is not None and now - self._jwt[0] < JWT_TTL_S:
            return self._jwt[1]
        return None

    async def jwt(self) -> str:
        cached = self._cached_jwt(self._clock())
        if cached is not None:
            return cached
        async with self._jwt_lock:
            now = self._clock()
            cached = self._cached_jwt(now)  # another send signed while this one waited
            if cached is not None:
                return cached
            return await self._sign(now)

    async def _sign(self, now: float) -> str:
        header = _b64url(json.dumps({"alg": "ES256", "kid": self.config.key_id}, separators=(",", ":")).encode())
        claims = _b64url(json.dumps({"iss": self.config.team_id, "iat": int(now)}, separators=(",", ":")).encode())
        signing_input = f"{header}.{claims}".encode("ascii")
        code, out, _err = await self._runner([OPENSSL, "dgst", "-sha256", "-sign", self.config.key_path],
                                             signing_input)
        if code != 0 or not out:
            raise RuntimeError(f"openssl signing failed (exit {code})")
        token = f"{header}.{claims}.{_b64url(der_to_raw_signature(out))}"
        self._jwt = (now, token)
        return token

    def reset_jwt(self) -> None:
        self._jwt = None

    async def __call__(self, environment: str, token: str, payload: dict) -> tuple[int, Optional[str]]:
        """POST one notification; a rejected provider token is dropped and the push retried once with a new one."""
        body = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
        status, reason = await self._post(HOSTS[environment], token, body)
        if status == 403 and reason in _JWT_REASONS:
            self.reset_jwt()
            status, reason = await self._post(HOSTS[environment], token, body)
        return status, reason

    async def _post(self, host: str, token: str, body: str) -> tuple[int, Optional[str]]:
        jwt = await self.jwt()
        config = "\n".join([
            f"url = {_curl_quote(f'https://{host}/3/device/{token}')}",
            f"header = {_curl_quote(f'authorization: bearer {jwt}')}",
            f"header = {_curl_quote(f'apns-topic: {self.config.topic}')}",
            'header = "apns-push-type: alert"',
            'header = "apns-priority: 10"',
            'header = "content-type: application/json"',
            f"data-binary = {_curl_quote(body)}",
        ]) + "\n"
        code, out, _err = await self._runner(  # -q first: ignore any ~/.curlrc
            [CURL, "-q", "--http2", "--silent", "--max-time", "15", "--write-out", "\n%{http_code}", "--config", "-"],
            config.encode("utf-8"))
        if code != 0:
            raise RuntimeError(f"curl failed (exit {code})")
        text = out.decode("utf-8", "replace")
        response, _, status = text.rpartition("\n")
        reason = None
        if response.strip():
            try:
                reason = (json.loads(response) or {}).get("reason")
            except (ValueError, AttributeError):
                reason = None
        return (int(status.strip()) if status.strip().isdigit() else 0), reason


Sender = Callable[[str, str, dict], Awaitable[tuple[int, Optional[str]]]]


class PushService:
    """Sends one notification to every registered device, each per its own settings. Off (a no-op) without a
    config. ``sender(environment, token, payload) -> (status, reason)`` is injectable for tests."""

    def __init__(self, config: Optional[ApnsConfig], store, sender: Optional[Sender] = None):
        self.config = config
        self.store = store
        if sender is None and config is not None:
            sender = ApnsClient(config)
        self.sender = sender

    @property
    def enabled(self) -> bool:
        return self.config is not None and self.sender is not None

    async def send(self, kind: str, title: str, body: Optional[str], *, thread_id: str, extra: dict,
                   filter: Callable[[dict], bool], private_title: Optional[str] = None,
                   claim: Optional[Callable[[str], bool]] = None) -> None:
        """``filter(settings)`` picks the devices; ``private_title`` replaces the title on devices with preview off
        (default: the title); ``claim(token)`` is asked right before each device's send, False skips the device.
        Never raises."""
        if not self.enabled:
            return
        try:
            devices = [d for d in self.store.list_devices() if filter(d["settings"])]
            if not devices:
                return
            badge = self.store.unread_count() if any(d["settings"]["badge"] for d in devices) else None
            for device in devices:
                if claim is not None and not claim(device["token"]):
                    continue
                settings = device["settings"]
                preview = settings["preview"]
                payload = build_payload(
                    title if preview else (private_title or title), body if preview else None,
                    badge=badge if settings["badge"] else None, thread_id=thread_id,
                    extra={**extra, "kind": kind})
                await self._send_one(device, payload)
        except Exception as exc:  # type only: messages can carry paths or tokens
            logger.warning("hermes-app: push (%s) failed (%s)", kind, type(exc).__name__)

    async def _send_one(self, device: dict, payload: dict) -> None:
        token = device["token"]
        try:
            status, reason = await self.sender(device["environment"], token, payload)
        except Exception as exc:
            logger.warning("hermes-app: push to %s… failed (%s)", token_tag(token), type(exc).__name__)
            return
        if status == 200:
            return
        logger.warning("hermes-app: APNs rejected push to %s… (%s %s)", token_tag(token), status, reason or "")
        if status != 410 and reason == "BadDeviceToken":
            # Often a token of the other APNs environment (e.g. a Release build signed with a development profile
            # registers a sandbox token while reporting production): try the other host once and keep the device
            # under the environment that works.
            other = next(e for e in ENVIRONMENTS if e != device["environment"])
            try:
                status, reason = await self.sender(other, token, payload)
            except Exception as exc:
                logger.warning("hermes-app: push to %s… failed (%s)", token_tag(token), type(exc).__name__)
                return
            if status == 200:
                self.store.upsert_device(token, other, {})  # settings are kept
                logger.info("hermes-app: device %s… moved to %s", token_tag(token), other)
                return
            logger.warning("hermes-app: APNs rejected push to %s… on %s too (%s %s)", token_tag(token), other,
                           status, reason or "")
            if status != 410 and reason not in _GONE_REASONS:
                return  # the other host failed for another reason: keep the device
        if status == 410 or reason in _GONE_REASONS:
            self.store.delete_device(token)
            logger.info("hermes-app: forgot device %s…", token_tag(token))


# -- notification policy ----------------------------------------------------------------------------------------

SUPPRESS_S = 10 * 60  # the same inbox notification key sends at most once per this window
PREVIEW_LEN = 140  # body characters (also keeps the payload far under APNs' 4 KB limit)
PLAIN_SCAN = 2000  # body characters the Markdown stripping looks at
REPLY_FAILED = "답장 실패"
JOB_DONE, JOB_FAILED = "작업 완료", "작업 실패"
DEFAULT_TITLE = "Hermes"
INBOX_PRIVATE_TITLE = "편지함 새 항목"
# Titles shown with preview off: the card's own title carries the command or question.
PROMPT_PRIVATE_TITLES = {"approval": "승인 요청", "clarify": "질문", "memory": "메모리 승인 요청"}
OUTCOME_SUCCESS, OUTCOME_FAILURE, OUTCOME_CANCELLED = "success", "failure", "cancelled"
# Memory approval cards can arrive in a burst (the first sync of records that piled up): at most this many pushes per
# window; the rest stay in the inbox only. Other prompt cards are never limited.
MEMORY_BURST, MEMORY_WINDOW_S = 3, 60.0

# Job failure signal. Core delivers a failed cron run's notice to the home channel BEFORE it records the run
# (cron/scheduler.py: deliver, then mark_job_run with the delivery error; ``_failure_streak_nudge`` says so), so the
# job's ``last_status`` (what jobs._LAST_STATUS classifies) still describes the PREVIOUS run when the inbox item is
# created, and the run record is not written yet either. The delivered text itself is the reliable signal: every
# failure notice core composes starts with ``⚠️ Cron '<name>' failed`` (cron/scheduler_failure_copy.py: provider,
# generic, script timeout, inactivity; also the crash path and agent-declared failures) or ``⛔ Cron '<name>' did
# not run`` (blocked config). Core 1.0 adds ``⚠️ Cron '<name>' ran, but delivering its result failed`` / ``... ran, but
# its result may not have been delivered`` (delivery_failed_notice). The cron header, when present, is already split
# off into the title.
_JOB_FAILURE = re.compile(r"^\s*(?:⚠️?\s*Cron '[^\n]*?' (?:failed\b|ran, but (?:delivering its result failed"
                          r"|its result may not have been delivered)\b)|⛔️?\s*Cron '[^\n]*?' did not run\b)")


def is_job_failure(item: dict) -> bool:
    """Whether a cron inbox item is a failure notice (see ``_JOB_FAILURE``)."""
    return bool(_JOB_FAILURE.match(item.get("body") or ""))


_MD_LINE_RULES = (
    (re.compile(r"^\s*(?:```|~~~).*$"), ""),                    # code fence lines (the code itself stays)
    (re.compile(r"^\s*\|?\s*:?-{3,}:?\s*(?:\|\s*:?-{3,}:?\s*)*\|?\s*$"), ""),  # table separator row
    (re.compile(r"^\s*(?:[-*_]\s*){3,}$"), ""),                  # horizontal rule
    (re.compile(r"^\s{0,3}#{1,6}\s+"), ""),                      # heading marks
    (re.compile(r"^\s*(?:>\s?)+"), ""),                          # quote marks
    (re.compile(r"^\s*(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?"), ""),  # list and task markers
)
_MD_INLINE_RULES = (
    (re.compile(r"!\[([^\]]*)\]\([^)]*\)"), r"\1"),              # image -> alt text
    (re.compile(r"\[([^\]]+)\]\((?:[^()]|\([^)]*\))*\)"), r"\1"),  # link -> its text
    (re.compile(r"`([^`]+)`"), r"\1"),                            # inline code
    (re.compile(r"\*\*(?=\S)(.+?)(?<=\S)\*\*"), r"\1"),             # **bold**
    (re.compile(r"(?<![\w.])__(?=\S)((?:(?!__).)+?)(?<=\S)__(?![\w.])"), r"\1"),  # __bold__ (not __init__.py)
    (re.compile(r"~~(?=\S)(.+?)(?<=\S)~~"), r"\1"),                # strikethrough
    (re.compile(r"(?<![\w*])\*(?=\S)([^*\n]+?)(?<=\S)\*(?![\w*])"), r"\1"),  # *italic*
    (re.compile(r"(?<![\w_])_(?=\S)([^_\n]+?)(?<=\S)_(?![\w_])"), r"\1"),      # _italic_ (not snake_case)
    (re.compile(r"<br\s*/?>", re.IGNORECASE), " "),
    (re.compile(r"[ \t]*\|[ \t]*"), " "),                            # table cell pipes
)


def plain_text(text: str) -> str:
    """Markdown as a notification shows it: the words without the marks (bold, headings, lists, links, code,
    tables, quotes). A lock-screen banner renders no Markdown, so the marks would only read as noise."""
    lines = []
    for line in text.splitlines():
        for pattern, repl in _MD_LINE_RULES:
            line = pattern.sub(repl, line)
        lines.append(line)
    text = "\n".join(lines)
    for pattern, repl in _MD_INLINE_RULES:
        text = pattern.sub(repl, text)
    return text


def _preview(text: Optional[str]) -> Optional[str]:
    # Only the head can show: cap what the patterns see (a long body would cost time on the event loop).
    text = " ".join(plain_text((text or "")[:PLAIN_SCAN]).split())
    if not text:
        return None
    return text if len(text) <= PREVIEW_LEN else text[: PREVIEW_LEN - 1].rstrip() + "…"


class Notifier:
    """Decides what becomes a push and hands it to the PushService on the running loop. Every entry point is
    synchronous, never raises, and returns the send task (None when nothing is sent)."""

    def __init__(self, service: Callable[[], PushService], app_connected: Callable[[], bool],
                 clock: Callable[[], float] = time.monotonic):
        self._service = service
        self._app_connected = app_connected
        self._clock = clock
        self._recent: dict[tuple, float] = {}  # suppression key -> when it last sent (lost on restart: fine)
        self._memory_window: tuple[float, int] = (float("-inf"), 0)  # (window start, memory pushes in it)
        self._tasks: set[asyncio.Task] = set()

    def reply_finished(self, chat_id: str, chat_title: Optional[str], text: Optional[str],
                       outcome: str) -> Optional[asyncio.Task]:
        """A conversation turn ended. Nothing while the app is connected (it is on screen) or for a stopped turn."""
        try:
            if outcome == OUTCOME_CANCELLED or self._app_connected():
                return None
            title = chat_title or DEFAULT_TITLE
            if outcome == OUTCOME_FAILURE:
                title, body = f"{REPLY_FAILED} · {title}", None
            else:
                body = _preview(text)
                if body is None:
                    return None
            return self._send("reply", title, body, thread_id=f"chat:{chat_id}", extra={"chat_id": chat_id},
                              filter=lambda s: s["replies"], private_title=title)
        except Exception as exc:
            logger.warning("hermes-app: reply push skipped (%s)", type(exc).__name__)
            return None

    def inbox_created(self, item: dict) -> Optional[asyncio.Task]:
        """A new inbox item. Prompt cards always notify (memory cards at most 3 a minute); other items are
        suppressed for 10 minutes per (kind, shown title, source job, job failed). A cron job's result follows the
        device's job setting, everything else its inbox setting."""
        try:
            kind, title, job = item["kind"], item["title"], item.get("source_job")
            body = _preview(item.get("body"))
            if item.get("prompt_id"):
                if kind == "memory" and not self._memory_allowed():
                    return None
                return self._send(kind, title, body, thread_id="inbox", extra={"inbox_id": item["id"]},
                                  filter=lambda s: s["inbox"],
                                  private_title=PROMPT_PRIVATE_TITLES.get(kind, INBOX_PRIVATE_TITLE))
            is_job = kind == "cron" and bool(job)
            failed = is_job and is_job_failure(item)
            now = self._clock()
            self._recent = {k: t for k, t in self._recent.items() if now - t < SUPPRESS_S}
            key = (kind, title, job, failed)  # a failure right after a completion is not a repeat
            if key in self._recent:
                return None
            self._recent[key] = now
            if is_job:
                title = f"{JOB_FAILED if failed else JOB_DONE} · {title}"
                # The app opens the result item (inbox_id) and falls back to the job (job_id).
                return self._send("job", title, body, thread_id=f"job:{job}",
                                  extra={"inbox_id": item["id"], "job_id": job},
                                  filter=lambda s: s["jobs"] == "all" or (failed and s["jobs"] == "failures"),
                                  private_title=title)
            return self._send(kind, title, body, thread_id="inbox", extra={"inbox_id": item["id"]},
                              filter=lambda s: s["inbox"], private_title=INBOX_PRIVATE_TITLE)
        except Exception as exc:
            logger.warning("hermes-app: inbox push skipped (%s)", type(exc).__name__)
            return None

    def room_event(self, title: str, body: str, *, room_id: str, card_id: str,
                   claim: Callable[[str], bool]) -> Optional[asyncio.Task]:
        """Something in a hosted room (the relay decides what and when); follows the device's reply setting."""
        try:
            return self._send("room", title or DEFAULT_TITLE, _preview(body), thread_id=f"room:{room_id}",
                              extra={"room_id": room_id, "card_id": card_id}, filter=lambda s: s["replies"],
                              claim=claim)
        except Exception as exc:
            logger.warning("hermes-app: room push skipped (%s)", type(exc).__name__)
            return None

    def _memory_allowed(self) -> bool:
        now = self._clock()
        start, count = self._memory_window
        if now - start >= MEMORY_WINDOW_S:
            start, count = now, 0
        self._memory_window = (start, count + 1)
        return count < MEMORY_BURST

    def _send(self, kind: str, title: str, body: Optional[str], **kwargs) -> Optional[asyncio.Task]:
        service = self._service()
        if not service.enabled:
            return None
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            logger.debug("hermes-app: push skipped outside the event loop")
            return None
        task = loop.create_task(service.send(kind, title, body, **kwargs))
        self._tasks.add(task)  # keep a reference until it finishes
        task.add_done_callback(self._tasks.discard)
        return task
