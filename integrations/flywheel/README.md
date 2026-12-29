# Pyroquet with Flywheel and io_uring

This optional package, `pyroquet_flywheel`, has two readers for Pyroquet's loaders.
They read through [Flywheel](https://github.com/Str-Gen/flywheel) and
[io_uring](https://github.com/Str-Gen/io_uring).

```mojo
from pyroquet.table_io import load_table
from pyroquet_flywheel import DirectReader

def main() raises:
    var table = load_table[DirectReader]("large.parquet", workers=8)
    print(table.num_rows())
```

| Reader | Behaviour | Memory for windows |
|---|---|---|
| Pyroquet's default | Reads each window when it is needed | 1 MiB for up to 8 workers, and 128 KiB for each further one |
| `IoUringReader` | Loads the next window during decoding | Twice the default |
| `DirectReader` | Also bypasses the page cache | 2 MiB per worker, plus 512 KiB to align reads |

Start with the default. Measure `DirectReader` on a large file that isn't cached
and that you load once. It is slower for cached files. `load_nested_table` and
`load_numeric` take a reader too: `load_numeric[DType.float32, IoUringReader](...)`.

Both readers raise if the system blocks io_uring, as many containers do.
`DirectReader` also raises if the filesystem doesn't support `O_DIRECT`. They
reopen the file through `/proc/self/fd`, so `/proc` must be mounted.

## Build and test

This directory is its own Pixi workspace. From the root of the repository:

```sh
git submodule update --init --recursive
cd integrations/flywheel
pixi run --locked check
```

The tests run Pyroquet's reader checks with both readers, and then check the errors
with io_uring blocked. To use the package from source, add
`-I integrations/flywheel/src` to the options for Pyroquet.

To build Conda packages, first run `pixi run --locked -e packaging conda-build` in
the root, and then the same command here. The packages land in `build/conda`.

## Update the dependencies

`deps/flywheel` is a submodule, which pins io_uring as its own submodule. Run
`git submodule update --init --remote deps/flywheel` and
`git submodule update --init --recursive`. If a version changed, update the recipes
in `conda.recipe`. Then run `pixi update mojo-flywheel mojo-io-uring` here, and commit
the submodule with `pixi.lock`.
