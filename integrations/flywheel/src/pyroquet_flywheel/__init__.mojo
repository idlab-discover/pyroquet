"""Read Parquet files with Pyroquet through Flywheel and io_uring.

Pass a reader to one of Pyroquet's loaders:

    from pyroquet.table_io import load_table
    from pyroquet_flywheel import IoUringReader

    var table = load_table[IoUringReader]("large.parquet")

Both readers raise if the system blocks io_uring.
"""

from flywheel import BatchReader, ReadMethod, Sample
from pyroquet.io import (
    FileRange,
    SharedFile,
    WindowReader,
    buffered_window_bytes,
)

comptime IoUringReader = FlywheelReader[direct=False]
"""Loads the next window while the current one is decoded.

This can help one worker load a file that isn't cached.
"""

comptime DirectReader = FlywheelReader[direct=True]
"""Like IoUringReader, but bypasses the page cache with O_DIRECT.

Use it for a large file that isn't cached and won't be read again soon. It raises
if the filesystem doesn't support it.
"""


struct FlywheelReader[*, direct: Bool](WindowReader):
    """Two windows in Flywheel's buffers: the current one, and the next one.

    Dropping the reader waits for the read in flight.

    Parameters:
        direct: Whether to bypass the page cache.
    """

    var _reader: BatchReader
    var _file: SharedFile
    """Keeps open the descriptor that the reader's path names."""

    @staticmethod
    def window_bytes(readers: Int) -> Int:
        # The kernel doesn't read ahead of direct reads, so make them large.
        return 1024 * 1024 if Self.direct else buffered_window_bytes(readers)

    def __init__(out self, file: SharedFile, capacity: Int) raises:
        # Don't use .auto. It may map the file, and then a file that shrinks
        # meanwhile ends the process instead of raising an error.
        self._reader = BatchReader(
            # Reopen the descriptor. The path may name another file by now.
            ["/proc/self/fd/" + String(file.descriptor())],
            method=ReadMethod.direct if Self.direct else ReadMethod.uring,
            batch_bytes=capacity,
            max_samples=1,
            # A window is at most two pieces of 512 KiB. Unaligned direct reads
            # can add a block of 128 KiB for each unit of depth.
            depth=4,
        )
        self._file = file

    def submit(mut self, range: FileRange) raises:
        self._reader.submit([Sample(0, range.offset, range.length)])

    def finish(mut self) raises:
        _ = self._reader.finish()

    def window[o: ImmOrigin, //](ref[o] self) raises -> ImmSpan[UInt8, o]:
        # SAFETY: only a method that mutates this reader changes the batch.
        return self._reader.current().bytes.unsafe_origin_cast[o]()
