"""Times every VirtualDJ Visuals shader on this machine's GPU.

Unpacks the shaders, renders each off screen through VirtualDJ's Wine with
bench.c, and writes the results and a summary to a new folder in ~/Documents.
Nothing in VirtualDJ's own folders or prefix is changed. It stops if VirtualDJ
starts, if the kernel reports a GPU problem, or if memory runs low.
"""
import argparse
import csv
import io
import json
import os
import re
import statistics
import struct
import subprocess
import sys
import threading
import time
import xml.etree.ElementTree as ET
import zipfile
from datetime import datetime

from PIL import Image

SHADERS = "/run/media/{user}/ExternalSSD/VirtualDJ/Plugins64/Visualisations"
WORK = os.path.expanduser("~/.cache/vdj-shader-bench")
GPU_TROUBLE = re.compile(
    r"\bxe\b.*(reset|timed? ?out|hang|banned|wedged)", re.IGNORECASE)
MIN_AVAILABLE_MB = 6144
TARGET_FPS = 30
SAFE_NAME = re.compile(r"[A-Za-z0-9_.-]+")
BANDS = [(60, "60 fps or more"), (30, "30-60 fps"), (15, "15-30 fps"),
         (5, "5-15 fps"), (0, "under 5 fps")]


def catalogue(folder):
    """The shaders VirtualDJ lists: name, folder and its own rating."""
    root = ET.parse(os.path.join(folder, "shaderslist.xml")).getroot()
    out = {}
    for shader in root:
        rating = shader.get("performance")
        out[shader.get("filename")] = {
            "name": (shader.get("prettyname") or "").strip(),
            "folder": shader.get("folder") or "",
            "rating": float(rating) if rating else None,
        }
    return out


def cstring(data, offset):
    return data[offset:data.index(b"\0", offset)].decode("latin1")


def constants(code):
    """Each constant buffer's slot, size and variables."""
    count = struct.unpack_from("<I", code, 28)[0]
    rdef = None
    for i in range(count):
        at = struct.unpack_from("<I", code, 32 + 4 * i)[0]
        if code[at:at + 4] == b"RDEF":
            size = struct.unpack_from("<I", code, at + 4)[0]
            rdef = code[at + 8:at + 8 + size]
    if rdef is None:
        return []
    buffers, at, bound, bound_at = struct.unpack_from("<IIII", rdef, 0)
    slots = {}
    for i in range(bound):
        name, kind, _, _, _, point = struct.unpack_from(
            "<6I", rdef, bound_at + 32 * i)
        if kind == 0:
            slots[cstring(rdef, name)] = point
    out = []
    for b in range(buffers):
        name, var_count, var_at, size = struct.unpack_from(
            "<IIII", rdef, at + 24 * b)
        variables = []
        for i in range(var_count):
            var, offset, _, _, kind = struct.unpack_from(
                "<IIIII", rdef, var_at + 24 * i)
            base = struct.unpack_from("<HH", rdef, kind)[1]
            variables.append((cstring(rdef, var), offset,
                              "i" if base in (2, 19) else "f"))
        out.append((slots.get(cstring(rdef, name), b), size, variables))
    return out


def write_image(data, path):
    image = Image.open(io.BytesIO(data)).convert("RGBA")
    if max(image.size) > 4096:
        image.thumbnail((4096, 4096))
    with open(path, "wb") as out:
        out.write(struct.pack("<II", *image.size))
        out.write(image.tobytes())


def prepare(path, shader, job):
    """Unpacks one shader into a job folder for bench.c."""
    os.makedirs(job, exist_ok=True)
    with zipfile.ZipFile(path) as z:
        names = set(z.namelist())
        # Names may hold characters that are not valid XML; they are not
        # needed here.
        text = re.sub(rb' name=".*?" nbpasses=', b" nbpasses=",
                      z.read("shader.xml"), flags=re.S)
        info = ET.fromstring(text)
        passes = info.findall("renderpass")
        # Buffers first, in order, and the image last, as Shadertoy runs them.
        passes.sort(key=lambda p: (p.get("type") == "image",
                                   int(p.get("id") or 0)))
        buffer_ids = {p.get("id") for p in passes if p.get("type") == "buffer"}
        lines = [f"id {shader}"]
        for number, item in enumerate(passes):
            source = f"compiled_D11_{item.get('pass')}.cso"
            if source not in names:
                raise ValueError("no D3D11 code")
            code = z.read(source)
            target = f"p{number}.cso"
            with open(os.path.join(job, target), "wb") as out:
                out.write(code)
            buffer = -1 if item.get("type") == "image" else int(item.get("id"))
            lines.append(f"pass {buffer} {target}")
            for slot, size, variables in constants(code):
                lines.append(f"cb {slot} {size}")
                lines += [f"var {n} {o} {k}" for n, o, k in variables]
            # Texture slots count the pass's inputs in channel order.
            inputs = sorted(item.findall("input"),
                            key=lambda e: int(e.get("channel")))
            for slot, entry in enumerate(inputs):
                channel, kind = int(entry.get("channel")), int(entry.get("type"))
                src = entry.get("src")
                if kind in (0, 1, 2, 3) and str(kind) in buffer_ids:
                    lines.append(f"input {slot} {channel} buffer {kind}")
                elif kind == 7:
                    lines.append(f"input {slot} {channel} audio")
                elif src and SAFE_NAME.fullmatch(src) and src in names:
                    image = f"{src}.rgba"
                    if not os.path.exists(os.path.join(job, image)):
                        write_image(z.read(src), os.path.join(job, image))
                    lines.append(f"input {slot} {channel} image {image}")
                else:
                    lines.append(f"input {slot} {channel} noise")
    with open(os.path.join(job, "job.txt"), "w") as out:
        out.write("\n".join(lines) + "\n")
    return len(passes)


def windows_path(path):
    return "Z:" + path.replace("/", "\\")


def wine_env(prefix):
    env = dict(os.environ)
    env.pop("DISPLAY", None)
    # Without the driver's disk cache, compile times are those of a shader's
    # first use, and this run leaves nothing in the desktop's cache.
    env.update(WINEPREFIX=prefix, WINEDEBUG="-all",
               WINEDLLOVERRIDES="mscoree,mshtml=",
               MESA_SHADER_CACHE_DISABLE="true")
    return env


def virtualdj_running():
    for entry in os.scandir("/proc"):
        if entry.name.isdigit():
            try:
                with open(f"/proc/{entry.name}/comm") as f:
                    if f.read().strip().lower() == "virtualdj.exe":
                        return True
            except OSError:
                pass
    return False


def available_mb():
    with open("/proc/meminfo") as f:
        for line in f:
            if line.startswith("MemAvailable:"):
                return int(line.split()[1]) // 1024
    return 0


class Guard:
    """Watches for a reason to stop."""

    def __init__(self):
        self.reason = None
        self.journal = subprocess.Popen(
            ["journalctl", "-k", "-f", "-n", "0", "-o", "cat"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
            errors="replace")
        threading.Thread(target=self.follow, daemon=True).start()

    def follow(self):
        for line in self.journal.stdout:
            if GPU_TROUBLE.search(line):
                self.reason = f"GPU problem: {line.strip()}"

    def check(self):
        if not self.reason and virtualdj_running():
            self.reason = "VirtualDJ started"
        if not self.reason and available_mb() < MIN_AVAILABLE_MB:
            self.reason = "memory is low"
        return self.reason

    def close(self):
        self.journal.terminate()


def done_ids(path):
    out = {}
    if os.path.exists(path):
        with open(path) as f:
            for line in f:
                try:
                    item = json.loads(line)
                except ValueError:
                    continue
                out[item["id"]] = item
    return out


def run(args, jobs, results, prefix, guard, images):
    """Runs the jobs, carrying on past a shader that kills the process."""
    env = wine_env(prefix)
    listing = os.path.join(WORK, "jobs.txt")
    while True:
        finished = done_ids(results)
        pending = [j for j in jobs if j not in finished]
        if not pending:
            return None
        with open(listing, "w") as out:
            for shader in pending:
                path = os.path.join(WORK, "jobs", shader)
                out.write(windows_path(path) + "\n")
        command = [args.wine, args.exe, windows_path(listing),
                   windows_path(results), str(args.width), str(args.height),
                   str(args.budget)]
        if images:
            command.append(windows_path(images))
        process = subprocess.Popen(command, env=env,
                                   stdout=subprocess.DEVNULL,
                                   stderr=subprocess.PIPE, text=True,
                                   errors="replace")
        last = time.monotonic()
        count = len(finished)
        while process.poll() is None:
            time.sleep(1)
            if guard.check():
                subprocess.run([args.wineserver, "-k"], env=env, check=False)
                process.wait()
                return guard.reason
            now = len(done_ids(results))
            if now != count:
                count, last = now, time.monotonic()
                print(f"\r{count} of {len(jobs)} shaders", end="", flush=True)
            elif time.monotonic() - last > args.stall:
                # A shader that never finishes: record it and move on.
                subprocess.run([args.wineserver, "-k"], env=env, check=False)
                process.wait()
                break
        finished = done_ids(results)
        pending = [j for j in jobs if j not in finished]
        if not pending:
            return None
        if process.returncode in (2, 3) and len(finished) == 0:
            return "the benchmark could not start: " + process.stderr.read()[-300:]
        with open(results, "a") as out:
            out.write(json.dumps({"id": pending[0],
                                  "error": "crashed or stalled"}) + "\n")


def percentile(values, share):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, int(share * len(ordered)))]


def rank(values):
    order = sorted(range(len(values)), key=values.__getitem__)
    ranks = [0.0] * len(values)
    i = 0
    while i < len(order):
        j = i
        while j + 1 < len(order) and values[order[j + 1]] == values[order[i]]:
            j += 1
        for k in range(i, j + 1):
            ranks[order[k]] = (i + j) / 2
        i = j + 1
    return ranks


def correlation(a, b):
    x, y = rank(a), rank(b)
    mx, my = statistics.fmean(x), statistics.fmean(y)
    top = sum((p - mx) * (q - my) for p, q in zip(x, y))
    low = (sum((p - mx) ** 2 for p in x) * sum((q - my) ** 2 for q in y)) ** .5
    return top / low if low else 0


def report(args, shaders, results, folder, stopped, passes):
    rows = []
    errors = []
    # Shading cost follows the pixel count: true 4K timings of a sample were
    # within 15% of four times 1080p for every shader slow enough to matter.
    to_4k = 3840 * 2160 / (args.width * args.height)
    for shader, item in done_ids(results).items():
        info = shaders.get(shader, {"name": shader, "folder": "", "rating": None})
        if "error" in item:
            errors.append((info["name"], item["error"]))
            continue
        costs = [c for _, c in item["frames"]]
        worst = max(costs)
        typical = statistics.median(costs)
        rows.append({
            "name": info["name"], "folder": info["folder"], "id": shader,
            "worst_fps": round(1000 / worst, 1),
            "typical_fps": round(1000 / typical, 1),
            "worst_fps_4k": round(1000 / (worst * to_4k), 1),
            "typical_fps_4k": round(1000 / (typical * to_4k), 1),
            "understated_by": "",
            "worst_ms": round(worst, 1), "typical_ms": round(typical, 1),
            "peak_to_typical": round(worst / typical, 2),
            "compile_ms": round(item["compile_ms"]),
            "vdj_rating": info["rating"], "passes": passes.get(shader, 0),
            "samples": len(costs),
        })
    rows.sort(key=lambda r: r["worst_ms"], reverse=True)

    # How much higher a shader's peak is than its rating implies, with the
    # rating's scale taken from the shaders heavy enough to time reliably.
    heavy = [r for r in rows if r["vdj_rating"] and r["vdj_rating"] >= 5]
    if heavy:
        scale = statistics.median(r["typical_ms"] / r["vdj_rating"] for r in heavy)
        for r in rows:
            if r["vdj_rating"]:
                r["understated_by"] = round(
                    r["worst_ms"] / (r["vdj_rating"] * scale), 1)

    path = os.path.join(folder, "shaders.csv")
    with open(path, "w", newline="") as out:
        if rows:
            log = csv.DictWriter(out, list(rows[0]))
            log.writeheader()
            log.writerows(rows)

    lines = [f"VirtualDJ shader benchmark, measured at {args.width}x{args.height}, "
             f"{len(rows)} shaders, {len(errors)} failed."]
    if stopped:
        lines.append(f"Stopped early: {stopped}")
    if rows:
        lines += ["", "Lowest frame rate of each shader "
                  f"(measured, and estimated for 4K):"]
        top = float("inf")
        for low, label in BANDS:
            here = sum(1 for r in rows if low <= r["worst_fps"] < top)
            at_4k = sum(1 for r in rows if low <= r["worst_fps_4k"] < top)
            lines.append(f"  {label:16}{here:5}{at_4k:7}")
            top = low
        compile_times = [r["compile_ms"] for r in rows]
        lines += ["", f"Compile stall: median {statistics.median(compile_times):.0f} ms, "
                  f"95% under {percentile(compile_times, .95):.0f} ms, "
                  f"worst {max(compile_times):.0f} ms."]
        rated = [r for r in rows if r["vdj_rating"]]
        if len(rated) > 2:
            lines.append("Agreement with VirtualDJ's rating (rank correlation, "
                         "1 is perfect): "
                         f"{correlation([r['vdj_rating'] for r in rated], [r['worst_ms'] for r in rated]):.2f}")
        lines += ["", "Slowest 30 (lowest fps at 4K, measured, VirtualDJ rating):"]
        for r in rows[:30]:
            lines.append(f"  {r['worst_fps_4k']:7.1f}{r['worst_fps']:8.1f}"
                         f"{r['vdj_rating'] or 0:9.1f}  {r['name']} [{r['folder']}]")
        slow = [r for r in rows if r["understated_by"] and r["worst_fps_4k"] < TARGET_FPS]
        slow.sort(key=lambda r: r["understated_by"], reverse=True)
        lines += ["", f"Most understated of the {len(slow)} under {TARGET_FPS} fps at 4K "
                  "(peak vs rating, lowest fps at 4K, rating):"]
        for r in slow[:30]:
            lines.append(f"  x{r['understated_by']:<6}{r['worst_fps_4k']:6.1f}"
                         f"{r['vdj_rating']:9.2f}  {r['name']} [{r['folder']}]")
        lines += ["", f"By folder (shaders, share under {TARGET_FPS} fps at 4K):"]
        folders = {}
        for r in rows:
            folders.setdefault(r["folder"], []).append(r)
        share = {k: sum(r["worst_fps_4k"] < TARGET_FPS for r in v) / len(v)
                 for k, v in folders.items()}
        for name in sorted(folders, key=share.get, reverse=True):
            lines.append(f"  {name:16}{len(folders[name]):5}{share[name]:7.0%}")
    for name, error in errors:
        lines.append(f"Failed: {name}: {error}")
    text = "\n".join(lines) + "\n"
    with open(os.path.join(folder, "summary.txt"), "w") as out:
        out.write(text)
    print("\n" + text)
    print(f"Results: {folder}")


def setup_prefix(args, prefix):
    env = wine_env(prefix)
    os.makedirs(prefix, exist_ok=True)
    if not os.path.exists(os.path.join(prefix, "system.reg")):
        subprocess.run([args.wineboot, "-i"], env=env, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if args.gpu_reg:
        subprocess.run([args.wine, "regedit", "/S", args.gpu_reg], env=env,
                       check=False, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL)


def main():
    user = os.environ.get("USER", "")
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--shaders", default=SHADERS.format(user=user))
    parser.add_argument("--size", default="3840x2160")
    parser.add_argument("--budget", type=float, default=4000,
                        help="milliseconds of rendering per shader")
    parser.add_argument("--only", default="",
                        help="comma-separated shader ids")
    parser.add_argument("--images", action="store_true",
                        help="keep the last frame of each shader")
    parser.add_argument("--resume", default="",
                        help="results folder of a run to continue")
    parser.add_argument("--stall", type=float, default=180,
                        help="seconds before giving up on one shader")
    parser.add_argument("--wine", default=os.environ.get("VDJ_BENCH_WINE", "wine"))
    parser.add_argument("--wineserver",
                        default=os.environ.get("VDJ_BENCH_WINESERVER", "wineserver"))
    parser.add_argument("--wineboot",
                        default=os.environ.get("VDJ_BENCH_WINEBOOT", "wineboot"))
    parser.add_argument("--exe", default=os.environ.get("VDJ_BENCH_EXE", ""))
    parser.add_argument("--gpu-reg", default=os.environ.get("VDJ_BENCH_GPU_REG", ""))
    args = parser.parse_args()
    args.width, args.height = (int(v) for v in args.size.split("x"))

    if not args.exe:
        sys.exit("vdj-shader-bench: no benchmark executable given")
    if not os.environ.get("WAYLAND_DISPLAY"):
        sys.exit("vdj-shader-bench: needs a Wayland session")
    if virtualdj_running():
        sys.exit("vdj-shader-bench: close VirtualDJ first")
    if not os.path.isdir(args.shaders):
        sys.exit(f"vdj-shader-bench: no shaders at {args.shaders}")

    shaders = catalogue(args.shaders)
    wanted = [s for s in args.only.split(",") if s] or sorted(shaders)
    prefix = os.path.join(WORK, "prefix")
    os.makedirs(os.path.join(WORK, "jobs"), exist_ok=True)

    if args.resume:
        folder = args.resume
    else:
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        folder = os.path.expanduser(f"~/Documents/vdj-shader-bench-{stamp}")
        os.makedirs(folder)
    results = os.path.join(folder, "raw.jsonl")
    images = os.path.join(folder, "images") if args.images else None
    if images:
        os.makedirs(images, exist_ok=True)

    jobs, passes = [], {}
    for shader in wanted:
        path = os.path.join(args.shaders, shader + ".vdjshader")
        if not SAFE_NAME.fullmatch(shader) or not os.path.exists(path):
            continue
        try:
            with zipfile.ZipFile(path) as z:
                if not any(n.startswith("compiled_D11_") for n in z.namelist()):
                    continue    # A video loop, not a shader.
            passes[shader] = prepare(path, shader,
                                     os.path.join(WORK, "jobs", shader))
            jobs.append(shader)
        except (ValueError, KeyError, OSError, ET.ParseError, zipfile.BadZipFile,
                struct.error) as error:
            with open(results, "a") as out:
                out.write(json.dumps({"id": shader,
                                      "error": f"unpack: {error}"}) + "\n")
    print(f"Timing {len(jobs)} shaders at {args.size}.", flush=True)

    setup_prefix(args, prefix)
    holder = None
    try:
        holder = subprocess.Popen(
            ["kde-inhibit", "--power", "--screenSaver", "tail",
             f"--pid={os.getpid()}", "-f", "/dev/null"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError:
        pass
    guard = Guard()
    stopped = None
    try:
        stopped = run(args, jobs, results, prefix, guard, images)
    except KeyboardInterrupt:
        stopped = "interrupted"
        subprocess.run([args.wineserver, "-k"], env=wine_env(prefix), check=False)
    finally:
        guard.close()
        if holder:
            holder.terminate()
    if images:
        for name in os.listdir(images):
            if name.endswith(".ppm"):
                source = os.path.join(images, name)
                Image.open(source).save(source[:-4] + ".png")
                os.remove(source)
    report(args, shaders, results, folder, stopped, passes)


if __name__ == "__main__":
    main()
