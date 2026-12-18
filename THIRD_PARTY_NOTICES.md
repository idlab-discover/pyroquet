# Third-party notices

Pyroquet is licensed under Apache-2.0; see [LICENSE](LICENSE). Dependency
licenses remain applicable to their respective code. These notices preserve the
licenses for the pinned release dependencies and development corpus.

| Component | Pinned source/version | License and retained notice |
| --- | --- | --- |
| [NuMojo](https://github.com/Mojo-Numerics-and-Algorithms-group/NuMojo) | `0.12.0` at `cc7517d1bbf4601f20df4590b8f23d30819edd7c` with [local compatibility changes](conda.recipe/numojo/signed-values.patch) | [Apache-2.0 with the upstream LLVM exceptions](licenses/NUMOJO-LICENSE) |
| [mojo-snappy](https://github.com/idlab-discover/mojo-snappy) | `0.2.1` at `a7751a507f5e54e499ed33c40926ae3a3b586021` | [Apache-2.0](licenses/MOJO-SNAPPY-LICENSE); [Google Snappy BSD-3-Clause notice](licenses/MOJO-SNAPPY-THIRD-PARTY-NOTICES.md) for the upstream-adapted algorithms |
| [zlib](https://zlib.net/) | `1.3.2` | [zlib license and copyright notice](licenses/ZLIB-LICENSE) |
| [Zstandard](https://github.com/facebook/zstd) | `1.5.7` | [BSD-3-Clause license and copyright notice](licenses/ZSTD-LICENSE) |
| MAX core | `26.8.0` | `LicenseRef-Modular-Proprietary`, as declared by the pinned Modular package; supplied separately with its upstream distribution terms |
| [Fastparquet golden corpus](https://github.com/dask/fastparquet) | `f4beb59382e584354c4b2ef2c7a42efa4e97f024` | [Upstream Apache-2.0 license](tests/release/notices/FASTPARQUET-LICENSE) and [corpus notice](tests/release/notices/FASTPARQUET-NOTICE.md) |

NuMojo and mojo-snappy are precompiled Mojo package dependencies. GZIP and ZSTD use their
external native codec libraries through FFI. The Fastparquet corpus and Python
oracle packages are development/qualification inputs, not library execution
dependencies. Their exact versions are recorded in `tests/oracle-requirements.txt`.

MAX core (required when consuming the precompiled package), the compiler, and
the Mojo runtime are supplied separately by the pinned Pixi packages and retain their upstream distribution terms and notices. This source
repository does not redistribute those package binaries.
