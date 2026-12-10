"""Server status (``GET /system``): CPU, memory, disks, top processes, system and Hermes info via psutil.

Read-only. Never sends command lines, environment, user names or full paths. Every blocking call runs off the event
loop; a mount that does not answer (a hung NFS share) only marks its own volume ``unreachable``."""
import asyncio
import logging
import os
import platform
import re
import socket
import subprocess
import threading
import time
from typing import Any, Optional

import psutil

log = logging.getLogger(__name__)

# psutil < 6.0 ran os.pathconf() on every mount inside disk_partitions() (maxfile/maxpath); on a dead NFS mount that
# blocks outside the per-mount probe and would hang the whole response. From 6.0 on it does not, so older versions
# get no disk list (the rest of the response still works).
MIN_PSUTIL = (6, 0)
_psutil_warned = False

PROCESS_BUDGET = 2.2  # seconds for the whole process scan (psutil + ps); /system must answer within 3 s
DISK_TIMEOUT = 1.5  # seconds per mount (all mounts are probed in parallel)
TOP_N = 20
_VERSIONY = re.compile(r"\d+(\.\d+)+")
_SKIP_FOLDERS = {"versions", "bin"}
_HOMES = {"Users", "home"}
_LOCAL_FS = {"apfs", "hfs", "exfat", "msdos", "ntfs", "udf"}
_REMOTE_FS = {"nfs", "smbfs", "afpfs", "webdav"}
_HD_NAME = "Macintosh HD"

_cpu_lock = threading.Lock()
_cpu_primed = False
_procs_primed = False
_probe_lock = threading.Lock()  # guards _probes check-and-set: one probe per mount, even across concurrent requests
_last_good: dict[str, dict] = {}   # mount -> last successful usage numbers
_probes: dict[str, tuple] = {}  # mount -> (thread, box, started_at) of the latest probe (alive = still in statvfs)
_last_procs: Optional[dict] = None   # last completed process lists, served when a scan overruns
_procs_inflight: Optional[asyncio.Future] = None  # the running scan: later requests wait on it, never start another
_DOT_OR_TM = re.compile(r"(^|/)\.|time ?machine", re.I)


def _reset_state() -> None:
    """Forget all module state (tests)."""
    global _cpu_primed, _procs_primed, _psutil_warned, _last_procs, _procs_inflight
    _last_procs = _procs_inflight = None
    _cpu_primed = _procs_primed = _psutil_warned = False
    with _probe_lock:
        _probes.clear()
    _last_good.clear()


def cpu_percent_now() -> float:
    """Utilisation since the previous call. The very first call has no earlier sample (psutil would return 0.0),
    so it measures over a short interval instead."""
    global _cpu_primed
    with _cpu_lock:
        if not _cpu_primed:
            _cpu_primed = True
            return psutil.cpu_percent(interval=0.2)
        return psutil.cpu_percent(interval=None)


def collect_cpu() -> dict:
    try:
        load = [round(x, 2) for x in os.getloadavg()]
    except OSError:
        load = [0.0, 0.0, 0.0]
    logical = psutil.cpu_count(logical=True) or 0
    return {"percent": cpu_percent_now(), "cores_logical": logical,
            "cores_physical": psutil.cpu_count(logical=False) or logical, "load": load}


def collect_memory() -> dict:
    vm, sw = psutil.virtual_memory(), psutil.swap_memory()
    return {"total": vm.total, "used": vm.total - vm.available, "available": vm.available,
            "percent": round((vm.total - vm.available) / vm.total * 100, 1) if vm.total else 0.0,
            "swap_total": sw.total, "swap_used": sw.used, "swap_percent": sw.percent}


# -- disks -------------------------------------------------------------------

def _volumes(parts) -> list[dict]:
    """Candidate volumes after exclusions: [{name, mount, fstype, device, remote}]."""
    mounts = {p.mountpoint: p for p in parts}
    out: list[dict] = []
    hd = mounts.get("/System/Volumes/Data") or mounts.get("/")
    if hd is not None and hd.fstype in _LOCAL_FS:
        out.append({"name": _HD_NAME, "mount": hd.mountpoint, "fstype": hd.fstype, "device": hd.device,
                    "remote": False})
    for p in parts:
        if p.fstype == "autofs" or "cryptexd" in p.mountpoint or not p.mountpoint.startswith("/Volumes/"):
            continue
        if _DOT_OR_TM.search(p.mountpoint[len("/Volumes/"):]):  # hidden and Time Machine mounts
            continue
        if p.fstype not in _LOCAL_FS and p.fstype not in _REMOTE_FS:
            continue
        out.append({"name": os.path.basename(p.mountpoint.rstrip("/")) or p.mountpoint, "mount": p.mountpoint,
                    "fstype": p.fstype, "device": p.device, "remote": p.fstype in _REMOTE_FS})
    return out


def _disk_usage(path: str) -> tuple:
    """(total, used, free, percent) from statvfs. psutil.disk_usage wraps a 64-bit product on macOS NFS mounts
    (a 26 TB share reads as 482 GB total), so the numbers are computed here, the way ``df`` does."""
    st = os.statvfs(path)
    if st.f_bfree > st.f_blocks:  # 32-bit counters wrapped (older Pythons on macOS): nonsense, not a value
        raise OSError("statvfs counters wrapped")
    total, free = st.f_blocks * st.f_frsize, st.f_bavail * st.f_frsize
    used = (st.f_blocks - st.f_bfree) * st.f_frsize
    denom = used + free
    return total, used, free, round(used / denom * 100, 1) if denom else 0.0


def _probe(mount: str, timeout: float) -> Optional[dict]:
    """disk_usage(mount) on a daemon thread; None when it errors or does not answer within ``timeout``."""
    box: dict[str, Any] = {}

    def run():
        try:
            total, used, free, percent = _disk_usage(mount)
            box["v"] = {"total": total, "used": used, "free": free, "percent": percent}
        except Exception:
            box["v"] = None

    t = threading.Thread(target=run, daemon=True, name="hermes-app-disk-probe")
    with _probe_lock:
        prev = _probes.get(mount)
        if prev is not None and prev[0].is_alive():
            pt, pbox, started = prev
            remaining = timeout - (time.monotonic() - started)
            if remaining <= 0:
                return None  # older than the timeout and still hanging: stuck, do not pile up threads
            t, box = pt, pbox  # a healthy probe from another request is still running: share its result
        else:
            _probes[mount] = (t, box, time.monotonic())
            t.start()
            remaining = timeout
    t.join(remaining)
    return box.get("v") if not t.is_alive() else None


def _probe_all(mounts: list[str], timeout: float) -> dict[str, Optional[dict]]:
    deadline = time.monotonic() + timeout
    results: dict[str, Optional[dict]] = {}
    threads = []
    for m in mounts:
        th = threading.Thread(target=lambda m=m: results.__setitem__(m, _probe(m, timeout)), daemon=True)
        threads.append(th)
        th.start()
    for th in threads:
        th.join(max(0.0, deadline - time.monotonic()) + 0.1)
    return {m: results.get(m) for m in mounts}


def _server_key(fstype: str, device: str) -> str:
    """Server part of a remote device, used only to group shares (never sent): NFS ``host:/path``,
    SMB/AFP ``//[user@]host/share``."""
    if device.startswith("//"):
        return device[2:].split("/", 1)[0].rsplit("@", 1)[-1].lower()
    return device.split(":", 1)[0].lower()


def collect_disks(timeout: float = DISK_TIMEOUT) -> list[dict]:
    global _psutil_warned
    if tuple(psutil.version_info[:2]) < MIN_PSUTIL:
        if not _psutil_warned:
            _psutil_warned = True
            log.warning("psutil %s is older than 6.0: disk list disabled (disk_partitions can hang on dead mounts)",
                        psutil.__version__)
        return []
    vols = _volumes(psutil.disk_partitions(all=True))
    usage = _probe_all([v["mount"] for v in vols], timeout)
    rows: list[dict] = []
    nas: dict[tuple, dict] = {}  # (fstype, total, used) -> row: one NAS pool exported as several shares
    for v in vols:
        u = usage.get(v["mount"])
        if u is not None:
            _last_good[v["mount"]] = u
        row = {"name": v["name"], "mount": v["mount"], "fstype": v["fstype"], "shares": [],
               "unreachable": u is None}
        known = u if u is not None else _last_good.get(v["mount"])
        for k in ("total", "used", "free", "percent"):
            row[k] = known[k] if known else None
        if v["remote"]:
            # Same pool = same server and size (used bytes drift between reads); shares that do not answer cannot be compared, so they group by server.
            server = _server_key(v["fstype"], v["device"])
            key = ((v["fstype"], server, u["total"]) if u is not None
                   else (v["fstype"], server, "down"))
            if key in nas:
                nas[key]["shares"].append(v["name"])
                continue
            nas[key] = row
            row["shares"] = [v["name"]]
        rows.append(row)
    for row in nas.values():
        if len(row["shares"]) > 1:
            row["name"] = "NAS"
        else:
            row["shares"] = []
    return rows


# -- processes ---------------------------------------------------------------

def _display_name(exe_of, name: str) -> str:
    """A version-looking name (``2.1.327``) becomes the first folder above its executable that is not a version,
    ``versions`` or ``bin`` (``claude``); only that one word leaves the machine. ``exe_of`` returns the path."""
    if not _VERSIONY.fullmatch(name):
        return name
    try:
        exe = exe_of()
    except Exception:
        return name
    parts = [p for p in exe.split("/")[:-1] if p]
    for i in range(len(parts) - 1, -1, -1):
        folder = parts[i]
        # Never a user name, a home folder or a hidden folder: give up and keep the original name.
        if folder.startswith(".") or folder in _HOMES or (i > 0 and parts[i - 1] in _HOMES):
            return name
        if folder.lower() not in _SKIP_FOLDERS and not _VERSIONY.fullmatch(folder):
            return folder
    return name


def _prime_processes() -> None:
    """Per-process cpu_percent has no baseline on first sight (always 0.0): take one, wait briefly, measure."""
    global _procs_primed
    _procs_primed = True
    for p in psutil.process_iter():
        try:
            p.cpu_percent(None)
        except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError):
            pass
    time.sleep(0.2)


def _ps_rows(pids: set) -> list[dict]:
    """Processes psutil cannot read (root and other users': WindowServer, kernel_task, mds_stores) from
    ``ps -axo pid=,rss=,%cpu=,comm=``, which macOS lets any user run. Only the basename of ``comm`` is used: never
    a path, arguments or user names. ``%cpu`` there is ps' decayed average, the best available without access."""
    try:
        out = subprocess.run(["/bin/ps", "-axo", "pid=,rss=,%cpu=,comm="], capture_output=True, text=True,
                             timeout=1.5, check=True).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    rows = []
    for line in out.splitlines():
        f = line.split(None, 3)
        if len(f) < 4:
            continue
        try:
            pid, rss, cpu = int(f[0]), int(f[1]) * 1024, float(f[2])
        except ValueError:
            continue
        if pid not in pids:
            continue
        comm = f[3].strip()
        name = os.path.basename(comm.rstrip("/")) or comm
        rows.append({"name": _display_name(lambda c=comm: c, name), "cpu": round(cpu, 1), "rss": rss})
    return rows


def collect_processes() -> dict:
    if not _procs_primed:
        _prime_processes()
    rows = []
    denied: set = set()
    for p in psutil.process_iter():
        try:
            with p.oneshot():
                name = p.name()
                cpu = p.cpu_percent(None)
                rss = p.memory_info().rss
            rows.append({"name": _display_name(p.exe, name), "cpu": round(cpu, 1), "rss": rss})
        except psutil.AccessDenied:
            denied.add(p.pid)
        except (psutil.NoSuchProcess, psutil.ZombieProcess, OSError):
            continue
    if denied:
        rows.extend(_ps_rows(denied))
    global _last_procs
    _last_procs = {"top_cpu": sorted(rows, key=lambda r: r["cpu"], reverse=True)[:TOP_N],
                   "top_memory": sorted(rows, key=lambda r: r["rss"], reverse=True)[:TOP_N]}
    return _last_procs


async def _procs_with_budget(loop) -> tuple:
    """(lists, stale). A scan that overruns PROCESS_BUDGET (heavy load) is left to finish on its worker thread;
    the response gets the last good lists (or empty ones) flagged stale. Only one scan runs at a time."""
    global _procs_inflight
    if _procs_inflight is None or _procs_inflight.done():
        fut = _procs_inflight = loop.run_in_executor(None, collect_processes)
        fut.add_done_callback(lambda f: f.cancelled() or f.exception())  # never "exception never retrieved"
    try:
        return await asyncio.wait_for(asyncio.shield(_procs_inflight), PROCESS_BUDGET), False
    except asyncio.TimeoutError:
        return (_last_procs or {"top_cpu": [], "top_memory": []}), True


# -- info --------------------------------------------------------------------

def _hermes_version() -> Optional[str]:
    try:
        import hermes_cli
        return str(hermes_cli.__version__)
    except Exception:
        return None


def collect_system() -> dict:
    mac = platform.mac_ver()[0]
    return {"hostname": socket.gethostname(), "os_version": f"macOS {mac}" if mac else platform.platform(),
            "uptime_s": int(time.time() - psutil.boot_time())}


def _collect_misc(answering: int) -> dict:
    return {"cpu": collect_cpu(), "memory": collect_memory(), "system": collect_system(),
            "hermes": {"version": _hermes_version(), "gateway_uptime_s": int(time.time() - psutil.Process().create_time()),
                       "answering": answering},
            "at": int(time.time())}


async def collect_status(adapter) -> dict:
    """Disk probing, the process scan and the rest run concurrently, so the worst case is the slowest of them."""
    answering = len(getattr(adapter, "_active_sessions", None) or ())
    loop = asyncio.get_running_loop()
    disks, (procs, stale), misc = await asyncio.gather(
        loop.run_in_executor(None, collect_disks), _procs_with_budget(loop),
        loop.run_in_executor(None, _collect_misc, answering))
    out = {**misc, "disks": disks, "processes": procs}
    if stale:
        out["processes_stale"] = True  # extra key only on overrun; clients may ignore it
    return out
