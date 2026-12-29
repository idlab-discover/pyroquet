"""Freeze a loader cohort using the project's locked Mojo environment."""

import argparse
import hashlib
import json
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PREFIX = ROOT / ".pixi/envs/default"
PIXI = ["pixi", "run", "--locked", "mojo"]


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def output(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def environment():
    """Fingerprint the compiler and actual dependency packages used by Pixi."""
    compiler = output(*PIXI, "--version")
    metadata = {}
    for package in ("mojo-compiler", "max-core", "mojo-snappy", "mojo-flywheel", "mojo-io-uring", "numojo"):
        (record,) = (PREFIX / "conda-meta").glob(f"{package}-[0-9]*.json")
        meta = json.loads(record.read_text())
        metadata[package] = {k: meta[k] for k in ("version", "build", "sha256")}
    runtime = (
        "bin/mojo",
        "lib/mojo/std.mojoc",
        "lib/mojo/max.mojoc",
        "lib/mojo/mojo_snappy.mojoc",
        "lib/mojo/flywheel.mojoc",
        "lib/mojo/io_uring.mojoc",
        "lib/mojo/numojo.mojoc",
        "lib/libKGENCompilerRTShared.so",
        "lib/libAsyncRTMojoBindings.so",
        "lib/libz.so.1",
        "lib/libzstd.so.1",
    )
    return {
        "compiler": compiler,
        "dependencies": metadata,
        "runtime": {name: digest(PREFIX / name) for name in runtime},
        "project": {name: digest(ROOT / name) for name in ("pixi.toml", "pixi.lock")},
    }


def snapshot(build):
    target = build / "source"
    build.mkdir(parents=True, exist_ok=True)
    for name in ("accepted-baseline", "source", "identity.json", "build.log", "load"):
        if (build / name).exists():
            raise SystemExit(f"Preserving {build / name}. Use a fresh --out directory.")
    target.mkdir()
    shutil.copytree(ROOT / "src", target / "src")
    for name in ("pixi.lock", "pixi.toml", "tests/large_files/load.mojo"):
        shutil.copy2(ROOT / name, target)
    return target


def source_hashes(tree):
    return {str(p.relative_to(tree)): digest(p) for p in sorted(tree.rglob("*")) if p.is_file()}


def build_loader(build, tree, *, profile=False):
    """Compile exactly one frozen tree. Record failed builds, too."""
    prefix = "profile-" if profile else ""
    binary = build / (prefix + "load")
    log = build / (prefix + "build.log")
    record = build / (prefix + "identity.json")
    if any(p.exists() for p in (binary, log, record)):
        raise SystemExit(f"Refusing to overwrite an earlier {prefix}build")
    cmd = [
        *PIXI,
        "build",
        "-O3",
        "-g",
        "-D",
        "ASSERT=none",
        "--target-accelerator=none",
        "-I",
        str(tree / "src"),
        str(tree / "load.mojo"),
        "-o",
        str(binary),
    ]
    info = {
        "source": output("git", "rev-parse", "HEAD"),
        "source_status": output("git", "status", "--short"),
        "environment": environment(),
        "sha256": source_hashes(tree),
        "cmd": cmd,
    }
    for name, fingerprint in info["environment"]["project"].items():
        if info["sha256"][name] != fingerprint:
            raise SystemExit(f"{name} changed after the snapshot")
    if profile:
        original = json.loads((build / "identity.json").read_text())
        if original["environment"] != info["environment"]:
            raise SystemExit("Environment changed since the uninstrumented build")
    with log.open("x") as stream:
        result = subprocess.run(cmd, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT)
    info["returncode"] = result.returncode
    if not result.returncode:
        info["binary_sha256"] = digest(binary)
        info["binary_bytes"] = binary.stat().st_size
    with record.open("x") as stream:
        json.dump(info, stream, indent=2)
    if result.returncode:
        print(log.read_text())
        raise SystemExit(result.returncode)
    print(binary, info["binary_sha256"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=Path("build/large-files"))
    base = parser.parse_args().out.resolve()
    build_loader(base, snapshot(base))
