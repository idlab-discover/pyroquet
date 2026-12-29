# Building and distribution

Pyroquet 0.2.0 is distributed as source on
[GitHub](https://github.com/idlab-discover/pyroquet). Build a later revision from a
clone with its submodules. GitHub's source archives leave them out. No PyPI or Conda channel package is published by this project.

## Conda package candidate

The recipe in `conda.recipe/recipe.yaml` packages the current checkout
for Linux x86-64. Build and test it with:

```sh
pixi run --locked -e packaging conda-build
```

Check out the submodules first. The task builds and tests the io_uring recipe in
`deps/flywheel/deps/io_uring/conda.recipe`, and then the packages in `conda.recipe`,
which find it in the output channel. `conda.recipe/flywheel` compiles the same submodule. Its tests need a host that permits io_uring.

This invokes Rattler-Build 0.76.1, installs `pyroquet.mojoc` and
`compact_protocol.mojoc` under `lib/mojo`, and tests the installed artifact with
both assertion modes. Tests cover numeric writes, Snappy pages, GZIP, ZSTD,
FLOAT16 mutation and ENUM access without source or sibling include paths.
Artifacts are written to `build/conda/linux-64/`.

The published builds of NuMojo and mojo-snappy target Mojo 1.2. Until compatible
packages are available, Pixi and Rattler both use the same local recipes in
`conda.recipe/numojo` and `conda.recipe/mojo-snappy`. Each recipe checks its
source archive against a SHA-256 digest. The pinned upstream NuMojo revision
targets Mojo 1.3.0 and MAX core 26.8.0 and builds without local patches.

All five packages live in the output channel. Keep the four dependency packages
with the Pyroquet artifact. Pyroquet pins their build strings and includes no
dependency modules. The local builds are for this project and are separate from
the packages published on modular-community.

To test the local artifact, add the absolute `file:///.../build/conda` channel
before the Modular and conda-forge channels in a fresh Pixi
project, then add `pyroquet ==0.2.0 mojo130_3`. Set the following in the consumer manifest
so the native codec loader finds the environment's libraries:

```toml
[activation.env]
LD_LIBRARY_PATH = "$CONDA_PREFIX/lib"
```

Applications can then import `pyroquet` without `-I src` or sibling checkouts.

Community publication requires submitting the recipe to
[`modular/modular-community`](https://github.com/modular/modular-community)
under `recipes/pyroquet/recipe.yaml`. The recipe lists GitHub user `Str-Gen`
as maintainer. The channel's maintainers control acceptance and publication;
creating a prefix.dev account does not grant channel upload access. A local
build or submitted PR does not establish that the package is published.

## Reproducible setup

The supported target is Linux x86-64. Install Git, Python 3, Pixi 0.87.0 and
uv 0.12.10, then run `python3 tools/bootstrap.py` from a clean checkout.
Bootstrap fetches missing submodules, installs the locked Pixi environment and sets
up pinned independent readers in `build/oracle-uv`. Pixi builds the Mojo
dependencies on first install without using sibling checkouts.

| Dependency | Pinned version |
|---|---|
| Mojo | 1.3.0 |
| NuMojo | 0.12.0 at [b377ba1](https://github.com/Mojo-Numerics-and-Algorithms-group/NuMojo/commit/b377ba1af5169bedf7ccd2dd2f4887159a58e17a) (`mojo130_b377ba1_2`) |
| mojo-snappy | 0.2.1 (`mojo130_1`) |
| Flywheel | 0.1.0, the submodule `deps/flywheel` (`mojo130_2`) |
| io_uring | 0.3.0, the submodule that `deps/flywheel` pins |
| MAX core (required by NuMojo) | 26.8.0 |
| zlib | 1.3.2 |
| ZSTD | 1.5.7 |

To update Flywheel and io_uring, run `git submodule update --init --remote deps/flywheel`
and `git submodule update --init --recursive`. If their versions changed, update
`conda.recipe/flywheel/recipe.yaml` and what pins it. Then run
`pixi update mojo-flywheel mojo-io-uring`, and commit the submodule with `pixi.lock`.

Keep the checkout in its installed location. If it moves, run `pixi clean` and then
`pixi install --locked`. Its environments contain absolute paths, and
`pixi reinstall` refuses to repair them.

## Build and consume the library

```sh
pixi run --locked package          # build/pyroquet.mojoc
pixi run --locked package-compact  # build/compact_protocol.mojoc
```

From this checkout, compile an application from source:

```sh
pixi run --locked mojo build -I src app.mojo -o build/app
pixi run --locked ./build/app
```

To import the precompiled packages instead, build both packages above and use
`-I build` in place of `-I src`. The locked environment, which supplies NuMojo,
mojo-snappy, Flywheel and io_uring, is still required. Use absolute include paths when building elsewhere.

The `.mojoc` files are tied to the pinned Mojo toolchain. They are not standalone
executables or self-contained installations. Run consumers through Pixi to use
the matching Mojo runtime and codec libraries. Python is used for development
and qualification, not library execution.

## CI and release qualification

Dependabot checks action versions weekly. After changing action references
manually, run [`gh actions-lock`](https://docs.github.com/en/actions/how-tos/secure-your-work/lock-workflow-dependencies)
and commit `.github/workflows/actions.lock` with the workflows.

GitHub Actions uses pinned action revisions and Pixi 0.87.0 on Ubuntu 24.04.
Every run performs ordinary qualification. Runs on `main` and version tags also
perform the mandatory large-file gate using the same frozen exporter. On other
branches, manual dispatch can enable large qualification.

The workflow uploads qualification reports and stdout/stderr logs, including
independent writer results. A separate package job tests an isolated Conda installation and uploads the
five packages, SHA256SUMS and SOURCE_COMMIT. Annotated version tags on main call
the same CI workflow, verify versions and checksums, and create a draft GitHub
release with these artifacts. Channel publication remains separate. See the [qualification workflow](../tests/release/README.md)
for the checks and evidence contracts.

For a release, commit the final source, documentation and assets together as a
reviewable release increment. Qualify that exact clean commit with both gates,
then create an annotated version tag and publish a GitHub release with the
release notes. Do not move an existing release tag. Known oracle limitations
must remain visible in the release description.
