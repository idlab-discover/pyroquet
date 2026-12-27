# Pyroquet

![Pyroquet: a flame mascot beside glowing data columns](assets/branding/pyroquet-logo-169.png)

Read, edit and write Parquet files in Mojo. Pyroquet loads numeric columns into
[NuMojo](https://github.com/Mojo-Numerics-and-Algorithms-group/NuMojo) arrays, so you
can work on their values in place and save the result to a new file.

The library runs in Mojo, with no Python runtime dependency. Snappy is native
Mojo; GZIP and ZSTD use their C codec libraries. This checkout targets
**Linux x86-64, Mojo 1.3.0 and MAX core 26.8.0**.

## Get started

Install Git, Python 3, [Pixi](https://pixi.sh) **0.87.0** and
[uv](https://docs.astral.sh/uv/) **0.12.10**, then:

```sh
git clone --recurse-submodules https://github.com/idlab-discover/pyroquet.git
cd pyroquet
python3 tools/bootstrap.py
pixi run --locked package
```

The bootstrap script installs the pinned toolchain and development readers.
Pixi builds NuMojo and mojo-snappy from checksum-pinned sources, and
[io_uring](https://github.com/Str-Gen/io_uring) from the submodule in `deps/flywheel`.
Existing environments are checked against the pins.

Files are read through io_uring, and with `pread` where that is blocked. The
library uses only the io_uring package. An integration test also reads Parquet
pages with [Flywheel](https://github.com/Str-Gen/flywheel), which supplies that
package; run it with `pixi run --locked test-flywheel`.

The release workflow builds a Conda package and attaches it to a draft GitHub
release after qualification. See [building and distribution](docs/distribution.md)
for dependency pins and using the precompiled library.

## Load, edit and save a column

Suppose `input.parquet` has a FLOAT64 column named `value`. This program fills its
values with `1.25` and writes a new ZSTD-compressed file:

```mojo
from pyroquet.numojo_io import load_numeric
from pyroquet.numojo_write import save_numeric, NumericWriteOptions

def main() raises:
    var column = load_numeric[DType.float64]("input.parquet", "value")
    var values = column.values_mut()
    values.fill(1.25)
    save_numeric("output.parquet", column, NumericWriteOptions(codec=6))
```

Save it as `app.mojo` in the repository root and run:

```sh
pixi run --locked mojo run -I src app.mojo
```

Choose the dtype that matches your input. Null entries stay null, even when you
change the underlying values. The mutable array shares storage with the column;
changes through either handle affect the same values.

**Saving requires a new destination:** Pyroquet refuses to overwrite an existing
file. For complete programs, see the [load and save examples](examples/) and the
[command-line mutation example](examples/mutate_numeric.mojo).

## Read more than one column

For a flat file with numeric fields named `x` and `y`, request both in
the order you want. Set `workers` to let them decode in parallel.

```mojo
from pyroquet.table_io import load_table

def main() raises:
    var fields: List[String] = ["y", "x"]
    var table = load_table("input.parquet", fields^, workers=2)
    print(table.column(0).name(), table.num_rows())
```

The default is one worker. For a large file that isn't cached and that you load
once, `direct=True` can be faster, because it bypasses the page cache. See [table loading](docs/format-and-api.md#tables-budgets-and-publication)
for the scope of parallelism and the memory budget.

## What can I read and write?

| Feature | Support in 0.2.0 |
|---|---|
| Numbers | Signed and unsigned 8-, 16-, 32- and 64-bit integers; FLOAT16, FLOAT32 and FLOAT64 |
| Other values | Booleans, UTF-8 strings, ENUM, raw bytes and fixed-width binary |
| Nulls | Nullable columns, with nulls distinct from floating-point NaNs |
| Tables | Flat tables; non-repeated STRUCTs and LISTs of primitive values |
| Compression | Uncompressed, Snappy, GZIP and ZSTD |
| Reading | V1/V2 pages; PLAIN, supported dictionary encodings, integer DELTA_BINARY_PACKED and RLE Boolean |
| Writing | PLAIN pages with configurable page and row-group sizes |

Floating-point I/O preserves bits, including signed zero and NaN payloads.
Nested data preserves the difference between null parents, null lists, empty
lists and null elements.

This first release supports a subset of Parquet. Dates and times, decimals,
INT96, MAP, LIST of LIST, LIST of STRUCT, dictionary writing, and several page
encodings are not supported. Parquet page CRCs are not verified. See the
[format and API contracts](docs/format-and-api.md) for the exact boundaries.

Loads have a **1 GiB decoded-output budget** by default. Increase
`max_output_bytes` for larger data. This is not a total memory limit: temporary
buffers, dictionaries and codec workspaces also use memory.

## Validation

Release checks compare complete values, types, null locations, row order and
relevant metadata against **PyArrow, DuckDB and Fastparquet**. They also cover
malformed files, ownership rules, package imports and two files larger than
1 GiB on disk.

```sh
pixi run --locked check-release
pixi run --locked check-release-large
```

Both gates are required for a release. Some reader features cannot be compared
fully; those outcomes remain documented nonpasses. Read the
[compatibility notes](docs/compatibility.md) and
[qualification workflow](tests/release/README.md) for details.

## More information

- [Format and API contracts](docs/format-and-api.md): types, nesting, mutation, memory budgets and file writing.
- [Building and distribution](docs/distribution.md): source dependencies, packages and CI.
- [0.2.0 release notes](docs/release-0.2.0.md): Mojo 1.3 and MAX 26.8 toolchain.
- [0.1.1 release notes](docs/release-0.1.1.md): mojo-snappy 0.2.0 update.
- [0.1.0 release notes](docs/release-0.1.0.md): release scope and limitations.

Pyroquet is licensed under [Apache-2.0](LICENSE). See the
[third-party notices](THIRD_PARTY_NOTICES.md) for dependency licenses and attribution.

<p align="center">
  <img src="assets/branding/pyroquet-logo-square.png" alt="Pyroquet flame mascot stacking data columns" width="160">
</p>
