# Pyroquet 0.2.0

This checkout targets Linux x86-64 with Mojo 1.3.0 and MAX core 26.8.0.
Rebuild all precompiled Mojo packages together when switching compiler versions.

## Changes

- Pixi and Rattler use the same checksum-pinned NuMojo and mojo-snappy source
  builds. The [distribution guide](distribution.md) lists the exact revisions
  and local build strings. No sibling repositories are required.
- Borrowed spans track the underlying list elements. File publication consumes
  the staging handle exactly once, including when a competing writer wins.
- GZIP and ZSTD load their own codec symbols on glibc. This avoids mixing the
  private state of the selected library with the copy in MAX's LLVM runtime.
- CI builds the current checkout as a Conda package. Annotated version tags
  produce a draft release with package checksums and the source revision.
- Internal dispatch on Parquet and Thrift codes uses Mojo `match`
  statements and named spec constants. Accepted and rejected inputs are
  unchanged.

The Pyroquet API, the supported Parquet subset and all limitations are the same
as in [0.1.0](release-0.1.0.md). The release workflow requires both ordinary and
large-file qualification on the tagged commit, plus isolated Conda installation
tests.

Licensed under Apache-2.0; see [third-party notices](../THIRD_PARTY_NOTICES.md).
