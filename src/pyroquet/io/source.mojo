"""One open Parquet file, read at explicit offsets."""

from std.ffi import ErrNo, external_call, get_errno
from std.io import RawFileDescriptor
from std.io.file import FileHandle
from std.memory import ArcPointer


@fieldwise_init
struct FileRange(ImplicitlyCopyable):
    """Bytes of a file."""

    var offset: Int
    var length: Int


struct SharedFile(ImplicitlyCopyable):
    """An open file for readers on any thread. The last copy closes it."""

    var _handle: ArcPointer[FileHandle]

    def __init__(out self, var handle: FileHandle):
        self._handle = ArcPointer(handle^)

    def descriptor(self) -> Int32:
        """Borrow the descriptor, which stays open as long as this value."""
        return RawFileDescriptor(self._handle[])._raw()

    def read_into(self, offset: Int, dst: MutSpan[UInt8, _]) raises:
        """Fill dst from a file offset, without using the file's cursor."""
        var done = 0
        while done < len(dst):
            var rest = dst[done:]
            # Linux reads at most about 2 GiB at once, and then returns less.
            var count = external_call["pread", Int](
                self.descriptor(),
                rest.unsafe_ptr(),
                len(rest),
                offset + done,
            )
            if count > 0:
                done += count
                continue
            var reason = String("the file ends early")
            if count < 0:
                var code = get_errno()
                if code == ErrNo.EINTR:
                    continue
                reason = String(code)
            raise Error(
                t"Read failed at offset {offset}, length {len(dst)}: {reason}"
            )


trait PageSource:
    """Bytes that a page cursor can look at before it knows a page's size."""

    def peek(mut self, offset: Int, length: Int) raises -> List[UInt8]:
        """Copy bytes at a file offset. Bodies are read separately."""
        ...


struct FileSource(Movable, PageSource):
    """Exact reads that each depend on the one before.

    Column chunks go through a ChunkReader over `share`.
    """

    var _file: SharedFile
    var _size: Int

    def __init__(out self, path: String) raises:
        var file = open(path, "r")
        # No read uses the cursor that this moves.
        var size = file.seek(0, 2)
        if size > UInt64(Int.max):
            raise Error(path + ": file is too large")
        self._size = Int(size)
        self._file = SharedFile(file^)

    def size(self) -> Int:
        return self._size

    def peek(mut self, offset: Int, length: Int) raises -> List[UInt8]:
        var bytes = List[UInt8](capacity=length)
        bytes.resize(unsafe_uninit_length=length)
        self._file.read_into(offset, Span(bytes))
        return bytes^

    def share(deinit self) -> SharedFile:
        """Hand over the open file, for readers on any thread."""
        return self._file


trait WindowReader(Deinitable, Movable):
    """Loads the windows of a ChunkReader, one after another, for one thread.

    Loaders take one as a parameter. PreadReader is the default. Another package
    can supply one that reads ahead.
    """

    @staticmethod
    def window_bytes(readers: Int) -> Int:
        """Choose the largest window for one of several readers of a load.

        Return a power of two. This bounds the memory of each reader.
        """
        ...

    def __init__(out self, file: SharedFile, capacity: Int) raises:
        """Prepare to read windows of at most `capacity` bytes."""
        ...

    def submit(mut self, range: FileRange) raises:
        """Request the window after the current one, which stays valid.

        Every request is finished before the next one.
        """
        ...

    def finish(mut self) raises:
        """Wait for the request, and make it the current window.

        If this raises, there is no current window, and requests may continue.
        """
        ...

    def window[o: ImmOrigin, //](ref[o] self) raises -> ImmSpan[UInt8, o]:
        """Borrow the current window."""
        ...


def buffered_window_bytes(readers: Int) -> Int:
    """Share 1 MiB between up to 8 readers. Further ones get 128 KiB each.

    The kernel already reads ahead of these windows. A lone reader wants few,
    large calls. Many readers with large windows push bytes out of the CPU's
    cache before they are decoded, which was slower even for files that came
    from the drive.
    """
    var bytes = 1024 * 1024
    while bytes > 128 * 1024 and bytes * readers > 1024 * 1024:
        bytes //= 2
    return bytes


struct PreadReader(WindowReader):
    """Reads each window with pread when it is needed."""

    var _file: SharedFile
    var _next: FileRange
    var _bytes: List[UInt8]

    @staticmethod
    def window_bytes(readers: Int) -> Int:
        return buffered_window_bytes(readers)

    def __init__(out self, file: SharedFile, capacity: Int) raises:
        self._file = file
        self._next = FileRange(0, 0)
        self._bytes = List[UInt8](capacity=capacity)

    def submit(mut self, range: FileRange) raises:
        self._next = range

    def finish(mut self) raises:
        self._bytes.resize(unsafe_uninit_length=self._next.length)
        self._file.read_into(self._next.offset, Span(self._bytes))

    def window[o: ImmOrigin, //](ref[o] self) raises -> ImmSpan[UInt8, o]:
        # SAFETY: only a method that mutates this reader changes the list.
        return Span(self._bytes).as_imm().unsafe_origin_cast[o]()
