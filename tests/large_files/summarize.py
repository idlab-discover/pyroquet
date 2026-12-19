"""Summarize accepted materializations against their exact validation records."""

import argparse
import hashlib
import json
import statistics
from pathlib import Path


def read(path):
    return json.loads(path.read_bytes())


def check_validation(directory, binary, run):
    identity = read(directory / "identity.json")
    if identity["binary_sha256"] != binary:
        raise ValueError(f"{directory} validates a different loader")
    if identity["manifest_sha256"] != run["manifest_sha256"]:
        raise ValueError(f"{directory} validates a different manifest")
    if identity.get("workers", 1) != run.get("workers", 1):
        raise ValueError(f"{directory} uses a different worker count")
    return {entry["case"]: entry for entry in read(directory / "results.json")["results"]}


def measure(rows, case, decoded):
    times = {}
    for entry in rows:
        if not entry["accepted"]:
            continue
        key = entry["round"]
        if key in times:
            raise ValueError("Duplicate engine round")
        (ns,) = entry["samples_ns"]
        times[key] = ns
    result = {"observed": len(rows), "accepted": len(times)}
    if times:
        ms = [ns / 1e6 for ns in times.values()]
        seconds = statistics.median(ms) / 1000
        result.update(
            median_ms=statistics.median(ms),
            stdev_ms=statistics.stdev(ms) if len(ms) > 1 else None,
            min_ms=min(ms),
            max_ms=max(ms),
            selected_input_MiB_s=case["selected_compressed_bytes"] / seconds / 2**20,
            output_MiB_s=decoded / seconds / 2**20,
            peak_rss_bytes=max(x["peak_rss_kib"] for x in rows if x["accepted"]) * 1024,
            rchar_lower_bound_per_load=[x["io"].get("rchar", 0) / 2 for x in rows if x["accepted"]],
        )
    return result, times


def summarize(run, validation, candidate=None):
    info = read(run / "run-identity.json")
    manifest = (run / "manifest-at-launch.json").read_bytes()
    if hashlib.sha256(manifest).hexdigest() != info["manifest_sha256"]:
        raise ValueError("Manifest at launch has changed")
    samples = read(run / "samples.json")
    verified = [check_validation(validation, info["baseline_sha256"], info)]
    if info.get("candidate_sha256"):
        if not candidate:
            raise ValueError("Provide --candidate-validation for paired runs")
        verified.append(check_validation(candidate, info["candidate_sha256"], info))
    output = []
    for case in json.loads(manifest)["cases"]:
        name = case["case"]
        rows = [r for r in samples if r["case"] == name]
        if not rows:
            continue
        checks = [items[name] for items in verified]
        if any(c["status"] != "validated" for c in checks):
            raise ValueError(f"{name} has unresolved validation outcomes")
        if any(c["dump_sha256"] != checks[0]["dump_sha256"] for c in checks[1:]):
            raise ValueError(f"{name} has different materialized values")
        decoded = checks[0]["materialized_output_bytes"]
        engines = {}
        timings = {}
        for engine in sorted({r["engine"] for r in rows}):
            selected = [r for r in rows if r["engine"] == engine]
            engines[engine], timings[engine] = measure(selected, case, decoded)
        pairs = {}
        base = timings.get("pyroquet", {})
        for engine, times in timings.items():
            if engine == "pyroquet":
                continue
            common = base.keys() & times.keys()
            pairs[engine] = {
                "accepted_pairs": len(common),
                "pyroquet_faster": sum(base[r] < times[r] for r in common),
            }
        output.append(
            dict(
                case=name,
                selected_compressed_bytes=case["selected_compressed_bytes"],
                materialized_output_bytes=decoded,
                engines=engines,
                paired_rounds=pairs,
            )
        )
    if not output:
        raise ValueError("No matching cases")
    return output


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("run", type=Path, help="Evidence directory created by run.py")
    cli.add_argument("--validation", type=Path, default=Path("build/large-files/validation"))
    cli.add_argument("--candidate-validation", type=Path)
    args = cli.parse_args()
    results = summarize(args.run, args.validation, args.candidate_validation)
    (args.run / "summary.json").write_text(json.dumps(results, indent=2))
    for case in results:
        for engine, row in case["engines"].items():
            print(
                case["case"],
                engine,
                row["accepted"],
                "of",
                row["observed"],
                "accepted, median ms",
                row.get("median_ms"),
            )
