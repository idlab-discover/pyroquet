"""One open Parquet file, read at explicit offsets."""

from std.io.file import FileHandle
from io_uring import DirectFile, PositionedReader, SharedFile


trait PageSource:
    """Bytes that a page cursor can look at before it knows a page's size."""

    def peek(mut self, offset: Int, length: Int) raises -> List[UInt8]:
        """Copy bytes at a file offset. Bodies are read separately."""
        ...


struct FileSource(Movable, PageSource):
    """Exact reads that each depend on the one before.

    A read of several MiB, such as the footer of a wide table, is split into
    pieces that run at once. Column chunks go through a ChunkReader over
    `share`.
    """

    var _path: String
    var _file: FileHandle
    var _reader: PositionedReader
    var _size: Int

    def __init__(out self, path: String) raises:
        self._path = path
        self._file = open(path, "r")
        # io_uring has no call for the size of an open file. No read uses the
        # cursor that this moves.
        var size = self._file.seek(0, 2)
        if size > UInt64(Int.max):
            raise Error(path + ": file is too large")
        self._size = Int(size)
        self._reader = PositionedReader(allow_fallback=True)

    def size(self) -> Int:
        return self._size

    def peek(mut self, offset: Int, length: Int) raises -> List[UInt8]:
        return self._reader.read_exact_at(self._file, offset, length)

    def share(deinit self, *, direct: Bool = False) raises -> SharedFile:
        """Hand over the open file, for readers on any thread.

        Args:
            direct: Bypass the page cache, or raise if the filesystem can't.
        """
        var file = SharedFile(self._file^)
        if not direct:
            return file
        # Reopen this descriptor, because the path may name another file by now.
        var descriptor = "/proc/self/fd/" + String(file.fd().unsafe_fd())
        var unbuffered: SharedFile
        try:
            unbuffered = SharedFile(DirectFile(descriptor))
        except error:
            raise Error(self._path + ": no direct I/O: " + String(error))
        # Keep the descriptor open until here.
        _ = file^
        return unbuffered^
