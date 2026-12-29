# Large-file materialization and validation

Use Linux x86-64 and the [pinned development environment](../../README.md).
Run from the repository root. Originals stay read-only. Keep snapshots
and raw evidence under the ignored `build/`, `benchmarks/` and
`profiling/` directories. Research notes belong in `docs/private/`.

## Inputs and reference

Set `DATA` to an authorized local directory containing the original
`ember-2017-v2-features`, `nfuqnidsv2` and `luflow` directories.

```sh
PY=build/oracle-uv/bin/python
T=tests/large_files
"$PY" "$T/inventory.py" "$DATA"
"$PY" "$T/select.py"
"$PY" "$T/page_shapes.py"
"$PY" "$T/build.py"
"$PY" "$T/validate.py" --workers 1
"$PY" "$T/run.py" --workers 1 --out one --rounds 7
"$PY" "$T/summarize.py" build/large-files/one
```

Inventory reads footers. Selection freezes ordered projections, whole-file
SHA-256, row counts, selected compressed bytes and output budgets in
`benchmarks/large-files/manifest.json`. These two commands regenerate the
local inventory and manifest. Preserve any previous snapshots separately.
The original EMBER training split remains distinct from the rejected concat
input. `page_shapes.py` distinguishes page encodings from decoded level runs.
To include retained controls explicitly, pass `--controls PATH/TO/cases.json`
to `select.py`. No historical control tree is required.

`build.py` makes a **new immutable snapshot** of the reader source, loader,
manifest and lock, then uses `pixi run --locked mojo` and the installed
precompiled packages. It records compiler, package, runtime and binary
fingerprints and uses CPU-only code with `-O3 -g -D ASSERT=none`. Use a
fresh directory if a snapshot exists. Keep the matching environment active
when launching the resulting executables. For direct runs from a shell
outside Pixi set `LD_LIBRARY_PATH="$PWD/.pixi/envs/default/lib"` for the
pinned codec and runtime libraries.

## Parallel and paired runs

Set the same positive worker count for validation and timing. The default
is one, which preserves the historical loader argument order. Multiworker
runs require a loader supporting `load --workers N PATH BUDGET REPEATS
OUTPUT [NAMES ...]`. Output `-` disables the untimed binary export.

```sh
B=build/large-files
"$PY" "$T/validate.py" --workers 8 --out valid-eight
# After changing the reader, freeze a distinct candidate.
"$PY" "$T/build.py" --out "$B/candidate"
"$PY" "$T/validate.py" --binary "$B/candidate/load" --workers 8 --out valid-new
"$PY" "$T/run.py" --workers 8 --candidate "$B/candidate/load" --out paired --rounds 7
"$PY" "$T/summarize.py" "$B/paired" --validation "$B/valid-eight" \
    --candidate-validation "$B/valid-new"
```

Pass `--cases ember-narrow nf-wide` to restrict the workloads in either
step. Use `--engines pyroquet` for direct paired comparisons without the
other timed engines. Both loaders must still pass independent validation.

Each trial uses a new process, one warmup, one timed materialization and
a check of both output dimensions. Timing excludes table destruction.
PyArrow loads a full table. DuckDB includes opening the connection,
materializing the Arrow result and closing the connection. Fastparquet
participates in validation only. Hash checks and warmups warm the page
cache. No cold-read claim follows from these runs.

Add `--cold` to measure loads from the drive. The runner then evicts the file
before each trial, checks with `mincore` that no page of it is left, and times
the first load of a new process. This needs `--engines pyroquet`. Kernel threads
decrypt and verify those reads, so their CPU time is recorded and doesn't count
as interference. `--candidate-reader io-uring` or `direct` selects a reader of the loader that
`integrations/flywheel` builds with `pixi run build-loader`.

```sh
"$PY" "$T/run.py" --cold --workers 8 --engines pyroquet --binary "$B/before/load" \
    --candidate "$B/candidate/load" --out cold --rounds 7
```

`run.py` randomizes the serial order, sets CPU affinity and records child
CPU time, peak RSS from `wait4` and sampled I/O counters. A child failure,
incorrect dimensions, swapping or recorded interference rejects a sample
and gives a nonzero runner exit. Retain the raw data. The summary counts
all observations, uses accepted observations for timings, and compares
only matched accepted rounds. Review evidence before using a median.
PID namespaces can obscure other processes. The runner also compares
busy time on the selected CPUs against the child CPU time.

## Value checks and profiling

Validation saves nine bytes per selected cell in temporary columns,
then compares every row, column name, scalar type, null position and
value against independent readers. Allow enough space for one projection.
PyArrow and DuckDB read 65,536-row batches. PyArrow must match floating
bits exactly. DuckDB NaN payloads are outside the comparison. Fastparquet
loads a column at a time and may conflate floating NaNs and nulls. Its
documented fixture-specific exception is matched by file hash, library
version, field and error. The outcome remains a nonpass. Summaries require
fully validated cases and matching binary, manifest and worker identities.

```sh
"$PY" "$T/instrument.py"
"$PY" "$T/profile_validate.py"
"$PY" "$T/profile.py"
"$PY" -m unittest discover -s "$T" -p test_summary.py
```

Instrumentation changes a disposable copy of the exact source snapshot.
`profile_validate.py` checks the single-worker profile build against saved
column digests and metadata. Diagnostic timers perturb execution. Use
`--build PATH` for a separate cohort and `--out PATH` on the two profiling
commands for fresh output directories. `profile.py` samples user cycles
with perf and records permission failures before trying Callgrind. Add
`--call-graph` only if DWARF profiling is available. Sample fractions differ
from elapsed time fractions.

The September 2026 measurements and their limitations remain in the
local `docs/private/investigations/large-file-baseline-20260918.md` archive.
