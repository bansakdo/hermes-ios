"""Hermes platform adapter for the hermes-app iOS client: store-backed send/edit plus an event hub."""
import asyncio
import contextvars
import functools
import json
import logging
import os
import re
import sys
import time
import uuid
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any, Optional

from agent import display as _display
from agent.i18n import t
from agent.redact import redact_sensitive_text
from gateway.config import Platform, PlatformConfig
from gateway.platforms._shared import get_scoped_secret
from gateway.platforms.base import BasePlatformAdapter, ExecApprovalPrompt, SendResult
from gateway.platforms.event import MessageEvent, MessageType
from gateway.session_context import get_session_env
from gateway.session_identity import replace_source

from . import handoff
from .hub import Hub
from .incident import INCIDENT_JOB, specific_title
from .jobs import CronBackend
from . import memory
from .group_runner import LANE_SEP, GroupRunner
from . import group_tools
from .group_tools import GroupTools
from .memory_inbox import MemoryInbox
from .models import ModelCatalog
from . import profile_routes
from .profiles import NO_TOOLS, ProfilesService, app_turn_toolsets
from .push import ApnsConfig, Notifier, PushService
from . import secret
from .room_gateway import HostGateway, RoomGateway
from .room_relay import PROFILES_ENV, RoomRelay, profile_list
from .room_store import RoomStore
from .router import (LLM, ROUTER_DEFAULTS, ROUTER_TASK, SUMMARY_EVERY, ProfileDecision, ProfileRouter, RouteDecision,
                     TopicRouter, aux_complete, main_complete, summarize_dialogue)
from .server import build_app, core_auto_titles, start_server
from .store import (DISPATCH_DELIVERED, DISPATCH_FAILED, DISPATCH_QUEUED, STATUS_INTERRUPTED, STOPPED_TEXT, Store,
                    _now, public_prompt)

# Invisible-separator-wrapped marker (U+2063 INVISIBLE SEPARATOR) that format_tool_preview embeds in
# tool-progress lines; it is stripped before storing.
TOOL_MARK = "⁣TOOL⁣"

DEFAULT_DB_PATH = Path("~/.hermes/data/hermes-app/app.db")
OWNER = "owner"
DEFAULT_PORT = 8643
VOICE_INSTRUCTION = "(음성 통화 중: 말로 읽기 좋게 짧게, 표·코드·링크 없이 답해 주세요)"
CALL_START_TEXT = "음성 통화 시작"


def call_end_text(duration_s: int | None) -> str:
    """The end-of-call marker: ``N분 N초`` (``N초`` under a minute); a plain ``종료`` when the client sent no length."""
    if duration_s is None:
        return "음성 통화 종료"
    minutes, seconds = divmod(duration_s, 60)
    return f"음성 통화 · {minutes}분 {seconds}초" if minutes else f"음성 통화 · {seconds}초"


HANDOFF_FAILED_TEXT = "Hermes 전달 실패 · 재전송 필요"
# A conversation's profile is no longer served by the host (parked, standalone, deleted or renamed): the message is
# failed with this reason instead of being handed to core, which would run it under a fallback home.
PROFILE_UNAVAILABLE = "profile_unavailable"
PROFILE_UNAVAILABLE_TEXT = "프로필 사용 불가 · 전달 안 됨"
SERVED_PROFILES_TTL = 5.0  # seconds a read of the served-profile set is reused
MEMORY_SYNC_S = 60.0  # seconds between syncs of pending memory records into inbox cards
# Core's one-time "no home channel" onboarding notice (gateway/run_turn_prepare.py ``_hmwa_first_contact_notes``,
# locales ``gateway.notify.no_home_channel``) reaches a pinned conversation on its first turn: the profile's own .env
# has no HERMES_APP_HOME_CHANNEL. It is about cron delivery, which the app does not offer per profile (D5).
_HOME_NOTICE_KEY = "gateway.notify.no_home_channel"
_HOME_NOTICE_MARK = "📬"
STOP_COMMAND = "/stop"
_STOPPED_WHILE_HELD = object()  # _carry_block: a stop came while the first message waited for its summary
MODEL_COMMAND = "/model"
REASONING_COMMAND = "/reasoning"
# Marks a command event the plugin issued itself (/stop, /model, /reasoning): an attribute on that event object,
# like core's ``_gateway_accepted``.
_OWN_COMMAND_ATTR = "_hermes_app_command"
# True while core handles one of the plugin's own command events: whatever it answers (EphemeralReply or plain
# text such as "no active task" or the /model confirmation) is dropped. Set per event by the two core paths that
# send a handler reply, so a task spawned meanwhile (e.g. core's drain of a follow-up) resets it for its own event
# instead of inheriting it.
_REPLYING_TO_OWN_COMMAND: contextvars.ContextVar[Optional[MessageEvent]] = contextvars.ContextVar(
    "hermes_app_replying_to_own_command", default=None)  # the plugin's own command event being answered
_SETTINGS_RETRIES = 3  # attempts to build the /model + /reasoning commands before the change is given up
_OWN_FAILURE_MARKS = ("❌", "⚠")  # core decorates failed /model and /reasoning replies (slash_commands_model.py)


# -- structured tool calls (pre/post_tool_call hooks) --------------------------

TOOL_ARGS_MAX = 2048
TOOL_RESULT_MAX = 4096
TOOL_DIFF_MAX = 32 * 1024
TOOL_ERROR_MAX = 1024
TOOL_SUMMARY_MAX = 80
_TOOL_RAW_CAP = 4  # redact at most this many times the stored size: a huge result must not stall the hook thread
REASONING_MAX = 20 * 1024
# Raw thinking kept per turn: a little over what is stored, so a secret cut at the raw end is still past the stored
# cut after redaction. Each flush redacts the whole buffer on the loop thread, so it must stay this small.
_REASONING_RAW_MAX = REASONING_MAX + 1024
REASONING_FLUSH_S = 0.25  # reasoning deltas reach the app at most this often
_TOOL_ROWS_MAX = 1000  # remembered call_id -> row pairings (a call whose post hook never came would otherwise leak)
_SUMMARY_KEYS = ("command", "path", "file_path", "query", "url", "pattern", "name", "action", "prompt", "text")
_UNIFIED_DIFF = re.compile(r"(?m)^(?:diff --git [^\n]*\n)?(?:index [^\n]*\n)?--- [^\n]*\n\+\+\+ ([^\n]*)\n@@ ")


def _redact(text: str) -> str:
    return redact_sensitive_text(text, force=True, redact_url_credentials=True)


def _clip(text: str, limit: int) -> tuple[str, bool]:
    """Redact first, then cut (a cut could otherwise leave an unrecognisable half secret); (text, was_cut)."""
    text = _redact(text[: limit * _TOOL_RAW_CAP])
    return (text[:limit], True) if len(text) > limit else (text, False)


def _json_text(value: Any) -> str:
    if isinstance(value, str):
        return value
    try:
        return json.dumps(value, ensure_ascii=False, default=str)
    except (TypeError, ValueError):
        return str(value)


def _tool_summary(name: str, args: Any) -> str:
    """``<name> <main argument>`` on one line, at most 80 characters, redacted."""
    detail = ""
    if isinstance(args, dict):
        for key in _SUMMARY_KEYS:
            if isinstance(args.get(key), str) and args[key].strip():
                detail = args[key]
                break
        else:
            detail = next((v for v in args.values() if isinstance(v, str) and v.strip()), "")
    line = " ".join(f"{name} {_redact(detail[:400])}".split())
    return line if len(line) <= TOOL_SUMMARY_MAX else line[: TOOL_SUMMARY_MAX - 1] + "…"


def _find_diff(args: Any, result: Any) -> tuple[str | None, str | None, Any]:
    """(diff text, file path, result without its diff). ``patch`` returns ``{"diff": ...}``; any other result
    (e.g. terminal ``git diff``) counts when it contains unified-diff headers, and the diff part is cut out of
    the returned result (what precedes it stays)."""
    parsed = result
    if isinstance(result, str):
        try:
            parsed = json.loads(result)
        except ValueError:
            parsed = result
    path = args.get("path") if isinstance(args, dict) and isinstance(args.get("path"), str) else None
    if isinstance(parsed, dict):
        if isinstance(parsed.get("resolved_path"), str):
            path = parsed["resolved_path"]
        elif isinstance(parsed.get("files_modified"), list) and len(parsed["files_modified"]) == 1:
            path = str(parsed["files_modified"][0])
        diff = parsed.get("diff")
        if isinstance(diff, str) and diff.strip():
            return diff, path, {k: v for k, v in parsed.items() if k != "diff"}
        texts = [(k, v) for k, v in parsed.items() if k in ("output", "stdout") and isinstance(v, str)]
    else:
        texts = [(None, parsed)] if isinstance(parsed, str) else []
    for key, text in texts:
        match = _UNIFIED_DIFF.search(text)
        if match:
            header = match.group(1).strip().split("\t")[0]
            end = match.start() + _diff_length(text[match.start():])
            # The diff is stored once, in its own field; output before and after it stays in the result.
            outside = text[:match.start()] + text[end:]
            rest = {**parsed, key: outside} if key else outside
            return text[match.start():end], path or (header[2:] if header[:2] in ("a/", "b/") else header), rest
    return None, path, parsed


_DIFF_HEADER_PREFIXES = ("diff ", "index ", "--- ", "+++ ", "new file mode", "deleted file mode", "old mode",
                         "new mode", "similarity index", "rename from", "rename to", "Binary files", "\\")
_HUNK_COUNTS = re.compile(r"^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@")


def _diff_length(text: str) -> int:
    """Length of the unified diff at the start of ``text``: it ends after the last hunk's counted lines, so output
    printed after the diff (e.g. by the next shell command) is not taken for context lines."""
    pos = 0
    remaining: tuple[int, int] | None = None  # (old, new) lines left in the open hunk; None = counts unknown
    in_hunk = False
    for line in text.splitlines(keepends=True):
        body = line.rstrip("\r\n")
        if remaining is not None and (remaining[0] > 0 or remaining[1] > 0):
            old, new = remaining
            if body.startswith("+"):
                new -= 1
            elif body.startswith("-"):
                old -= 1
            elif not body.startswith("\\"):  # "\ No newline at end of file" consumes nothing
                old, new = old - 1, new - 1
            remaining = (max(old, 0), max(new, 0))
        elif body.startswith("@@"):
            match = _HUNK_COUNTS.match(body)
            remaining = (int(match.group(1) or 1), int(match.group(2) or 1)) if match else None
            in_hunk = True
        elif body.startswith(_DIFF_HEADER_PREFIXES):
            in_hunk = in_hunk and body.startswith("\\")
            remaining = None if not in_hunk else remaining
        elif in_hunk and remaining is None and body[:1] in ("+", "-", " "):
            pass  # a hunk whose counts could not be read: take its body lines as they come
        else:
            break
        pos += len(line)
    return pos


def _tool_record(name: str, args: Any, call_id: str, *, result: Any = None, status: str = "running",
                 duration_ms: Any = None, error: Any = None) -> dict:
    """The ``tool`` field of a message: everything redacted and size-capped."""
    args_text, _ = _clip(_json_text(args if args is not None else {}), TOOL_ARGS_MAX)
    diff = path = None
    result_text = None
    diff_truncated = result_truncated = False
    if status != "running":
        raw_diff, path, rest = _find_diff(args, result) if result is not None else (None, None, result)
        if raw_diff is not None:
            diff, diff_truncated = _clip(raw_diff, TOOL_DIFF_MAX)
        if rest is not None and rest != "":
            result_text, result_truncated = _clip(_json_text(rest), TOOL_RESULT_MAX)
    elif isinstance(args, dict) and isinstance(args.get("path"), str):
        path = args["path"]
    if path is not None:
        path = _redact(path[:1024])
    return {
        "call_id": call_id, "name": name, "summary": _tool_summary(name, args), "args": args_text,
        "status": status, "duration_ms": duration_ms if isinstance(duration_ms, int) else None,
        "result": result_text, "error": _clip(str(error), TOOL_ERROR_MAX)[0] if error else None,
        "path": path, "diff": diff, "diff_truncated": diff_truncated,
        "result_truncated": result_truncated,
    }


@functools.lru_cache(maxsize=1)
def _core_failure_prefixes() -> tuple[str, ...]:
    """Locale-proof start-of-reply markers of core's /model and /reasoning failures: the text before the first
    placeholder of ``gateway.model.error_prefix`` / ``err_switch_failed`` / ``err_skew`` (the stale-code refusal,
    slash_commands_model.py _model_switch_skew_guard) / ``gateway.reasoning.unknown_arg``."""
    marks = list(_OWN_FAILURE_MARKS)
    placeholders = {"error": "\0", "model": "\0", "arg": "\0", "current": "\0", "boot_rev": "\0", "disk_rev": "\0"}
    for key in ("gateway.model.error_prefix", "gateway.model.err_switch_failed", "gateway.model.err_skew",
                "gateway.reasoning.unknown_arg"):
        try:
            head = t(key, **placeholders).split("\0")[0].strip()
        except Exception:
            continue
        if head:
            marks.append(head)
    return tuple(marks)


def _is_core_failure(text: str) -> bool:
    return text.lstrip().startswith(_core_failure_prefixes())


def _starts_new_session(event: MessageEvent) -> bool:
    """The hand-off is core's ``/new`` (or its alias ``/reset``): it opens a fresh session for the chat."""
    name = event.get_command()
    if not name:
        return False
    try:
        from hermes_cli.commands import resolve_command
        command = resolve_command(name)
    except Exception:
        return name in ("new", "reset")
    return command is not None and command.name == "new"


_CORE_FLAG_DASHES = "-\u2012\u2013\u2014\u2015"  # core turns a leading Unicode dash into "--" (model_switch.py)


def _command_token(value: str) -> str:
    """A model id / provider slug as one ``/model`` argument. Core's flag parser splits on whitespace and never
    unquotes (hermes_cli/model_switch.py parse_model_flags_detailed), so quoting cannot protect a value: one with
    whitespace or a leading dash could smuggle a flag such as ``--global`` and is refused instead."""
    if not isinstance(value, str) or not value or any(c.isspace() for c in value) or value[0] in _CORE_FLAG_DASHES:
        raise _UnsafeCommandArgument("model argument not passable to core")
    return value


class _UnsafeCommandArgument(ValueError):
    """A stored model value that cannot be passed to core's /model safely (never retried)."""
# Files core decides to describe as text by MIME (gateway/run_inbound.py _prepend_inbound_document_notes: text/*
# gets "read the cached file", anything else "binary format such as PDF"): these text formats go as text/plain.
_TEXT_DISPATCH_MIME = {"application/json": "text/plain", "application/yaml": "text/plain",
                       "application/xml": "text/plain"}
_STATUS_IDS_MAX = 256
# Core's background memory/skill review reports through the turn's status lane once the turn is over
# (locales: display.review.summary_callback, "💾 <localized title>: <summary>"). Only that report starts with it.
_BG_REVIEW_MARK = "💾"
# Home channel for proactive deliveries (HERMES_APP_HOME_CHANNEL=inbox): stored in the inbox, not a conversation.
INBOX_CHAT = "inbox"
# Report context put in front of the first question of an inbox follow-up conversation (once).
FOLLOWUP_PREFIX = "다음은 편지함에 온 보고서야. 이걸 바탕으로 질문에 답해줘.\n\n<report>\n{body}\n</report>\n\n{text}"
_CRON_HEADER = "Cronjob Response: "  # cron/scheduler_delivery.py wraps each delivery with this line
_INBOX_TITLE_LEN = 60
_MD_HEADING_PREFIX = re.compile(r"^#+\s+")
# Hermes appends t("gateway.clarify.skip_hint") on its own line to every clarify question sent to a messaging
# adapter (gateway/run_turn_runner.py:524). These are the locales/*.yaml `gateway.clarify.skip_hint` strings
# (en.yaml:664 and the 16 other locale files); the reply they ask for is SKIP_WORD, recognised
# case-insensitively at tools/clarify_gateway.py:183 (SKIP_WORD defined at :44).
_SKIP_HINTS = frozenset({
    'Reply "skip" to skip this question.',
    'Antwoord "skip" om hierdie vraag oor te slaan.',
    'Responde "skip" para omitir esta pregunta.',
    'Antworte mit „skip“, um diese Frage zu überspringen.',
    'رُدّ بـ "skip" لتخطي هذا السؤال.',
    'Répondez « skip » pour passer cette question.',
    'Freagair "skip" chun an cheist seo a scipeáil.',
    'Válaszolj „skip” szóval a kérdés kihagyásához.',
    'Rispondi "skip" per saltare questa domanda.',
    'この質問をスキップするには「skip」と返信してください。',
    '이 질문을 건너뛰려면 "skip"이라고 답장하세요.',
    'Responda "skip" para pular esta pergunta.',
    'Ответьте «skip», чтобы пропустить этот вопрос.',
    'Відповідайте «skip», щоб пропустити це питання.',
    'Bu soruyu atlamak için "skip" yazın.',
    '回复“skip”即可跳过此问题。',
    '回覆「skip」即可略過此問題。',
})
_SKIP_WORD = "skip"
# Hermes suffixes the first of several choices with this label (tools/clarify_tool.py:14, :19-25) and ignores it
# when matching a typed answer (tools/clarify_gateway.py:126-133), so the app may answer with the clean text.
_RECOMMENDED_SUFFIX = re.compile(r"\s*\(Recommended\)\s*$", re.IGNORECASE)

logger = logging.getLogger(__name__)


_DEDUP_SUFFIX = re.compile(r" \(×\d+\)$")  # Hermes' repeat counter on a progress line
_PENDING_LINE = re.compile(r"^(\S+) (\S+)\.\.\.$")


def _is_template_progress_line(line: str) -> bool:
    """A progress line Hermes renders without a preview (so without TOOL_MARK): exactly its
    ``gateway.progress.tool_pending`` template, or a preview-dropping verb line (``📚 Listing skills``)."""
    line = _DEDUP_SUFFIX.sub("", line)
    m = _PENDING_LINE.match(line)
    if m and line == t("gateway.progress.tool_pending",
                       emoji=_display.get_tool_emoji(m.group(2), default="⚙️"), tool=m.group(2)):
        return True
    for tool in getattr(_display, "_TOOL_VERBS_NO_PREVIEW", ()):
        verb = _display.get_tool_verb(tool)
        if verb and line == f"{_display.get_tool_emoji(tool, default='⚙️')} {verb}":
            return True
    return False


def _is_tool_progress(content: str) -> bool:
    """Hermes' tool-progress bubble: any marked line, or only preview-less template lines."""
    if TOOL_MARK in content:
        return True
    lines = [line for line in content.split("\n") if line.strip()]
    return bool(lines) and all(_is_template_progress_line(line) for line in lines)


def _split_inbox_content(content: str) -> tuple[str, str]:
    """(title, body) of a home-channel delivery. The first ``Cronjob Response: <job>`` line (with the
    following ``(job_id: …)`` / dashed rule) becomes the title and is dropped from the body; lines before
    it (e.g. a provider-fallback banner) move to the end of the body. Without a header the title is the
    start of the first non-empty line (stripped) and the body is everything."""
    lines = content.split("\n")
    idx = next((i for i, line in enumerate(lines) if line.startswith(_CRON_HEADER)), None)
    if idx is None:
        first = next((line.strip() for line in lines if line.strip()), "")
        first = _MD_HEADING_PREFIX.sub("", first) or first
        return first[:_INBOX_TITLE_LEN], content
    title, rest = lines[idx][len(_CRON_HEADER):].strip(), lines[idx + 1:]
    if rest and rest[0].startswith("(job_id:"):
        rest = rest[1:]
    if rest and rest[0].strip() and not rest[0].strip("-"):
        rest = rest[1:]
    while rest and not rest[0].strip():
        rest = rest[1:]
    body = "\n".join(rest)
    before = "\n".join(lines[:idx]).strip()
    if before:
        body = f"{body}\n\n{before}" if body else before
    return title, body


def _job_name(job_id: Any) -> str | None:
    """Name of a Hermes cron job (imported lazily); None when unknown or unavailable."""
    if not job_id:
        return None
    try:
        from cron.jobs import get_job
        name = (get_job(str(job_id)) or {}).get("name")
    except Exception:
        return None
    return str(name) if name else None


def _strip_skip_hint(question: str) -> tuple[str, bool]:
    """(question without Hermes' trailing skip-hint line, whether the hint was there)."""
    head, sep, last = question.rstrip().rpartition("\n")
    if sep and last.strip() in _SKIP_HINTS:
        return head.rstrip(), True
    return question, False


def _choice_text(choice: Any) -> str:
    """A clarify choice as button text: strings as-is, dicts by label/text/value."""
    if isinstance(choice, dict):
        for key in ("label", "text", "value"):
            if choice.get(key):
                return str(choice[key])
    return str(choice)


def _resolve_approval(session_key: str, choice: str) -> int:
    """Hermes' approval resolver (imported lazily): number of pending approvals resolved, 0 if none/expired."""
    from tools.approval import resolve_gateway_approval
    return resolve_gateway_approval(session_key, choice)


def _resolve_clarify(clarify_id: str, text: str) -> bool:
    """Hermes' clarify resolver (imported lazily): False if the question already ended."""
    from tools.clarify_gateway import resolve_gateway_clarify
    return resolve_gateway_clarify(clarify_id, text)


async def _resolve_slash_confirm(session_key: str, confirm_id: str, choice: str) -> Optional[str]:
    """Core's slash-confirm resolver (imported lazily, tools/slash_confirm.py ``resolve``): runs the pending
    handler with "once"/"always"/"cancel" and returns its reply text, None if it was stale or superseded."""
    from tools.slash_confirm import resolve
    return await resolve(session_key, confirm_id, choice)


def _clarify_cancelled() -> str:
    """Hermes' clarify answer meaning "cancelled" (imported lazily), as the gateway sends it when it releases a
    clarify the user will not answer."""
    from tools.clarify_gateway import CANCELLED
    return CANCELLED


_APPROVAL_DENY = "deny"  # the deny choice Hermes offers on every approval (gateway/platforms/base.py)


def _is_home_channel_notice(content: str) -> bool:
    """Core's no-home-channel notice for this platform, compared with what core renders: the platform name
    title-cased and the plain ``/sethome`` command, in the active language (``send`` runs in the scope core rendered
    it in) or English (core's fallback)."""
    text = content.strip()
    if not text.startswith(_HOME_NOTICE_MARK):
        return False
    fields = {"platform": "hermes-app".title(), "sethome_cmd": "/sethome"}
    return text in {t(_HOME_NOTICE_KEY, **fields).strip(), t(_HOME_NOTICE_KEY, lang="en", **fields).strip()}


def _served_profile_names() -> frozenset[str]:
    """Profiles the host gateway serves (``default`` plus live named profiles that are not parked, standalone or
    deleted); a directory read, so callers run it off the loop."""
    from hermes_cli.profiles import profiles_to_serve
    return frozenset(name for name, _home in profiles_to_serve(multiplex=True))


def _profile_home(profile: str | None) -> Path:
    """A profile's Hermes home (the default home for None); its state.db holds the profile's sessions."""
    from hermes_cli.profiles import get_profile_dir
    return get_profile_dir(profile or "default")


def _streaming_cursor() -> str:
    """The cursor Hermes appends to in-progress stream edits (``streaming.cursor``); the app draws its own."""
    from gateway.config import DEFAULT_STREAMING_CURSOR, StreamingConfig
    try:
        from gateway.config_loader import read_yaml_layers
        from hermes_cli.config import get_hermes_home
        section = read_yaml_layers(get_hermes_home()).get("streaming") or {}
        return StreamingConfig.from_dict(section).cursor if isinstance(section, dict) else DEFAULT_STREAMING_CURSOR
    except Exception:
        return DEFAULT_STREAMING_CURSOR


class HermesAppAdapter(BasePlatformAdapter):
    # Rows carry a streaming/final status, so the gateway must route the finalize=True edit even
    # when the text is unchanged (stream_consumer_transport._edit_existing skips it otherwise).
    REQUIRES_EDIT_FINALIZE = True

    def __init__(self, config: PlatformConfig, *, store: Store | None = None, hub: Hub | None = None,
                 router: TopicRouter | None = None, llm: LLM | None = None, jobs: CronBackend | None = None,
                 catalog: ModelCatalog | None = None, profiles: ProfilesService | None = None,
                 profile_router: ProfileRouter | None = None, push: PushService | None = None):
        super().__init__(config=config, platform=Platform("hermes-app"))
        self.store = store if store is not None else Store(DEFAULT_DB_PATH.expanduser())
        self.hub = hub if hub is not None else Hub()
        self._llm: LLM = llm if llm is not None else aux_complete  # summaries (and an injected router model)
        if router is None:
            # The default profile's main model first, the router task's free models as the fallback.
            router = TopicRouter(self._llm) if llm is not None else TopicRouter(main_complete, fallback=aux_complete)
        self.router = router
        # Profile auto-route reads profile descriptions: the default profile's main model, never the router task's.
        self.profile_router = profile_router if profile_router is not None else ProfileRouter(main_complete)
        self.jobs: CronBackend = jobs if jobs is not None else CronBackend()
        self.catalog: ModelCatalog = catalog if catalog is not None else ModelCatalog()
        # Profiles API backend; also the source of a pinned conversation's model catalog (shared with build_app).
        self.profiles: ProfilesService = profiles if profiles is not None else ProfilesService()
        self._summary_tasks: dict[str, asyncio.Task] = {}
        # After a turn, core writes its summary title in the background: the watch per chat that stores it and tells
        # the app (the stored title is the one last told).
        self._title_tasks: dict[str, asyncio.Task] = {}
        # A finished turn's reply push held by that watch until the summary title is in (see _hold_reply_push).
        self._held_pushes: dict[str, dict] = {}
        # Profile hand-off: the summary model (the default profile's main model; swappable in tests), its time limit,
        # and the running summary per new conversation.
        self.handoff_llm = handoff.summary_complete
        self.handoff_summary_timeout = handoff.SUMMARY_TIMEOUT
        self._handoff_tasks: dict[str, asyncio.Task] = {}
        # A first message held for its summary, per chat: (set by a stop, the held message's id).
        self._held_for_summary: dict[str, tuple[asyncio.Event, str]] = {}
        self._runner = None
        self._cursor = _streaming_cursor()
        # send_or_update_status(): {(chat_id, status_key) -> platform_message_id} so repeat calls edit in place.
        self._status_message_ids: dict[tuple[str, str], str] = {}
        # Hermes resolvers, swappable in tests: (session_key, choice) -> count and (clarify_id, text) -> bool.
        self.resolve_approval = _resolve_approval
        self.resolve_clarify = _resolve_clarify
        self._answering: set[str] = set()  # prompt ids whose resolver call is in flight
        # Pending Hermes memory writes of every profile as inbox approval cards (prompt kind "memory").
        self.memory_inbox = MemoryInbox(self.store, self.hub)
        self._memory_sync_task: asyncio.Task | None = None
        # Queue of messages sent while a reply runs: one drain task per chat, woken by the turn-finished hook.
        self._drain_tasks: dict[str, asyncio.Task] = {}
        self._queue_wake: dict[str, asyncio.Event] = {}
        self._disconnected = False  # set by disconnect(): no drain task may start afterwards
        # Hand-offs decided but not yet through handle_message, per chat: the turn is not visible to core yet, so
        # a message arriving meanwhile must queue instead of racing it into core (busy_input_mode).
        self._dispatching: dict[str, int] = {}
        # Per-chat settings (/model, /reasoning) decided but not yet handed to core: {chat_id -> {"model": bool,
        # "reasoning": bool, "before": queued message ids that were sent before the change and so go first}}.
        self._settings_pending: dict[str, dict] = {}
        # Chats whose stored settings were already handed to core since this plugin started (core keeps its own
        # session overrides; after a plugin restart the first dispatch re-applies the stored ones).
        self._settings_synced: set[str] = set()
        # Core session id each chat had when its stored settings were last checked: core keeps /model --session and
        # /reasoning only for one conversation, so a new core session (/new or /reset, /resume, a suspended or
        # compression-exhausted route) starts on the profile default and the stored settings must go in again.
        self._settings_session: dict[str, str] = {}
        self._settings_session_unread: set[str] = set()  # chats whose session id read failed (warned once)
        # Chats whose /model + /reasoning commands are being handed to core right now: messages queue behind them.
        self._settings_inflight: set[str] = set()
        # Failure text of core's reply to the plugin's own /model or /reasoning, per chat (until checked).
        self._command_failures: dict[str, str] = {}
        self._confirm_tasks: dict[str, asyncio.Task] = {}
        # Structured tool cards: hooks run in core's threads, so storage/publishing is handed to this loop.
        self._loop: asyncio.AbstractEventLoop | None = None
        self._tool_rows: dict[str, str] = {}  # tool_call_id -> message id of its running card (loop thread only)
        # Thinking captured from on_stream_delta, per chat (loop thread only); see _reasoning_delta.
        self._reasoning: dict[str, dict] = {}
        self._turn_since: dict[str, str] = {}  # chat -> when its latest hand-off began (reply rows are newer)
        # Chats whose turn core is processing (on_processing_start -> on_processing_complete, for every turn:
        # the plugin's hand-offs and turns core starts itself, e.g. auto-resume, wakes, its own follow-up drain;
        # loop thread only). Tool hooks outside it come from core's background memory/skill review, which
        # inherits the chat's session context after the answer is done.
        self._turn_open: set[str] = set()
        self._reasoning_flush_s = REASONING_FLUSH_S
        self.resolve_slash_confirm = _resolve_slash_confirm  # swappable in tests
        self.load_served_profiles = self._read_served_profiles  # swappable in tests
        self._served_cache: tuple[float, frozenset[str]] | None = None  # (monotonic time read, names)
        # Group chats: requests, wake-ups and lane output. Lane rows never reach the app: the hub's screen copies
        # them into their group instead.
        self.group_runner = GroupRunner(self)
        self.hub.screen = self.group_runner.screen
        self.group_tools = GroupTools(self)  # facilitator tools, plan cards, the pre-approval write block
        # APNs pushes: off until connect() reads the key settings (an injected service is kept as is).
        self._push_injected = push is not None
        self.push: PushService = push if push is not None else PushService(None, self.store)
        # What becomes a push: replies only while the app is away (no event socket), inbox items always.
        self.notifier = Notifier(lambda: self.push, self.hub.has_subscribers)
        self.memory_inbox.on_created = self.notifier.inbox_created
        # Hosted rooms: the relay to Hermes' own gateway. It connects in the background from connect() on.
        # Only the profiles in HERMES_APP_ROOM_PROFILES (read at connect) may be put into one from the app.
        self.room_profiles: list[str] = []
        self.rooms = RoomRelay(RoomStore(self.store), RoomGateway, self.hub.publish, host_gateway=HostGateway,
                               allowed=lambda: self.room_profiles,
                               notify=self.notifier.room_event, profile_names=self._profile_display_names,
                               excluded=lambda: self.secret_profile)
        self._turn_started_at: dict[str, str] = {}  # chat -> when core began its current turn (loop thread only)
        # Secret conversations: the profile they are pinned to (HERMES_APP_SECRET_PROFILE, read at connect), their ids
        # (read by the log filter and the tool hook from core's threads, so a plain set), the hourly sweep, and the
        # core delete calls (swappable in tests: no test reaches a real core store).
        self.secret_profile = secret.DEFAULT_PROFILE
        self._secret_chats: set[str] = set(self.store.secret_chat_ids())
        self._secret_log_filter = secret.SecretLogFilter(self.is_secret_chat)
        self._secret_sweep_task: asyncio.Task | None = None
        self.find_core_sessions = secret.find_core_sessions
        self.delete_core_sessions = secret.delete_core_sessions
        self.core_cache_dirs = secret.core_cache_dirs
        self.check_secret_profile = secret.unsafe_reasons  # (profile dir) -> reasons it is unsafe; [] = safe
        # Chats being deleted: nothing more is stored for them or handed to core (queue, settings, new messages).
        self._deleting: set[str] = set()
        self.delete_stop_wait_s = 15.0  # how long a delete waits for a stopped turn to end before deleting anyway

    # -- lifecycle ------------------------------------------------------------

    async def connect(self, *, is_reconnect: bool = False) -> bool:
        token = (get_scoped_secret("HERMES_APP_TOKEN", "") or "").strip()
        if not token:
            logger.warning("hermes-app: HERMES_APP_TOKEN is not set; not starting the server")
            return False
        if _other_copy_serving(self):
            # Core loads this plugin once per profile scope; only the default profile's copy serves the app.
            logger.warning("hermes-app: another copy of the plugin is already serving; not starting a second server")
            return False
        self._disconnected = False
        if self._runner is not None:  # already serving: a repeat connect must not sweep live rows or open cards
            self._loop = asyncio.get_running_loop()
            _activate(self)
            await self._sync_profile_routes()
            self._start_memory_sync()
            self._start_secret_sweep()
            self.rooms.start()
            return True
        raw_port = get_scoped_secret("HERMES_APP_PORT", "") or DEFAULT_PORT
        try:
            port = int(raw_port)
        except ValueError as exc:
            logger.error("hermes-app: invalid HERMES_APP_PORT %r (%s); not starting the server",
                         raw_port, type(exc).__name__)
            return False
        # Bind first: the restart sweeps below rewrite shared app.db rows, so an adapter that cannot own the port
        # (e.g. a second instance while the live one serves) must leave them alone. No request is handled
        # between the bind and the sweeps: they run synchronously right after start_server returns.
        try:
            self._runner = await start_server(build_app(self, token), "127.0.0.1", port)
        except OSError as exc:
            logger.error("hermes-app: could not listen on port %s (%s)", port, type(exc).__name__)
            return False
        try:
            self._startup_sweeps()
        except Exception as exc:
            # Release the port: a bound runner would make the next connect() take the "already serving" path and
            # skip the sweeps and the rest of the startup for good.
            logger.error("hermes-app: startup sweep failed (%s); not starting the server", type(exc).__name__)
            runner, self._runner = self._runner, None
            await runner.cleanup()
            return False
        self._loop = asyncio.get_running_loop()  # hooks run only once the server is up
        if not self._push_injected:
            config = ApnsConfig.from_env(lambda name: get_scoped_secret(name, ""))
            self.push = PushService(config, self.store)
            if config is None:
                logger.info("hermes-app: APNs is not configured; push notifications are off")
        self.secret_profile = secret.profile_name(get_scoped_secret(secret.PROFILE_ENV, ""))
        self.room_profiles = profile_list(get_scoped_secret(PROFILES_ENV, ""))
        _activate(self)
        await self._sync_profile_routes()
        self._mark_connected()
        self._start_memory_sync()
        self._start_secret_sweep()
        self.rooms.start()
        self.store.purge_orphan_attachments()  # uploads that never got sent
        for chat_id in self.store.chats_with_queued():  # queued before a restart: send once no turn is running
            self.kick_queue(chat_id)
        return True

    def _startup_sweeps(self) -> None:
        """Settle rows a restart cut off (synchronous: no request runs before it finishes)."""
        # A reply cut off by a restart never gets its finalize edit: settle it so the app stops showing it as live.
        for msg in self.store.finalize_streaming():
            self.hub.publish({"type": "message.updated", "data": msg})
        for msg in self.store.settle_running_tools():  # a tool card whose end hook never came
            self.hub.publish({"type": "message.updated", "data": msg})
        # A hand-off still pending was cut off by the restart: offer "resend" instead of an endless spinner.
        for msg in self.store.fail_stuck_dispatches():
            self.hub.publish({"type": "message.updated", "data": msg})
        # Pending approvals/clarifies live in Hermes' memory and are gone after a restart: no edit will close their cards.
        for prompt in self.store.expire_open_prompts():
            self.hub.publish({"type": "prompt.resolved", "data": public_prompt(prompt)})
        # A hand-off summary cut off by the restart is not retried: the new chat carries the recent turns only.
        for chat_id in self.store.handoff_chats(handoff.STATE_SUMMARIZING):
            task = self._handoff_tasks.get(chat_id)
            if task is None or task.done():  # a summary still running in this process is left to finish
                self._finish_handoff(chat_id, None)
        self.group_runner.recover()  # a request cut off mid-run ends; one waiting for plan approval is kept

    async def _profile_display_names(self) -> dict[str, str]:
        rows = (await self.profiles.list())["profiles"]
        return {r["name"]: r["display_name"] for r in rows if r.get("display_name")}

    def _start_secret_sweep(self) -> None:
        """Attach the log filter and start the secret sweep once (a repeat connect keeps the running one)."""
        secret.attach_log_filter(self._secret_log_filter)
        if self._secret_sweep_task is None or self._secret_sweep_task.done():
            self._secret_sweep_task = asyncio.get_running_loop().create_task(self._secret_sweep_loop())

    async def _secret_sweep_loop(self) -> None:
        while True:  # at start, then every SWEEP_S
            try:
                secret.attach_log_filter(self._secret_log_filter)  # also onto log handlers added since
                await self.sweep_secrets()
            except asyncio.CancelledError:
                raise
            except Exception as exc:  # type only
                logger.warning("hermes-app: secret sweep failed (%s)", type(exc).__name__)
            await asyncio.sleep(secret.SWEEP_S)

    async def sweep_secrets(self, now: datetime | None = None) -> int:
        """Delete secret conversations idle for STALE_HOURS (one with a reply running is left for the next sweep),
        then retry core deletes that did not go through earlier. Returns how many conversations were deleted."""
        cutoff = (now or datetime.now().astimezone()) - timedelta(hours=secret.STALE_HOURS)
        deleted = 0
        for chat_id in self.store.secret_chat_ids(idle_before=cutoff):
            if self.chat_has_work(chat_id):
                continue
            if await self.purge_conversation(chat_id) is not None:
                deleted += 1
        await self._retry_core_purges(now)
        return deleted

    async def purge_all_secrets(self, chat_ids: list[str] | None = None) -> int:
        """Delete these secret conversations (default: every one; the app asks for this when it starts); returns how
        many were deleted. Ids that are not secret conversations are skipped."""
        deleted = 0
        secret_ids = set(self.store.secret_chat_ids())
        for chat_id in [c for c in (secret_ids if chat_ids is None else chat_ids) if c in secret_ids]:
            if await self.purge_conversation(chat_id) is not None:
                deleted += 1
        return deleted

    def is_secret_chat(self, chat_id: str) -> bool:
        return chat_id in self._secret_chats

    async def secret_profile_unsafe(self) -> list[str]:
        """Why the secret profile's settings would keep the conversation (see secret.unsafe_reasons); [] = safe."""
        def check() -> list[str]:
            return list(self.check_secret_profile(_profile_home(self.secret_profile)))
        try:
            return await asyncio.to_thread(check)
        except Exception as exc:
            logger.warning("hermes-app: secret profile check failed (%s)", type(exc).__name__)
            return ["unreadable"]

    def create_secret_conversation(self) -> dict:
        conv = self.store.create_conversation(profile=self.secret_profile, secret=True)
        self._secret_chats.add(conv["chat_id"])
        return conv

    def _start_memory_sync(self) -> None:
        """Start the periodic pending-memory sync once (a repeat connect keeps the running one)."""
        if self._memory_sync_task is None or self._memory_sync_task.done():
            self._memory_sync_task = asyncio.get_running_loop().create_task(self._memory_sync_loop())

    async def _memory_sync_loop(self) -> None:
        while True:
            await asyncio.sleep(MEMORY_SYNC_S)  # sleep first: also keeps tests that connect() off the real ~/.hermes
            if not memory.memory_supported():
                continue
            try:
                await self.memory_inbox.refresh()
            except Exception as exc:  # type only: messages can carry paths
                logger.warning("hermes-app: pending memory sync failed (%s)", type(exc).__name__)

    async def disconnect(self) -> None:
        self._disconnected = True
        _deactivate(self)
        config = self._route_config()
        if config is not None:  # a stopped adapter routes nothing
            profile_routes.sync_routes(config, {})
        self._loop = None
        self._tool_rows.clear()
        for state in self._reasoning.values():
            if state.get("timer") is not None:
                state["timer"].cancel()
        self._reasoning.clear()
        self._turn_since.clear()
        self._turn_open.clear()
        self._turn_started_at.clear()
        self.group_runner.reset()
        for task in list(self._summary_tasks.values()):
            task.cancel()
        self._summary_tasks.clear()
        for chat_id, held in list(self._held_pushes.items()):  # sent now with the title it has, not lost
            self._send_held_push(chat_id, held)
        self._held_pushes.clear()
        for task in list(self._title_tasks.values()):
            task.cancel()
        self._title_tasks.clear()
        for task in list(self._handoff_tasks.values()):  # its block stays "summarizing" until the next start
            task.cancel()
        self._handoff_tasks.clear()
        for task in list(self._drain_tasks.values()):
            task.cancel()
        self._drain_tasks.clear()
        self._settings_pending.clear()
        self._settings_inflight.clear()
        for task in list(self._confirm_tasks.values()):
            task.cancel()
        self._confirm_tasks.clear()
        if self._memory_sync_task is not None:
            self._memory_sync_task.cancel()
            self._memory_sync_task = None
        if self._secret_sweep_task is not None:
            self._secret_sweep_task.cancel()
            self._secret_sweep_task = None
        secret.detach_log_filter(self._secret_log_filter)
        await self.rooms.stop()
        if self._runner is not None:
            await self._runner.cleanup()
            self._runner = None
        self._mark_disconnected()

    # -- outbound (Hermes -> app) --------------------------------------------

    async def send(self, chat_id: str, content: str, reply_to: Optional[str] = None,
                   metadata: Optional[dict[str, Any]] = None) -> SendResult:
        md = metadata or {}
        if chat_id == INBOX_CHAT:
            return self._store_inbox(content, md)
        if _is_home_channel_notice(content) and self._pinned_profile(chat_id):
            logger.debug("hermes-app: dropped the no-home-channel notice in a profile conversation")
            return SendResult(success=True)
        if _is_tool_progress(content):
            role = "tool"
        elif md.get("_interim_send"):
            # Gateway marks every mid-turn status/advisory send (heartbeats, approvals, commentary).
            if content.startswith(_BG_REVIEW_MARK) and chat_id not in self._turn_open:
                # The background review's report, released after the answer: not part of the conversation.
                logger.debug("hermes-app: dropped background review status outside a turn")
                return SendResult(success=True)
            role = "system"
        else:
            role = "assistant"
        return self._store_outbound(chat_id, role, content, md)

    async def send_or_update_status(self, chat_id: str, status_key: str, content: str, *,
                                    metadata: Optional[dict[str, Any]] = None) -> SendResult:
        """Gateway status-callback lane (provider fallback, lifecycle, context pressure). Repeat calls with the same
        ``(chat_id, status_key)`` edit the earlier row instead of appending one (same pattern as the Telegram adapter)."""
        if chat_id == INBOX_CHAT:
            return self._store_inbox(content, metadata or {}, kind="notice")
        key = (str(chat_id), str(status_key))
        cached = self._status_message_ids.get(key)
        if cached is not None:
            result = await self.edit_message(chat_id, cached, content, finalize=True)
            if result.success:
                return result
            self._status_message_ids.pop(key, None)
        result = self._store_outbound(chat_id, "system", content, metadata or {})
        if result.success and result.message_id:
            if len(self._status_message_ids) >= _STATUS_IDS_MAX:
                for stale in list(self._status_message_ids)[: _STATUS_IDS_MAX // 2]:
                    self._status_message_ids.pop(stale, None)
            self._status_message_ids[key] = result.message_id
        return result

    async def emit_warning(self, chat_id: str, content: str, *, reply_to=None, metadata=None,
                           logical_platform=None) -> Optional[SendResult]:
        """Gateway diagnostics (e.g. stuck-agent warning); None when warnings are suppressed."""
        if not self.warning_notifications_enabled(logical_platform, chat_id=chat_id, metadata=metadata):
            return None
        if chat_id == INBOX_CHAT:
            return self._store_inbox(content, metadata or {}, kind="notice")
        return self._store_outbound(chat_id, "system", content, metadata or {})

    def log_tool_event(self, title: str, body: str) -> dict:
        """A "notice" inbox item for a tool-connection change (command MCP added or enabled). The action has
        succeeded already: a failing record is logged (type only) and returns {}."""
        try:
            item = self.store.add_inbox_item("notice", title, body)
            self.hub.publish({"type": "inbox.created", "data": item})
            self.notifier.inbox_created(item)
            return item
        except Exception as exc:
            logger.warning("hermes-app: tool event record failed (%s)", type(exc).__name__)
            return {}

    def _store_inbox(self, content: str, md: dict[str, Any], kind: str | None = None) -> SendResult:
        """Home-channel delivery (cron results, gateway notices): an inbox item, kept even with no app connected."""
        title, body = _split_inbox_content(content)
        if _CRON_HEADER not in content:
            # cron.wrap_response: false delivers the bare output, so the job record is the only source of the name.
            title = _job_name(md.get("job_id")) or title
        if kind is None:
            kind = "incident" if title == INCIDENT_JOB else "cron"
        if kind == "incident":
            title = specific_title(title, body)
        item = self.store.add_inbox_item(kind, title, body, source_job=md.get("job_id"))
        self.hub.publish({"type": "inbox.created", "data": item})
        self.notifier.inbox_created(item)
        return SendResult(success=True, message_id=item["id"])

    def _store_outbound(self, chat_id: str, role: str, content: str, md: dict[str, Any]) -> SendResult:
        if self.store.get_conversation(chat_id) is None:
            logger.info("hermes-app: dropped output for unknown or deleted chat")
            return SendResult(success=False, error="unknown chat")
        # The gateway stream consumer flags an in-progress first send with ``expect_edits``.
        streaming = bool(md.get("streaming") or md.get("expect_edits"))
        platform_message_id = f"m_{uuid.uuid4().hex}"
        msg = self.store.add_message(
            chat_id, role, self._clean(content, streaming),
            status="streaming" if streaming else "final",
            platform_message_id=platform_message_id,
        )
        if msg is None:
            return SendResult(success=False, error="unknown chat")
        if role == "assistant":
            msg = self._attach_reasoning(chat_id, msg) or msg  # thinking that came before this reply's first send
        self.hub.publish({"type": "message.created", "data": msg})
        if role == "assistant" and not streaming:
            self._maybe_summarize(chat_id)
        return SendResult(success=True, message_id=platform_message_id)

    async def edit_message(self, chat_id: str, message_id: str, content: str, *,
                           finalize: bool = False) -> SendResult:
        prompt = self.store.get_prompt_by_message_id(message_id)
        finalize = finalize or prompt is not None  # a card is never a live stream (the timeout edit omits finalize)
        msg = self.store.update_message_by_platform_id(
            message_id, self._clean(content, not finalize), "final" if finalize else "streaming")
        if msg is None:
            return SendResult(success=False, error="unknown message")
        if msg["status"] == STATUS_INTERRUPTED:  # a late edit from the cancelled turn must not undo the stop
            return SendResult(success=True, message_id=message_id)
        self.hub.publish({"type": "message.updated", "data": msg})
        if prompt is not None and prompt["kind"] == "approval":
            # Hermes edits an approval card only when it timed out (R3).
            self._close_prompt(prompt["id"], "expired")
        if finalize and msg["role"] == "assistant":
            self._maybe_summarize(msg["chat_id"])
        return SendResult(success=True, message_id=message_id)

    # -- structured tool calls (core pre/post_tool_call hooks) -----------------

    def _hook_chat(self) -> str | None:
        """The hermes-app chat the calling tool belongs to, from core's per-turn session context (ContextVars that
        the hook worker thread inherits); None for other platforms, CLI, cron or subagents without context."""
        if get_session_env("HERMES_SESSION_PLATFORM") != self.platform.value:
            return None
        return get_session_env("HERMES_SESSION_CHAT_ID") or None

    def _on_loop(self, fn, *args) -> None:
        loop = self._loop
        if loop is None or loop.is_closed():
            return
        def run() -> None:
            try:
                fn(*args)
            except Exception:
                logger.warning("hermes-app: tool call event failed", exc_info=True)
        loop.call_soon_threadsafe(run)

    def on_pre_tool_call(self, *, tool_name: str = "", args: Any = None, tool_call_id: Any = None, **_: Any) -> None:
        """Observer for ``pre_tool_call``: show a running card. Never raises, never blocks (returns None)."""
        try:
            chat_id = self._hook_chat()
            if chat_id is None or not tool_call_id:
                return None
            record = _tool_record(str(tool_name), args, str(tool_call_id))
            self._on_loop(self._tool_started, chat_id, record)
        except Exception:
            logger.warning("hermes-app: pre_tool_call hook failed", exc_info=True)
        return None

    def pre_tool_block(self, *, tool_name: str = "", args: Any = None, **_: Any) -> Optional[str]:
        """``pre_tool_call``'s veto: the block message for a write tool in a group lane waiting for plan approval
        (``GroupTools.pre_tool_block``), else None. Never raises. Fails closed like the check itself: when the
        lookup or the check raises, a write in a hermes-app lane-shaped chat is blocked (only a session context that
        cannot be read at all lets the call through, since the chat is then unknown)."""
        try:
            # No session context (None): not a hermes-app turn as far as core tells, so neither a secret chat nor a
            # lane; let it run (other platforms, CLI, cron). Secret turns always carry the context: core binds it for
            # every gateway turn and the hook thread inherits it.
            chat_id = self._hook_chat()
            if chat_id is not None and self.is_secret_chat(chat_id):
                return None if str(tool_name) in secret.TOOLS else secret.BLOCK_TEXT
            return None if chat_id is None else self.group_tools.pre_tool_block(chat_id, str(tool_name), args)
        except Exception as exc:
            logger.warning("hermes-app: pre-approval write check failed (%s)", type(exc).__name__)
        try:
            if get_session_env("HERMES_SESSION_PLATFORM") != self.platform.value:
                return None
            chat_id = get_session_env("HERMES_SESSION_CHAT_ID") or ""
            return group_tools.BLOCK_TEXT if LANE_SEP in chat_id and group_tools.is_write(str(tool_name), args) else None
        except Exception:
            return None

    def on_post_tool_call(self, *, tool_name: str = "", args: Any = None, result: Any = None, tool_call_id: Any = None,
                          duration_ms: Any = None, status: Any = None, error_message: Any = None,
                          **_: Any) -> None:
        """Observer for ``post_tool_call``: settle the card with status, duration, result (and diff)."""
        try:
            chat_id = self._hook_chat()
            if chat_id is None:
                return None
            failed = status in ("error", "blocked")  # "blocked": a pre_tool_call veto (ours or another hook's)
            record = _tool_record(str(tool_name), args, str(tool_call_id or f"t_{uuid.uuid4().hex}"), result=result,
                                  status="failed" if failed else "ok", duration_ms=duration_ms,
                                  error=(error_message or "failed") if failed else None)
            self._on_loop(self._tool_finished, chat_id, record)
        except Exception:
            logger.warning("hermes-app: post_tool_call hook failed", exc_info=True)
        return None

    def _tool_started(self, chat_id: str, record: dict) -> None:
        if chat_id not in self._turn_open:  # background review after the answer (see _turn_open)
            return
        msg = self.store.add_message(chat_id, "tool", record["summary"], tool=record)
        if msg is None:  # unknown or deleted chat
            return
        self._tool_rows[record["call_id"]] = msg["id"]
        while len(self._tool_rows) > _TOOL_ROWS_MAX:
            self._tool_rows.pop(next(iter(self._tool_rows)))
        self.hub.publish({"type": "message.created", "data": msg})

    def _tool_finished(self, chat_id: str, record: dict) -> None:
        row_id = self._tool_rows.pop(record["call_id"], None)
        msg = self.store.update_message_tool(row_id, record, record["summary"]) if row_id else None
        if msg is not None:  # this turn's card, even when its end hook lands just after the turn ended
            self.hub.publish({"type": "message.updated", "data": msg})
            return
        if chat_id not in self._turn_open:  # background review after the answer (see _turn_open)
            return
        msg = self.store.add_message(chat_id, "tool", record["summary"], tool=record)  # no (live) running card
        if msg is not None:
            self.hub.publish({"type": "message.created", "data": msg})

    def _settle_tools(self, chat_id: str) -> None:
        try:
            for msg in self.store.settle_running_tools(chat_id):
                self.hub.publish({"type": "message.updated", "data": msg})
        except Exception:
            logger.warning("hermes-app: settling tool cards failed", exc_info=True)

    # -- thinking (core on_stream_delta hook, kind="reasoning") -------------------

    def on_stream_delta(self, *, delta: Any = None, kind: Any = None, turn_id: Any = None, **_: Any) -> None:
        """Observer for ``on_stream_delta``: collect reasoning fragments (text fragments are the gateway's job).
        Runs in core's hook worker with the turn's ContextVars. Never raises."""
        try:
            if kind != "reasoning" or not isinstance(delta, str) or not delta:
                return None
            chat_id = self._hook_chat()
            if chat_id is None:
                return None
            self._on_loop(self._reasoning_delta, chat_id, str(turn_id or ""), delta, time.monotonic())
        except Exception:
            logger.warning("hermes-app: on_stream_delta hook failed", exc_info=True)
        return None

    def _reasoning_delta(self, chat_id: str, turn_id: str, delta: str, at: float) -> None:
        state = self._reasoning.get(chat_id)
        if state is not None and state["turn_id"] != turn_id:  # another turn: its thinking is not ours
            self._drop_reasoning(chat_id)
            state = None
        if state is None:
            state = self._reasoning[chat_id] = {
                "turn_id": turn_id, "raw": "", "first": at, "last": at, "row_id": None, "timer": None,
                "since": self._turn_since.get(chat_id, ""), "dirty": False}
        if len(state["raw"]) < _REASONING_RAW_MAX:
            state["raw"] += delta[: _REASONING_RAW_MAX - len(state["raw"])]
            state["dirty"] = True
        state["last"] = at
        if state["timer"] is None and self._loop is not None:
            state["timer"] = self._loop.call_later(self._reasoning_flush_s, self._reasoning_flush, chat_id)

    def _reasoning_flush(self, chat_id: str) -> None:
        """Timer: write the thinking collected so far to the turn's reply row (if it exists yet) and publish."""
        state = self._reasoning.get(chat_id)
        if state is None:
            return
        state["timer"] = None
        try:
            if state["row_id"] is None:
                row = self.store.latest_streaming_assistant(chat_id, state["since"])
                if row is None:
                    return  # no reply row yet: _store_outbound attaches when the first text is sent
                state["row_id"] = row["id"]
            msg = self._write_reasoning(state)
            if msg is not None:
                self.hub.publish({"type": "message.updated", "data": msg})
        except Exception:
            logger.warning("hermes-app: reasoning update failed", exc_info=True)

    def _write_reasoning(self, state: dict) -> dict | None:
        if not state["dirty"]:
            return None
        text, _ = _clip(state["raw"], REASONING_MAX)
        state["dirty"] = False
        return self.store.update_message_reasoning(
            state["row_id"], text, max(0, int((state["last"] - state["first"]) * 1000)))

    def _attach_reasoning(self, chat_id: str, msg: dict) -> dict | None:
        """A reply row was just created: give it the chat's buffered thinking (the row, updated, or None)."""
        state = self._reasoning.get(chat_id)
        if state is None or state["row_id"] is not None:
            return None
        state["row_id"] = msg["id"]
        return self._write_reasoning(state)

    def _drop_reasoning(self, chat_id: str) -> None:
        state = self._reasoning.pop(chat_id, None)
        if state is not None and state["timer"] is not None:
            state["timer"].cancel()

    # -- approval / clarify cards ---------------------------------------------

    async def _send_exec_approval_prompt(self, prompt: ExecApprovalPrompt) -> SendResult:
        """Overriding this hook makes Hermes send approvals as cards (``supports_exec_approval_buttons``)."""
        payload = {
            "command": prompt.command,
            "description": prompt.description,
            "actions": [{"label": label, "choice": choice} for label, choice, _style in prompt.actions],
            "smart_denied": prompt.smart_denied,
        }
        return self._store_prompt_card(
            "approval", prompt.chat_id, prompt.text, payload, session_key=prompt.session_key,
            inbox_title=f"승인 요청: {prompt.command[:_INBOX_TITLE_LEN]}",
            inbox_body=prompt.description or prompt.command)

    async def send_clarify(self, chat_id: str, question: str, choices: Optional[list], clarify_id: str,
                           session_key: str, metadata: Optional[dict[str, Any]] = None) -> SendResult:
        question, skippable = _strip_skip_hint(question)
        texts = [_choice_text(c) for c in choices or []]
        recommended = [i for i, t in enumerate(texts) if _RECOMMENDED_SUFFIX.search(t)]
        payload = {"question": question, "choices": [_RECOMMENDED_SUFFIX.sub("", t) for t in texts],
                   "recommended": recommended, "skippable": skippable,
                   "skip_text": _SKIP_WORD if skippable else None}
        return self._store_prompt_card(
            "clarify", chat_id, question, payload, session_key=session_key, clarify_id=clarify_id,
            inbox_title=f"질문: {question[:_INBOX_TITLE_LEN]}", inbox_body=question)

    def _store_prompt_card(self, kind: str, chat_id: str, text: str, payload: dict, *, session_key: str | None,
                           inbox_title: str, inbox_body: str, clarify_id: str | None = None,
                           author_profile: str | None = None) -> SendResult:
        """A card message in the conversation, its ``prompts`` row and an inbox item pointing at both.
        ``author_profile``: the group member a group's card comes from."""
        if self.store.get_conversation(chat_id) is None:
            logger.info("hermes-app: dropped prompt card for unknown or deleted chat")
            return SendResult(success=False, error="unknown chat")
        platform_message_id = f"m_{uuid.uuid4().hex}"
        prompt = self.store.add_prompt(kind, chat_id, payload, session_key=session_key, clarify_id=clarify_id,
                                       message_id=platform_message_id)
        msg = self.store.add_message(chat_id, "system", text, platform_message_id=platform_message_id,
                                     prompt_id=prompt["id"], author_profile=author_profile)
        self.hub.publish({"type": "message.created", "data": msg})
        self.hub.publish({"type": "prompt.created", "data": public_prompt(prompt)})
        if self.is_secret_chat(chat_id):  # the card stays in its chat only: no inbox item, no push
            return SendResult(success=True, message_id=platform_message_id)
        # A group lane is hidden: its card's inbox item opens the group (the prompt itself stays bound to the lane).
        where = self.store.group_of_lane(chat_id) if LANE_SEP in chat_id else None
        item = self.store.add_inbox_item(kind, inbox_title, inbox_body, chat_id=where[0] if where else chat_id,
                                         prompt_id=prompt["id"])
        self.hub.publish({"type": "inbox.created", "data": item})
        self.notifier.inbox_created(item)
        return SendResult(success=True, message_id=platform_message_id)

    async def retire_clarify_card(self, clarify_id: str, notice: str) -> None:
        """Hermes ended the question another way (timeout, typed answer, superseding message)."""
        prompt = self.store.get_prompt_by_clarify_id(clarify_id)
        if prompt is None:
            return
        self._close_prompt(prompt["id"], "closed")
        if notice:
            msg = self.store.update_message_by_platform_id(prompt["message_id"], notice, "final")
            if msg is not None:
                self.hub.publish({"type": "message.updated", "data": msg})

    def _close_prompt(self, prompt_id: str, state: str, answer: str | None = None) -> dict | None:
        """Close an open prompt and publish ``prompt.resolved``; None (and no event) if it was already closed."""
        closed = self.store.close_prompt(prompt_id, state, answer)
        if closed is not None:
            self.hub.publish({"type": "prompt.resolved", "data": public_prompt(closed)})
        return closed

    async def answer_prompt(self, prompt_id: str, *, choice: str | None = None,
                            text: str | None = None) -> tuple[str, dict | None]:
        """The owner's answer to a card: ``ok`` | ``not_found`` | ``closed`` | ``invalid`` | ``expired`` (memory
        cards: ``failed`` instead of ``expired``; group proposal cards: ``failed`` too), with the prompt in public shape. The Hermes resolver runs at most
        once per prompt."""
        prompt = self.store.get_prompt(prompt_id)
        if prompt is None:
            return "not_found", None
        if prompt["kind"] == "memory":  # a pending Hermes memory write: approve | reject, also ``failed``
            return await self.memory_inbox.answer(prompt_id, choice)
        if prompt["kind"] == group_tools.PLAN_KIND:  # a group's plan card: approve | revise (+ text)
            return await self.group_tools.answer_plan(prompt, choice, text)
        if prompt["kind"] == group_tools.PROPOSAL_KIND:  # a group proposal: create (refused by now) | dismiss
            return await self.group_tools.answer_proposal(prompt, choice)
        if prompt["state"] != "open" or prompt_id in self._answering:
            return "closed", public_prompt(prompt)
        if prompt["kind"] == "approval":
            answer = choice
            valid = choice in [a["choice"] for a in prompt["payload"]["actions"]]
        else:
            answer = text
            valid = isinstance(text, str) and bool(text.strip())
        if not valid:
            return "invalid", public_prompt(prompt)
        self._answering.add(prompt_id)  # claimed: a concurrent answer now sees "closed"
        try:
            if prompt["kind"] == "approval":
                resolved = self.resolve_approval(prompt["session_key"], answer)
            else:
                resolved = self.resolve_clarify(prompt["clarify_id"], answer)
            if asyncio.iscoroutine(resolved):
                resolved = await resolved
            state = "answered" if resolved else "expired"
            closed = self._close_prompt(prompt_id, state, answer if resolved else None)
        finally:
            self._answering.discard(prompt_id)
        if closed is None:  # Hermes closed it meanwhile (e.g. the timeout edit)
            return "closed", public_prompt(self.store.get_prompt(prompt_id))
        return ("ok" if resolved else "expired"), public_prompt(closed)

    async def delete_conversation(self, chat_id: str) -> dict | None:
        return await self.purge_conversation(chat_id)

    async def purge_conversation(self, chat_id: str) -> dict | None:
        """Delete a conversation everywhere, ordinary or secret: ``{"core_deleted": bool}``, None if unknown.
        A running reply is stopped first and waited for (a turn still running would write its session again). Its open
        cards are answered for the owner, exactly as if they had denied the approval / cancelled the question, so
        Hermes is not left waiting until the timeout; each card closes with its inbox item resolved and
        ``prompt.resolved`` published. A group stops every lane first and takes its lanes' cards along. The app's
        rows go next (nothing can be handed to core for the chat afterwards), then core's sessions of the chat (and
        its lanes): see ``_purge_core``. ``core_deleted`` false: core's copy could not be deleted (it is retried by
        the hourly sweep); the app's copy is gone either way. A conversation another one was handed off to keeps
        that one: only sessions of this chat's own session key are deleted."""
        conv = self.store.get_conversation(chat_id)
        if conv is None:
            return None
        was_group = conv.get("kind") == "group"
        forget = [chat_id, *(self.store.lane_ids(chat_id) if was_group else [])]
        if was_group:  # every lane's turn stops first; lane output arriving from now on is dropped
            await self.group_runner.close(chat_id)
        self._deleting.add(chat_id)
        held = self._held_pushes.pop(chat_id, None)  # a held reply push of a deleted chat is never sent
        if held is not None:
            held.clear()
        title_task = self._title_tasks.pop(chat_id, None)  # its title is not looked for any more
        if title_task is not None:
            title_task.cancel()
        written: list[tuple[str, str | None]] = []
        rows_deleted = False
        try:
            try:
                # While the rows that name the profiles and files exist. The core sessions are written ahead: a
                # restart between the app delete and the core delete leaves them to the next sweep.
                targets = self._core_targets(chat_id, was_group)
                cached = self.store.attachment_paths([chat_id, *(self.store.lane_ids(chat_id) if was_group else [])])
                known = {(p["session_key"], p["profile"]) for p in self.store.core_purges()}
                written = [(k, profile) for profile, keys in targets for k in keys if (k, profile) not in known]
                self.store.add_core_purges(written)
                if not was_group:
                    await self._end_turn_for_delete(chat_id)
                rows_deleted = await self._delete_conversation(chat_id, was_group)
                if not rows_deleted:
                    return None
            finally:
                if was_group:
                    self.group_runner.closed(chat_id)
                # Cancelled, failed or gone meanwhile with the row still there: the chat's sessions are not ours to
                # delete. A row already gone (a later step failed) keeps its purge for the sweep to finish.
                if not rows_deleted and self.store.get_conversation(chat_id) is not None:
                    for key, profile in written:
                        self.store.remove_core_purge(key, profile)
            self._secret_chats.discard(chat_id)
            for cid in forget:  # its settings bookkeeping goes with the rows
                self.discard_settings(cid)
            await self._remove_cached_attachments(cached)
            return {"core_deleted": await self._purge_core(targets)}
        finally:
            self._deleting.discard(chat_id)

    async def _remove_cached_attachments(self, paths: list[str]) -> None:
        """The copies of the chat's uploads in core's image / document caches (the plugin's own copies go with the
        rows); only files inside those caches are touched."""
        if not paths:
            return
        try:
            await asyncio.to_thread(lambda: secret.remove_cached_files(paths, self.core_cache_dirs()))
        except Exception as exc:
            logger.warning("hermes-app: cached attachment copies not removed (%s)", type(exc).__name__)

    async def _end_turn_for_delete(self, chat_id: str) -> None:
        """Drop what was waiting to go to core (queued messages stay unsent until their rows go, a pending settings
        change is dropped), then stop a running (or arriving) reply and wait, up to ``delete_stop_wait_s``, until core
        lets the chat go. ``_deleting`` keeps the queue and new messages from starting another turn meanwhile."""
        self._settings_pending.pop(chat_id, None)
        if not (self._chat_busy(chat_id) or chat_id in self._held_for_summary):
            return
        try:
            await self.stop_handed_off(chat_id)
        except Exception as exc:
            logger.warning("hermes-app: stopping a deleted chat's reply failed (%s)", type(exc).__name__)
        loop = asyncio.get_running_loop()
        deadline = loop.time() + self.delete_stop_wait_s
        while self._chat_busy(chat_id) and loop.time() < deadline:
            await asyncio.sleep(self.QUEUE_POLL_FAST)

    def _core_targets(self, chat_id: str, was_group: bool) -> list[tuple[str | None, list[str]]]:
        """[(profile (None = default), session keys)] of the chat and, for a group, its lanes: the key core stores
        the chat's sessions under (the same key every hand-off uses) plus the default-shaped key as a fallback."""
        by_profile: dict[str | None, list[str]] = {}
        for cid in [chat_id, *(self.store.lane_ids(chat_id) if was_group else [])]:
            keys = self.title_session_keys(cid)
            profile = (self.store.get_conversation(cid) or {}).get("profile") or None
            listed = by_profile.setdefault(profile, [])
            listed.extend(k for k in keys if k not in listed)
        return list(by_profile.items())

    def title_session_keys(self, chat_id: str) -> list[str]:
        """The keys core may store the chat's sessions under: the one every hand-off uses (a pinned profile's
        ``agent:<profile>:…``), then the default-shaped key as a fallback."""
        keys = [f"agent:main:{self.platform.value}:dm:{chat_id}"]
        try:
            key = self._source_session_key(self._source_for(chat_id))
            if key not in keys:
                keys.insert(0, key)
        except Exception as exc:
            logger.warning("hermes-app: session key of a chat unresolved (%s)", type(exc).__name__)
        return keys

    async def _purge_core(self, targets: list[tuple[str | None, list[str]]]) -> bool:
        """Delete core's sessions of the given keys (written ahead to ``core_purges``). A delete that went through
        clears its entries; one that did not keeps them for the hourly retry (not without a runner: then there is no
        core to retry against)."""
        ok = True
        runner = getattr(self, "gateway_runner", None)
        for profile, keys in targets:
            self._evict_agents(keys)
            done = await self._purge_core_keys(profile, keys)
            ok = ok and done
            if done or runner is None:
                for key in keys:
                    self.store.remove_core_purge(key, profile)
        return ok

    def _evict_agents(self, keys: list[str]) -> None:
        """Drop core's cached agent of each key (it holds the conversation in memory and would write it back)."""
        evict = getattr(getattr(self, "gateway_runner", None), "_evict_cached_agent", None)
        if not callable(evict):
            return
        for key in keys:
            try:
                evict(key)
            except Exception as exc:
                logger.warning("hermes-app: cached agent eviction failed (%s)", type(exc).__name__)

    async def _purge_core_keys(self, profile: str | None, keys: list[str]) -> bool:
        runner = getattr(self, "gateway_runner", None)
        try:
            home = await asyncio.to_thread(_profile_home, profile)
            ids = await asyncio.to_thread(self.find_core_sessions, keys, runner=runner, home=home)
            if ids is None:
                return False
            if not ids:  # never handed to core (or already gone)
                return True
            return bool(await asyncio.to_thread(self.delete_core_sessions, ids, runner=runner, home=home))
        except Exception as exc:
            logger.warning("hermes-app: core session delete failed (%s)", type(exc).__name__)
            return False

    async def _retry_core_purges(self, now: datetime | None = None) -> None:
        give_up = ((now or datetime.now().astimezone()) - timedelta(days=secret.PENDING_MAX_DAYS)).isoformat(
            timespec="microseconds")
        for entry in self.store.core_purges():
            chat_id = entry["session_key"].rsplit(":", 1)[-1].split("~", 1)[0]  # a group lane key ends `c_x~profile`
            if chat_id in self._deleting or self.store.get_conversation(chat_id) is not None:
                continue  # a delete still under way (it purges core itself), or a conversation that is still there
            if entry["created_at"] < give_up:
                logger.warning("hermes-app: gave up deleting a core session after %d days", secret.PENDING_MAX_DAYS)
            elif not await self._purge_core_keys(entry["profile"], [entry["session_key"]]):
                continue
            self.store.remove_core_purge(entry["session_key"], entry["profile"])

    async def _delete_conversation(self, chat_id: str, was_group: bool) -> bool:
        lanes = self.store.lane_ids(chat_id) if was_group else []
        for prompt in [p for c in [chat_id, *lanes] for p in self.store.open_prompts(c)]:
            if prompt["id"] in self._answering:  # an answer already in flight unblocks Hermes itself
                continue
            self._answering.add(prompt["id"])
            try:
                if prompt["kind"] == "approval":
                    answer, state = _APPROVAL_DENY, "answered"
                    resolved = self.resolve_approval(prompt["session_key"], answer)
                else:
                    answer, state = None, "closed"
                    resolved = self.resolve_clarify(prompt["clarify_id"], _clarify_cancelled())
                if asyncio.iscoroutine(resolved):
                    resolved = await resolved
            except Exception:
                logger.warning("hermes-app: releasing a %s card of a deleted chat failed", prompt["kind"],
                               exc_info=True)
                resolved = False
            finally:
                self._answering.discard(prompt["id"])
            self._close_prompt(prompt["id"], state if resolved else "expired", answer if resolved else None)
        deleted = self.store.delete_conversation(chat_id)
        config = self._route_config()
        if deleted and config is not None:
            profile_routes.drop_route(config, chat_id)
            if was_group:
                await self._sync_profile_routes()  # the lanes' routes go with their rows
        return deleted

    # -- routing and summaries ------------------------------------------------

    async def route_new_message(self, text: str) -> RouteDecision:
        """Topic routing of a new message (no profile chosen). A conversation pinned to a profile stays a
        candidate only while that profile is served: the existing conversation wins with its own profile (D6), and
        one that could not run is never offered."""
        candidates = self.store.route_candidates()
        if any(c["profile"] for c in candidates):
            served = await self.served_profiles()
            candidates = [c for c in candidates if not c["profile"] or c["profile"] in served]
        return await self.router.route(text, candidates)

    async def route_new_profile(self, text: str) -> ProfileDecision:
        """Which profile a new conversation runs under (D6). Candidates: served named profiles with app chat
        allowed and auto-route on, judged by their cards; none, or a failed card read, means the default."""
        served = await self.served_profiles() - {self.secret_profile}  # secret chats only, never auto-routed to
        if not served - {"default"}:
            return ProfileDecision("default", None, 0.0, (), "no_candidates")
        try:
            cards = await self.profiles.route_cards(served)
        except Exception as exc:
            logger.warning("hermes-app: profile cards unavailable (%s)", type(exc).__name__)
            return ProfileDecision("default", None, 0.0, (), "error")
        return await self.profile_router.route(text, cards)

    def undo_route(self, message_id: str, client_msg_id: str) -> dict | None:
        """Move an auto-routed user message into a new conversation; the caller dispatches the result."""
        existing = self.store.get_message_by_client_msg_id(client_msg_id)
        if existing is not None:
            return existing
        original = self.store.get_message(message_id)
        if original is None or original["role"] != "user" or self.is_secret_chat(original["chat_id"]):
            return None  # a secret message never moves into an ordinary conversation
        new_chat = self.store.create_conversation()["chat_id"]
        msg, _ = self.store_user_message(new_chat, original["content"], client_msg_id, via=original.get("via"))
        if msg is not None:  # the photos / files travel with the text
            # A still-queued original is removed in the same step, so the old chat's queue never sends it too.
            dropped = self.store.move_attachments(original["id"], msg["id"], drop_queued_source=True)
            msg = self.store.get_message(msg["id"])
            self.hub.publish({"type": "message.updated", "data": msg})
            if dropped:
                self.hub.publish({"type": "message.deleted",
                                  "data": {"id": original["id"], "chat_id": original["chat_id"]}})
            else:
                self.hub.publish({"type": "message.updated", "data": self.store.get_message(original["id"])})
        notice = self.store.add_message(original["chat_id"], "system", "이 메시지는 새 대화로 이동됨",
                                       touch=False)
        if notice is not None:  # None: the original chat was deleted
            self.hub.publish({"type": "message.created", "data": notice})
        return msg

    def _maybe_summarize(self, chat_id: str) -> None:
        if self.group_runner.lane_of(chat_id) is not None:  # a hidden lane is never routed to: no summary
            return
        if self.is_secret_chat(chat_id):  # never sent to the summary model
            return
        task = self._summary_tasks.get(chat_id)
        if task is not None and not task.done():
            return
        if self.store.messages_since_summary(chat_id) < SUMMARY_EVERY:
            return
        try:
            task = asyncio.get_running_loop().create_task(self._summarize(chat_id))
        except RuntimeError:
            return  # no event loop (synchronous caller): try again after the next reply
        self._summary_tasks[chat_id] = task
        task.add_done_callback(lambda t, c=chat_id: self._summary_tasks.get(c) is t and self._summary_tasks.pop(c))

    async def _summarize(self, chat_id: str) -> None:
        try:
            conv = self.store.get_conversation(chat_id)
            if conv is None:
                return
            summary = await summarize_dialogue(self._llm, conv["summary"], self.store.recent_dialogue(chat_id))
            self.store.set_summary(chat_id, summary)
        except asyncio.CancelledError:
            raise
        except Exception:
            logger.warning("hermes-app: conversation summary failed for %s", chat_id, exc_info=True)

    def _clean(self, content: str, streaming: bool) -> str:
        """Drop the tool marker and, while streaming, Hermes' trailing cursor (the app shows its own)."""
        content = content.replace(TOOL_MARK, "")
        if streaming and self._cursor and content.endswith(self._cursor):
            content = content[: -len(self._cursor)]
        return content

    async def send_typing(self, chat_id: str, metadata=None) -> None:
        self.hub.publish({"type": "typing", "data": {"chat_id": chat_id}})

    async def stop_typing(self, chat_id: str, metadata=None) -> None:
        """Core calls this after cancelling the turn's typing loop (also once mid-turn), so the app's last
        typing event for a turn is this one, after the final tick; the app clears its indicator on it."""
        self.hub.publish({"type": "typing.stopped", "data": {"chat_id": chat_id}})

    def format_tool_preview(self, preview: Any) -> str:
        """Hermes builds every tool-progress line with a preview through this hook; the marker lets
        send()/edit_message() store the bubble as role="tool"."""
        return TOOL_MARK + super().format_tool_preview(preview)

    async def get_chat_info(self, chat_id: str) -> dict[str, Any]:
        conv = self.store.get_conversation(chat_id)
        if self.is_secret_chat(chat_id):
            return {"name": secret.CHAT_NAME, "type": "dm"}
        return {"name": (conv or {}).get("title") or chat_id, "type": "dm"}

    # -- inbound (app -> Hermes) ---------------------------------------------

    def cache_image(self, data: bytes, ext: str) -> str:
        """Save image bytes in Hermes' image cache (core validates the bytes); returns the path. Swappable in tests."""
        from gateway.platforms.base import cache_image_from_bytes
        return cache_image_from_bytes(data, ext)

    def cache_document(self, data: bytes, filename: str) -> str:
        """Save a document in Hermes' document cache (core strips directory parts from the name); returns the path."""
        from gateway.platforms.base import cache_document_from_bytes
        return cache_document_from_bytes(data, filename)

    def store_user_message(self, chat_id: str, text: str, client_msg_id: str | None,
                           route_candidate: dict | None = None,
                           attachment_ids: list[str] | None = None,
                           profile_route: str | None = None,
                           via: str | None = None) -> tuple[dict | None, bool]:
        """Store + publish the owner's message. Returns (message, is_new); a repeated client_msg_id is not new.
        ``route_candidate`` is kept on an auto-routed message so a retry can answer with it.
        ``attachment_ids`` are linked to the new message (ValueError when one is unknown or already used); a
        repeated client_msg_id never links again.
        (None, False) when the conversation does not exist (or is being deleted)."""
        if chat_id in self._deleting:
            return None, False
        if client_msg_id is not None:
            existing = self.store.get_message_by_client_msg_id(client_msg_id)
            if existing is not None:
                return existing, False
        queued = self.should_queue(chat_id)
        msg = self.store.add_message(chat_id, "user", text, client_msg_id=client_msg_id,
                                     route_candidate=route_candidate, queued=queued, attachment_ids=attachment_ids,
                                     profile_route=profile_route, via=via)
        if msg is None:
            return None, False
        self.hub.publish({"type": "message.created", "data": msg})
        return msg, True

    def _source_for(self, chat_id: str, message_id: str | None = None):
        """The chat's source for every hand-off, command and session-key check (one place, so the keys always
        agree). A conversation pinned to a profile carries it as ``source.profile``: core then runs the turn in that
        profile's scope under ``agent:<profile>:…`` while replies still come back through this adapter.
        ``replace_source`` (not ``dataclasses.replace``) keeps the transport provenance core routes replies by."""
        conv = self.store.get_conversation(chat_id) or {}
        chat_name = secret.CHAT_NAME if conv.get("secret") else conv.get("title") or chat_id
        source = self.build_source(
            chat_id=chat_id, chat_name=chat_name, chat_type="dm",
            user_id=OWNER, user_name=OWNER, message_id=message_id,
        )
        profile = conv.get("profile")
        return replace_source(source, profile=profile) if profile else source

    def _pinned_profile(self, chat_id: str) -> str | None:
        """The named profile a conversation is pinned to (None: default, or unknown chat)."""
        return (self.store.get_conversation(chat_id) or {}).get("profile") or None

    def toolsets_for_source(self, source) -> Optional[list[str]]:
        """Core's per-source toolset seam (gateway/run_turn.py ``_resolve_enabled_toolsets_for_source``; the result
        replaces ``platform_toolsets.hermes-app`` and is re-validated by core). A pinned conversation gets the
        profile's own choice (profiles.app_turn_toolsets), never the app platform's default list."""
        chat_id = getattr(source, "chat_id", "") or ""
        if self.is_secret_chat(chat_id):
            return list(secret.TOOLSETS)
        profile = self._pinned_profile(chat_id)
        if profile is None:
            return None
        try:
            from hermes_cli.profiles import get_profile_dir
            return app_turn_toolsets(get_profile_dir(profile))
        except Exception:
            logger.warning("hermes-app: toolsets of a pinned conversation unresolved; no tools", exc_info=True)
            return [NO_TOOLS]

    def _route_config(self):
        """The live gateway config whose ``profile_routes`` core matches turns against; None without a runner."""
        config = getattr(getattr(self, "gateway_runner", None), "config", None)
        return config if config is not None and hasattr(config, "profile_routes") else None

    def _read_served_profiles(self) -> frozenset[str]:
        """The runner's served-profile reservation when it has one (what core checks a route against), else the
        profile directory read. Blocking: runs off the loop."""
        reserved = getattr(self._route_config(), "_runtime_profile_homes", None)
        if reserved is not None:
            return frozenset(name for name, _home in reserved)
        return _served_profile_names()

    def _ensure_profile_route(self, chat_id: str, profile: str) -> bool:
        """Install the chat's profile route in the live runner config; False when there is no runner to route
        through (core would then refuse the profile, so the caller must not hand the turn over) or when the route
        would make the profile a shared-bot satellite (see ``_satellite_safe``)."""
        config = self._route_config()
        if config is None:
            return False
        profile_routes.set_route(config, chat_id, profile)
        if not self._satellite_safe(config, profile):
            profile_routes.drop_profile(config, profile)
            return False
        return True

    def _satellite_safe(self, config, profile: str) -> bool:
        """D3: the app's routes must not turn ``profile`` into a shared-bot satellite of the default profile. Core
        would then resolve that profile's adapters to the default profile's (gateway/authz_mixin.py
        ``_adapters_for_profile``): a send_message reaction or send in one of its turns, its loop wakeups and plugin
        injections would leave through the default Discord/Slack/... bot. The routes are built so core does not count
        them (profile_routes ``bot_profile="default"``); this asks core itself, so a core change to that rule fails
        closed here instead of silently borrowing the default bot. A satellite made by the user's own routes is not
        the app's doing and is left alone."""
        check = getattr(self.gateway_runner, "_is_shared_bot_satellite", None)
        if not callable(check):
            return True  # a runner without the rule has no satellites
        try:
            satellite = bool(check(profile))
        except Exception:
            logger.warning("hermes-app: satellite check failed; not routing the profile", exc_info=True)
            return False
        if satellite and not profile_routes.satellite_from_other_routes(config, profile):
            logger.error("hermes-app: an app route would make a profile a satellite of the default bot; "
                         "its conversations are not routed")
            return False
        return True

    async def sync_group_routes(self) -> None:
        """Re-install every route after a group was created or edited (lanes included, see ``pinned_profiles``)."""
        await self._sync_profile_routes()

    async def _sync_profile_routes(self) -> None:
        """Rebuild the plugin's routes from app.db: one per conversation pinned to a served profile, group lanes
        included (none for a profile the satellite check refuses)."""
        config = self._route_config()
        if config is None:
            return
        try:
            served = await self.served_profiles()
            pinned = {c: p for c, p in self.store.pinned_profiles().items() if p in served}
            profile_routes.sync_routes(config, pinned)
            for profile in sorted(set(pinned.values())):
                if not self._satellite_safe(config, profile):
                    profile_routes.drop_profile(config, profile)
        except Exception:
            logger.warning("hermes-app: could not rebuild profile routes", exc_info=True)

    async def served_profiles(self) -> frozenset[str]:
        """Names of the profiles the host serves, read off the loop and reused for SERVED_PROFILES_TTL seconds.
        A failed read is not cached and counts as "none served" (a pinned conversation's message then fails with
        PROFILE_UNAVAILABLE and can be re-sent)."""
        now = time.monotonic()
        cached = self._served_cache
        if cached is not None and now - cached[0] < SERVED_PROFILES_TTL:
            return cached[1]
        try:
            names = frozenset(await asyncio.to_thread(self.load_served_profiles))
        except Exception:
            logger.warning("hermes-app: could not read the served profiles", exc_info=True)
            return frozenset()
        self._served_cache = (time.monotonic(), names)
        return names

    async def _profile_ready(self, chat_id: str) -> bool:
        """True for a default chat; for a pinned one, True once its profile is served and routed. Every hand-off
        to core for a pinned chat (message, /stop, /model, /reasoning) checks this first: core must never run it
        under another profile's home."""
        profile = self._pinned_profile(chat_id)
        if profile is None:
            return True
        return profile in await self.served_profiles() and self._ensure_profile_route(chat_id, profile)

    async def catalog_for(self, chat_id: str) -> ModelCatalog:
        """The model catalog a conversation's settings are checked and sent against: the pinned profile's own
        (M12 ``/profiles/{name}/models``), else the default one. Raises ProfileError for a profile that is gone."""
        profile = self._pinned_profile(chat_id)
        return self.catalog if profile is None else await self.profiles.catalog(profile)

    def _fail_profile_unavailable(self, msg: dict) -> None:
        failed = self.store.set_dispatch_state(msg["id"], DISPATCH_FAILED, PROFILE_UNAVAILABLE)
        if failed is not None:
            # For a group lane this publish is also the turn's failure: the hub screen settles it
            # (GroupRunner.on_lane_output posts the failure line and wakes the facilitator).
            self.hub.publish({"type": "message.updated", "data": failed})
        notice = self.store.add_message(msg["chat_id"], "system", PROFILE_UNAVAILABLE_TEXT)
        if notice is not None:
            self.hub.publish({"type": "message.created", "data": notice})

    def should_queue(self, chat_id: str) -> bool:
        """A new or re-sent message must wait: a reply is running, a hand-off is on its way into core, or messages
        are already waiting (keeps FIFO)."""
        return (self._chat_busy(chat_id) or self.store.next_queued(chat_id) is not None
                or chat_id in self._settings_pending or chat_id in self._settings_inflight)

    def profile_busy_chats(self, profile: str) -> int:
        """App conversations pinned to ``profile`` (group lanes included) that a profile-off would cut: a reply
        running, a hand-off on its way into core, or messages waiting in the queue."""
        try:
            chats = [c for c, p in self.store.pinned_profiles().items() if p == profile]
            return sum(1 for c in chats if self.chat_has_work(c))
        except Exception:
            logger.warning("hermes-app: busy-chat check failed", exc_info=True)
            return 0

    def chat_has_work(self, chat_id: str) -> bool:
        """A reply running, a hand-off on its way into core, or messages waiting in the queue (what a profile-off
        would cut, and what refuses a hand-off to another profile)."""
        return self._chat_busy(chat_id) or self.store.next_queued(chat_id) is not None

    def _chat_busy(self, chat_id: str) -> bool:
        return self.is_turn_running(chat_id) or self._dispatching.get(chat_id, 0) > 0

    def reserve_dispatch(self, chat_id: str) -> None:
        """Count a hand-off from the moment it is decided (synchronously, before its task runs) until
        handle_message returns; dispatch_user_message(reserved=True) releases it."""
        self._dispatching[chat_id] = self._dispatching.get(chat_id, 0) + 1

    def _release_dispatch(self, chat_id: str) -> None:
        n = self._dispatching.get(chat_id, 0) - 1
        if n > 0:
            self._dispatching[chat_id] = n
        else:
            self._dispatching.pop(chat_id, None)

    def is_turn_running(self, chat_id: str) -> bool:
        """True while Hermes holds the session guard for this chat (base adapter ``_active_sessions``, set by
        handle_message / _start_session_processing and released only when the owner task and its queued
        follow-up drain have finished; also held for the duration of a /stop, /new, /reset command)."""
        try:
            return self._source_session_key(self._source_for(chat_id)) in self._active_sessions
        except Exception:
            logger.warning("hermes-app: could not resolve session for turn check", exc_info=True)
            return False

    def _unwrap_ephemeral(self, response: Any) -> tuple[Optional[str], int]:
        """Core answers /stop with an EphemeralReply ("stopped") or a plain string ("no active task",
        gateway/slash_commands.py), /model and /reasoning with a plain confirmation string, and sends it only when
        the text is non-empty. A reply to one of the plugin's own commands is dropped; the app shows its own
        system line (or nothing) instead."""
        own = _REPLYING_TO_OWN_COMMAND.get()
        if own is not None:
            text = getattr(response, "text", response)
            if isinstance(text, str) and text:
                self._note_own_reply(own, text)
            return None, 0
        return super()._unwrap_ephemeral(response)

    def _note_own_reply(self, event: MessageEvent, text: str) -> None:
        """A reply to the plugin's own /model or /reasoning that is a core failure is remembered for the chat, so the
        stored setting can be reverted; the text itself is only logged at debug (it can carry provider detail)."""
        if event.get_command() in ("model", "reasoning") and _is_core_failure(text):
            self._command_failures[event.source.chat_id] = text
            logger.debug("hermes-app: core refused %s: %s", event.get_command(), text)

    async def send_slash_confirm(self, chat_id: str, title: str, message: str, session_key: str, confirm_id: str,
                                 metadata: Optional[dict[str, Any]] = None) -> SendResult:
        """Core asks to confirm an expensive /model switch (cost guard, slash_commands_model.py
        _model_selection_guard_reply). For the plugin's own /model the owner already chose the model in the app, so it
        is confirmed "once" (resolved after the command handler returns: it holds core's model-switch lock). Any other
        confirmation keeps core's default (unsupported -> text prompt)."""
        own = _REPLYING_TO_OWN_COMMAND.get()
        if own is None or own.get_command() != "model":
            return SendResult(success=False, error="Not supported")
        task = asyncio.get_running_loop().create_task(self._confirm_once(chat_id, session_key, confirm_id, own))
        self._confirm_tasks[chat_id] = task
        task.add_done_callback(lambda t_, c=chat_id: self._confirm_tasks.get(c) is t_ and self._confirm_tasks.pop(c))
        return SendResult(success=True)

    async def _confirm_once(self, chat_id: str, session_key: str, confirm_id: str, event: MessageEvent) -> None:
        try:
            text = await self.resolve_slash_confirm(session_key, confirm_id, "once")
        except Exception:
            logger.warning("hermes-app: confirming the model switch failed", exc_info=True)
            self._command_failures[chat_id] = "confirm failed"
            return
        if isinstance(text, str) and text:
            self._note_own_reply(event, text)
        elif text is None:  # stale or superseded: the switch did not happen
            self._command_failures[chat_id] = "confirm expired"

    async def _dispatch_inline_reply(self, event: MessageEvent, **kwargs) -> None:
        """Core's inline-reply path (a command while a turn runs): flags whether this event is one of the plugin's
        own commands."""
        token = _REPLYING_TO_OWN_COMMAND.set(event if getattr(event, _OWN_COMMAND_ATTR, False) else None)
        try:
            await super()._dispatch_inline_reply(event, **kwargs)
        finally:
            _REPLYING_TO_OWN_COMMAND.reset(token)

    async def _process_message_background(self, event: MessageEvent, session_key: str) -> None:
        """Core's turn task (also a command when no turn was running): same per-event flag."""
        token = _REPLYING_TO_OWN_COMMAND.set(event if getattr(event, _OWN_COMMAND_ATTR, False) else None)
        try:
            await super()._process_message_background(event, session_key)
        finally:
            _REPLYING_TO_OWN_COMMAND.reset(token)

    def _command_event(self, chat_id: str, text: str) -> MessageEvent:
        """A slash-command event for the chat's session; core's reply to it is never stored or published. Callers
        check ``_profile_ready`` first (it installs a pinned chat's route, without which core refuses the command)."""
        event = MessageEvent(text=text, message_type=MessageType.TEXT, source=self._source_for(chat_id))
        setattr(event, _OWN_COMMAND_ATTR, True)
        return event

    async def stop(self, chat_id: str) -> bool:
        """Interrupt the chat's running turn by handing Hermes a ``/stop`` command. False: nothing was running. A
        group stops every lane (``GroupRunner.stop``)."""
        if self.group_runner.is_group(chat_id):
            return await self.group_runner.stop(chat_id)
        held = self._held_for_summary.get(chat_id)
        if held is not None:
            return self._stop_held(chat_id, *held)
        if not self.is_turn_running(chat_id):
            return False
        if not await self._profile_ready(chat_id):
            logger.warning("hermes-app: conversation profile is not served or routed; /stop not handed off (%s)",
                           PROFILE_UNAVAILABLE)
            return False
        event = self._command_event(chat_id, STOP_COMMAND)
        self._drop_reasoning(chat_id)
        # Mark before cancelling: a stream consumer finalizing on cancel must find the row already interrupted.
        for msg in self.store.interrupt_streaming(chat_id):
            self.hub.publish({"type": "message.updated", "data": msg})
        self._settle_tools(chat_id)  # a cancelled tool may never reach its end hook
        try:
            await self.handle_message(event)
        except Exception:
            logger.warning("hermes-app: /stop hand-off failed", exc_info=True)
        notice = self.store.add_message(chat_id, "system", STOPPED_TEXT)
        if notice is not None:  # None: the chat was deleted meanwhile
            self.hub.publish({"type": "message.created", "data": notice})
        self.kick_queue(chat_id)  # waiting messages go out once core has released the session after /stop
        return True

    def _stop_held(self, chat_id: str, stopped: asyncio.Event, msg_id: str) -> bool:
        """A stop while the chat's first message waits for its summary (core has nothing running yet): the message
        is never handed off and fails, as one cut off by a restart does (a re-send carries the block); the app gets
        the failed message and the usual stop line."""
        stopped.set()
        self._held_for_summary.pop(chat_id, None)
        failed = self.store.set_dispatch_state(msg_id, DISPATCH_FAILED)
        if failed is not None:
            self.hub.publish({"type": "message.updated", "data": failed})
        notice = self.store.add_message(chat_id, "system", STOPPED_TEXT)
        if notice is not None:  # None: the chat was deleted meanwhile
            self.hub.publish({"type": "message.created", "data": notice})
        self.kick_queue(chat_id)
        return True

    async def stop_handed_off(self, chat_id: str) -> bool:
        """``stop`` for a turn that may still be on its way into core: a hand-off in flight (reserved, handle_message
        not yet returned) is waited for, up to QUEUE_START_TIMEOUT, so the /stop does not land ahead of the turn it
        means. False: nothing ran (or the turn is already over)."""
        loop = asyncio.get_running_loop()
        deadline = loop.time() + self.QUEUE_START_TIMEOUT
        while (self._dispatching.get(chat_id, 0) > 0 and not self.is_turn_running(chat_id)
               and chat_id not in self._held_for_summary and loop.time() < deadline):
            await asyncio.sleep(self.QUEUE_POLL_FAST)
        return await self.stop(chat_id)

    # -- queue (messages sent while a reply is running) -----------------------

    QUEUE_POLL_FAST = 0.2   # seconds between checks right after a wake-up signal
    QUEUE_FAST_WINDOW = 10.0  # how long the fast poll lasts before falling back to QUEUE_POLL_SLOW
    QUEUE_POLL_SLOW = 1.0
    QUEUE_START_TIMEOUT = 2.0  # after a hand-off, how long to wait for core to register the turn
    # Seconds after a turn's start and again after its end to look for core's summary title (core writes it in the
    # turn's first seconds; a self-hosted title route waits for the turn's model request).
    TITLE_CHECK_DELAYS: tuple[float, ...] = (1, 3, 6, 12, 25)
    # Longest a chat's first reply push waits for that summary title (core's own wait of 10 s plus slack; a check runs
    # at this point); then it goes as is.
    REPLY_PUSH_TITLE_WAIT = 12.0

    async def on_processing_start(self, event) -> None:
        """Core's turn-started hook (top of its turn task, every turn): opens the chat's turn window. The plugin's
        own /model and /reasoning commands are not turns and leave it alone."""
        await super().on_processing_start(event)
        chat_id = getattr(event.source, "chat_id", None)
        if chat_id and not getattr(event, _OWN_COMMAND_ATTR, False):
            self._turn_open.add(chat_id)
            self._turn_started_at[chat_id] = _now()
            self.group_runner.on_turn_start(event)  # a group lane's hand-off really runs
            if LANE_SEP not in chat_id and self._auto_title_target(chat_id) is not None:
                # Core writes its summary title in the turn's first seconds (title_generator.maybe_auto_title runs at
                # turn start): look for it now, not only after a turn that may run for minutes. The turn's end
                # replaces this watch (one per chat).
                self._watch_title(chat_id)

    async def on_processing_complete(self, event, outcome) -> None:
        """Core's turn-finished hook (also after /stop). It fires before the session guard is released, so it
        only wakes the queue; the drain waits until is_turn_running() is False."""
        await super().on_processing_complete(event, outcome)
        chat_id = getattr(event.source, "chat_id", None)
        if chat_id and not getattr(event, _OWN_COMMAND_ATTR, False):
            self._turn_open.discard(chat_id)
            # The turn is over: a card still running lost its end hook (an end hook still in flight corrects it,
            # since its row pairing is kept).
            self._settle_tools(chat_id)
            wake = self._queue_wake.get(chat_id)
            if wake is not None:
                wake.set()
            self.kick_queue(chat_id)
            self.group_runner.on_turn_end(event)  # a group lane's turn: its answer may wake the facilitator
            if LANE_SEP not in chat_id:  # a group lane is hidden from the app: nothing to tap through to
                # An earlier turn's push still held goes out first, with the title the chat has: one push per turn,
                # in turn order, never two, never dropped.
                earlier = self._held_pushes.pop(chat_id, None)
                if earlier is not None:
                    self._send_held_push(chat_id, earlier)
                held = self._hold_reply_push(chat_id, outcome)
                if held is None:
                    self._push_reply(chat_id, outcome)
                self._watch_title(chat_id, held)

    def _hold_reply_push(self, chat_id: str, outcome) -> dict | None:
        """The chat's first reply push, held for the title watch while the chat may still get core's summary title
        (it would otherwise carry the first question as its title); None: push it now (a later turn, since a chat core
        never names would wait on every turn; the app is on screen; the title is set by hand / secret / a group; or no
        watch can run)."""
        since = self._turn_started_at.get(chat_id)
        if (self._disconnected or not self.TITLE_CHECK_DELAYS or since is None or self.hub.has_subscribers()
                or self._auto_title_target(chat_id) is None):
            return None
        try:
            asyncio.get_running_loop()
            if self.store.has_reply_before(chat_id, since):
                return None
        except Exception:
            return None
        self._turn_started_at.pop(chat_id, None)
        try:  # read now: a later turn's reply must not stand in for this one
            reply = self.store.latest_reply(chat_id, since)
        except Exception as exc:
            logger.warning("hermes-app: reply push skipped (%s)", type(exc).__name__)
            return {}
        return {"text": reply["content"] if reply else None, "outcome": str(getattr(outcome, "value", outcome))}

    def _send_held_push(self, chat_id: str, held: dict) -> None:
        """Send a held reply push once (it is emptied), titled with the chat's title now; the notifier looks again
        whether the app is connected. Nothing for a chat deleted, being deleted or secret, or once the app was seen
        connected while it was held (the reply was on screen)."""
        if not held:
            return
        text, outcome, seen = held.pop("text"), held.pop("outcome"), held.pop("app_seen", False)
        held.clear()
        try:
            if seen or chat_id in self._deleting or self.is_secret_chat(chat_id):
                return
            conv = self.store.get_conversation(chat_id)
            if conv is None or conv.get("secret"):
                return
            self.notifier.reply_finished(chat_id, conv["title"], text, outcome)
        except Exception as exc:  # a push must never break the watch
            logger.warning("hermes-app: reply push skipped (%s)", type(exc).__name__)

    def _watch_title(self, chat_id: str, held: dict | None = None) -> None:
        """Start (or restart, for an overlapping turn) the short watch for the core's summary title; ``held``: the
        turn's reply push it sends once that title is in (or REPLY_PUSH_TITLE_WAIT has passed)."""
        old = self._title_tasks.pop(chat_id, None)
        if old is not None:
            old.cancel()
        if self._disconnected or not self.TITLE_CHECK_DELAYS:
            if held is not None:
                self._send_held_push(chat_id, held)
            return
        try:
            task = asyncio.get_running_loop().create_task(self._title_watch(chat_id, held))
        except RuntimeError:
            if held is not None:
                self._send_held_push(chat_id, held)
            return
        self._title_tasks[chat_id] = task
        if held is not None:
            self._held_pushes[chat_id] = held
        task.add_done_callback(lambda t, c=chat_id: self._title_tasks.get(c) is t and self._title_tasks.pop(c))

    def _auto_title_target(self, chat_id: str) -> dict | None:
        """The chat while its title may still follow core's: not gone, being deleted, secret, a group or named by hand."""
        if chat_id in self._deleting or self.is_secret_chat(chat_id):
            return None
        conv = self.store.get_conversation(chat_id)
        if conv is None or conv.get("secret") or conv.get("kind") == "group" or not self.store.accepts_auto_title(conv):
            return None
        return conv

    async def _title_watch(self, chat_id: str, held: dict | None = None) -> None:
        """Store and tell the app core's summary title once it lands (checked a few times, each delay after the turn's
        end); nothing is told when the stored title already matches. A held reply push adds a check right away and
        one at REPLY_PUSH_TITLE_WAIT, and goes out as soon as the title is stored or that wait is over (also when the
        watch ends early: a title named by hand meanwhile is its title; a deleted chat sends nothing)."""
        try:
            await self._title_checks(chat_id, held)
        finally:
            if held is not None:
                if self._held_pushes.get(chat_id) is held:
                    del self._held_pushes[chat_id]
                self._send_held_push(chat_id, held)

    async def _title_checks(self, chat_id: str, held: dict | None) -> None:
        delays = sorted({*self.TITLE_CHECK_DELAYS, *((0.0, self.REPLY_PUSH_TITLE_WAIT) if held else ())})
        elapsed = 0.0
        for delay in delays:
            if held and elapsed >= self.REPLY_PUSH_TITLE_WAIT:
                self._send_held_push(chat_id, held)  # waited long enough: it goes with the title it has
            if delay not in self.TITLE_CHECK_DELAYS and not held:
                continue  # a check only the push needed, and it went
            await asyncio.sleep(max(0.0, delay - elapsed))
            elapsed = delay
            if held and self.hub.has_subscribers():
                held["app_seen"] = True  # opened meanwhile, even if closed again by the time it is sent
            conv = self._auto_title_target(chat_id)
            if conv is None:
                return
            try:
                titles = await asyncio.to_thread(core_auto_titles, conv["profile"] or "default",
                                                 {chat_id: self.title_session_keys(chat_id)})
            except Exception as exc:  # the next check may read it
                logger.debug("hermes-app: title check failed (%s)", type(exc).__name__)
                continue
            title = titles.get(chat_id)
            if title is None:
                continue
            if self._auto_title_target(chat_id) is None:  # deleted or turned secret while reading
                return
            changed = title != conv["title"]
            if chat_id in self.store.save_auto_titles({chat_id: title}) and changed:
                self.hub.publish({"type": "conversation.title", "data": {"chat_id": chat_id, "title": title}})
            return  # core names a session once: the next turn looks again (a held push goes out on the way out)

    def _push_reply(self, chat_id: str, outcome) -> None:
        """Hand the finished turn's latest reply to the notifier (it skips everything while the app is connected)."""
        since = self._turn_started_at.pop(chat_id, None)
        try:
            conv = self.store.get_conversation(chat_id)
            if conv is None or conv.get("secret"):  # a secret reply is never pushed
                return
            reply = self.store.latest_reply(chat_id, since) if since else None
            self.notifier.reply_finished(chat_id, conv["title"], reply["content"] if reply else None,
                                         str(getattr(outcome, "value", outcome)))
        except Exception as exc:  # a push must never break the turn's end
            logger.warning("hermes-app: reply push skipped (%s)", type(exc).__name__)

    def kick_queue(self, chat_id: str) -> None:
        """Make sure a drain task is running for this chat when it has queued messages."""
        if self._disconnected or chat_id in self._deleting:
            return
        task = self._drain_tasks.get(chat_id)
        if task is not None and not task.done():
            return
        if self.store.next_queued(chat_id) is None and chat_id not in self._settings_pending:
            return
        try:
            task = asyncio.get_running_loop().create_task(self._drain_queue(chat_id))
        except RuntimeError:
            return  # no event loop (synchronous caller): the next kick starts it
        self._drain_tasks[chat_id] = task
        task.add_done_callback(lambda t, c=chat_id: self._drain_tasks.get(c) is t and self._drain_tasks.pop(c))

    async def _wait_turn_end(self, chat_id: str) -> None:
        loop = asyncio.get_running_loop()
        wake = self._queue_wake.setdefault(chat_id, asyncio.Event())
        fast_until = loop.time() + self.QUEUE_FAST_WINDOW
        try:
            while self._chat_busy(chat_id):
                interval = self.QUEUE_POLL_FAST if loop.time() < fast_until else self.QUEUE_POLL_SLOW
                try:
                    await asyncio.wait_for(wake.wait(), interval)
                except asyncio.TimeoutError:
                    continue
                wake.clear()
                fast_until = loop.time() + self.QUEUE_FAST_WINDOW
        finally:
            self._queue_wake.pop(chat_id, None)

    async def _drain_queue(self, chat_id: str) -> None:
        """Hand queued messages to Hermes one at a time, oldest first, each only once no turn is running. A pending
        settings change goes in as soon as the messages sent before it are out, ahead of those sent after it."""
        while self.store.next_queued(chat_id) is not None or chat_id in self._settings_pending:
            await self._wait_turn_end(chat_id)
            if chat_id in self._deleting:  # nothing more goes to core for a chat being deleted
                return
            pending = self._settings_pending.get(chat_id)
            if pending is not None and self._settings_due(pending):
                if self._chat_busy(chat_id):
                    continue
                if not await self._profile_ready(chat_id):
                    # Not core's refusal: the stored choice stays, and the first hand-off that can run re-sends it.
                    logger.warning("hermes-app: conversation profile is not served or routed; settings not handed "
                                   "off (%s)", PROFILE_UNAVAILABLE)
                    del self._settings_pending[chat_id]
                    self._settings_synced.discard(chat_id)
                    continue
                try:  # built first: a failure must not lose the pending change
                    commands = await self._settings_commands(chat_id, pending)
                except Exception as exc:
                    pending["attempts"] = (_SETTINGS_RETRIES if isinstance(exc, _UnsafeCommandArgument)
                                           else pending.get("attempts", 0) + 1)
                    logger.warning("hermes-app: could not build settings commands (attempt %d)",
                                   pending["attempts"], exc_info=True)
                    if pending["attempts"] >= _SETTINGS_RETRIES:
                        del self._settings_pending[chat_id]
                        self._revert_settings(chat_id, pending["previous"], pending["model"], pending["reasoning"])
                    else:
                        await asyncio.sleep(self.QUEUE_POLL_SLOW)
                    continue
                del self._settings_pending[chat_id]
                self._settings_inflight.add(chat_id)  # until both commands are through: new messages queue
                try:
                    await self._run_settings_commands(chat_id, commands, pending)
                finally:
                    self._settings_inflight.discard(chat_id)
                continue
            if self.store.next_queued(chat_id) is None:
                if pending is not None:  # guard: nothing left to wait for, never spin
                    del self._settings_pending[chat_id]
                continue
            msg = self.store.next_queued(chat_id)  # may have been cancelled while waiting
            if msg is None or not self.store.claim_queued(msg["id"]):
                continue
            claimed = self.store.get_message(msg["id"])
            self.hub.publish({"type": "message.updated", "data": claimed})
            try:
                await self.dispatch_user_message(claimed)
            except Exception:
                logger.warning("hermes-app: handing a queued message to Hermes failed", exc_info=True)
                continue
            await self._wait_turn_start(chat_id)

    def _settings_due(self, pending: dict) -> bool:
        """True once every message that was queued when the change was made has been handed over (or removed)."""
        for msg_id in pending["before"]:
            msg = self.store.get_message(msg_id)
            if msg is not None and msg["dispatch_state"] == DISPATCH_QUEUED:
                return False
        return True

    # -- per-conversation model and reasoning ----------------------------------

    def discard_settings(self, chat_id: str) -> None:
        """Forget a settings hand-off that was marked but must not run (the conversation is removed right away)."""
        self._settings_pending.pop(chat_id, None)
        self._settings_synced.discard(chat_id)
        self._settings_session.pop(chat_id, None)
        self._settings_session_unread.discard(chat_id)

    def apply_settings(self, chat_id: str, *, model: bool = True, reasoning: bool = True,
                       previous: dict | None = None) -> None:
        """Hand the chat's stored model / reasoning effort to Hermes as ``/model`` and ``/reasoning`` commands.
        Never during a running turn and never ahead of messages that were already waiting: the commands wait for the
        turn like a queued message does. ``model`` / ``reasoning`` say which of the two changed; ``previous``
        ({"model", "reasoning"} before the change) is what the stored settings revert to if core refuses."""
        pending = self._settings_pending.setdefault(chat_id, {
            "model": False, "reasoning": False, "before": set(),
            "previous": previous or {"model": None, "reasoning": None}})
        pending["model"] = pending["model"] or model
        pending["reasoning"] = pending["reasoning"] or reasoning
        self._settings_synced.add(chat_id)
        while (queued := self.store.next_queued_after(chat_id, pending["before"])) is not None:
            pending["before"].add(queued)
        self.kick_queue(chat_id)

    async def _settings_commands(self, chat_id: str, pending: dict) -> list[tuple[str, str]]:
        """[(kind, command text)] for what changed; raises when the default model cannot be resolved (for a pinned
        conversation: its profile's default, which is what an unset model means in that profile's session)."""
        conv = self.store.get_conversation(chat_id)
        if conv is None:
            return []
        commands: list[tuple[str, str]] = []
        if pending["model"]:
            target = conv["model"]
            if target is None:  # core has no "unset" for /model: name the (profile's) default explicitly
                default = (await (await self.catalog_for(chat_id)).get())["default"]
                target = {"provider": default["provider"], "id": default["model"]} if default["model"] else None
            if target is not None:
                commands.append(("model", f"{MODEL_COMMAND} {_command_token(target['id'])} "
                                          f"--provider {_command_token(target['provider'])} --session"))
        if pending["reasoning"]:
            commands.append(("reasoning", f"{REASONING_COMMAND} {conv['reasoning'] or 'reset'}"))
        return commands

    def _revert_settings(self, chat_id: str, previous: dict, model: bool, reasoning: bool) -> None:
        """Core did not take the change: put the stored values back and tell the app the real state. A refused model
        takes the reasoning level back too (it was chosen for that model)."""
        current = self.store.get_conversation(chat_id)
        if current is None:
            return
        conv = self.store.set_settings(
            chat_id, model=previous["model"] if model else current["model"],
            reasoning=previous["reasoning"] if (model or reasoning) else current["reasoning"])
        self.hub.publish({"type": "conversation.updated",
                          "data": {"chat_id": chat_id, "model": conv["model"], "reasoning": conv["reasoning"]}})

    async def _wait_session_idle(self, chat_id: str) -> None:
        while self.is_turn_running(chat_id):
            await asyncio.sleep(self.QUEUE_POLL_FAST)

    async def _run_settings_commands(self, chat_id: str, commands: list[tuple[str, str]], pending: dict,
                                     *, in_dispatch: bool = False, revert: bool = True) -> bool:
        """Send the commands one by one, each after core finished the previous one. A refusal reverts the stored
        settings when ``revert`` (a model refusal also drops the reasoning command that belonged to it). True when
        every command was handed over and none was refused."""
        ok = True
        for kind, text in commands:
            self._command_failures.pop(chat_id, None)
            try:
                await self.handle_message(self._command_event(chat_id, text))
            except Exception:
                logger.warning("hermes-app: handing a settings command to Hermes failed", exc_info=True)
                ok = False
                continue
            await self._wait_turn_start(chat_id)
            # In a hand-off the chat counts as busy until it returns, so only core's own guard can be awaited.
            await (self._wait_session_idle(chat_id) if in_dispatch else self._wait_turn_end(chat_id))
            task = self._confirm_tasks.get(chat_id)
            if task is not None:
                await asyncio.gather(task, return_exceptions=True)
            if self._command_failures.pop(chat_id, None) is not None:
                ok = False
                if revert:
                    self._revert_settings(chat_id, pending["previous"], kind == "model", kind == "reasoning")
                if kind == "model":
                    return False
        return ok

    def _core_session_id(self, chat_id: str) -> str | None:
        """The core session the chat's key points at now (None: no runner, no session yet, or unreadable). A failed
        read is logged once per chat (every hand-off asks)."""
        peek = getattr(getattr(getattr(self, "gateway_runner", None), "session_store", None), "peek_session_id", None)
        if not callable(peek):
            return None
        try:
            sid = peek(self._source_session_key(self._source_for(chat_id)))
        except Exception as exc:
            if chat_id not in self._settings_session_unread:
                self._settings_session_unread.add(chat_id)
                logger.warning("hermes-app: core session of a chat unresolved (%s)", type(exc).__name__)
            return None
        self._settings_session_unread.discard(chat_id)
        return sid if isinstance(sid, str) and sid else None

    def _core_settings_lost(self, chat_id: str, conv: dict) -> tuple[bool, bool]:
        """(model, reasoning): which of the chat's stored settings core no longer holds for its session key. A
        compression rotation moves the key to a new session id but keeps both, and re-sending them would only add a
        "model switched" note and drop core's cached agent; a conversation boundary clears both. The model is read
        from core's persisted route entry (lock-held, survives a restart), the reasoning level from its in-memory
        conversation state; whatever cannot be read counts as lost (sent again, never skipped)."""
        runner = getattr(self, "gateway_runner", None)
        try:
            key = self._source_session_key(self._source_for(chat_id))
            model_lost = False
            if conv["model"] is not None:
                read = getattr(getattr(runner, "session_store", None), "get_model_override", None)
                model_lost = not callable(read) or not read(key)
            reasoning_lost = False
            if conv["reasoning"] is not None:
                peek = getattr(runner, "_peek_session_state", None)
                state = peek(key) if callable(peek) else None
                reasoning_lost = getattr(getattr(state, "conversation", None), "reasoning_override", None) is None
            return model_lost, reasoning_lost
        except Exception as exc:
            logger.warning("hermes-app: core session settings unreadable (%s)", type(exc).__name__)
            return conv["model"] is not None, conv["reasoning"] is not None

    async def _sync_settings(self, chat_id: str) -> None:
        """First hand-off to a chat since the plugin started, after a /new or /reset it handed over, or once core
        moved the chat to a new session that lost the overrides (/resume, a suspended or compression-exhausted
        route): the stored non-default settings are sent again, before the message.

        Limit: a session core replaces inside the very turn of a message (get_or_create_session rotating a route,
        e.g. a suspended one, while it admits that message) is only seen at the next hand-off, so that one message
        runs on the profile default. Core has no idle or daily auto-reset for routed chats
        (session_lifecycle._route_reset_reason), and its only pre-admission check is private, so none is made here.

        If core refuses (or the
        commands cannot be built) the owner's stored choice is kept and the chat stays unsynced: the next hand-off
        tries again (reverting here would turn a passing refusal, e.g. core's stale-code guard, into a silent reset
        to the default)."""
        current = self._core_session_id(chat_id)
        recorded = self._settings_session.get(chat_id)
        if current is not None:
            self._settings_session[chat_id] = current
        conv = self.store.get_conversation(chat_id)
        if conv is None or (conv["model"] is None and conv["reasoning"] is None):
            self._settings_synced.add(chat_id)
            return
        if chat_id in self._settings_synced:
            if recorded is None or current in (None, recorded):
                return
            model, reasoning = self._core_settings_lost(chat_id, conv)
            if not (model or reasoning):  # e.g. a compression rotation: core kept them
                return
        else:
            model, reasoning = conv["model"] is not None, conv["reasoning"] is not None
        self._settings_synced.add(chat_id)
        pending = {"model": model, "reasoning": reasoning, "previous": {"model": None, "reasoning": None}}
        try:
            commands = await self._settings_commands(chat_id, pending)
        except Exception:
            logger.warning("hermes-app: could not re-apply stored settings", exc_info=True)
            self._settings_synced.discard(chat_id)
            return
        if not await self._run_settings_commands(chat_id, commands, pending, in_dispatch=True, revert=False):
            logger.warning("hermes-app: core did not take the stored settings; retrying on the next message")
            if chat_id not in self._settings_pending:  # a newer app change already re-marked the chat
                self._settings_synced.discard(chat_id)

    async def _wait_turn_start(self, chat_id: str) -> None:
        """handle_message sets the session guard before it returns on the normal path, but it can return without
        one (message rejected, or the turn already over). Give the guard a moment to appear so the next queued
        message is never handed over while this turn is starting (core would then apply busy_input_mode)."""
        loop = asyncio.get_running_loop()
        deadline = loop.time() + self.QUEUE_START_TIMEOUT
        while not self.is_turn_running(chat_id) and loop.time() < deadline:
            await asyncio.sleep(self.QUEUE_POLL_FAST)

    async def dispatch_user_message(self, msg: dict, *, reserved: bool = False) -> None:
        """Hand an already stored user message to Hermes. ``reserved``: the caller already counted this hand-off
        with reserve_dispatch(); either way it stops counting once handle_message returns."""
        chat_id = msg["chat_id"]
        if not reserved:
            self.reserve_dispatch(chat_id)
        try:
            await self._dispatch(msg)
        finally:
            self._release_dispatch(chat_id)

    async def _dispatch(self, msg: dict) -> None:
        chat_id = msg["chat_id"]
        if chat_id in self._deleting:  # its rows are about to go: no new turn
            return
        if not await self._profile_ready(chat_id):
            logger.warning("hermes-app: conversation profile is not served or routed; message not handed off (%s)",
                           PROFILE_UNAVAILABLE)
            self._fail_profile_unavailable(msg)
            return
        # A chat made by a profile hand-off carries the earlier conversation in front of its first message to core
        # (waiting for the summary when it is still being made); the stored message stays as typed.
        carry = await self._carry_block(chat_id, msg["id"])
        if carry is _STOPPED_WHILE_HELD:  # stop() already failed the message and told the app
            return
        self._drop_reasoning(chat_id)  # a new turn starts: thinking buffered for the previous one is not its own
        self._turn_since[chat_id] = _now()
        # An inbox follow-up carries its report into the first hand-off only (R2); the stored message stays as typed.
        await self._sync_settings(chat_id)
        context = self.store.pop_pending_context(chat_id)
        text = msg["content"] if context is None else FOLLOWUP_PREFIX.format(body=context, text=msg["content"])
        if msg.get("via") == "voice":  # the one seam every hand-off (first, queued, retried) goes through
            text = f"{VOICE_INSTRUCTION}\n{text}"
        if carry is not None:
            text = f"{carry}\n\n{text}"
        source = self._source_for(chat_id, msg["id"])
        try:
            attachments = await self._ensure_cached(self.store.attachments_for(msg["id"]))
            images = [a["kind"] == "image" for a in attachments]
            media = {}
            if attachments:
                media = {
                    "media_urls": [a["path"] for a in attachments],
                    "media_types": [_TEXT_DISPATCH_MIME.get(a["mime"], a["mime"]) for a in attachments],
                    # Files are cached, never inlined into the text: core must tell the agent to read them
                    # (gateway/platforms/event.py: a missing flag means "text already inlined").
                    "media_text_inlined": [None if image else False for image in images],
                }
            kind = (MessageType.PHOTO if any(images) else MessageType.DOCUMENT) if attachments else MessageType.TEXT
            event = MessageEvent(
                text=text, message_type=kind, source=source,
                message_id=msg["id"], raw_message=msg, **media,
            )
            await self.handle_message(event)
            if _starts_new_session(event):  # core drops the session's /model and /reasoning: send them again
                self._settings_synced.discard(chat_id)
        except Exception:
            self._turn_open.discard(chat_id)  # a hand-off that failed after processing started
            if context is not None:  # the retry must carry the report again
                self.store.set_pending_context(chat_id, context)
            # Tell the owner instead of failing silently; a retry with the same client_msg_id re-dispatches.
            failed = self.store.set_dispatch_state(msg["id"], DISPATCH_FAILED)
            if failed is not None:
                # A group lane's turn is settled from this publish by the hub screen (GroupRunner.on_lane_output).
                self.hub.publish({"type": "message.updated", "data": failed})
            notice = self.store.add_message(chat_id, "system", HANDOFF_FAILED_TEXT)
            if notice is not None:  # None: the chat was deleted meanwhile
                self.hub.publish({"type": "message.created", "data": notice})
            raise
        self.store.set_dispatch_state(msg["id"], DISPATCH_DELIVERED)
        if carry is not None:  # used once: only a hand-off that failed carries it again on the re-send
            self.store.consume_handoff(chat_id)

    async def _ensure_cached(self, attachments: list[dict]) -> list[dict]:
        """Core prunes its media cache after 24 h (e.g. a message queued that long, or a re-send): re-cache a
        pruned file from the plugin's copy through the same core helper and point the row at the new path."""
        missing = [a for a in attachments if not os.path.exists(a["path"])]
        if not missing:
            return attachments

        def recache() -> None:
            for a in missing:
                data = self.store.attachment_file(a["id"]).read_bytes()
                if a["kind"] == "image":
                    a["path"] = self.cache_image(data, os.path.splitext(a["path"])[1] or ".jpg")
                else:
                    a["path"] = self.cache_document(data, a["name"])
                self.store.set_attachment_path(a["id"], a["path"])

        await asyncio.to_thread(recache)
        return attachments

    # -- profile hand-off ----------------------------------------------------------

    def hand_off(self, source: dict, profile: str | None, client_handoff_id: str, title: str | None) -> dict:
        """Continue ``source`` in a new conversation pinned to ``profile`` (None = default); see
        Store.create_handoff. A long conversation's summary is then made in the background. A repeated
        ``client_handoff_id`` returns the conversation made the first time."""
        source_profile = source["profile"]
        conv, card, marker, created = self.store.create_handoff(
            source["chat_id"], profile, client_handoff_id, title,
            lambda rows, prior: handoff.prepare(rows, prior, source_profile), handoff.card,
            card_text=handoff.card_text(source_profile), out_text=handoff.out_text(profile))
        if not created:
            return conv
        self.hub.publish({"type": "message.created", "data": card})
        self.hub.publish({"type": "message.created", "data": marker})
        block = self.store.handoff_block(conv["chat_id"])
        # Lengths and counts only, never content.
        logger.info("hermes-app: handoff created state=%s turns=%d carried_turns=%d block_chars=%d earlier_chars=%d",
                    block["state"], block["turns"], len(block["recent"]), len(handoff.render_block(block)),
                    len(block["earlier"] or ""))
        if block["state"] == handoff.STATE_SUMMARIZING:
            task = asyncio.get_running_loop().create_task(self._summarize_handoff(conv["chat_id"]))
            self._handoff_tasks[conv["chat_id"]] = task
            task.add_done_callback(
                lambda t, c=conv["chat_id"]: self._handoff_tasks.get(c) is t and self._handoff_tasks.pop(c))
        return conv

    async def _summarize_handoff(self, chat_id: str) -> None:
        block = self.store.handoff_block(chat_id)
        if block is None or block["state"] != handoff.STATE_SUMMARIZING:
            return
        start = time.monotonic()
        summary, outcome = None, "ok"
        try:
            summary = await asyncio.wait_for(
                handoff.summarize(self.handoff_llm, block["earlier"], self.handoff_summary_timeout),
                self.handoff_summary_timeout)
        except asyncio.TimeoutError:
            outcome = "timeout"
        except Exception as exc:
            outcome = type(exc).__name__
        if not summary and outcome == "ok":
            outcome = "empty"
        card = self._finish_handoff(chat_id, summary)
        logger.info("hermes-app: handoff summary %s turns=%d input_chars=%d summary_chars=%d elapsed_ms=%d",
                    outcome if card is not None else "superseded", block["turns"], len(block["earlier"]),
                    len(summary or ""), int((time.monotonic() - start) * 1000))

    def _finish_handoff(self, chat_id: str, summary: str | None) -> dict | None:
        """Settle a block still waiting for its summary (None: failed, the recent turns only) and tell the app
        through its card; None when it was already settled."""
        def change(block):
            if block["state"] != handoff.STATE_SUMMARIZING:
                return None
            done = handoff.finish(block, summary)
            return done, handoff.card(done)
        card = self.store.update_handoff(chat_id, change)
        if card is not None:
            self.hub.publish({"type": "message.updated", "data": card})
        return card

    async def _carry_block(self, chat_id: str, msg_id: str):
        """The text to put in front of this hand-off, or None (no block, or it was already used). A block still
        waiting for its summary is waited on, at most the summary's own time limit and a little more; one whose
        summary is not running (cut off) or did not finish goes out with the recent turns only. A stop during the
        wait ends it at once: ``_STOPPED_WHILE_HELD``."""
        block = self.store.handoff_block(chat_id)
        if block is None or block.get("consumed"):
            return None
        if block["state"] == handoff.STATE_SUMMARIZING:
            task = self._handoff_tasks.get(chat_id)
            if task is not None:
                stopped = asyncio.Event()
                self._held_for_summary[chat_id] = (stopped, msg_id)
                stop_wait = asyncio.get_running_loop().create_task(stopped.wait())
                try:
                    await asyncio.wait({task, stop_wait}, timeout=self.handoff_summary_timeout + 2.0,
                                       return_when=asyncio.FIRST_COMPLETED)
                finally:
                    stop_wait.cancel()
                    if self._held_for_summary.get(chat_id, (None,))[0] is stopped:
                        self._held_for_summary.pop(chat_id)
                if stopped.is_set():
                    return _STOPPED_WHILE_HELD
            self._finish_handoff(chat_id, None)  # a no-op once the summary has settled it
            block = self.store.handoff_block(chat_id)
            if block is None:  # deleted meanwhile
                return None
        return handoff.render_block(block)

    def start_followup(self, item_id: str) -> dict | None:
        """A new conversation seeded with an inbox report; its first question is sent with the report."""
        item = self.store.get_inbox_item(item_id)
        if item is None:
            return None
        chat_id = self.store.create_conversation(item["title"])["chat_id"]
        notice = self.store.add_message(chat_id, "system", f"📥 {item['title']}\n\n{item['body']}")
        self.hub.publish({"type": "message.created", "data": notice})
        self.store.set_pending_context(chat_id, item["body"])
        read = self.store.mark_inbox_read(item_id)
        if item["read_at"] is None and read is not None:  # other clients drop the unread dot and badge
            self.hub.publish({"type": "inbox.read", "data": {
                "ids": [item_id], "read_at": read["read_at"], "unread": self.store.unread_count()}})
        return self.store.get_conversation(chat_id)

    def record_call(self, chat_id: str, event: str, call_id: str, duration_s: int | None = None) -> dict | None:
        """The system marker for a call's start or end, once per (call_id, event): the id doubles as the row's
        client_msg_id, so a repeat returns the stored marker and publishes nothing. None: unknown conversation."""
        client_msg_id = f"call_{call_id}_{event}"
        existing = self.store.get_message_by_client_msg_id(client_msg_id)
        if existing is not None:
            return existing
        text = CALL_START_TEXT if event == "start" else call_end_text(duration_s)
        marker = self.store.add_message(chat_id, "system", text, client_msg_id=client_msg_id, touch=False)
        if marker is not None:
            self.hub.publish({"type": "message.created", "data": marker})
        return marker


# -- plugin registration ------------------------------------------------------

_ACTIVE: set[HermesAppAdapter] = set()  # this module copy's connected adapters

# Process-wide registry of connected adapters, shared by every copy of this plugin. Core keeps one plugin manager per
# profile and imports a directory plugin once per profile scope under different module names
# (``hermes_plugins.hermes_app``, ``hermes_plugins.hermes_app__home_<digest>``), and a turn under profile P calls the
# hooks registered by P's copy, whose ``_ACTIVE`` is empty: P's copy never connects an adapter (P has no token). Its
# hooks find the default profile's adapter here. Kept on ``sys`` because that is the one module every copy shares;
# the value is a plain set so no copy depends on another copy's classes.
_BRIDGE_ATTR = "_hermes_app_bridge"


def _bridge() -> set:
    return vars(sys).setdefault(_BRIDGE_ATTR, set())


def _activate(adapter: HermesAppAdapter) -> None:
    _ACTIVE.add(adapter)
    _bridge().add(adapter)


def _deactivate(adapter: HermesAppAdapter) -> None:
    _ACTIVE.discard(adapter)
    _bridge().discard(adapter)


def _other_copy_serving(adapter: HermesAppAdapter) -> bool:
    """True when an adapter from another copy of this plugin is connected (the app already has its server)."""
    return any(type(other).__module__ != type(adapter).__module__ for other in list(_bridge()))


def _hook_adapters() -> list:
    """Adapters a hook call goes to: this copy's own, else (a profile copy) those registered by another copy."""
    return list(_ACTIVE) or list(_bridge())


def _pre_tool_call(**kwargs: Any) -> Optional[dict]:
    """Tool cards, and core's block directive (``{"action": "block", "message"}``, hermes_cli.plugins
    ``_get_pre_tool_call_directive_details``) for a write before plan approval; None lets the call run."""
    block = None
    for adapter in _hook_adapters():
        adapter.on_pre_tool_call(**kwargs)
        block = block or adapter.pre_tool_block(**kwargs)
    return {"action": "block", "message": block} if block else None


def _post_tool_call(**kwargs: Any) -> None:
    for adapter in _hook_adapters():
        adapter.on_post_tool_call(**kwargs)


def _on_stream_delta(**kwargs: Any) -> None:
    for adapter in _hook_adapters():
        adapter.on_stream_delta(**kwargs)


def _token_configured(*_args: Any) -> bool:
    """True when HERMES_APP_TOKEN is set (shared by check_fn / validate_config / is_connected)."""
    return bool((get_scoped_secret("HERMES_APP_TOKEN", "") or "").strip())


def _env_enablement() -> Optional[dict]:
    """Enable from env alone: {} (no extras to seed) when the token is set, else None."""
    return {} if _token_configured() else None


def register(ctx) -> None:
    """Hermes plugin entry point."""
    ctx.register_platform(
        name="hermes-app", label="Hermes App", adapter_factory=lambda cfg: HermesAppAdapter(cfg),
        check_fn=_token_configured, validate_config=_token_configured, is_connected=_token_configured,
        required_env=["HERMES_APP_TOKEN"], env_enablement_fn=_env_enablement,
        cron_deliver_env_var="HERMES_APP_HOME_CHANNEL",
        allowed_users_env="HERMES_APP_ALLOWED_USERS", max_message_length=100000, emoji="📱",
        pii_safe=True,
        platform_hint=("You are chatting with the owner through the Hermes iOS app. "
                       "Markdown is rendered. Replies are streamed."),
    )
    ctx.register_hook("pre_tool_call", _pre_tool_call)
    ctx.register_hook("post_tool_call", _post_tool_call)
    ctx.register_hook("on_stream_delta", _on_stream_delta)
    group_tools.register_tools(ctx, _hook_adapters)
    ctx.register_auxiliary_task(
        ROUTER_TASK, display_name="Hermes App 라우터", description="새 대화의 주제 판단과 대화 요약",
        defaults=ROUTER_DEFAULTS)
