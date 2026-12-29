# Third-party notices

Pyroquet is licensed under Apache-2.0; see [LICENSE](LICENSE). Dependency
licenses remain applicable to their respective code. These notices preserve the
licenses for the pinned release dependencies and development corpus.

| Component | Pinned source/version | License and retained notice |
| --- | --- | --- |
| [NuMojo](https://github.com/Mojo-Numerics-and-Algorithms-group/NuMojo) | `0.12.0` at `b377ba1af5169bedf7ccd2dd2f4887159a58e17a` | [Apache-2.0 with the upstream LLVM exceptions](licenses/NUMOJO-LICENSE) |
| [mojo-snappy](https://github.com/idlab-discover/mojo-snappy) | `0.2.1` at `a7751a507f5e54e499ed33c40926ae3a3b586021` | [Apache-2.0](licenses/MOJO-SNAPPY-LICENSE); [Google Snappy BSD-3-Clause notice](licenses/MOJO-SNAPPY-THIRD-PARTY-NOTICES.md) for the upstream-adapted algorithms |
| [Flywheel](https://github.com/Str-Gen/flywheel) | the submodule `deps/flywheel` | [Apache-2.0 with LLVM exceptions](licenses/FLYWHEEL-LICENSE) |
| [io_uring](https://github.com/Str-Gen/io_uring) | the submodule pinned by `deps/flywheel` | [Apache-2.0 with LLVM exceptions](licenses/IO-URING-LICENSE) |
| [zlib](https://zlib.net/) | `1.3.2` | [zlib license and copyright notice](licenses/ZLIB-LICENSE) |
| [Zstandard](https://github.com/facebook/zstd) | `1.5.7` | [BSD-3-Clause license and copyright notice](licenses/ZSTD-LICENSE) |
| MAX core | `26.8.0` | `LicenseRef-Modular-Proprietary`, as declared by the pinned Modular package; supplied separately with its upstream distribution terms |
| [Fastparquet golden corpus](https://github.com/dask/fastparquet) | `f4beb59382e584354c4b2ef2c7a42efa4e97f024` | [Upstream Apache-2.0 license](tests/release/notices/FASTPARQUET-LICENSE) and [corpus notice](tests/release/notices/FASTPARQUET-NOTICE.md) |

NuMojo, mojo-snappy, Flywheel and io_uring are precompiled Mojo package
dependencies. GZIP and ZSTD use their
external native codec libraries through FFI. The Fastparquet corpus and Python
oracle packages are development/qualification inputs, not library execution
dependencies. Their exact versions are recorded in `tests/oracle-requirements.txt`.

MAX core (required when consuming the precompiled package), the compiler, and
the Mojo runtime are supplied separately by the pinned Pixi packages and retain their upstream distribution terms and notices. This source
repository does not redistribute those package binaries.
