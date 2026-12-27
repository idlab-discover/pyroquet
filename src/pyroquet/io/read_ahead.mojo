"""Column chunks read ahead of the decoder, within a fixed amount of memory.

A ReadPlan lists the file ranges of every selected column. Each worker owns one
ChunkReader, which claims columns from the plan and keeps windows of them in
flight while the worker decodes earlier ones. The next column is claimed as soon
as the current one has no more bytes to request, so the drive stays busy across
column boundaries.
"""

from std.atomic import Atomic
from std.memory import unsafe_memcpy
from io_uring import (
    AlignedBuffer,
    FileRange,
    Finished,
    ReadQueue,
    RequestId,
    SharedFile,
)
from .source import PageSource


@fieldwise_init
struct ReadAhead(ImplicitlyCopyable):
    """How far one reader reads ahead, which bounds its memory."""

    var windows: Int
    """The most buffers that it holds, at least two."""
    var window_bytes: Int
    """The size of one read and its buffer, which is a power of two."""

    @staticmethod
    def buffered(readers: Int) -> Self:
        """Share 2 MiB between up to 8 readers. Further ones add 256 KiB each.

        The kernel already reads ahead of these windows. Every read hands over
        to a kernel thread, so a lone reader wants large ones. Many readers
        with large windows push bytes out of the CPU's cache before they are
        decoded, which was slower even for files that came from the drive.
        """
        var bytes = 1024 * 1024
        while bytes > 128 * 1024 and bytes * readers > 1024 * 1024:
            bytes //= 2
        return Self(2, bytes)

    @staticmethod
    def direct() -> Self:
        """Hold 1 MiB for direct I/O, where nothing else reads ahead.

        The queue allocates as much again if a chunk isn't aligned, which is
        usual.
        """
        return Self(8, 128 * 1024)

    def bytes(self) -> Int:
        return self.windows * self.window_bytes


# _get_owned_interior is private to the standard library, so keep it here. It
# makes using borrowed bytes after the next call to a reader a compile error.
comptime ChunkOrigin[origin: Origin] = origin._get_owned_interior["window"]


struct ReadPlan(Movable):
    """The chunks of each selected column, and which column is claimed next."""

    var _columns: List[List[FileRange]]
    var _order: List[Int]
    var _next: Int64
    var _longest: Int
    """The bytes of the longest chunk."""

    def __init__(out self, var columns: List[List[FileRange]]):
        """Plan to decode columns in the order listed.

        Args:
            columns: The chunks of each column, in the order they are decoded.
        """
        self._columns = columns^
        self._order = [i for i in range(len(self._columns))]
        self._next = 0
        self._longest = 0
        for chunks in self._columns:
            for chunk in chunks:
                self._longest = max(self._longest, chunk.length)

    def __init__(
        out self, var columns: List[List[FileRange]], costs: List[Int]
    ):
        """Plan to decode the most expensive columns first.

        No worker then starts a long column when the others are nearly done.
        """
        self = Self(columns^)

        def dearer(a: Int, b: Int) {imm costs} -> Bool:
            return costs[a] > costs[b] or (costs[a] == costs[b] and a < b)

        sort(self._order, dearer)

    def claim(self) -> Optional[Int]:
        """Take the next column. Each is returned once, to any thread."""
        # SAFETY: only this atomic counter changes while readers share the plan.
        var next = Pointer(to=self._next).unsafe_mut_cast[True]()
        var i = Int(Atomic[Int64].fetch_add[ordering=.relaxed](next, 1))
        if i >= len(self._order):
            return None
        return self._order[i]


struct _Window(Movable):
    """One requested piece of a chunk."""

    var column: Int
    var chunk: Int
    var range: FileRange
    var id: RequestId
    var buffer: Optional[AlignedBuffer]
    """The bytes, once the read has finished."""
    var error: Optional[Error]

    def __init__(
        out self, column: Int, chunk: Int, range: FileRange, id: RequestId
    ):
        self.column = column
        self.chunk = chunk
        self.range = range
        self.id = id
        self.buffer = None
        self.error = None

    def end(self) -> Int:
        return self.range.offset + self.range.length


struct ChunkReader[plan_origin: ImmOrigin](Movable, PageSource):
    """Sequential access to the claimed columns of a plan, for one thread.

    Holds at most the buffers of its ReadAhead, counting those in flight, plus
    one page or header that crosses them. A failed read raises only when
    its bytes are used. Dropping the reader waits for the reads in flight.
    """

    var _queue: ReadQueue[AlignedBuffer]
    var _file: SharedFile
    var _plan: ImmPointer[ReadPlan, Self.plan_origin]
    var _ahead: ReadAhead
    var _buffers: Int
    """Buffers allocated so far."""
    var _free: List[AlignedBuffer]
    var _windows: List[_Window]
    """Requested windows, in the order they are used."""
    var _claimed: List[Int]
    """Columns to decode, starting with the current one."""
    var _chunk: Int
    """The chunk of the current column that is being decoded."""
    var _next_chunk: Int
    """The chunk of the last claimed column that is being requested."""
    var _requested: Int
    """Bytes of that chunk requested so far."""
    var _page: List[UInt8]
    """A page that crosses windows."""

    def __init__(
        out self,
        file: SharedFile,
        plan: ImmPointer[ReadPlan, Self.plan_origin],
        *,
        ahead: ReadAhead = .buffered(1),
    ) raises:
        self._queue = ReadQueue[AlignedBuffer](
            depth=ahead.windows, allow_fallback=True
        )
        self._file = file
        self._plan = plan
        self._ahead = ahead
        self._buffers = 0
        self._free = []
        self._windows = []
        self._claimed = []
        self._chunk = 0
        self._next_chunk = 0
        self._requested = 0
        self._page = []

    def method(self) -> StaticString:
        """Return "uring" or "pread"."""
        return self._queue.method()

    def next_column(mut self) -> Optional[Int]:
        """Move to the next claimed column, dropping what is left of this one.

        Return its index in the plan, or None when every column is claimed.
        """
        if len(self._claimed):
            var column = self._claimed.pop(0)
            while len(self._windows) and self._windows[0].column == column:
                self._drop_window()
        if not len(self._claimed) and not self._claim():
            return None
        self._chunk = -1
        return self._claimed[0]

    def next_chunk(mut self):
        """Move to the next chunk of this column. Call it before the first."""
        self._chunk += 1

    def peek(mut self, offset: Int, length: Int) raises -> List[UInt8]:
        """Copy bytes of the current chunk, which stay available.

        Both this and `take` need offsets that never decrease within a chunk.
        """
        if length > self._ahead.window_bytes // 2:
            return self._read_alone(offset, length)
        var result = List[UInt8](capacity=length)
        if length == 0:
            return result^
        self._seek(offset)
        var i = 0
        while True:
            self._load(i, offset + len(result))
            ref window = self._windows[i]
            var at = offset + len(result) - window.range.offset
            var count = min(length - len(result), window.range.length - at)
            result.extend(window.buffer.value().span()[at : at + count])
            if len(result) == length:
                return result^
            i += 1

    def take(
        mut self, offset: Int, length: Int
    ) raises -> ImmSpan[UInt8, ChunkOrigin[ImmOrigin(origin_of(self))]]:
        """Borrow bytes of the current chunk until the next call."""
        comptime origin = ChunkOrigin[ImmOrigin(origin_of(self))]
        if length == 0:
            return {}
        self._seek(offset)
        self._load(0, offset)
        var at = offset - self._windows[0].range.offset
        if length <= self._windows[0].range.length - at:
            # SAFETY: the window keeps its buffer until a later call, which
            # ends this borrow. The same holds for the page below.
            return ImmSpan[UInt8, origin](
                unsafe_ptr=self._windows[0]
                .buffer.value()
                .span()
                .unsafe_ptr()
                .unsafe_offset(at)
                .unsafe_mut_cast[False]()
                .unsafe_origin_cast[origin](),
                length=length,
            )
        if self._page.capacity() < length:
            # Growing would double the size, and copy the previous page.
            self._page = []
            self._page.reserve(length)
        self._page.resize(unsafe_uninit_length=length)
        var done = 0
        while True:
            ref window = self._windows[0]
            var count = min(length - done, window.range.length - at)
            unsafe_memcpy(
                dest=self._page.unsafe_ptr().unsafe_offset(done),
                src=window.buffer.value().span().unsafe_ptr().unsafe_offset(at),
                count=count,
            )
            done += count
            if done == length:
                return ImmSpan[UInt8, origin](
                    unsafe_ptr=self._page.unsafe_ptr()
                    .unsafe_mut_cast[False]()
                    .unsafe_origin_cast[origin](),
                    length=length,
                )
            self._drop_window()
            self._load(0, offset + done)
            at = 0

    def _read_alone(mut self, offset: Int, length: Int) raises -> List[UInt8]:
        """Read bytes that the windows may be too small for."""
        var id = self._queue.read(
            self._file, FileRange(offset, length), AlignedBuffer(length)
        )
        while True:
            guard case .some(var done) = self._queue.wait() else:
                raise Error("A requested read is missing")
            if done.id == id:
                return List(done^.take().span())
            self._keep(done^)

    def _claim(mut self) -> Bool:
        """Add a column to request, or return False if none is left."""
        guard case .some(var column) = self._plan[].claim() else:
            return False
        self._claimed.append(column)
        self._next_chunk = 0
        self._requested = 0
        return True

    def _request(mut self) raises:
        """Request as many windows as there are buffers."""
        var added = False
        while len(self._free) or self._buffers < self._ahead.windows:
            var column = self._claimed[len(self._claimed) - 1]
            ref chunks = self._plan[]._columns[column]
            if self._next_chunk == len(chunks):
                if not self._claim():
                    break
                continue
            var chunk = chunks[self._next_chunk]
            if self._requested == chunk.length:
                self._next_chunk += 1
                self._requested = 0
                continue
            var range = FileRange(
                chunk.offset + self._requested,
                # Direct reads avoid a copy if they start at a multiple of this.
                min(
                    self._ahead.window_bytes
                    - (chunk.offset + self._requested)
                    % self._ahead.window_bytes,
                    chunk.length - self._requested,
                ),
            )
            var buffer: AlignedBuffer
            if len(self._free):
                buffer = self._free.pop()
            else:
                buffer = AlignedBuffer(
                    min(self._ahead.window_bytes, self._plan[]._longest)
                )
                self._buffers += 1
            var id = self._queue.read(self._file, range, buffer^)
            self._windows.append(_Window(column, self._next_chunk, range, id))
            self._requested += range.length
            added = True
        if added:
            self._queue.submit()

    def _request_until(mut self, count: Int) raises:
        """Request at least `count` windows, which must fit the bound."""
        self._request()
        while len(self._windows) < count:
            # Reads of dropped windows hold their buffers until they finish.
            guard self._queue.pending() else:
                raise Error("Read past the planned column chunks")
            self._collect()
            self._request()

    def _seek(mut self, offset: Int) raises:
        """Drop the windows before an offset of the current chunk."""
        while True:
            self._request_until(1)
            ref window = self._windows[0]
            if window.column != self._claimed[0] or window.chunk > self._chunk:
                raise Error("Read past the end of a column chunk")
            if window.chunk == self._chunk and offset < window.end():
                if offset < window.range.offset:
                    raise Error("Read before the current column chunk offset")
                return
            self._drop_window()

    def _load(mut self, i: Int, offset: Int) raises:
        """Wait for window i, which must continue the chunk at an offset."""
        self._request_until(i + 1)
        if (
            self._windows[i].column != self._claimed[0]
            or self._windows[i].chunk != self._chunk
            or offset < self._windows[i].range.offset
        ):
            raise Error("Read past the end of a column chunk")
        while not self._windows[i].buffer:
            self._collect()
        if case .some(ref error) = self._windows[i].error:
            raise error.copy()

    def _collect(mut self) raises:
        """Wait for any request to finish."""
        guard case .some(var done) = self._queue.wait() else:
            raise Error("A requested window is missing")
        self._keep(done^)

    def _keep(mut self, var done: Finished[AlignedBuffer]):
        """Give a finished read to its window, or recycle its buffer."""
        for i in range(len(self._windows)):
            if self._windows[i].id == done.id:
                self._windows[i].error = done.error.copy()
                self._windows[i].buffer = done^.into_buffer()
                return
        # Its window was dropped before the read finished.
        self._free.append(done^.into_buffer())

    def _drop_window(mut self):
        """Drop the first window. A read in flight keeps its buffer for now."""
        var window = self._windows.pop(0)
        if window.buffer:
            self._free.append(window.buffer.take())
