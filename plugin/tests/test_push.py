import asyncio
import base64
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from hermes_app import push  # noqa: E402
from hermes_app.push import (ApnsClient, ApnsConfig, Notifier, PushService, build_payload,  # noqa: E402
                             der_to_raw_signature, is_job_failure, merge_settings)
from hermes_app.store import Store  # noqa: E402

TOKEN_A = "a" * 64
TOKEN_B = "b" * 64


def _der(r: int, s: int) -> bytes:
    def integer(v: int) -> bytes:
        raw = v.to_bytes((v.bit_length() + 7) // 8 or 1, "big")
        if raw[0] & 0x80:
            raw = b"\x00" + raw
        return b"\x02" + bytes([len(raw)]) + raw
    body = integer(r) + integer(s)
    return b"\x30" + bytes([len(body)]) + body


def _b64url_decode(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


class FakeRunner:
    """Records (argv, stdin); answers openssl with a DER signature and curl with ``curl_out``."""

    def __init__(self, curl_out=b"\n200", curl_code=0):
        self.calls = []
        self.curl_out, self.curl_code = curl_out, curl_code

    async def __call__(self, argv, data):
        self.calls.append((argv, data))
        if argv[0] == push.OPENSSL:
            return 0, _der(1 << 255 | 5, 7), b""
        return self.curl_code, self.curl_out, b""


class FakeSender:
    def __init__(self, answers=None, error=None):
        self.calls = []
        self.answers = answers or {}
        self.error = error

    async def __call__(self, environment, token, payload):
        self.calls.append((environment, token, payload))
        if self.error is not None:
            raise self.error
        answer = self.answers.get(token, (200, None))
        return answer.get(environment, (200, None)) if isinstance(answer, dict) else answer


class StoreBase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.store = Store(pathlib.Path(self._tmp.name) / "app.db")
        self.addCleanup(self.store.close)


class DeviceStoreTest(StoreBase):
    def test_upsert_defaults_merge_and_delete(self):
        self.store.upsert_device(TOKEN_A, "sandbox", {"jobs": "failures", "bogus": 1})
        [device] = self.store.list_devices()
        self.assertEqual(device, {"token": TOKEN_A, "environment": "sandbox", "settings": {
            "replies": True, "inbox": True, "jobs": "failures", "preview": True, "badge": True}})
        # Re-registering refreshes the environment and keeps settings not sent again.
        self.store.upsert_device(TOKEN_A, "production", {"preview": False})
        [device] = self.store.list_devices()
        self.assertEqual(device["environment"], "production")
        self.assertEqual(device["settings"]["jobs"], "failures")
        self.assertFalse(device["settings"]["preview"])
        self.assertTrue(self.store.update_device_settings(TOKEN_A, {"inbox": False, "jobs": "nope", "badge": "x"}))
        settings = self.store.list_devices()[0]["settings"]
        self.assertFalse(settings["inbox"])
        self.assertEqual(settings["jobs"], "failures")  # invalid values are ignored
        self.assertTrue(settings["badge"])
        self.assertFalse(self.store.update_device_settings(TOKEN_B, {"inbox": False}))
        self.store.delete_device(TOKEN_A)
        self.assertEqual(self.store.list_devices(), [])

    def test_merge_settings_ignores_unknown_and_mistyped(self):
        self.assertEqual(merge_settings(None, None), push.DEFAULT_SETTINGS)
        self.assertEqual(merge_settings({"replies": False}, {"replies": 1, "x": True})["replies"], False)


class PayloadTest(unittest.TestCase):
    def test_full_payload(self):
        p = build_payload("제목", "본문", badge=3, thread_id="chat:c_1", extra={"chat_id": "c_1", "job_id": None})
        self.assertEqual(p, {"chat_id": "c_1", "aps": {"alert": {"title": "제목", "body": "본문"}, "sound": "default",
                                                       "thread-id": "chat:c_1", "badge": 3}})

    def test_no_body_and_no_badge(self):
        p = build_payload("제목", None, badge=None, thread_id="inbox", extra={})
        self.assertNotIn("body", p["aps"]["alert"])
        self.assertNotIn("badge", p["aps"])


class ConfigTest(unittest.TestCase):
    def test_from_env_needs_all_values_and_an_existing_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            key = pathlib.Path(tmp) / "AuthKey_TEST.p8"
            key.write_text("not a real key")
            env = {push.ENV_KEY_PATH: str(key), push.ENV_KEY_ID: "KID", push.ENV_TEAM_ID: "TEAM"}
            config = ApnsConfig.from_env(env.get)
            self.assertEqual((config.key_path, config.key_id, config.team_id, config.topic),
                             (str(key), "KID", "TEAM", "com.bansakdo.hermes"))
            self.assertIsNone(ApnsConfig.from_env({**env, push.ENV_KEY_ID: ""}.get))
            self.assertIsNone(ApnsConfig.from_env({**env, push.ENV_KEY_PATH: str(key) + ".missing"}.get))
            self.assertIsNone(ApnsConfig.from_env(lambda name: None))


class SignatureTest(unittest.TestCase):
    def test_der_to_raw_pads_and_strips(self):
        raw = der_to_raw_signature(_der(1 << 255 | 5, 7))
        self.assertEqual(len(raw), 64)
        self.assertEqual(int.from_bytes(raw[:32], "big"), 1 << 255 | 5)
        self.assertEqual(int.from_bytes(raw[32:], "big"), 7)
        with self.assertRaises(ValueError):
            der_to_raw_signature(b"\x02\x01\x00")


CONFIG = ApnsConfig(key_path="/keys/AuthKey_TEST.p8", key_id="KID123", team_id="TEAM456")


class ApnsClientTest(unittest.IsolatedAsyncioTestCase):
    async def test_jwt_signs_with_key_path_only_and_is_cached(self):
        runner, now = FakeRunner(), [1_000_000.0]
        client = ApnsClient(CONFIG, runner=runner, clock=lambda: now[0])
        token = await client.jwt()
        [(argv, data)] = runner.calls
        self.assertEqual(argv, [push.OPENSSL, "dgst", "-sha256", "-sign", "/keys/AuthKey_TEST.p8"])
        header, claims, sig = token.split(".")
        self.assertEqual(data, f"{header}.{claims}".encode())  # stdin is the signing input, never key material
        self.assertEqual(json.loads(_b64url_decode(header)), {"alg": "ES256", "kid": "KID123"})
        self.assertEqual(json.loads(_b64url_decode(claims)), {"iss": "TEAM456", "iat": 1_000_000})
        self.assertEqual(len(_b64url_decode(sig)), 64)
        now[0] += 49 * 60
        self.assertEqual(await client.jwt(), token)
        self.assertEqual(len(runner.calls), 1)
        now[0] += 2 * 60  # past 50 minutes: signed again
        await client.jwt()
        self.assertEqual(len(runner.calls), 2)

    async def test_send_uses_environment_host_and_keeps_secrets_off_argv(self):
        runner = FakeRunner(curl_out=b'{"reason":"BadDeviceToken"}\n400')
        client = ApnsClient(CONFIG, runner=runner, clock=lambda: 1_000_000.0)
        status, reason = await client("sandbox", TOKEN_A, {"aps": {"alert": {"title": "\"따옴표\" \\ 끝"}}})
        self.assertEqual((status, reason), (400, "BadDeviceToken"))
        argv, data = runner.calls[-1]
        self.assertEqual(argv[0], push.CURL)
        self.assertIn("--http2", argv)
        joined = " ".join(argv)
        self.assertNotIn("bearer", joined)
        self.assertNotIn(TOKEN_A, joined)
        config = data.decode()
        self.assertIn(f'url = "https://api.sandbox.push.apple.com/3/device/{TOKEN_A}"', config)
        self.assertIn('header = "apns-topic: com.bansakdo.hermes"', config)
        self.assertIn("authorization: bearer ", config)
        await client("production", TOKEN_A, {})
        self.assertIn("https://api.push.apple.com/3/device/", runner.calls[-1][1].decode())

    async def test_curl_failure_raises(self):
        client = ApnsClient(CONFIG, runner=FakeRunner(curl_code=7), clock=lambda: 1.0)
        with self.assertRaises(RuntimeError):
            await client("production", TOKEN_A, {})

    async def test_expired_provider_token_is_resigned_and_retried_once(self):
        answers = [b'{"reason":"ExpiredProviderToken"}\n403', b"\n200"]

        class Runner(FakeRunner):
            async def __call__(self, argv, data):
                if argv[0] == push.CURL:
                    self.curl_out = answers.pop(0) if answers else b'{"reason":"ExpiredProviderToken"}\n403'
                return await super().__call__(argv, data)

        runner = Runner()
        client = ApnsClient(CONFIG, runner=runner, clock=lambda: 1.0)
        self.assertEqual(await client("production", TOKEN_A, {}), (200, None))
        kinds = [argv[0] for argv, _ in runner.calls]
        self.assertEqual(kinds, [push.OPENSSL, push.CURL, push.OPENSSL, push.CURL])
        # Rejected again after the retry: no third attempt.
        self.assertEqual((await client("production", TOKEN_A, {}))[0], 403)
        self.assertEqual(sum(1 for k, _ in runner.calls if k[0] == push.CURL), 4)

    async def test_concurrent_sends_share_one_jwt(self):
        class SlowRunner(FakeRunner):
            async def __call__(self, argv, data):
                if argv[0] == push.OPENSSL:
                    await asyncio.sleep(0.01)
                return await super().__call__(argv, data)

        runner = SlowRunner()
        client = ApnsClient(CONFIG, runner=runner, clock=lambda: 1.0)
        tokens = await asyncio.gather(*(client.jwt() for _ in range(5)))
        self.assertEqual(len(set(tokens)), 1)
        self.assertEqual(sum(1 for argv, _ in runner.calls if argv[0] == push.OPENSSL), 1)

    async def test_curl_ignores_curlrc(self):
        runner = FakeRunner()
        await ApnsClient(CONFIG, runner=runner, clock=lambda: 1.0)("production", TOKEN_A, {})
        argv = runner.calls[-1][0]
        self.assertEqual(argv[:2], [push.CURL, "-q"])

    @unittest.skipUnless(os.path.exists(push.OPENSSL), "no system openssl")
    async def test_real_openssl_signature_verifies(self):
        # A throwaway key made here (never the real APNs key): sign through ApnsClient, verify with openssl.
        with tempfile.TemporaryDirectory() as tmp:
            key = os.path.join(tmp, "test.pem")
            pub = os.path.join(tmp, "test.pub")
            subprocess.run([push.OPENSSL, "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key],
                           check=True, capture_output=True)
            subprocess.run([push.OPENSSL, "ec", "-in", key, "-pubout", "-out", pub], check=True, capture_output=True)
            client = ApnsClient(ApnsConfig(key_path=key, key_id="K", team_id="T"))
            header, claims, sig = (await client.jwt()).split(".")
            raw = _b64url_decode(sig)
            der = _der(int.from_bytes(raw[:32], "big"), int.from_bytes(raw[32:], "big"))
            sig_path = os.path.join(tmp, "sig.der")
            pathlib.Path(sig_path).write_bytes(der)
            result = subprocess.run([push.OPENSSL, "dgst", "-sha256", "-verify", pub, "-signature", sig_path],
                                    input=f"{header}.{claims}".encode(), capture_output=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


def _all(_settings):
    return True


class PushServiceTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.store = Store(pathlib.Path(self._tmp.name) / "app.db")
        self.addCleanup(self.store.close)

    async def test_no_config_sends_nothing(self):
        self.store.upsert_device(TOKEN_A, "sandbox", {})
        sender = FakeSender()
        await PushService(None, self.store, sender=sender).send(
            "reply", "t", "b", thread_id="x", extra={}, filter=_all)
        self.assertEqual(sender.calls, [])

    async def test_claim_is_asked_per_device_right_before_its_send(self):
        self.store.upsert_device(TOKEN_A, "sandbox", {})
        self.store.upsert_device(TOKEN_B, "sandbox", {})
        self.store.upsert_device("c" * 64, "sandbox", {"replies": False})
        sender, asked = FakeSender(), []

        def claim(token):
            asked.append((token, len(sender.calls)))
            return token != TOKEN_A

        await PushService(CONFIG, self.store, sender=sender).send(
            "room", "t", "b", thread_id="x", extra={}, filter=lambda s: s["replies"], claim=claim)
        self.assertEqual([t for t, _ in asked], [d["token"] for d in self.store.list_devices()][:2])
        self.assertEqual([token for _, token, _ in sender.calls], [TOKEN_B])

    async def test_per_device_preview_badge_and_filter(self):
        self.store.add_inbox_item("cron", "x", "y")
        self.store.upsert_device(TOKEN_A, "sandbox", {})
        self.store.upsert_device(TOKEN_B, "production", {"preview": False, "badge": False})
        self.store.upsert_device("c" * 64, "production", {"replies": False})
        sender = FakeSender()
        await PushService(CONFIG, self.store, sender=sender).send(
            "approval", "승인 요청: rm -rf", "설명", thread_id="inbox", extra={"inbox_id": "i_1"},
            filter=lambda s: s["replies"], private_title="승인 요청")
        self.assertEqual([(e, t) for e, t, _ in sender.calls], [("sandbox", TOKEN_A), ("production", TOKEN_B)])
        a, b = sender.calls[0][2], sender.calls[1][2]
        self.assertEqual(a["aps"]["alert"], {"title": "승인 요청: rm -rf", "body": "설명"})
        self.assertEqual(a["aps"]["badge"], 1)
        self.assertEqual((a["kind"], a["inbox_id"]), ("approval", "i_1"))
        self.assertEqual(b["aps"]["alert"], {"title": "승인 요청"})
        self.assertNotIn("badge", b["aps"])

    async def test_gone_devices_are_deleted(self):
        self.store.upsert_device(TOKEN_A, "sandbox", {})
        self.store.upsert_device(TOKEN_B, "sandbox", {})
        self.store.upsert_device("c" * 64, "sandbox", {})
        self.store.upsert_device("d" * 64, "sandbox", {})
        sender = FakeSender({TOKEN_A: (410, "Unregistered"), TOKEN_B: (400, "BadDeviceToken"),
                             "c" * 64: (500, "InternalServerError")})
        await PushService(CONFIG, self.store, sender=sender).send("reply", "t", "b", thread_id="x", extra={},
                                                                  filter=_all)
        self.assertEqual(sorted(d["token"] for d in self.store.list_devices()), ["c" * 64, "d" * 64])

    async def test_bad_device_token_tries_the_other_environment(self):
        moved, kept = "c" * 64, "d" * 64
        self.store.upsert_device(TOKEN_A, "production", {"jobs": "failures"})
        self.store.upsert_device(moved, "sandbox", {})
        self.store.upsert_device(kept, "production", {})
        sender = FakeSender({TOKEN_A: {"production": (400, "BadDeviceToken"), "sandbox": (200, None)},
                             moved: {"sandbox": (400, "BadDeviceToken"), "production": (200, None)},
                             kept: {"production": (400, "BadDeviceToken"), "sandbox": (503, "ServiceUnavailable")}})
        await PushService(CONFIG, self.store, sender=sender).send("reply", "t", "b", thread_id="x", extra={},
                                                                  filter=_all)
        devices = {d["token"]: d for d in self.store.list_devices()}
        self.assertEqual(devices[TOKEN_A]["environment"], "sandbox")
        self.assertEqual(devices[TOKEN_A]["settings"]["jobs"], "failures")
        self.assertEqual(devices[moved]["environment"], "production")
        self.assertEqual(devices[kept]["environment"], "production")  # other host failed otherwise: kept as is
        self.assertEqual([(e, t[:1]) for e, t, _ in sender.calls],
                         [("production", "a"), ("sandbox", "a"), ("sandbox", "c"), ("production", "c"),
                          ("production", "d"), ("sandbox", "d")])

    async def test_unregistered_is_not_retried(self):
        self.store.upsert_device(TOKEN_A, "production", {})
        sender = FakeSender({TOKEN_A: (410, "Unregistered")})
        await PushService(CONFIG, self.store, sender=sender).send("reply", "t", "b", thread_id="x", extra={},
                                                                  filter=_all)
        self.assertEqual(len(sender.calls), 1)
        self.assertEqual(self.store.list_devices(), [])

    async def test_sender_errors_never_escape(self):
        self.store.upsert_device(TOKEN_A, "sandbox", {})
        self.store.upsert_device(TOKEN_B, "sandbox", {})
        sender = FakeSender(error=RuntimeError("openssl signing failed"))
        with self.assertLogs("hermes_app.push", "WARNING") as logs:
            await PushService(CONFIG, self.store, sender=sender).send("reply", "t", "b", thread_id="x", extra={},
                                                                      filter=_all)
        self.assertEqual(len(sender.calls), 2)  # one bad send does not stop the next device
        self.assertTrue(all(TOKEN_A not in line and TOKEN_B not in line for line in logs.output))
        self.assertEqual(len(self.store.list_devices()), 2)

    async def test_filter_or_store_errors_never_escape(self):
        self.store.upsert_device(TOKEN_A, "sandbox", {})

        def boom(_settings):
            raise KeyError("x")
        await PushService(CONFIG, self.store, sender=FakeSender()).send("reply", "t", "b", thread_id="x", extra={},
                                                                        filter=boom)


FAILURE_BODY = ("⚠️ Cron 'NAS 감시' failed: the model service timed out. See the full run with "
                "`hermes cron runs j1`.")


class JobFailureTest(unittest.TestCase):
    def test_core_failure_notices(self):
        for body in (FAILURE_BODY, "  ⚠ Cron 'x' failed: boom", "⛔ Cron 'x' did not run: missing key. Nothing was charged.",
                     "⚠️ Cron 'NAS 감시' failed: its script timed out. No model was invoked.",
                     "⚠️ Cron 'NAS 감시' ran, but delivering its result failed: timeout. The output is saved under x.",
                     "⚠️ Cron 'x' ran, but its result may not have been delivered: sender died."):
            self.assertTrue(is_job_failure({"body": body}), body)

    def test_ordinary_results(self):
        for body in ("디스크 정상", "", None, "요약\n⚠️ Cron 'x' failed: quoted later", "⚠️ 디스크 90%",
                     "Cron 'x' failed", "⚠️ Cron 'x' ran, but nothing changed"):
            self.assertFalse(is_job_failure({"body": body}), body)


class NotifierTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.store = Store(pathlib.Path(self._tmp.name) / "app.db")
        self.addCleanup(self.store.close)
        self.sender = FakeSender()
        self.service = PushService(CONFIG, self.store, sender=self.sender)
        self.connected = False
        self.now = 1000.0
        self.notifier = Notifier(lambda: self.service, lambda: self.connected, clock=lambda: self.now)
        self.store.upsert_device(TOKEN_A, "sandbox", {})

    async def _sent(self, task):
        if task is not None:
            await task
        calls, self.sender.calls = self.sender.calls, []
        return [payload for _env, _token, payload in calls]

    def _item(self, kind="cron", title="NAS 감시", body="디스크 정상", job="j1", **extra):
        return {"id": f"i_{self.now}", "kind": kind, "title": title, "body": body, "source_job": job,
                "prompt_id": None, **extra}

    async def test_reply_skipped_while_app_connected(self):
        self.connected = True
        self.assertIsNone(self.notifier.reply_finished("c_1", "대화", "답장", "success"))
        self.connected = False
        [p] = await self._sent(self.notifier.reply_finished("c_1", "대화", "가" * 300, "success"))
        self.assertEqual(p["aps"]["alert"]["title"], "대화")
        self.assertEqual(len(p["aps"]["alert"]["body"]), 140)
        self.assertEqual((p["chat_id"], p["kind"], p["aps"]["thread-id"]), ("c_1", "reply", "chat:c_1"))

    async def test_reply_failure_cancel_and_empty(self):
        [p] = await self._sent(self.notifier.reply_finished("c_1", None, None, "failure"))
        self.assertEqual(p["aps"]["alert"], {"title": "답장 실패 · Hermes"})
        self.assertIsNone(self.notifier.reply_finished("c_1", "대화", "답장", "cancelled"))
        self.assertIsNone(self.notifier.reply_finished("c_1", "대화", "  ", "success"))

    async def test_reply_setting_off(self):
        self.store.update_device_settings(TOKEN_A, {"replies": False})
        self.assertEqual(await self._sent(self.notifier.reply_finished("c_1", "대화", "답장", "success")), [])

    async def test_inbox_repeat_suppressed_for_ten_minutes(self):
        item = self._item(kind="notice", title="게이트웨이 경고", job=None)
        [p] = await self._sent(self.notifier.inbox_created(item))
        self.assertEqual((p["inbox_id"], p["kind"], p["aps"]["alert"]["title"]), (item["id"], "notice", "게이트웨이 경고"))
        self.assertIsNone(self.notifier.inbox_created(self._item(kind="notice", title="게이트웨이 경고", job=None)))
        self.now += 9 * 60
        self.assertIsNone(self.notifier.inbox_created(self._item(kind="notice", title="게이트웨이 경고", job=None)))
        # A different key is not affected.
        self.assertEqual(len(await self._sent(self.notifier.inbox_created(
            self._item(kind="notice", title="다른 경고", job=None)))), 1)
        self.now += 60  # 10 minutes after the first send
        self.assertEqual(len(await self._sent(self.notifier.inbox_created(
            self._item(kind="notice", title="게이트웨이 경고", job=None)))), 1)

    async def test_burst_in_the_same_minute_sends_once(self):
        tasks = [self.notifier.inbox_created(self._item()) for _ in range(5)]
        self.assertEqual(sum(t is not None for t in tasks), 1)
        self.assertEqual(len(await self._sent(next(t for t in tasks if t))), 1)

    async def test_hourly_repeat_sends_every_time(self):
        for _ in range(3):
            self.assertEqual(len(await self._sent(self.notifier.inbox_created(self._item(body=FAILURE_BODY)))), 1)
            self.now += 3600

    async def test_prompt_cards_always_notify(self):
        for _ in range(3):
            [p] = await self._sent(self.notifier.inbox_created(
                self._item(kind="approval", title="승인 요청: rm x", body="설명", job=None, prompt_id="p_1")))
            self.assertEqual(p["aps"]["alert"]["title"], "승인 요청: rm x")
        self.store.update_device_settings(TOKEN_A, {"preview": False})
        [p] = await self._sent(self.notifier.inbox_created(
            self._item(kind="clarify", title="질문: 어느 쪽?", body="어느 쪽?", job=None, prompt_id="p_2")))
        self.assertEqual(p["aps"]["alert"], {"title": "질문"})

    async def test_job_titles_and_job_setting(self):
        [p] = await self._sent(self.notifier.inbox_created(self._item()))
        self.assertEqual(p["aps"]["alert"], {"title": "작업 완료 · NAS 감시", "body": "디스크 정상"})
        self.assertEqual((p["job_id"], p["kind"], p["aps"]["thread-id"]), ("j1", "job", "job:j1"))
        self.assertTrue(p["inbox_id"].startswith("i_"))  # the app opens the result item first
        [p] = await self._sent(self.notifier.inbox_created(self._item(job="j2", title="백업", body=FAILURE_BODY)))
        self.assertEqual(p["aps"]["alert"]["title"], "작업 실패 · 백업")
        self.store.update_device_settings(TOKEN_A, {"jobs": "failures"})
        self.assertEqual(await self._sent(self.notifier.inbox_created(self._item(job="j3", title="c"))), [])
        self.assertEqual(len(await self._sent(self.notifier.inbox_created(
            self._item(job="j4", title="d", body=FAILURE_BODY)))), 1)
        self.store.update_device_settings(TOKEN_A, {"jobs": "off"})
        self.assertEqual(await self._sent(self.notifier.inbox_created(
            self._item(job="j5", title="e", body=FAILURE_BODY))), [])

    async def test_failure_right_after_completion_is_not_suppressed(self):
        self.assertEqual(len(await self._sent(self.notifier.inbox_created(self._item()))), 1)
        [p] = await self._sent(self.notifier.inbox_created(self._item(body=FAILURE_BODY)))
        self.assertEqual(p["aps"]["alert"]["title"], "작업 실패 · NAS 감시")
        self.assertIsNone(self.notifier.inbox_created(self._item(body=FAILURE_BODY)))
        self.assertIsNone(self.notifier.inbox_created(self._item()))

    async def test_memory_cards_limited_to_three_a_minute(self):
        def memory(i):
            return self._item(kind="memory", title=f"기억 추가 · {i}", body="x", job=None, prompt_id=f"p_{i}")
        tasks = [self.notifier.inbox_created(memory(i)) for i in range(5)]
        self.assertEqual([t is not None for t in tasks], [True, True, True, False, False])
        for t in tasks[:3]:
            await t
        self.sender.calls.clear()
        # Approval and question cards are never limited.
        for i in range(4):
            self.assertIsNotNone(self.notifier.inbox_created(
                self._item(kind="approval", title="승인 요청: x", job=None, prompt_id=f"a_{i}")))
        self.now += 59
        self.assertIsNone(self.notifier.inbox_created(memory(6)))
        self.now += 1  # the minute is over
        self.assertIsNotNone(self.notifier.inbox_created(memory(7)))
        await asyncio.gather(*list(self.notifier._tasks))

    async def test_inbox_off_keeps_job_results(self):
        self.store.update_device_settings(TOKEN_A, {"inbox": False})
        self.assertEqual(len(await self._sent(self.notifier.inbox_created(self._item()))), 1)
        self.assertEqual(await self._sent(self.notifier.inbox_created(self._item(kind="notice", job=None))), [])
        self.assertEqual(await self._sent(self.notifier.inbox_created(
            self._item(kind="approval", job=None, prompt_id="p_1"))), [])
        self.store.update_device_settings(TOKEN_A, {"inbox": True, "jobs": "off"})
        self.assertEqual(len(await self._sent(self.notifier.inbox_created(
            self._item(kind="notice", title="n", job=None)))), 1)

    async def test_disabled_service_and_bad_items_do_nothing(self):
        self.service = PushService(None, self.store)
        self.assertIsNone(self.notifier.inbox_created(self._item()))
        self.assertIsNone(self.notifier.reply_finished("c", "t", "x", "success"))
        self.assertIsNone(self.notifier.inbox_created({"bogus": True}))

    def test_outside_a_loop_does_nothing(self):
        self.assertIsNone(self.notifier.reply_finished("c", "t", "x", "success"))


if __name__ == "__main__":
    unittest.main()


class PlainTextTest(unittest.TestCase):
    """Notification previews show the words without Markdown marks (a banner renders no Markdown)."""

    def p(self, text):
        return push._preview(text)

    def test_bold_and_list_marks_go(self):
        self.assertEqual(self.p("네, **백업 확인 후 정리**했습니다.\n- **처리:** 5건 완료"),
                         "네, 백업 확인 후 정리했습니다. 처리: 5건 완료")

    def test_headings_quotes_rules_and_numbered_lists(self):
        self.assertEqual(self.p("## 요약\n> 인용문\n---\n1. 첫째\n2) 둘째\n- [x] 끝난 일"),
                         "요약 인용문 첫째 둘째 끝난 일")

    def test_links_images_code_and_tables(self):
        text = "[출처](https://a.com/x_(y)) ![그림](i.png) `run.sh` 실행\n```bash\nls -la\n```\n| 항목 | 값 |\n|---|:---:|\n| a | b |"
        self.assertEqual(self.p(text), "출처 그림 run.sh 실행 ls -la 항목 값 a b")

    def test_italic_strike_without_touching_snake_case_or_math(self):
        self.assertEqual(self.p("*기울임* _밑줄_ ~~취소~~ snake_case_name 2 * 3 * 4"),
                         "기울임 밑줄 취소 snake_case_name 2 * 3 * 4")

    def test_length_limit_counts_the_plain_text(self):
        body = self.p("**" + "가" * 200 + "**")
        self.assertEqual(len(body), push.PREVIEW_LEN)
        self.assertTrue(body.endswith("…"))
        self.assertNotIn("*", body)

    def test_dunder_names_stay_and_long_blank_runs_are_fast(self):
        import time
        self.assertEqual(self.p("__init__.py 파일과 __굵게__"), "__init__.py 파일과 굵게")
        start = time.monotonic()
        self.p(" " * 50000 + "x" + "[" * 50000)
        self.assertLess(time.monotonic() - start, 0.5)
