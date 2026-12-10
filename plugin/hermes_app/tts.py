"""Text to speech for the app: one sentence in, audio bytes out, through Hermes core's TTS.

Core's public ``tools.tts_tool.text_to_speech_tool`` picks the provider and voice from the Hermes config, cleans the
text for speech and writes a file; this module calls it on a worker thread inside the default profile's secret
scope (``llm_scope``: provider keys resolve under the multiplexing gateway), reads the file back, deletes it and
keeps the last few results in memory. The text is never logged."""
import asyncio
import collections
import concurrent.futures
import hashlib
import json
import logging
import os
import struct
import threading
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

try:
    from . import llm_scope
except ImportError:  # loaded as a bare file (diagnostics): the caller sets ``llm_scope``
    llm_scope = None

logger = logging.getLogger(__name__)

MAX_CHARS = 1000
CACHE_SIZE = 20
TIMEOUT_S = 8.0
POOL_SIZE = 4  # concurrent syntheses; more are refused with 503
LIGHT_WORKERS = 2  # extra threads for the quick settings reads, so stuck syntheses never starve them
CACHE_BYTES = 16 * 1024 * 1024

OPENROUTER_BASE = "https://openrouter.ai/api/v1"
HEYGEN_MODEL = "heygen/heygen-voice-1-turbo:free"
HEYGEN_TIMEOUT_S = 4.0  # leaves the rest of TIMEOUT_S for the core fallback
HEYGEN_COOLDOWN_S = 60.0  # after a 429 (daily free limit) go straight to core for a while
HEYGEN_ERROR_COOLDOWN_S = 15.0  # network failure, timeout, 5xx
HEYGEN_AUTH_COOLDOWN_S = 600.0  # 401/402/403: the key or the account will not heal in seconds
VOICES_TTL_S = 24 * 3600
VOICES_TIMEOUT_S = 4.0
ENGINES = ("hermes", "heygen")
DEFAULT_SETTINGS = {"engine": "heygen", "voice": "nadine"}
# Used only when the model list cannot be fetched and nothing is cached yet.
FALLBACK_VOICES = ["nadine", "tabitha", "bram", "gareth", "noelle", "meredith", "sabrina", "lucian", "weston", "vincent"]

_CONTENT_TYPES = {
    ".mp3": "audio/mpeg", ".wav": "audio/wav", ".ogg": "audio/ogg", ".opus": "audio/ogg", ".oga": "audio/ogg",
    ".m4a": "audio/mp4", ".aac": "audio/aac", ".flac": "audio/flac", ".webm": "audio/webm",
}


class TtsUnavailable(Exception):
    """Core has no TTS here (module missing, or no usable provider): 501."""


class TtsBusy(Exception):
    """Every synthesis worker is taken (providers are stuck): 503, retry later."""


class TtsFailed(Exception):
    """Synthesis failed or timed out: 502. The message is safe to show (never the text)."""


def content_type_for(path: str) -> str:
    return _CONTENT_TYPES.get(os.path.splitext(path)[1].lower(), "application/octet-stream")


class SettingsInvalid(ValueError):
    """The app voice setting names an unknown engine or voice: 400."""


class HeygenFailed(Exception):
    """OpenRouter/HeyGen gave no usable audio. ``status`` is the HTTP status, 0 for network errors/timeouts."""

    def __init__(self, status: int = 0):
        super().__init__(f"heygen failed status={status}")
        self.status = status


def wrap_wav(pcm: bytes, content_type: str = "") -> bytes:
    """16-bit little-endian PCM in a RIFF/WAVE container; rate and channels come from a Content-Type such as
    ``audio/pcm;rate=44100;channels=1`` (default 44100 Hz mono)."""
    rate, channels = 44100, 1
    for part in content_type.split(";")[1:]:
        key, _, value = part.strip().partition("=")
        try:
            if key.lower() == "rate" and int(value) > 0:
                rate = int(value)
            elif key.lower() == "channels" and int(value) > 0:
                channels = int(value)
        except ValueError:
            pass
    pcm = pcm[: len(pcm) - len(pcm) % (2 * channels)]
    block = 2 * channels
    header = (b"RIFF" + struct.pack("<I", 36 + len(pcm)) + b"WAVE" + b"fmt " +
              struct.pack("<IHHIIHH", 16, 1, channels, rate, rate * block, block, 16) +
              b"data" + struct.pack("<I", len(pcm)))
    return header + pcm


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """The request carries the API key: never follow a redirect with it."""

    def redirect_request(self, *args, **kwargs):
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


def _http_get_json(url: str, timeout: float) -> dict:
    with urllib.request.urlopen(urllib.request.Request(url), timeout=timeout) as resp:
        return json.loads(resp.read())


def _http_post(url: str, headers: dict, body: bytes, timeout: float) -> tuple[int, str, bytes]:
    """``(status, content type, body)``; HTTP error statuses are returned, network errors raise OSError."""
    request = urllib.request.Request(url, data=body, headers=headers, method="POST")
    try:
        with _OPENER.open(request, timeout=timeout) as resp:
            return resp.status, resp.headers.get("Content-Type", ""), resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.headers.get("Content-Type", "") if exc.headers else "", b""


def _api_key() -> str | None:
    """The OpenRouter key through core's secret mechanism (call inside the default profile scope)."""
    from agent.secret_scope import get_secret
    return get_secret("OPENROUTER_API_KEY")


def _core_entry():
    from tools import tts_tool
    return tts_tool.text_to_speech_tool


def _core_available() -> bool:
    from tools import tts_tool
    return bool(tts_tool.check_tts_requirements())


def _settings() -> tuple[str, str]:
    """``(provider, voice key)`` from the Hermes ``tts`` config. The voice key is a digest of the provider's own
    section (voice, model, speed ...), so a changed voice never serves a stale cached sentence."""
    from hermes_cli.config import load_config
    section = load_config().get("tts") or {}
    provider = (section.get("provider") or "edge").lower().strip()
    own = section.get(provider)
    voice = hashlib.sha256(json.dumps(own, sort_keys=True, default=str).encode()).hexdigest()[:16]
    return provider, voice


def _scope():
    if llm_scope is None:
        raise RuntimeError("llm_scope is not loaded")
    return llm_scope.default_profile_scope_sync()


def _remove(prefix: Path) -> None:
    """Delete every file core may have written for this request (it can change the extension)."""
    try:
        for entry in prefix.parent.glob(prefix.name + "*"):
            try:
                entry.unlink()
            except OSError:
                pass
    except OSError:
        pass


class Tts:
    """One per app. Synthesis, settings reads and info run on this object's own small pool, never the loop's
    default executor: a provider that hangs can only occupy these few threads, and when they are all busy a new
    request is refused at once (503) instead of queueing behind them."""

    def __init__(self, cache_dir: Path, settings_path: Path | None = None):
        self.cache_dir = Path(cache_dir)
        self.settings_path = Path(settings_path) if settings_path else self.cache_dir.parent / "tts-settings.json"
        self._settings_lock = threading.RLock()
        self._voices_refreshing = False
        self._voices_cache: tuple[float, list] | None = None
        self._heygen_blocked_until = 0.0
        self._cache: collections.OrderedDict = collections.OrderedDict()
        self._cache_bytes = 0
        self._inflight: dict = {}
        self._pool = concurrent.futures.ThreadPoolExecutor(max_workers=POOL_SIZE + LIGHT_WORKERS, thread_name_prefix="hermes-app-tts")
        self._busy = 0

    def _submit(self, fn, *args, heavy: bool = False) -> "asyncio.Future":
        """Run on the pool. A synthesis (``heavy``) raises TtsBusy when POOL_SIZE are already running (a stuck
        provider keeps its worker); the light settings reads always have their own spare workers."""
        if heavy:
            if self._busy >= POOL_SIZE:
                raise TtsBusy("speech synthesis is busy")
            self._busy += 1
        future = asyncio.get_running_loop().run_in_executor(self._pool, fn, *args)
        future.add_done_callback(lambda f: self._release(f, heavy))
        return future

    def _release(self, future, heavy: bool) -> None:
        if heavy:
            self._busy -= 1
        if not future.cancelled():
            future.exception()  # consumed: a late failure of an abandoned request is not an unhandled error

    def _remember(self, key, value) -> None:
        old = self._cache.pop(key, None)
        if old is not None:
            self._cache_bytes -= len(old[0])
        self._cache[key] = value
        self._cache_bytes += len(value[0])
        while self._cache and (len(self._cache) > CACHE_SIZE or self._cache_bytes > CACHE_BYTES):
            _, dropped = self._cache.popitem(last=False)
            self._cache_bytes -= len(dropped[0])

    # -- worker thread --------------------------------------------------------------------------------------

    def _heygen_blocking(self, text: str, voice: str) -> tuple[bytes, str, str]:
        if time.monotonic() < self._heygen_blocked_until:
            raise HeygenFailed(429)
        try:
            with _scope():
                key = _api_key()
        except Exception:
            raise HeygenFailed(0) from None  # secret scope or lookup broke: core speaks
        if not key:
            raise HeygenFailed(0)
        body = json.dumps({"model": HEYGEN_MODEL, "input": text, "voice": voice, "response_format": "pcm"}).encode()
        headers = {"Authorization": f"Bearer {key}", "Content-Type": "application/json"}
        try:
            status, ctype, data = _http_post(f"{OPENROUTER_BASE}/audio/speech", headers, body, HEYGEN_TIMEOUT_S)
        except Exception:
            status, ctype, data = 0, "", b""  # never chain: the request carries the key
        if status == 200 and data and "json" not in ctype.lower():
            return wrap_wav(data, ctype), "audio/wav", "heygen"
        if status == 429:
            pause = HEYGEN_COOLDOWN_S
        elif status in (401, 402, 403):
            pause = HEYGEN_AUTH_COOLDOWN_S
        else:
            pause = HEYGEN_ERROR_COOLDOWN_S
        self._heygen_blocked_until = time.monotonic() + pause
        raise HeygenFailed(status if status != 200 else 502)

    def _heygen_key_present(self) -> bool:
        try:
            with _scope():
                return bool(_api_key())
        except Exception:
            return False

    def _core_blocking(self, text: str, prefix: Path) -> tuple[bytes, str, str]:
        try:
            with _scope():
                entry = _core_entry()
                raw = entry(text, output_path=str(prefix) + ".mp3")
            result = json.loads(raw) if isinstance(raw, str) else {}
            if not result.get("success"):
                raise TtsFailed("speech synthesis failed")
            path = result.get("file_path") or ""
            if not path or not os.path.isfile(path):
                raise TtsFailed("speech synthesis produced no audio")
            with open(path, "rb") as f:
                data = f.read()
            if not data:
                raise TtsFailed("speech synthesis produced no audio")
            return data, content_type_for(path), str(result.get("provider") or "")
        finally:
            _remove(prefix)  # whenever the worker is done, even long after the request gave up

    def _synthesize_blocking(self, text: str, prefix: Path, engine: str = "hermes", voice: str = "") -> tuple[bytes, str, str]:
        if engine == "heygen":
            started = time.monotonic()
            try:
                return self._heygen_blocking(text, voice)
            except HeygenFailed as exc:
                logger.info("hermes-app: tts heygen failed status=%d ms=%d, falling back to core", exc.status,
                            int((time.monotonic() - started) * 1000))
        try:
            return self._core_blocking(text, prefix)
        except ImportError as exc:
            if engine == "heygen":
                raise TtsFailed("speech synthesis failed") from exc
            raise

    # -- settings and voices (worker thread) ---------------------------------------------------------------------

    def _read_settings(self) -> dict:
        with self._settings_lock:
            try:
                raw = json.loads(self.settings_path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                raw = {}
        engine = raw.get("engine") if raw.get("engine") in ENGINES else DEFAULT_SETTINGS["engine"]
        voice = raw.get("voice") if isinstance(raw.get("voice"), str) and raw.get("voice") else DEFAULT_SETTINGS["voice"]
        return {"engine": engine, "voice": voice}

    def _voices_blocking(self, force: bool = False) -> list:
        """HeyGen's voices from OpenRouter's speech model list, cached for a day; the stale list (or the built-in
        one) when the fetch fails."""
        cached = self._voices_cache
        if cached and not force and time.monotonic() - cached[0] < VOICES_TTL_S:
            return list(cached[1])
        try:
            data = _http_get_json(f"{OPENROUTER_BASE}/models?output_modalities=speech", VOICES_TIMEOUT_S)
            entry = next(m for m in data["data"] if m.get("id") == HEYGEN_MODEL)
            voices = [v for v in entry["supported_voices"] if isinstance(v, str) and v]
            if not voices:
                raise ValueError("no voices")
        except Exception:
            return list(cached[1]) if cached else list(FALLBACK_VOICES)
        self._voices_cache = (time.monotonic(), voices)
        return list(voices)

    def _voices_nowait(self) -> list:
        """The cached list (or the built-in one) at once; a stale or missing list is refreshed in the background, so
        ``/tts/info`` never waits for the network."""
        cached = self._voices_cache
        if not cached or time.monotonic() - cached[0] >= VOICES_TTL_S:
            with self._settings_lock:
                start = not self._voices_refreshing
                self._voices_refreshing = True
            if start:
                threading.Thread(target=self._refresh_voices, daemon=True, name="hermes-app-tts-voices").start()
        return list(cached[1]) if cached else list(FALLBACK_VOICES)

    def _refresh_voices(self) -> None:
        try:
            self._voices_blocking(force=True)
        finally:
            self._voices_refreshing = False

    def _write_settings_blocking(self, changes: dict) -> dict:
        engine, voice = changes.get("engine"), changes.get("voice")
        if engine is not None and engine not in ENGINES:
            raise SettingsInvalid("unknown engine")
        if voice is not None and (not isinstance(voice, str) or voice not in self._voices_blocking()):
            raise SettingsInvalid("unknown voice")
        with self._settings_lock:  # one read-modify-write at a time
            merged = self._read_settings()
            if engine is not None:
                merged["engine"] = engine
            if voice is not None:
                merged["voice"] = voice
            self.settings_path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.settings_path.with_suffix(".tmp")
            tmp.write_text(json.dumps(merged), encoding="utf-8")
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.settings_path)
        return merged

    def _prepare_blocking(self):
        settings = self._read_settings()
        with _scope():
            provider, voice = _settings()
            try:
                available = _core_available()
            except ImportError:
                if settings["engine"] != "heygen":
                    raise
                available = False
            return provider, voice, available, settings

    def _info_blocking(self):
        settings = self._read_settings()
        with _scope():
            provider, available = _settings()[0], _core_available()
        return provider, available, settings, self._voices_nowait(), self._heygen_key_present()

    # -- event loop -----------------------------------------------------------------------------------------

    async def info(self) -> dict:
        try:
            provider, available, settings, voices, has_key = await asyncio.wait_for(
                asyncio.shield(self._submit(self._info_blocking)), TIMEOUT_S)
        except Exception:
            return {"provider": None, "available": False, "heygen_available": False, **await self._settings_safe()}
        return {"provider": provider, "available": available, **settings, "voices": voices, "heygen_available": has_key}

    async def _settings_safe(self) -> dict:
        try:
            return await asyncio.wait_for(asyncio.shield(self._submit(self._read_settings)), TIMEOUT_S)
        except Exception:
            return dict(DEFAULT_SETTINGS)

    async def get_settings(self) -> dict:
        return await self._settings_safe()

    async def put_settings(self, changes: dict) -> dict:
        return await asyncio.wait_for(asyncio.shield(self._submit(self._write_settings_blocking, changes)), TIMEOUT_S)

    async def speak(self, text: str) -> tuple[bytes, str]:
        started = time.monotonic()
        try:
            provider, core_voice, available, settings = await asyncio.wait_for(
                asyncio.shield(self._submit(self._prepare_blocking)), TIMEOUT_S)
        except (TtsBusy, TtsUnavailable):
            raise
        except ImportError as exc:
            raise TtsUnavailable("speech synthesis is not available") from exc
        except Exception as exc:
            raise TtsFailed("speech settings unreadable") from exc
        engine = settings["engine"]
        if engine != "heygen" and not available:
            raise TtsUnavailable("speech synthesis is not configured")
        if engine == "heygen":
            key = (text, "heygen", settings["voice"], provider, core_voice)  # a fallback result is cached under it too
        else:
            key = (text, "hermes", provider, core_voice)
        hit = self._cache.get(key)
        if hit is not None:
            self._cache.move_to_end(key)
            self._log(engine if engine == "heygen" else provider, text, started, "cached")
            return hit
        future = self._inflight.get(key)
        if future is None:  # one provider call per sentence at a time; identical requests wait for it
            self.cache_dir.mkdir(parents=True, exist_ok=True)
            future = self._submit(self._synthesize_blocking, text, self.cache_dir / f"tts-{uuid.uuid4().hex}",
                                  engine, settings["voice"], heavy=True)
            self._inflight[key] = future
            future.add_done_callback(lambda f, k=key: self._finished(k, f))
        try:
            data, ctype, used = await asyncio.wait_for(asyncio.shield(future), TIMEOUT_S)
        except asyncio.TimeoutError as exc:
            self._log(provider, text, started, "timeout")
            raise TtsFailed("speech synthesis timed out") from exc
        except ImportError as exc:
            raise TtsUnavailable("speech synthesis is not available") from exc
        except TtsFailed:
            self._log(provider, text, started, "failed")
            raise
        except Exception as exc:
            self._log(provider, text, started, f"failed {type(exc).__name__}")
            raise TtsFailed("speech synthesis failed") from exc
        self._log(used or provider, text, started, "ok")
        return data, ctype

    def _finished(self, key, future) -> None:
        """Runs on the loop when the worker ends (also long after the requests timed out): cache a success."""
        self._inflight.pop(key, None)
        if not future.cancelled() and future.exception() is None:
            data, ctype, used = future.result()
            if key[1] == "heygen" and used != "heygen":
                # HeyGen failed and core spoke: keep it under core's key, so HeyGen is tried again once it recovers.
                key = (key[0], "hermes", key[3], key[4])
            self._remember(key, (data, ctype))

    @staticmethod
    def _log(provider: str, text: str, started: float, outcome: str) -> None:
        logger.info("hermes-app: tts %s provider=%s chars=%d ms=%d", outcome, provider, len(text),
                    int((time.monotonic() - started) * 1000))
