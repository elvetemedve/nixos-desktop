"""Logs VirtualDJ's memory while it runs, to see if GPU buffers pile up.

Waits for virtualdj.exe, adds a line every 10 seconds (or every [seconds]
given as the argument) to ~/Documents/vdj-memory-<date>-<time>.csv, and when
VirtualDJ exits prints how each kind of memory grew.

It only reads /proc, at idle priority, and leaves out what could disturb
VirtualDJ while it plays: smaps takes the process's memory lock, and a GPU
driver's fdinfo queries the driver. KWin's file descriptors cannot be read
without privileges, so only its totals are logged.
"""
import csv
import os
import signal
import statistics
import sys
import time
from datetime import datetime

VDJ = {"virtualdj.exe"}
KWIN = {".kwin_wayland-w", "kwin_wayland"}
FIELDS = [
    "time", "seconds",
    "available_mb", "shmem_mb", "gpu_active_mb", "gpu_pool_mb",
    "vdj_anon_mb", "vdj_shmem_mb", "vdj_fds",
    "vdj_buffers", "vdj_buffer_mb",
    "kwin_anon_mb", "kwin_shmem_mb",
]
REPORT = [
    ("GPU memory, whole system", "gpu_active_mb"),
    ("VirtualDJ's GPU buffers", "vdj_buffer_mb"),
    ("VirtualDJ's shared memory", "vdj_shmem_mb"),
    ("VirtualDJ's private memory", "vdj_anon_mb"),
    ("KWin's shared memory", "kwin_shmem_mb"),
    ("KWin's private memory", "kwin_anon_mb"),
]
# Loading a skin and tracks is not growth.
WARM_UP = 300
SHORTEST_USEFUL = 900
# What comes back once VirtualDJ has gone is worth recording too.
AFTER_EXIT = 30
MB = 1024 * 1024


def read(path):
    try:
        with open(path) as f:
            return f.read()
    except (OSError, UnicodeDecodeError):
        return ""


def fields(text):
    """The numbers in meminfo, status, vmstat or fdinfo, by name."""
    out = {}
    for line in text.splitlines():
        parts = line.replace(":", " ", 1).split()
        if len(parts) >= 2 and parts[1].isdigit():
            out[parts[0]] = int(parts[1])
    return out


def alive(pid, names):
    if read(f"/proc/{pid}/comm").strip().lower() not in names:
        return False
    stat = read(f"/proc/{pid}/stat").rsplit(")", 1)[-1].split()
    return bool(stat) and stat[0] != "Z"


def find(names):
    """The oldest of this user's processes with one of these names."""
    best = None
    for entry in os.scandir("/proc"):
        pid = entry.name
        if not pid.isdigit() or not alive(pid, names):
            continue
        if fields(read(f"/proc/{pid}/status")).get("Uid") != os.getuid():
            continue
        stat = read(f"/proc/{pid}/stat").rsplit(")", 1)[-1].split()
        if len(stat) > 19 and (best is None or int(stat[19]) < best[0]):
            best = (int(stat[19]), pid)
    return best[1] if best else None


def buffers(pid):
    """How many fds the process has, and its GPU buffers' sizes by inode."""
    sizes = {}
    count = 0
    try:
        entries = list(os.scandir(f"/proc/{pid}/fd"))
    except OSError:
        return 0, sizes
    for entry in entries:
        count += 1
        try:
            if "dmabuf" not in os.readlink(entry.path):
                continue
            inode = os.stat(entry.path).st_ino
        except OSError:
            continue
        info = fields(read(f"/proc/{pid}/fdinfo/{entry.name}"))
        sizes[inode] = info.get("size", 0)
    return count, sizes


def sample(seconds, vdj, kwin):
    mem = fields(read("/proc/meminfo"))
    vm = fields(read("/proc/vmstat"))
    who = fields(read(f"/proc/{vdj}/status"))
    wm = fields(read(f"/proc/{kwin}/status")) if kwin else {}
    count, sizes = buffers(vdj)
    return {
        "time": datetime.now().strftime("%H:%M:%S"),
        "seconds": round(seconds),
        "available_mb": mem.get("MemAvailable", 0) // 1024,
        "shmem_mb": mem.get("Shmem", 0) // 1024,
        "gpu_active_mb": vm.get("nr_gpu_active", 0) * 4 // 1024,
        "gpu_pool_mb": vm.get("nr_gpu_reclaim", 0) * 4 // 1024,
        "vdj_anon_mb": who.get("RssAnon", 0) // 1024,
        "vdj_shmem_mb": who.get("RssShmem", 0) // 1024,
        "vdj_fds": count,
        "vdj_buffers": len(sizes),
        "vdj_buffer_mb": sum(sizes.values()) // MB,
        "kwin_anon_mb": wm.get("RssAnon", 0) // 1024,
        "kwin_shmem_mb": wm.get("RssShmem", 0) // 1024,
    }


def per_hour(rows, key):
    xs = [r["seconds"] / 3600 for r in rows]
    ys = [r[key] for r in rows]
    mx, my = statistics.fmean(xs), statistics.fmean(ys)
    spread = sum((x - mx) ** 2 for x in xs)
    if not spread:
        return 0
    return sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / spread


def report(rows, path):
    print()
    if not rows:
        print("VirtualDJ was not sampled.")
        return
    length = rows[-1]["seconds"]
    print(f"VirtualDJ logged for {length // 3600} h "
          f"{length % 3600 // 60} min.")
    settled = [r for r in rows if r["seconds"] >= WARM_UP]
    if length < SHORTEST_USEFUL or len(settled) < 10:
        print("Too short to tell growth from start-up.")
    else:
        fourth = max(1, len(settled) // 4)
        print("After the first 5 minutes (median of the first and last "
              "quarter, trend):")
        for label, key in REPORT:
            first = statistics.median(r[key] for r in settled[:fourth])
            last = statistics.median(r[key] for r in settled[-fourth:])
            print(f"  {label:27}{first:7.0f} -> {last:6.0f} MB"
                  f"{per_hour(settled, key):+9.0f} MB/h")
        first = statistics.median(r["vdj_buffers"] for r in settled[:fourth])
        last = statistics.median(r["vdj_buffers"] for r in settled[-fourth:])
        print(f"  {'VirtualDJ buffers open':27}{first:7.0f} -> {last:6.0f}")
    print(f"Lowest available memory: "
          f"{min(r['available_mb'] for r in rows)} MB.")
    print(f"Log: {path}")


def interrupted(*_):
    raise KeyboardInterrupt


def main():
    interval = 10.0
    if len(sys.argv) > 2:
        sys.exit("usage: vdj-memory-log [seconds between samples]")
    if len(sys.argv) == 2:
        try:
            interval = float(sys.argv[1])
        except ValueError:
            interval = 0
        if interval <= 0:
            sys.exit("usage: vdj-memory-log [seconds between samples]")

    os.nice(19)
    try:
        os.sched_setscheduler(0, os.SCHED_IDLE, os.sched_param(0))
    except OSError:
        pass
    signal.signal(signal.SIGTERM, interrupted)

    rows = []
    path = None
    try:
        vdj = find(VDJ)
        if not vdj:
            print("Waiting for VirtualDJ to start. Ctrl+C to give up.",
                  flush=True)
        while not vdj:
            time.sleep(2)
            vdj = find(VDJ)
        kwin = find(KWIN)

        folder = os.path.expanduser("~/Documents")
        os.makedirs(folder, exist_ok=True)
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        path = os.path.join(folder, f"vdj-memory-{stamp}.csv")
        print(f"Logging every {interval:g} s to {path}", flush=True)
        print("It stops by itself when VirtualDJ exits.", flush=True)

        with open(path, "w", newline="") as out:
            log = csv.DictWriter(out, FIELDS)
            log.writeheader()
            out.flush()
            start = time.monotonic()
            gone = None
            while True:
                now = time.monotonic()
                running = alive(vdj, VDJ)
                if not running and gone is None:
                    gone = now
                row = sample(now - start, vdj, kwin)
                log.writerow(row)
                out.flush()
                if running:
                    rows.append(row)
                if gone is not None and now - gone >= AFTER_EXIT:
                    break
                time.sleep(interval)
    except KeyboardInterrupt:
        pass
    if path:
        report(rows, path)


if __name__ == "__main__":
    main()
