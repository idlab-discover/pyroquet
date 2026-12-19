"""Serialized user-space profiling, preserving permission failures and fallback."""

import argparse
import json
import os
import subprocess
from pathlib import Path

cli = argparse.ArgumentParser(description=__doc__)
cli.add_argument("--build", type=Path, default=Path("build/large-files"))
cli.add_argument("--out", type=Path, default=Path("profiling/large-files/samples"))
cli.add_argument("--cases", nargs="+", default=["nf-narrow", "luflow-narrow"])
cli.add_argument("--call-graph", action="store_true")
args = cli.parse_args()
B = args.build
P = args.out
P.mkdir(parents=True, exist_ok=False)
cpu = str(min(os.sched_getaffinity(0)))
cases = json.load(open("benchmarks/large-files/manifest.json"))["cases"]
results = []
if not set(args.cases) <= set(c["case"] for c in cases):
    cli.error("Unknown case name")
for name in args.cases:
    c = next(x for x in cases if x["case"] == name)
    slug = name.replace("/", "-").replace(" ", "-")
    load = [
        "taskset",
        "-c",
        cpu,
        str(B / "load"),
        c["path"],
        str(c["max_output_bytes"]),
        ("999" if name == "Repo dictionary/nulls" else "19" if name == "nf-narrow" else "9"),
        "-",
        *c["selected_names"],
    ]
    cmd = [
        "perf",
        "record",
        "-e",
        "cycles:u",
        "-F",
        "999",
        *(["--call-graph", "dwarf"] if args.call_graph else []),
        "-o",
        str(P / (slug + ".perf.data")),
        "--",
        *load,
    ]
    with (P / (slug + ".perf.log")).open("w") as f:
        p = subprocess.run(cmd, stdout=f, stderr=subprocess.STDOUT)
    item = dict(case=name, perf_command=cmd, perf_returncode=p.returncode)
    if p.returncode == 0:
        with (P / (slug + ".perf-report.txt")).open("w") as f:
            subprocess.run(
                [
                    "perf",
                    "report",
                    "--stdio",
                    "--percent-limit",
                    "0.5",
                    "-i",
                    str(P / (slug + ".perf.data")),
                ],
                stdout=f,
                stderr=subprocess.STDOUT,
            )
    else:
        load[6] = "0"
        cmd = [
            "valgrind",
            "--tool=callgrind",
            "--cache-sim=no",
            "--branch-sim=no",
            "--callgrind-out-file=" + str(P / (slug + ".callgrind")),
            *load[3:],
        ]
        with (P / (slug + ".callgrind.log")).open("w") as f:
            p = subprocess.run(cmd, stdout=f, stderr=subprocess.STDOUT, timeout=300)
        item.update(callgrind_command=cmd, callgrind_returncode=p.returncode)
        if p.returncode == 0:
            with (P / (slug + ".callgrind.txt")).open("w") as f:
                subprocess.run(
                    [
                        "callgrind_annotate",
                        "--inclusive=no",
                        "--threshold=95",
                        str(P / (slug + ".callgrind")),
                    ],
                    stdout=f,
                    stderr=subprocess.STDOUT,
                )
    results.append(item)
    (P / "profiles.json").write_text(json.dumps(results, indent=2))
    print(name, item, flush=True)
