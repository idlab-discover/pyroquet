"""Preserve and compare every instrumented output byte to validated baseline exports."""

import argparse
import collections
import hashlib
import json
import os
import subprocess
from pathlib import Path


def meta(text):
    return [line for line in text.splitlines() if line.startswith(("COLUMN ", "NAME "))]


cli = argparse.ArgumentParser(description=__doc__)
cli.add_argument("--build", type=Path, default=Path("build/large-files"))
cli.add_argument("--out", type=Path, default=Path("profiling/large-files/phases"))
cli.add_argument("--validation", type=Path)
cli.add_argument("--cases", nargs="+", default=["ember-wide", "nf-wide", "luflow-wide"])
args = cli.parse_args()
B = args.build
V = args.validation or B / "validation"
P = args.out
P.mkdir(exist_ok=False, parents=True)
out = []
cpu = str(min(os.sched_getaffinity(0)))
manifest = json.loads((V / "manifest.json").read_bytes())["cases"]
identity = json.loads((V / "identity.json").read_bytes())
if hashlib.sha256((V / "manifest.json").read_bytes()).hexdigest() != identity["manifest_sha256"]:
    raise ValueError("Modified validation manifest")
if hashlib.sha256((B / "load").read_bytes()).hexdigest() != identity["binary_sha256"]:
    raise ValueError("The reference binary differs from the validation run")
if (
    hashlib.sha256((B / "profile-load").read_bytes()).hexdigest()
    != json.loads((B / "profile-identity.json").read_bytes())["binary_sha256"]
):
    raise ValueError("The instrumented binary has changed")
validation = json.loads((V / "results.json").read_bytes())
validated = validation["results"]
if not set(args.cases) <= set(row["case"] for row in validated):
    cli.error("A requested case has no validation result")
dump = P / "profile-dump"
dump.mkdir()
for name in args.cases:
    c = next(x for x in manifest if x["case"] == name)
    vi = next(i for i, x in enumerate(validated) if x["case"] == name)
    reference = validated[vi]
    known = json.loads(Path("tests/large_files/oracle_exceptions.json").read_text())
    errors = reference["oracles"]["fastparquet"].get("errors", [])
    expected = bool(errors) and all(
        any(
            k["file_sha256"] == c["file_sha256"]
            and k["version"] == validation["versions"]["fastparquet"]
            and k["column"] == e["column"]
            and k["error"] == e["error"]
            for k in known
        )
        for e in errors
    )
    assert reference["status"] == "validated" or (
        reference["status"] == "validated_with_known_oracle_failure" and expected
    )
    with open(c["path"], "rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != c["file_sha256"]:
            raise ValueError("Input file has changed")
    slug = name.replace("/", "-").replace(" ", "-")
    log = P / (slug + ".phases.txt")
    cmd = [
        "taskset",
        "-c",
        cpu,
        str(B / "profile-load"),
        c["path"],
        str(c["max_output_bytes"]),
        "0",
        str(dump),
        *c["selected_names"],
    ]
    with log.open("w") as f:
        p = subprocess.run(cmd, stdout=f, stderr=subprocess.STDOUT)
    item = dict(
        case=name, reference_status=reference["status"], command=cmd, returncode=p.returncode
    )
    assert p.returncode == 0, log

    assert meta(log.read_text()) == meta((V / (str(vi + 1) + ".stdout")).read_text())
    for i, col in enumerate(c["selected_names"]):
        path = dump / f"{i}.bin"
        with path.open("rb") as f:
            actual = hashlib.file_digest(f, "sha256").hexdigest()
        assert actual == reference["dump_sha256"][col], (name, col)
        path.unlink()
    totals = collections.Counter()
    pages = collections.Counter()
    nulls = 0
    for line in log.read_text().splitlines():
        if not line.startswith("PHASE "):
            continue
        x = line.split()
        kind = x[1]
        v = list(map(int, x[2:]))
        if kind == "page":
            totals["levels"] += v[1]
            totals["values_ids_gather_scatter"] += v[2]
            nulls += v[3]
            pages[v[4]] += 1
        elif kind == "allocation":
            totals["allocation_values"] += v[0]
            totals["allocation_validity"] += v[1]
        else:
            totals[kind] += v[0]
    if (
        not pages
        or not {"metadata", "codec", "read", "levels", "values_ids_gather_scatter"} <= totals.keys()
    ):
        raise ValueError(f"Missing measured reads or pages for {name}")
    item.update(
        status="pass complete binary export and metadata identity",
        phase_ns=dict(totals),
        encoding_page_counts=dict(pages),
        decoded_nulls=nulls,
        load_ns=int(
            next(
                line for line in log.read_text().splitlines() if line.startswith("WARMUP ")
            ).split()[1]
        ),
    )
    out.append(item)
    (P / "phase-summary.json").write_text(json.dumps(out, indent=2))
    print(name, dict(totals), flush=True)
