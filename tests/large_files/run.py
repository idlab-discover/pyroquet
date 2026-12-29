"""Serialized randomized full materializers, raw output, exact-PID monitoring."""

import argparse
import ctypes
import hashlib
import json
import mmap
import os
import random
import subprocess
import time
from pathlib import Path

P = Path("benchmarks/large-files")
B = Path("build/large-files")
py = str(Path("build/oracle-uv/bin/python").absolute())
parser = argparse.ArgumentParser()
parser.add_argument("--rounds", type=int, default=6)
parser.add_argument("--out", default="baseline")
parser.add_argument(
    "--engines",
    nargs="+",
    choices=["pyroquet", "arrow", "duckdb"],
    default=["pyroquet", "arrow", "duckdb"],
)
parser.add_argument("--cases", nargs="*")
parser.add_argument("--binary", default=str(B / "load"))
parser.add_argument(
    "--candidate", help="Optional paired candidate binary; same lifecycle and projections"
)
parser.add_argument(
    "--candidate-reader", choices=("io-uring", "direct"), help="For integrations/flywheel"
)
parser.add_argument("--workers", type=int, default=1)
parser.add_argument(
    "--cold",
    action="store_true",
    help="Evict the file before each load and time the first load of the process",
)
a = parser.parse_args()
if a.cold and set(a.engines) & {"arrow", "duckdb"}:
    parser.error("--cold times one load per process, so choose --engines pyroquet")
if a.candidate_reader and not a.candidate:
    parser.error("--candidate-reader needs --candidate")
allowed = sorted(os.sched_getaffinity(0))
if not 1 <= a.workers <= len(allowed):
    parser.error("Choose a positive worker count within the available logical CPUs")
cpus = allowed[: a.workers]
options = ["--workers", str(a.workers)] if a.workers != 1 else []
if a.rounds < 1:
    parser.error("--rounds must be positive")
if a.candidate:
    a.engines.append("candidate")
cases = json.loads((P / "manifest.json").read_text())["cases"]
if a.cases and not set(a.cases) <= set(c["case"] for c in cases):
    parser.error("Unknown case name")
if not cases or len(a.engines) != len(set(a.engines)):
    parser.error("Use a nonempty manifest and distinct engines")
out = B / a.out
out.mkdir(parents=True, exist_ok=False)
samples = []
(out / "runner-at-launch.py").write_text(Path(__file__).read_text())
(out / "manifest-at-launch.json").write_text((P / "manifest.json").read_text())


def file_hash(path):
    with Path(path).open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


identity = dict(
    workers=a.workers,
    cold=a.cold,
    candidate_reader=a.candidate_reader,
    manifest_sha256=file_hash(P / "manifest.json"),
    runner_sha256=file_hash(__file__),
    oracle_sha256=file_hash("tests/large_files/oracle.py"),
    baseline_binary=str(Path(a.binary).absolute()),
    baseline_sha256=file_hash(a.binary),
    candidate_binary=a.candidate,
    candidate_sha256=file_hash(a.candidate) if a.candidate else None,
    versions=subprocess.check_output(
        [
            py,
            "-c",
            "import pyarrow,duckdb,fastparquet;print(pyarrow.__version__,duckdb.__version__,fastparquet.__version__)",
        ],
        text=True,
    ).strip(),
)
(out / "run-identity.json").write_text(json.dumps(identity, indent=2))
cpu = cpus[0]
os.sched_setaffinity(0, {allowed[min(a.workers, len(allowed) - 1)]})


def counters(path):
    try:
        return {
            x.split()[0].rstrip(":"): int(x.split()[1])
            for x in Path(path).read_text().splitlines()
            if len(x.split()) >= 2 and x.split()[1].isdigit()
        }
    except OSError:
        return {}


LIBC = ctypes.CDLL(None, use_errno=True)
LIBC.mincore.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p]


def resident_pages(path):
    """Count the pages of a file in the page cache, without loading any."""
    with open(path, "rb") as f, mmap.mmap(f.fileno(), 0, prot=mmap.PROT_READ | mmap.PROT_WRITE,
                                          flags=mmap.MAP_PRIVATE) as view:
        size = len(view)
        pages = (ctypes.c_ubyte * (-(-size // mmap.PAGESIZE)))()
        start = ctypes.c_char.from_buffer(view)
        failed = LIBC.mincore(ctypes.addressof(start), size, pages)
        code = ctypes.get_errno()
        del start
        if failed:
            raise OSError(code, "mincore")
        return bytes(pages).translate(bytes(x & 1 for x in range(256))).count(1)


def evict(path):
    """Drop a file from the page cache, and prove that nothing is left."""
    for _ in range(20):
        fd = os.open(path, os.O_RDONLY)
        try:
            os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        finally:
            os.close(fd)
        if not resident_pages(path):
            return
        time.sleep(0.1)
    raise RuntimeError(f"{resident_pages(path)} pages of {path} stay cached")


def cpu_busy():
    names = {"cpu" + str(index) for index in cpus}
    total = 0
    for line in Path("/proc/stat").read_text().splitlines():
        parts = line.split()
        if parts[0] in names:
            total += sum(int(parts[i]) for i in (1, 2, 3, 6, 7, 8))
    return total / os.sysconf("SC_CLK_TCK")


def procs():
    d = {}
    for p in Path("/proc").iterdir():
        if not p.name.isdigit():
            continue
        try:
            s = (p / "stat").read_text().rsplit(")", 1)[1].split()
            name = (p / "comm").read_text().strip()
            # Threads of the kernel are children of kthreadd, which is PID 2.
            d[int(p.name)] = (int(s[11]) + int(s[12]), name, int(s[1]) == 2)
        except (OSError, IndexError, ValueError):
            pass
    return d


seen = set()
for c in cases:
    if a.cases and c["case"] not in a.cases:
        continue
    if c["path"] not in seen:
        with open(c["path"], "rb") as f:
            assert hashlib.file_digest(f, "sha256").hexdigest() == c["file_sha256"]
        seen.add(c["path"])
(out / "host.json").write_text(
    json.dumps(
        dict(
            affinity=allowed,
            cpu=cpu,
            cpus=cpus,
            coordinator=list(os.sched_getaffinity(0)),
            lscpu=subprocess.check_output(["lscpu"], text=True),
            meminfo=Path("/proc/meminfo").read_text(),
            proc_namespace=str(Path("/proc/self/ns/pid").readlink()),
            visible_processes=procs(),
            seed=180926,
            cache="evicted before every load, confirmed with mincore"
            if a.cold
            else "hash warmed file cache + untimed materialization; no eviction",
            lifecycle="construct/load/materialize/close; result destruction outside timer; fresh process each trial"
            + ("; first load of the process" if a.cold else ""),
            threads=a.workers,
            paired_candidate=bool(a.candidate),
        ),
        indent=2,
    )
)
rng = random.Random(180926)
for rd in range(a.rounds):
    order = [
        (i, e)
        for i, c in enumerate(cases)
        if not a.cases or c["case"] in a.cases
        for e in a.engines
    ]
    rng.shuffle(order)
    if a.candidate:
        indices = list(dict.fromkeys(i for i, e in order))
        order = []
        for ci in indices:
            engines = a.engines.copy()
            rng.shuffle(engines)
            order.extend((ci, e) for e in engines)
    for ci, engine in order:
        c = cases[ci]
        available = counters("/proc/meminfo").get("MemAvailable", 0) * 1024
        if available < 3 * c.get("output_bytes", c["max_output_bytes"]) + (2 << 30):
            raise RuntimeError("Insufficient RAM for materializer plus staging: " + c["case"])
        stem = f"{rd}-{ci}-{engine}"
        base = (
            [
                str(Path(a.candidate if engine == "candidate" else a.binary).absolute()),
                *(["--" + a.candidate_reader] if a.candidate_reader and engine == "candidate" else []),
                *options,
                c["path"],
                str(c["max_output_bytes"]),
                "0" if a.cold else "1",
                "-",
                *c["selected_names"],
            ]
            if engine in ("pyroquet", "candidate")
            else [py, str(Path("tests/large_files/oracle.py")), engine, str(ci), str(a.workers)]
        )
        cmd = ["taskset", "-c", ",".join(map(str, cpus)), *base]
        env = os.environ.copy()
        env.update(OMP_NUM_THREADS="1", OPENBLAS_NUM_THREADS="1", MKL_NUM_THREADS="1")
        if a.cold:
            evict(c["path"])
        cpu0 = cpu_busy()
        vm0 = counters("/proc/vmstat")
        before = procs()
        kernel0 = {pid: ticks for pid, (ticks, _, kernel) in before.items() if kernel}
        beg = time.monotonic()
        rss = 0
        swap = 0
        io = {}
        activity = []
        last = beg
        with (
            (out / (stem + ".stdout")).open("w") as stdout,
            (out / (stem + ".stderr")).open("w") as stderr,
        ):
            child = subprocess.Popen(cmd, stdout=stdout, stderr=stderr, env=env)
            while True:
                ended, wait_status, usage = os.wait4(child.pid, os.WNOHANG)
                if ended:
                    child.returncode = os.waitstatus_to_exitcode(wait_status)
                    break
                status = counters(f"/proc/{child.pid}/status")
                rss = max(rss, status.get("VmHWM", 0))
                swap = max(swap, status.get("VmSwap", 0))
                io = counters(f"/proc/{child.pid}/io") or io
                now = time.monotonic()
                if now - last < 0.04:
                    # A CPU tick is 10 ms, which would look like a busy CPU.
                    time.sleep(0.05)
                    continue
                current = procs()
                for pid, (ticks, name, kernel) in current.items():
                    if pid in (child.pid, os.getpid()) or pid not in before:
                        continue
                    if a.cold and kernel:
                        # Reading decrypts and verifies in kernel threads.
                        continue
                    use = (
                        (ticks - before[pid][0]) / os.sysconf("SC_CLK_TCK") / max(now - last, 0.001)
                    )
                    if use > 0.15:
                        activity.append(dict(pid=pid, comm=name, cpu=use))
                before = current
                last = now
                time.sleep(0.05)
        vm1 = counters("/proc/vmstat")
        raw = (out / (stem + ".stdout")).read_text()
        timed = "WARMUP" if a.cold else "TIME"
        vals = [int(line.split()[1]) for line in raw.splitlines() if line.startswith(timed + " ")]
        swapped = (
            swap > 0
            or vm1.get("pswpout", 0) > vm0.get("pswpout", 0)
            or vm1.get("pswpin", 0) > vm0.get("pswpin", 0)
        )
        records = [
            line.split() for line in raw.splitlines() if line.startswith(("WARMUP ", "TIME "))
        ]
        valid = [line[0] for line in records] == (
            ["WARMUP"] if a.cold else ["WARMUP", "TIME"]
        ) and all(
            len(line) == 4
            and int(line[1]) > 0
            and int(line[2]) == c["rows"]
            and int(line[3]) == len(c["selected_names"])
            for line in records
        )
        kernel_cpu = 0
        if a.cold:
            # Not specific to the pinned CPUs, so this is an upper bound.
            kernel_cpu = sum(
                ticks - kernel0.get(pid, 0) for pid, (ticks, _, kernel) in procs().items() if kernel
            ) / os.sysconf("SC_CLK_TCK")
        foreign_cpu = max(0, cpu_busy() - cpu0 - usage.ru_utime - usage.ru_stime - kernel_cpu)
        item = dict(
            pinned_cpu_unattributed_busy_s=foreign_cpu,
            child_cpu_s=usage.ru_utime + usage.ru_stime,
            kernel_thread_cpu_s=kernel_cpu,
            round=rd,
            case=c["case"],
            engine=engine,
            cmd=cmd,
            child_pid=child.pid,
            returncode=child.returncode,
            samples_ns=vals,
            process_wall_s=time.monotonic() - beg,
            peak_rss_kib=usage.ru_maxrss,
            peak_rss_sampled_kib=rss,
            minor_faults=usage.ru_minflt,
            major_faults=usage.ru_majflt,
            peak_swap_kib=swap,
            io=io,
            swap_counters_before={k: vm0.get(k) for k in ["pswpin", "pswpout"]},
            swap_counters_after={k: vm1.get(k) for k in ["pswpin", "pswpout"]},
            interference=activity,
            materialized=valid,
            accepted=child.returncode == 0
            and valid
            and len(vals) == 1
            and not swapped
            and not activity
            and foreign_cpu < max(0.1, 0.05 * (time.monotonic() - beg)),
        )
        samples.append(item)
        (out / "samples.json").write_text(json.dumps(samples, indent=2))
        print(rd, c["case"], engine, vals, "accepted", item["accepted"], flush=True)

if any(not x["accepted"] for x in samples):
    raise SystemExit(1)
