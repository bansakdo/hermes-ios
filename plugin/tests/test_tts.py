"""POST /tts and GET /tts/info: one sentence of audio from Hermes core's TTS (configured provider and voice).
Core's entry point and settings are faked; nothing here touches the real ~/.hermes or a real provider."""
import asyncio
import contextlib
import json
import os
import struct
import threading
import time
import unittest
from unittest import mock

from tests.test_server import AUTH, ServerTestBase  # noqa: F401  (also registers the platform)

from hermes_app import tts  # noqa: E402

SECRET_TEXT = "비밀 문장 입니다"


class FakeCore:
    """Stands in for tools.tts_tool.text_to_speech_tool: writes bytes to output_path like core does."""

    def __init__(self, data=b"ID3fake-mp3", suffix=".mp3", error=None, delay=0.0, raises=None):
        self.data, self.suffix, self.error, self.delay, self.raises = data, suffix, error, delay, raises
        self.block = None
        self.calls, self.threads, self.scoped, self.paths = [], [], [], []
        self.in_scope = threading.local()

    def __call__(self, text, output_path=None, **kw):
        self.calls.append(text)
        self.threads.append(threading.get_ident())
        self.scoped.append(getattr(self.in_scope, "on", False))
        if self.block is not None:
            self.block.wait(30)
        if self.delay:
            time.sleep(self.delay)
        if self.raises:
            raise self.raises
        if self.error:
            return json.dumps({"success": False, "error": self.error})
        path = os.path.splitext(output_path)[0] + self.suffix
        self.paths.append(path)
        with open(path, "wb") as f:
            f.write(self.data)
        return json.dumps({"success": True, "file_path": path, "provider": "edge"})


VOICES = ["nadine", "tabitha", "bram", "gareth", "noelle", "meredith", "sabrina", "lucian", "weston", "vincent"]
SECRET_KEY = "sk-or-v1-TOPSECRETKEY"  # gitleaks:allow (fake test key)


class FakeOpenRouter:
    """Stands in for the two HTTP helpers: records every request, answers with a canned status/body."""

    def __init__(self):
        self.status, self.ctype, self.body = 200, "audio/pcm;rate=44100;channels=1", b"\x01\x02" * 2205
        self.raises, self.delay = None, 0.0
        self.posts, self.model_gets, self.voices = [], 0, list(VOICES)
        self.models_fail, self.models_delay = False, 0.0

    def post(self, url, headers, body, timeout):
        self.posts.append((url, headers, json.loads(body), timeout))
        if self.delay:
            time.sleep(self.delay)
        if self.raises:
            raise self.raises
        return self.status, self.ctype, self.body

    def get_json(self, url, timeout):
        self.model_gets += 1
        if self.models_delay:
            time.sleep(self.models_delay)
        if self.models_fail:
            raise OSError("down")
        return {"data": [{"id": "other/model", "supported_voices": ["x"]},
                         {"id": tts.HEYGEN_MODEL, "supported_voices": self.voices}]}


class TtsTestBase(ServerTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.core = FakeCore()
        self.provider = "edge"
        self.voice = "ko-KR-SunHiNeural"
        self.available = True

        @contextlib.contextmanager
        def scope():
            self.core.in_scope.on = True
            try:
                yield
            finally:
                self.core.in_scope.on = False

        self.router = FakeOpenRouter()
        for p in (mock.patch.object(tts, "_http_post", self.router.post),
                  mock.patch.object(tts, "_http_get_json", self.router.get_json),
                  mock.patch.object(tts, "_api_key", lambda: SECRET_KEY),
                  mock.patch.object(tts, "_core_entry", lambda: self.core),
                  mock.patch.object(tts, "_core_available", lambda: self.available),
                  mock.patch.object(tts, "_settings", lambda: (self.provider, self.voice)),
                  mock.patch.object(tts.llm_scope, "default_profile_scope_sync", scope)):
            p.start()
            self.addCleanup(p.stop)

        await self.use_engine("hermes")  # the core-path tests below; the HeyGen tests switch to heygen

    async def use_engine(self, engine, voice=None):
        body = {"engine": engine, **({"voice": voice} if voice else {})}
        resp = await self.client.put("/tts/settings", json=body, headers=AUTH)
        self.assertEqual(resp.status, 200)
        return await resp.json()

    def cache_files(self):
        d = self.adapter.store.attachments_dir.parent / "tts"
        return sorted(os.listdir(d)) if d.exists() else []

    async def say(self, text=SECRET_TEXT, **extra):
        return await self.client.post("/tts", json={"text": text, **extra}, headers=AUTH)


class TtsApiTest(TtsTestBase):
    async def test_requires_auth(self):
        self.assertEqual((await self.client.post("/tts", json={"text": "안녕"})).status, 401)
        self.assertEqual((await self.client.get("/tts/info")).status, 401)
        self.assertEqual((await self.client.post("/app/tts", json={"text": "안녕"})).status, 401)
        self.assertEqual(self.core.calls, [])

    async def test_returns_audio_bytes_with_content_type_from_the_file(self):
        resp = await self.say()
        self.assertEqual(resp.status, 200)
        self.assertEqual(resp.headers["Content-Type"], "audio/mpeg")
        self.assertEqual(await resp.read(), b"ID3fake-mp3")
        self.assertEqual((await self.client.post("/app/tts", json={"text": "안녕"}, headers=AUTH)).status, 200)

    async def test_content_type_follows_the_produced_format(self):
        for suffix, ctype in ((".wav", "audio/wav"), (".ogg", "audio/ogg"), (".opus", "audio/ogg"),
                              (".m4a", "audio/mp4"), (".flac", "audio/flac")):
            self.core.suffix = suffix
            resp = await self.say(text=f"문장 {suffix}")
            self.assertEqual(resp.status, 200, suffix)
            self.assertEqual(resp.headers["Content-Type"], ctype, suffix)

    async def test_length_limit(self):
        self.assertEqual((await self.say("가" * 1000)).status, 200)
        resp = await self.say("가" * 1001)
        self.assertEqual(resp.status, 400)
        self.assertIn("error", await resp.json())
        for bad in ("", "   ", None, 5):
            self.assertEqual((await self.client.post("/tts", json={"text": bad}, headers=AUTH)).status, 400)
        self.assertEqual((await self.client.post("/tts", data=b"x", headers=AUTH)).status, 400)
        self.assertEqual(len(self.core.calls), 1)

    async def test_core_runs_inside_the_secret_scope_and_off_the_event_loop(self):
        await self.say()
        self.assertEqual(self.core.scoped, [True])
        self.assertNotEqual(self.core.threads[0], threading.get_ident())

    async def test_repeat_is_served_from_the_cache(self):
        a = await (await self.say()).read()
        b = await (await self.say()).read()
        self.assertEqual(a, b)
        self.assertEqual(len(self.core.calls), 1)

    async def test_cache_key_has_text_provider_and_voice(self):
        await self.say()
        self.provider = "openai"
        await self.say()
        self.voice = "other"
        await self.say()
        await self.say("다른 문장")
        self.assertEqual(len(self.core.calls), 4)

    async def test_cache_keeps_the_last_20(self):
        for i in range(21):
            await self.say(f"문장 {i}")
        self.assertEqual(len(self.core.calls), 21)
        await self.say("문장 20")  # newest: still cached
        self.assertEqual(len(self.core.calls), 21)
        await self.say("문장 0")  # oldest: evicted
        self.assertEqual(len(self.core.calls), 22)

    async def test_failure_is_502_and_not_cached(self):
        self.core.error = "boom: provider says no"
        resp = await self.say()
        self.assertEqual(resp.status, 502)
        self.assertEqual(set(await resp.json()), {"error"})
        self.core.error = None
        self.assertEqual((await self.say()).status, 200)
        self.assertEqual(len(self.core.calls), 2)

    async def test_exception_is_502(self):
        self.core.raises = RuntimeError("provider exploded on " + SECRET_TEXT)
        resp = await self.say()
        self.assertEqual(resp.status, 502)
        self.assertNotIn("비밀", await resp.text())
        self.assertEqual(self.cache_files(), [])

    async def test_unsupported_is_501(self):
        self.available = False
        resp = await self.say()
        self.assertEqual(resp.status, 501)
        self.assertIn("error", await resp.json())
        self.assertEqual(self.core.calls, [])

    async def test_missing_core_module_is_501(self):
        def gone():
            raise ImportError("no tts")
        with mock.patch.object(tts, "_core_entry", gone):
            self.assertEqual((await self.say()).status, 501)

    async def test_stuck_provider_times_out_as_502_and_cleans_up(self):
        self.core.delay = 0.6
        with mock.patch.object(tts, "TIMEOUT_S", 0.1):
            t0 = time.monotonic()
            resp = await self.say()
            self.assertLess(time.monotonic() - t0, 0.5)
        self.assertEqual(resp.status, 502)
        await asyncio.sleep(0.9)  # the stuck worker finishes later: its file must not linger
        self.assertEqual(self.cache_files(), [])

    def block_core(self):
        self.core.block = threading.Event()
        self.addCleanup(self.core.block.set)

    async def test_saturated_pool_answers_503_fast(self):
        self.block_core()
        with mock.patch.object(tts, "TIMEOUT_S", 0.1):
            first = [await self.say(f"막힌 문장 {i}") for i in range(tts.POOL_SIZE)]
            self.assertEqual([r.status for r in first], [502] * tts.POOL_SIZE)
            t0 = time.monotonic()
            resp = await self.say("새 문장")
            self.assertLess(time.monotonic() - t0, 0.05)
        self.assertEqual(resp.status, 503)
        self.assertIn("error", await resp.json())
        self.assertEqual((await self.client.get("/tts/info", headers=AUTH)).status, 200)
        self.core.block.set()  # workers free again: service recovers
        await asyncio.sleep(0.2)
        self.core.block = None
        self.assertEqual((await self.say("새 문장")).status, 200)

    async def test_identical_in_flight_requests_make_one_provider_call(self):
        self.core.delay = 0.3
        results = await asyncio.gather(*[self.say() for _ in range(4)])
        self.assertEqual([r.status for r in results], [200] * 4)
        self.assertEqual(len(self.core.calls), 1)

    async def test_retry_after_timeout_joins_the_running_call(self):
        self.core.delay = 0.4
        with mock.patch.object(tts, "TIMEOUT_S", 0.1):
            self.assertEqual((await self.say()).status, 502)
        resp = await self.say()  # the first provider call is still running: join it
        self.assertEqual(resp.status, 200)
        self.assertEqual(len(self.core.calls), 1)

    async def test_late_result_is_cached_after_a_timeout(self):
        self.core.delay = 0.3
        with mock.patch.object(tts, "TIMEOUT_S", 0.1):
            self.assertEqual((await self.say()).status, 502)
        await asyncio.sleep(0.5)
        self.assertEqual((await self.say()).status, 200)
        self.assertEqual(len(self.core.calls), 1)

    async def test_cache_is_bounded_by_bytes_too(self):
        self.core.data = b"x" * 5000
        with mock.patch.object(tts, "CACHE_BYTES", 12000):
            for i in range(3):
                await self.say(f"긴 문장 {i}")
            self.assertEqual(len(self.core.calls), 3)
            await self.say("긴 문장 2")  # newest two fit (10000 <= 12000)
            await self.say("긴 문장 1")
            self.assertEqual(len(self.core.calls), 3)
            await self.say("긴 문장 0")  # evicted by bytes, not by count
            self.assertEqual(len(self.core.calls), 4)

    async def test_temp_files_are_deleted_after_the_response(self):
        await self.say()
        self.assertEqual(self.core.paths and all(p.startswith(str(self.adapter.store.attachments_dir.parent / "tts"))
                                                 for p in self.core.paths), True)
        self.assertEqual(self.cache_files(), [])
        self.core.error = "boom"
        await self.say("실패 문장")
        self.assertEqual(self.cache_files(), [])

    async def test_log_has_provider_length_and_ms_but_never_the_text(self):
        with self.assertLogs("hermes_app.tts", level="DEBUG") as logs:
            await self.say()
            self.core.error = f"failed on {SECRET_TEXT}"
            await self.say("다른 비밀 문장")
        text = "\n".join(logs.output)
        self.assertIn("edge", text)
        self.assertIn("chars=", text)
        self.assertIn("ms=", text)
        self.assertNotIn("비밀", text)
        self.assertNotIn("문장", text)

    async def test_error_body_never_echoes_the_text(self):
        self.core.error = f"failed on {SECRET_TEXT}"
        body = await (await self.say()).text()
        self.assertNotIn("비밀", body)


class TtsInfoTest(TtsTestBase):
    async def test_info(self):
        resp = await self.client.get("/tts/info", headers=AUTH)
        self.assertEqual(resp.status, 200)
        data = await resp.json()
        self.assertEqual({k: data[k] for k in ("provider", "available", "engine", "voice")},
                         {"provider": "edge", "available": True, "engine": "hermes", "voice": "nadine"})
        self.assertEqual(data["voices"], VOICES)
        self.assertEqual((await self.client.get("/app/tts/info", headers=AUTH)).status, 200)

    async def test_info_unavailable(self):
        self.available = False
        self.provider = "elevenlabs"
        data = await (await self.client.get("/tts/info", headers=AUTH)).json()
        self.assertEqual((data["provider"], data["available"]), ("elevenlabs", False))

    async def test_info_runs_in_scope_off_the_loop_and_survives_errors(self):
        def boom():
            raise RuntimeError("config broken")
        with mock.patch.object(tts, "_settings", boom):
            resp = await self.client.get("/tts/info", headers=AUTH)
        self.assertEqual(resp.status, 200)
        data = await resp.json()
        self.assertEqual((data["provider"], data["available"], data["engine"]), (None, False, "hermes"))


class TtsSettingsTest(TtsTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        (self.adapter.store.attachments_dir.parent / "tts-settings.json").unlink()  # back to a fresh install

    async def test_defaults_are_heygen_nadine(self):
        resp = await self.client.get("/tts/settings", headers=AUTH)
        self.assertEqual(resp.status, 200)
        self.assertEqual(await resp.json(), {"engine": "heygen", "voice": "nadine"})
        self.assertEqual((await self.client.get("/tts/settings")).status, 401)
        self.assertEqual((await self.client.put("/tts/settings", json={"engine": "hermes"})).status, 401)

    async def test_put_persists_across_a_new_service(self):
        resp = await self.client.put("/tts/settings", json={"engine": "hermes", "voice": "bram"}, headers=AUTH)
        self.assertEqual(await resp.json(), {"engine": "hermes", "voice": "bram"})
        fresh = tts.Tts(self.adapter.store.attachments_dir.parent / "tts")
        self.assertEqual(fresh._read_settings(), {"engine": "hermes", "voice": "bram"})

    async def test_partial_update_keeps_the_other_field(self):
        await self.client.put("/tts/settings", json={"voice": "tabitha"}, headers=AUTH)
        self.assertEqual(await self.use_engine("hermes"), {"engine": "hermes", "voice": "tabitha"})

    async def test_validation(self):
        for bad in ({"engine": "azure"}, {"voice": "nobody"}, {"voice": 5}, {"engine": 3}, {}):
            resp = await self.client.put("/tts/settings", json=bad, headers=AUTH)
            self.assertEqual(resp.status, 400, bad)
            self.assertIn("error", await resp.json())
        self.assertEqual(await (await self.client.get("/tts/settings", headers=AUTH)).json(),
                         {"engine": "heygen", "voice": "nadine"})

    async def test_voice_list_is_fetched_once_a_day_and_survives_outages(self):
        from hermes_app import server
        svc = self.client.server.app[server._TTS]
        for _ in range(3):
            await self.client.get("/tts/info", headers=AUTH)
            await asyncio.sleep(0.05)  # the background refresh
        self.assertEqual(self.router.model_gets, 1)
        svc._voices_cache = (time.monotonic() - tts.VOICES_TTL_S - 1, ["old"])
        self.router.models_fail = True
        # stale: served at once, the refresh fails in the background and the stale list stays
        self.assertEqual((await (await self.client.get("/tts/info", headers=AUTH)).json())["voices"], ["old"])
        await asyncio.sleep(0.05)
        self.assertEqual((await (await self.client.get("/tts/info", headers=AUTH)).json())["voices"], ["old"])
        svc._voices_cache = None
        self.assertEqual((await (await self.client.get("/tts/info", headers=AUTH)).json())["voices"],
                         tts.FALLBACK_VOICES)

    async def test_info_never_waits_for_the_network(self):
        self.router.models_delay = 0.6
        self.router.voices = ["nadine", "fresh"]
        t0 = time.monotonic()
        data = await (await self.client.get("/tts/info", headers=AUTH)).json()
        self.assertLess(time.monotonic() - t0, 0.3)
        self.assertEqual(data["voices"], tts.FALLBACK_VOICES)
        await asyncio.sleep(0.9)  # the background refresh lands
        data = await (await self.client.get("/tts/info", headers=AUTH)).json()
        self.assertEqual(data["voices"], ["nadine", "fresh"])
        self.assertEqual(self.router.model_gets, 1, "one refresh at a time")

    async def test_info_reports_heygen_availability_without_the_key(self):
        data = await (await self.client.get("/tts/info", headers=AUTH)).json()
        self.assertIs(data["heygen_available"], True)
        self.assertNotIn(SECRET_KEY, json.dumps(data))
        for key in (None, ""):
            with mock.patch.object(tts, "_api_key", lambda key=key: key):
                data = await (await self.client.get("/tts/info", headers=AUTH)).json()
            self.assertIs(data["heygen_available"], False)

        def boom():
            raise RuntimeError("no scope")
        with mock.patch.object(tts, "_api_key", boom):
            data = await (await self.client.get("/tts/info", headers=AUTH)).json()
        self.assertIs(data["heygen_available"], False)

    async def test_settings_file_is_private_and_parallel_puts_both_land(self):
        path = self.adapter.store.attachments_dir.parent / "tts-settings.json"
        await self.use_engine("hermes", "bram")
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
        await asyncio.gather(self.client.put("/tts/settings", json={"engine": "heygen"}, headers=AUTH),
                             self.client.put("/tts/settings", json={"voice": "gareth"}, headers=AUTH))
        self.assertEqual(json.loads(path.read_text()), {"engine": "heygen", "voice": "gareth"})

    async def test_voice_must_be_in_the_fetched_list(self):
        self.router.voices = ["nadine", "newcomer"]
        self.assertEqual((await self.client.put("/tts/settings", json={"voice": "newcomer"}, headers=AUTH)).status, 200)
        self.assertEqual((await self.client.put("/tts/settings", json={"voice": "bram"}, headers=AUTH)).status, 400)

    async def test_info_reports_engine_voice_and_voices(self):
        data = await (await self.client.get("/tts/info", headers=AUTH)).json()
        self.assertEqual((data["engine"], data["voice"], data["provider"]), ("heygen", "nadine", "edge"))
        self.assertEqual(data["voices"], VOICES)


def pcm_wav_fields(wav):
    riff, size, wave = struct.unpack("<4sI4s", wav[:12])
    fmt, fsize, tag, ch, rate, byte_rate, align, bits = struct.unpack("<4sIHHIIHH", wav[12:36])
    data, dsize = struct.unpack("<4sI", wav[36:44])
    return dict(riff=riff, size=size, wave=wave, fmt=fmt, fsize=fsize, tag=tag, ch=ch, rate=rate, byte_rate=byte_rate,
                align=align, bits=bits, data=data, dsize=dsize)


class WavWrapTest(unittest.TestCase):
    def test_header_fields_and_length(self):
        pcm = bytes(range(200)) * 10  # 2000 bytes
        wav = tts.wrap_wav(pcm, "audio/pcm;rate=44100;channels=1")
        f = pcm_wav_fields(wav)
        self.assertEqual((f["riff"], f["wave"], f["fmt"], f["data"]), (b"RIFF", b"WAVE", b"fmt ", b"data"))
        self.assertEqual((f["fsize"], f["tag"], f["ch"], f["rate"], f["bits"]), (16, 1, 1, 44100, 16))
        self.assertEqual((f["byte_rate"], f["align"]), (88200, 2))
        self.assertEqual((f["dsize"], f["size"], len(wav)), (2000, 2036, 2044))
        self.assertEqual(wav[44:], pcm)

    def test_rate_and_channels_come_from_the_content_type(self):
        f = pcm_wav_fields(tts.wrap_wav(b"\0" * 8, "audio/pcm; rate=24000; channels=2"))
        self.assertEqual((f["rate"], f["ch"], f["byte_rate"], f["align"]), (24000, 2, 96000, 4))

    def test_defaults_and_garbage(self):
        for ctype in ("", "audio/pcm", "audio/pcm;rate=abc;channels=", "audio/pcm;rate=0"):
            f = pcm_wav_fields(tts.wrap_wav(b"\0" * 4, ctype))
            self.assertEqual((f["rate"], f["ch"]), (44100, 1), ctype)

    def test_odd_trailing_byte_is_dropped(self):
        wav = tts.wrap_wav(b"\x01\x02\x03", "audio/pcm")
        self.assertEqual(pcm_wav_fields(wav)["dsize"], 2)
        self.assertEqual(len(wav), 46)


class HeygenTest(TtsTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        await self.use_engine("heygen", "nadine")

    async def test_request_shape_and_wav_response(self):
        resp = await self.say()
        self.assertEqual(resp.status, 200)
        self.assertEqual(resp.headers["Content-Type"], "audio/wav")
        wav = await resp.read()
        self.assertEqual(wav, tts.wrap_wav(self.router.body, self.router.ctype))
        self.assertEqual(pcm_wav_fields(wav)["rate"], 44100)
        url, headers, body, timeout = self.router.posts[0]
        self.assertEqual(url, "https://openrouter.ai/api/v1/audio/speech")
        self.assertEqual(body, {"model": "heygen/heygen-voice-1-turbo:free", "input": SECRET_TEXT, "voice": "nadine",
                                "response_format": "pcm"})
        self.assertEqual(headers["Authorization"], f"Bearer {SECRET_KEY}")
        self.assertLess(timeout, tts.TIMEOUT_S)
        self.assertEqual(self.core.calls, [])

    async def test_rate_from_the_response_content_type(self):
        self.router.ctype = "audio/pcm;rate=24000;channels=1"
        wav = await (await self.say()).read()
        self.assertEqual(pcm_wav_fields(wav)["rate"], 24000)

    async def test_cache_key_includes_engine_and_voice(self):
        await self.say()
        await self.say()
        self.assertEqual(len(self.router.posts), 1)
        await self.use_engine("heygen", "bram")
        await self.say()
        self.assertEqual([p[2]["voice"] for p in self.router.posts], ["nadine", "bram"])
        await self.use_engine("hermes")
        await self.say()
        self.assertEqual(len(self.core.calls), 1)
        await self.use_engine("heygen", "bram")
        await self.say()
        self.assertEqual((len(self.router.posts), len(self.core.calls)), (2, 1))

    async def test_429_falls_back_to_core_and_pauses_heygen(self):
        self.router.status, self.router.body = 429, b""
        resp = await self.say()
        self.assertEqual((resp.status, resp.headers["Content-Type"]), (200, "audio/mpeg"))
        self.assertEqual(await resp.read(), b"ID3fake-mp3")
        await self.say("다음 문장")  # inside the cooldown: no second request to the limited model
        self.assertEqual((len(self.router.posts), len(self.core.calls)), (1, 2))

    def svc(self):
        from hermes_app import server
        return self.client.server.app[server._TTS]

    async def test_cooldowns_by_failure_kind(self):
        for status, raises, low, high in ((429, None, 55, 61), (500, None, 10, 16), (503, None, 10, 16),
                                          (200, OSError("reset"), 10, 16), (401, None, 590, 601),
                                          (402, None, 590, 601), (403, None, 590, 601)):
            self.svc()._heygen_blocked_until = 0.0
            self.router.status, self.router.raises = status, raises
            await self.say(f"문장 {status} {bool(raises)}")
            left = self.svc()._heygen_blocked_until - time.monotonic()
            self.assertTrue(low <= left <= high, (status, left))
        posts = len(self.router.posts)
        await self.say("쿨다운 중")
        self.assertEqual(len(self.router.posts), posts, "inside the cooldown HeyGen is skipped")

    async def test_key_lookup_or_scope_failure_falls_back_to_core(self):
        def boom():
            raise RuntimeError("secret scope unavailable")
        with mock.patch.object(tts, "_api_key", boom):
            resp = await self.say()
        self.assertEqual((resp.status, resp.headers["Content-Type"]), (200, "audio/mpeg"))
        self.assertEqual(self.router.posts, [])
        scope_boom = mock.MagicMock(side_effect=RuntimeError("no home"))
        with mock.patch.object(tts, "_scope", scope_boom):
            self.assertEqual((await self.say("다른 문장")).status, 502, "the core path needs the scope too")

    def test_requests_never_follow_redirects(self):
        self.assertIsNone(tts._NoRedirect().redirect_request(None, None, 302, "Found", {}, "https://evil.example/"))

    async def test_fallback_audio_is_not_cached_as_heygen(self):
        self.router.status = 500
        self.assertEqual((await self.say()).headers["Content-Type"], "audio/mpeg")
        await asyncio.sleep(0.05)
        self.svc()._heygen_blocked_until = 0.0  # the cooldown is over
        self.router.status = 200  # heygen recovered
        resp = await self.say()
        self.assertEqual(resp.headers["Content-Type"], "audio/wav", "same sentence tries HeyGen again")
        self.assertEqual((len(self.router.posts), len(self.core.calls)), (2, 1))
        self.assertEqual((await self.say()).headers["Content-Type"], "audio/wav")
        self.assertEqual(len(self.router.posts), 2)  # the HeyGen result is now cached

    async def test_fallback_audio_is_cached_under_the_core_key(self):
        self.router.status = 500
        await self.say()
        await asyncio.sleep(0.05)
        await self.use_engine("hermes")
        await self.say()  # the Hermes engine reuses the core audio
        self.assertEqual(len(self.core.calls), 1)

    async def test_server_error_and_network_failure_fall_back(self):
        for i, (status, raises) in enumerate(((500, None), (503, None), (200, OSError("reset")))):
            self.router.status, self.router.raises = status, raises
            self.assertEqual((await self.say(f"문장 {i}")).status, 200)
        self.assertEqual(len(self.core.calls), 3)

    async def test_empty_or_json_body_falls_back(self):
        self.router.body = b""
        self.assertEqual((await self.say("가")).headers["Content-Type"], "audio/mpeg")
        self.router.body, self.router.ctype = b'{"error":"x"}', "application/json"
        self.assertEqual((await self.say("나")).headers["Content-Type"], "audio/mpeg")

    async def test_timeout_falls_back_to_core(self):
        self.router.raises = TimeoutError("timed out")
        self.assertEqual((await self.say()).headers["Content-Type"], "audio/mpeg")

    async def test_missing_key_falls_back(self):
        with mock.patch.object(tts, "_api_key", lambda: None):
            resp = await self.say()
        self.assertEqual(resp.headers["Content-Type"], "audio/mpeg")
        self.assertEqual(self.router.posts, [])

    async def test_both_failing_is_502(self):
        self.router.status = 500
        self.core.error = "boom"
        resp = await self.say()
        self.assertEqual(resp.status, 502)
        self.assertEqual(set(await resp.json()), {"error"})

    async def test_core_missing_and_heygen_failing_is_502_not_501(self):
        self.router.status = 500
        def gone():
            raise ImportError("no tts")
        with mock.patch.object(tts, "_core_entry", gone), mock.patch.object(tts, "_core_available", gone):
            self.assertEqual((await self.say()).status, 502)

    async def test_heygen_works_even_without_core_tts(self):
        def gone():
            raise ImportError("no tts")
        with mock.patch.object(tts, "_core_available", gone):
            self.assertEqual((await self.say()).status, 200)

    async def test_key_and_text_never_in_logs_or_responses(self):
        self.router.status = 500
        self.router.raises = OSError(f"connect failed Bearer {SECRET_KEY} {SECRET_TEXT}")
        with self.assertLogs("hermes_app.tts", level="DEBUG") as logs:
            resp = await self.say()
            self.router.raises = None
            self.router.status = 200
            await self.say("다른 비밀 문장")
        blob = "\n".join(logs.output) + await resp.text() + json.dumps(await (await self.client.get(
            "/tts/info", headers=AUTH)).json()) + json.dumps(await (await self.client.get(
                "/tts/settings", headers=AUTH)).json())
        self.assertNotIn(SECRET_KEY, blob)
        self.assertNotIn("비밀", blob)
        self.assertIn("heygen", "\n".join(logs.output))
        self.assertIn("chars=", blob)
        self.assertIn("ms=", blob)


if __name__ == "__main__":
    unittest.main()
