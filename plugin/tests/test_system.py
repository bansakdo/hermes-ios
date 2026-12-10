import asyncio
import json
import os
import time
import unittest
from collections import namedtuple
from unittest import mock

from tests.test_server import AUTH, ServerTestBase  # noqa: F401  (also registers the platform)

import psutil  # noqa: E402

from hermes_app import system  # noqa: E402

Part = namedtuple("Part", "device mountpoint fstype opts")
Usage = namedtuple("Usage", "total used free percent")
GB = 10 ** 9


def part(dev, mnt, fs="apfs"):
    return Part(dev, mnt, fs, "rw")


class FakeProc:
    def __init__(self, pid, name, cpu=0.0, rss=0, exe="/usr/bin/x", gone=False, denied=False):
        self.pid, self._name, self._cpu, self._rss, self._exe = pid, name, cpu, rss, exe
        self._gone, self._denied = gone, denied
        self.info = {}

    def oneshot(self):
        return mock.MagicMock(__enter__=lambda s: s, __exit__=lambda *a: False)

    def name(self):
        if self._gone:
            raise psutil.NoSuchProcess(self.pid)
        return self._name

    def cpu_percent(self, interval=None):
        if self._denied:
            raise psutil.AccessDenied(self.pid)
        return self._cpu

    def memory_info(self):
        return mock.Mock(rss=self._rss)

    def exe(self):
        return self._exe

    def cmdline(self):  # must never be used
        raise AssertionError("cmdline must not be read")


MOUNTS = [
    part("/dev/disk3s1s1", "/"),
    part("/dev/disk3s5", "/System/Volumes/Data"),
    part("/dev/disk3s6", "/System/Volumes/VM"),
    part("/dev/disk3s2", "/System/Volumes/Preboot"),
    part("/dev/disk3s7", "/System/Volumes/Update"),
    part("/dev/disk9s1", "/private/var/run/com.apple.security.cryptexd/mnt/x"),
    part("map auto_home", "/System/Volumes/Data/home", "autofs"),
    part("map -fstab", "/Volumes/media", "autofs"),
    part("nas:/volume1/media", "/Volumes/media", "nfs"),
    part("nas:/volume1/files", "/Volumes/files", "nfs"),
    part("nas:/volume1/docs", "/Volumes/docs", "nfs"),
    part("nas:/volume1/archive", "/Volumes/archive", "nfs"),
    part("/dev/disk5s1", "/Volumes/USB Stick", "exfat"),
]


def usage(path):
    if path.startswith("/Volumes/USB"):
        return (64 * GB, 16 * GB, 48 * GB, 25.0)
    if path.startswith("/Volumes/"):
        return (8000 * GB, 2000 * GB, 6000 * GB, 25.0)
    return (460 * GB, 440 * GB, 20 * GB, 96.0)


class DiskTests(unittest.TestCase):
    def setUp(self):
        system._reset_state()

    def collect(self, parts=MOUNTS, du=usage, timeout=1.5):
        with mock.patch.object(psutil, "disk_partitions", return_value=parts), \
                mock.patch.object(system, "_disk_usage", side_effect=du):
            return system.collect_disks(timeout=timeout)

    def test_exclusions_and_grouping(self):
        disks = self.collect()
        self.assertEqual([d["name"] for d in disks], ["Macintosh HD", "NAS", "USB Stick"])
        hd, nas, usb = disks
        self.assertEqual(hd["mount"], "/System/Volumes/Data")
        self.assertEqual(nas["shares"], ["media", "files", "docs", "archive"])
        self.assertEqual(nas["total"], 8000 * GB)
        self.assertEqual(hd["shares"], [])
        self.assertFalse(any(d["unreachable"] for d in disks))
        self.assertEqual(usb["percent"], 25.0)

    def test_root_used_when_no_data_volume(self):
        disks = self.collect([part("/dev/disk1", "/")])
        self.assertEqual(disks[0]["name"], "Macintosh HD")
        self.assertEqual(disks[0]["mount"], "/")

    def test_hung_mount_is_unreachable_and_fast(self):
        release = __import__("threading").Event()
        self.addCleanup(release.set)

        def du(path):
            if path == "/Volumes/docs":
                release.wait(30)
            return usage(path)

        t0 = time.monotonic()
        disks = self.collect(du=du, timeout=0.3)
        self.assertLess(time.monotonic() - t0, 1.5)
        names = {d["name"]: d for d in disks}
        self.assertTrue(names["Macintosh HD"]["total"] > 0)
        # A share that hangs makes only that share unreachable; the others stay grouped and reachable.
        self.assertTrue(names["docs"]["unreachable"])
        self.assertEqual(names["NAS"]["shares"], ["media", "files", "archive"])
        self.assertFalse(names["NAS"]["unreachable"])
        self.assertFalse(names["Macintosh HD"]["unreachable"])
        self.assertFalse(names["USB Stick"]["unreachable"])

    def test_all_shares_hung_make_one_unreachable_nas_row(self):
        self.collect()  # remember the good values
        release = __import__("threading").Event()
        self.addCleanup(release.set)

        def du(path):
            if path.startswith("/Volumes/") and "USB" not in path:
                release.wait(30)
            return usage(path)

        nas = [d for d in self.collect(du=du, timeout=0.2) if d["name"] == "NAS"]
        self.assertEqual(len(nas), 1)
        self.assertTrue(nas[0]["unreachable"])
        self.assertEqual(nas[0]["shares"], ["media", "files", "docs", "archive"])
        self.assertEqual(nas[0]["percent"], 25.0)

    def test_no_thread_pile_up_on_hung_mount(self):
        import threading
        release, entered = threading.Event(), []
        self.addCleanup(release.set)

        def du(path):
            entered.append(path)
            release.wait(30)
            return usage(path)

        parts = [part("/dev/disk5s1", "/Volumes/USB Stick", "exfat")]
        self.collect(parts, du=du, timeout=0.1)
        base = threading.active_count()
        for _ in range(2):
            disks = self.collect(parts, du=du, timeout=0.1)
            self.assertTrue(disks[0]["unreachable"])
        self.assertEqual(len(entered), 1)
        self.assertEqual(threading.active_count(), base)

    def test_concurrent_requests_start_one_probe(self):
        import threading
        release, entered = threading.Event(), []
        self.addCleanup(release.set)

        def du(path):
            entered.append(path)
            release.wait(30)
            return usage(path)

        parts = [part("/dev/disk5s1", "/Volumes/USB Stick", "exfat")]
        with mock.patch.object(psutil, "disk_partitions", return_value=parts), \
                mock.patch.object(system, "_disk_usage", side_effect=du):
            ts = [threading.Thread(target=system.collect_disks, kwargs={"timeout": 0.3}) for _ in range(6)]
            for t in ts:
                t.start()
            for t in ts:
                t.join()
        self.assertEqual(len(entered), 1)

    def test_overlapping_request_shares_healthy_probe(self):
        import threading
        release, entered = threading.Event(), []

        def du(path):
            entered.append(path)
            release.wait(5)
            return usage(path)

        parts = [part("/dev/disk5s1", "/Volumes/USB Stick", "exfat")]
        results = []
        with mock.patch.object(psutil, "disk_partitions", return_value=parts), \
                mock.patch.object(system, "_disk_usage", side_effect=du):
            ts = [threading.Thread(target=lambda: results.append(system.collect_disks(timeout=1.5))) for _ in range(2)]
            ts[0].start()
            time.sleep(0.1)
            ts[1].start()
            time.sleep(0.1)
            release.set()
            for t in ts:
                t.join()
        self.assertEqual(len(entered), 1)
        self.assertEqual([r[0]["unreachable"] for r in results], [False, False])

    def test_smb_shares_on_one_server_group(self):
        parts = [part("//bob@nas.local/media", "/Volumes/media", "smbfs"),
                 part("//bob@nas.local/music", "/Volumes/music", "smbfs"),
                 part("//bob@other/x", "/Volumes/x", "smbfs")]
        disks = self.collect(parts)
        self.assertEqual([(d["name"], d["shares"]) for d in disks], [("NAS", ["media", "music"]), ("x", [])])
        self.assertNotIn("bob", json.dumps(disks))

    def test_old_psutil_gives_no_disks_and_logs_once(self):
        with mock.patch.object(psutil, "version_info", (5, 9, 8)), \
                mock.patch.object(psutil, "disk_partitions", side_effect=AssertionError("must not be called")), \
                self.assertLogs("hermes_app.system", "WARNING") as cm:
            self.assertEqual(system.collect_disks(), [])
            self.assertEqual(system.collect_disks(), [])
        self.assertEqual(len(cm.records), 1)

    def test_grouping_ignores_exact_used_bytes(self):
        def du(path):
            n = {"media": 1, "files": 2}.get(path.rsplit("/", 1)[1], 0)
            return (8000 * GB, 2000 * GB + n * 4096, 6000 * GB, 25.0)

        parts = [part("nas:/volume1/media", "/Volumes/media", "nfs"),
                 part("nas:/volume1/files", "/Volumes/files", "nfs"),
                 part("other:/volume1/x", "/Volumes/x", "nfs")]
        disks = self.collect(parts, du=du)
        self.assertEqual([(d["name"], d["shares"]) for d in disks],
                         [("NAS", ["media", "files"]), ("x", [])])

    def test_time_machine_and_dot_mounts_excluded(self):
        parts = MOUNTS + [part("/dev/disk6s1", "/Volumes/.timemachine/ABC", "apfs"),
                          part("/dev/disk6s2", "/Volumes/Backups of Mac TimeMachine", "apfs"),
                          part("/dev/disk6s3", "/Volumes/com.apple.TimeMachine.localsnapshots", "apfs"),
                          part("/dev/disk6s4", "/Volumes/.hidden", "apfs"),
                          part("/dev/disk6s5", "/Volumes/Time Machine Backups", "apfs")]
        self.assertEqual([d["name"] for d in self.collect(parts)], ["Macintosh HD", "NAS", "USB Stick"])

    def test_unreachable_keeps_last_value(self):
        self.collect()  # remember the good values
        release = __import__("threading").Event()
        self.addCleanup(release.set)

        def du(path):
            if path.startswith("/Volumes/"):
                release.wait(30)
            return usage(path)

        disks = self.collect(du=du, timeout=0.2)
        usb = [d for d in disks if d["name"] == "USB Stick"][0]
        self.assertTrue(usb["unreachable"])
        self.assertEqual(usb["percent"], 25.0)

    def test_disk_usage_error_is_unreachable(self):
        def du(path):
            if path == "/Volumes/USB Stick":
                raise OSError("io")
            return usage(path)

        usb = [d for d in self.collect(du=du) if d["name"] == "USB Stick"][0]
        self.assertTrue(usb["unreachable"])


class DiskUsageMathTests(unittest.TestCase):
    def test_statvfs_math_survives_huge_nfs(self):
        st = os.statvfs_result((1048576, 512, 52481753088, 9807321488, 9807321488, 0, 0, 0, 2, 255))
        with mock.patch.object(os, "statvfs", return_value=st):
            total, used, free, pct = system._disk_usage("/x")
        self.assertEqual(total, 52481753088 * 512)  # 26.8 TB, not wrapped
        self.assertGreater(total, used)
        self.assertEqual(used + free, total)
        self.assertAlmostEqual(pct, 81.3, places=1)


class ProcessTests(unittest.TestCase):
    def setUp(self):
        system._reset_state()

    def procs(self, items, ps=""):
        out = mock.Mock(stdout=ps)
        with mock.patch.object(psutil, "process_iter", return_value=items), \
                mock.patch.object(system.subprocess, "run", return_value=out):
            return system.collect_processes()

    def test_sorting_limits_and_names_only(self):
        items = [FakeProc(i, f"p{i}", cpu=float(i), rss=(100 - i) * 10) for i in range(1, 31)]
        out = self.procs(items)
        self.assertEqual(len(out["top_cpu"]), 20)
        self.assertEqual(len(out["top_memory"]), 20)
        self.assertEqual(out["top_cpu"][0]["name"], "p30")
        self.assertEqual(out["top_memory"][0]["name"], "p1")
        cpus = [p["cpu"] for p in out["top_cpu"]]
        self.assertEqual(cpus, sorted(cpus, reverse=True))
        rss = [p["rss"] for p in out["top_memory"]]
        self.assertEqual(rss, sorted(rss, reverse=True))
        self.assertEqual(set(out["top_cpu"][0]), {"name", "cpu", "rss"})

    def test_first_call_primes_process_baseline(self):
        p = FakeProc(1, "a", 5.0, 10)
        p.cpu_percent = mock.Mock(return_value=5.0)
        self.procs([p])
        self.assertEqual(p.cpu_percent.call_count, 2)  # baseline, then the measured value
        self.procs([p])
        self.assertEqual(p.cpu_percent.call_count, 3)

    def test_vanished_and_denied_skipped(self):
        items = [FakeProc(1, "ok", 5, 10), FakeProc(2, "gone", gone=True), FakeProc(3, "denied", denied=True)]
        out = self.procs(items)  # ps reports nothing for pid 3
        self.assertEqual([p["name"] for p in out["top_cpu"]], ["ok"])

    def test_denied_processes_come_from_ps_names_only(self):
        ps = ("    1  20000   0.0 /sbin/launchd\n"
              "   88 300000  12.5 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer\n"
              "    0 900000   3.0 kernel_task\n"
              "  500  4096   1.0 /Library/Spotlight/Google Chrome Helper\n"
              "  600  1024   1.0 /Users/bob/.local/share/claude/versions/2.1.3\n"
              "  700  1024   9.0 /nope/not-denied\n")
        items = [FakeProc(1, "launchd", denied=True), FakeProc(88, "WindowServer", denied=True),
                 FakeProc(0, "kernel_task", denied=True), FakeProc(500, "x", denied=True),
                 FakeProc(600, "x", denied=True), FakeProc(9, "ok", 2.0, 5)]
        out = self.procs(items, ps)
        by = {r["name"]: r for r in out["top_memory"]}
        self.assertEqual(set(by), {"launchd", "WindowServer", "kernel_task", "Google Chrome Helper", "claude", "ok"})
        self.assertEqual(by["WindowServer"]["rss"], 300000 * 1024)
        self.assertEqual(by["WindowServer"]["cpu"], 12.5)
        self.assertNotIn("/", json.dumps(out))
        self.assertNotIn("bob", json.dumps(out))

    def test_ps_failure_is_ignored(self):
        with mock.patch.object(psutil, "process_iter", return_value=[FakeProc(1, "a", denied=True)]), \
                mock.patch.object(system.subprocess, "run", side_effect=OSError("no ps")):
            self.assertEqual(system.collect_processes()["top_cpu"], [])

    def test_version_name_becomes_folder_name(self):
        exe = "/Users/someone/.local/share/claude/versions/2.1.327"
        out = self.procs([FakeProc(1, "2.1.327", 1, 5, exe=exe)])
        self.assertEqual(out["top_cpu"][0]["name"], "claude")

    def test_version_name_skips_bin_and_versions(self):
        exe = "/opt/tool/versions/1.2.3/bin/1.2.3"
        out = self.procs([FakeProc(1, "1.2.3", 1, 5, exe=exe)])
        self.assertEqual(out["top_cpu"][0]["name"], "tool")

    def test_version_name_never_leaks_user_or_dot_folder(self):
        for exe in ("/Users/bob/2.1.3", "/Users/bob/.local/2.1.3", "/home/bob/1.2.3", "/Users/2.1.3"):
            out = self.procs([FakeProc(1, "2.1.3", 1, 5, exe=exe)])
            self.assertEqual(out["top_cpu"][0]["name"], "2.1.3", exe)

    def test_version_name_exe_denied_keeps_name(self):
        p = FakeProc(1, "2.1.327", 1, 5)
        p.exe = mock.Mock(side_effect=psutil.AccessDenied(1))
        self.assertEqual(self.procs([p])["top_cpu"][0]["name"], "2.1.327")


class ProcessBudgetTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        system._reset_state()

    async def test_slow_scan_returns_stale_last_good_then_recovers(self):
        import threading
        good = {"top_cpu": [{"name": "a", "cpu": 1.0, "rss": 1}], "top_memory": []}
        system._last_procs = good
        release = threading.Event()
        self.addCleanup(release.set)
        calls = []

        def slow():
            calls.append(1)
            release.wait(5)
            return good

        loop = asyncio.get_running_loop()
        with mock.patch.object(system, "PROCESS_BUDGET", 0.1), mock.patch.object(system, "collect_processes", slow):
            t0 = time.monotonic()
            procs, stale = await system._procs_with_budget(loop)
            self.assertLess(time.monotonic() - t0, 0.5)
            self.assertTrue(stale)
            self.assertEqual(procs, good)
            await system._procs_with_budget(loop)  # still running: no second scan
            self.assertEqual(len(calls), 1)
            release.set()
            procs, stale = await system._procs_with_budget(loop)
            self.assertFalse(stale)

    async def test_status_flags_stale_and_stays_fast(self):
        import threading
        release = threading.Event()
        self.addCleanup(release.set)
        with mock.patch.object(system, "PROCESS_BUDGET", 0.1), \
                mock.patch.object(system, "collect_processes", lambda: release.wait(5)), \
                mock.patch.object(psutil, "disk_partitions", return_value=[]):
            t0 = time.monotonic()
            body = await system.collect_status(None)
        self.assertLess(time.monotonic() - t0, 1.0)
        self.assertTrue(body["processes_stale"])
        self.assertEqual(body["processes"], {"top_cpu": [], "top_memory": []})

    def test_ps_timeout_is_ignored(self):
        with mock.patch.object(psutil, "process_iter", return_value=[FakeProc(1, "a", denied=True)]), \
                mock.patch.object(system.subprocess, "run", side_effect=system.subprocess.TimeoutExpired("ps", 1.5)):
            self.assertEqual(system.collect_processes()["top_cpu"], [])


class CpuTests(unittest.TestCase):
    def setUp(self):
        system._reset_state()

    def test_first_value_is_not_zero(self):
        calls = []

        def cp(interval=None):
            calls.append(interval)
            return 0.0 if interval is None else 37.5

        with mock.patch.object(psutil, "cpu_percent", side_effect=cp):
            self.assertEqual(system.cpu_percent_now(), 37.5)  # primed with a short measurement
            self.assertTrue(system.cpu_percent_now() is not None)
        self.assertIsNotNone(calls[0])
        self.assertIsNone(calls[-1])


class EndpointTests(ServerTestBase):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        system._reset_state()

    async def test_requires_auth(self):
        self.assertEqual((await self.client.get("/system")).status, 401)
        self.assertEqual((await self.client.get("/app/system")).status, 401)

    async def test_shape_and_rules(self):
        with mock.patch.object(psutil, "disk_partitions", return_value=MOUNTS), \
                mock.patch.object(system, "_disk_usage", side_effect=usage), \
                mock.patch.object(psutil, "process_iter",
                                  return_value=[FakeProc(1, "a", 3.0, 100), FakeProc(2, "b", 9.0, 50)]):
            resp = await self.client.get("/system", headers=AUTH)
            self.assertEqual(resp.status, 200)
            body = await resp.json()
            self.assertEqual((await self.client.get("/app/system", headers=AUTH)).status, 200)
        self.assertEqual(set(body), {"cpu", "memory", "disks", "processes", "system", "hermes", "at"})
        self.assertEqual(set(body["cpu"]), {"percent", "cores_logical", "cores_physical", "load"})
        self.assertEqual(len(body["cpu"]["load"]), 3)
        mem = body["memory"]
        self.assertEqual(set(mem), {"total", "used", "available", "percent", "swap_total", "swap_used", "swap_percent"})
        self.assertEqual(mem["used"], mem["total"] - mem["available"])
        self.assertEqual(set(body["disks"][0]), {"name", "mount", "fstype", "total", "used", "free", "percent",
                                                 "shares", "unreachable"})
        self.assertEqual(set(body["processes"]), {"top_cpu", "top_memory"})
        self.assertEqual(body["processes"]["top_cpu"][0]["name"], "b")
        self.assertEqual(set(body["system"]), {"hostname", "os_version", "uptime_s"})
        self.assertEqual(set(body["hermes"]), {"version", "gateway_uptime_s", "answering"})
        self.assertIsInstance(body["hermes"]["answering"], int)
        self.assertNotIn(TOKEN_PLACEHOLDER, json.dumps(body))
        self.assertNotIn(os.environ.get("USER", "\0nouser"), json.dumps(body["processes"]) + json.dumps(body["disks"]))

    async def test_answering_counts_active_sessions(self):
        self.adapter._active_sessions = {"a": object(), "b": object()}
        with mock.patch.object(psutil, "disk_partitions", return_value=[]), \
                mock.patch.object(psutil, "process_iter", return_value=[]):
            body = await (await self.client.get("/system", headers=AUTH)).json()
        self.assertEqual(body["hermes"]["answering"], 2)

    async def test_whole_response_fast_when_mount_hangs(self):
        release = __import__("threading").Event()
        self.addCleanup(release.set)

        def du(path):
            release.wait(30)
            return usage(path)

        with mock.patch.object(psutil, "disk_partitions", return_value=MOUNTS), \
                mock.patch.object(system, "_disk_usage", side_effect=du), \
                mock.patch.object(psutil, "process_iter", return_value=[FakeProc(1, "a", 1, 1)]):
            t0 = time.monotonic()
            resp = await self.client.get("/system", headers=AUTH)
            self.assertEqual(resp.status, 200)
            body = await resp.json()
        self.assertLess(time.monotonic() - t0, 3.0)
        self.assertTrue(all(d["unreachable"] for d in body["disks"]))
        self.assertLess(time.monotonic() - t0, 2.5)


TOKEN_PLACEHOLDER = "secret-token"

if __name__ == "__main__":
    unittest.main()
