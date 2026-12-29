"""One open Parquet file, read at explicit offsets."""

from std.io.file import FileHandle
from io_uring import PositionedReader, SharedFile


trait PageSource:
    """Bytes that a page cursor can look at before it knows a page's size."""

    def peek(mut self, offset: Int, length: Int) raises -> List[UInt8]:
        """Copy bytes at a file offset. Bodies are read separately."""
        ...


struct FileSource(Movable, PageSource):
    """Exact reads that each depend on the one before.

    There is nothing to overlap, so this uses pread, which saves setting up a
    ring. Column chunks go through a ChunkReader over `share`.
    """

    var _file: FileHandle
    var _reader: PositionedReader
    var _size: Int

    def __init__(out self, path: String) raises:
        self._file = open(path, "r")
        # io_uring has no call for the size of an open file. No read uses the
        # cursor that this moves.
        var size = self._file.seek(0, 2)
        if size > UInt64(Int.max):
            raise Error(path + ": file is too large")
        self._size = Int(size)
        self._reader = PositionedReader.synchronous()

    def size(self) -> Int:
        return self._size

    def peek(mut self, offset: Int, length: Int) raises -> List[UInt8]:
        return self._reader.read_exact_at(self._file, offset, length)

    def share(deinit self) -> SharedFile:
        """Hand over the open file, for readers on any thread."""
        return SharedFile(self._file^)
