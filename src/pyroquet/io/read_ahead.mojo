"""Column chunks in the order they are decoded, within a fixed amount of memory.

A ReadPlan lists the file ranges of every selected column. Each worker owns one
ChunkReader, which claims columns from the plan and asks a WindowReader for the
next window as soon as it has the current one. The next column is claimed when
the current one has no more bytes to request, so a WindowReader that reads ahead
keeps the drive busy across column boundaries.
"""

from std.atomic import Atomic
from .source import (
    FileRange,
    PageSource,
    PreadReader,
    SharedFile,
    WindowReader,
)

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


@fieldwise_init
struct _Window(ImplicitlyCopyable):
    """One requested piece of a chunk."""

    var column: Int
    var chunk: Int
    var range: FileRange

    def end(self) -> Int:
        return self.range.offset + self.range.length


struct ChunkReader[Reader: WindowReader, plan_origin: ImmOrigin](
    Movable, PageSource
):
    """Sequential access to the claimed columns of a plan, for one thread.

    Holds the windows of its WindowReader, plus one page or header that crosses
    them. A failed read raises only when its bytes are used.
    """

    var _reader: Self.Reader
    var _plan: ImmPointer[ReadPlan, Self.plan_origin]
    var _window_bytes: Int
    var _window: Optional[_Window]
    """The piece that the reader's current window holds."""
    var _next: Optional[_Window]
    """The piece requested after it."""
    var _failure: Optional[Error]
    """Why the next piece could not be requested."""
    var _claimed: List[Int]
    """Columns to decode, starting with the current one."""
    var _chunk: Int
    """The chunk of the current column that is being decoded."""
    var _next_chunk: Int
    """The chunk of the last claimed column that is being requested."""
    var _requested: Int
    """Bytes of that chunk requested so far."""
    var _page: List[UInt8]
    """Bytes that cross windows, ending inside the current one."""
    var _page_offset: Int

    def __init__(
        out self,
        file: SharedFile,
        plan: ImmPointer[ReadPlan, Self.plan_origin],
        *,
        window_bytes: Int = Self.Reader.window_bytes(1),
    ) raises:
        """Prepare to read, with windows of a power of two bytes."""
        # The longest chunk may be empty, but a window may not.
        self._reader = Self.Reader(
            file, max(1, min(window_bytes, plan[]._longest))
        )
        self._plan = plan
        self._window_bytes = window_bytes
        self._window = None
        self._next = None
        self._failure = None
        self._claimed = []
        self._chunk = 0
        self._next_chunk = 0
        self._requested = 0
        self._page = []
        self._page_offset = 0

    def next_column(mut self) -> Optional[Int]:
        """Move to the next claimed column, dropping what is left of this one.

        Return its index in the plan, or None when every column is claimed.
        """
        if len(self._claimed):
            _ = self._claimed.pop(0)
        if not len(self._claimed) and not self._claim():
            return None
        self._chunk = -1
        return self._claimed[0]

    def next_chunk(mut self):
        """Move to the next chunk of this column. Call it before the first."""
        self._chunk += 1
        self._page.clear()

    def peek(mut self, offset: Int, length: Int) raises -> List[UInt8]:
        """Copy bytes of the current chunk, which stay available.

        Both this and `take` need offsets that never decrease within a chunk.
        """
        return List(self.take(offset, length))

    def take(
        mut self, offset: Int, length: Int
    ) raises -> ImmSpan[UInt8, ChunkOrigin[ImmOrigin(origin_of(self))]]:
        """Borrow bytes of the current chunk until the next call."""
        comptime origin = ChunkOrigin[ImmOrigin(origin_of(self))]
        if length == 0:
            return {}
        var kept = offset - self._page_offset
        if len(self._page) and 0 <= kept < len(self._page):
            if kept + length <= len(self._page):
                # SAFETY: only a later call changes the page, which ends this
                # borrow. The same holds for the window below.
                return (
                    Span(self._page)
                    .as_imm()[kept : kept + length]
                    .unsafe_origin_cast[origin]()
                )
            if not self._holds(offset):
                self._extend(offset, length)
                return Span(self._page).as_imm().unsafe_origin_cast[origin]()
        else:
            self._seek(offset)
        var window = self._window.value()
        if offset + length <= window.end():
            var at = offset - window.range.offset
            return self._reader.window()[at : at + length].unsafe_origin_cast[
                origin
            ]()
        self._extend(offset, length)
        return Span(self._page).as_imm().unsafe_origin_cast[origin]()

    def _holds(self, offset: Int) -> Bool:
        """Return whether the current window has this byte of the chunk."""
        guard case .some(window) = self._window else:
            return False
        return (
            len(self._claimed) != 0
            and window.column == self._claimed[0]
            and window.chunk == self._chunk
            and window.range.offset <= offset < window.end()
        )

    def _extend(mut self, offset: Int, length: Int) raises:
        """Collect bytes that cross windows in the page buffer."""
        var page = List[UInt8]()
        swap(page, self._page)
        var kept = offset - self._page_offset
        self._page_offset = offset
        if not 0 <= kept < len(page):
            kept = len(page)
        if kept or page.capacity() < length:
            # Keep what a peek collected from windows that are gone.
            var tail = List(Span(page)[kept:])
            page.clear()
            if page.capacity() < length:
                # Growing would double the size, so allocate it exactly.
                page = List[UInt8](capacity=length)
            page.extend(Span(tail))
        while True:
            var at = offset + len(page)
            if not self._holds(at):
                self._advance()
                if not self._holds(at):
                    raise Error("Read past the end of a column chunk")
            var window = self._window.value()
            var start = at - window.range.offset
            var count = min(length - len(page), window.end() - at)
            page.extend(self._reader.window()[start : start + count])
            if len(page) == length:
                break
        self._page = page^

    def _seek(mut self, offset: Int) raises:
        """Load the window that holds an offset of the current chunk."""
        while not self._holds(offset):
            if case .some(window) = self._window:
                if window.column == self._claimed[0] and (
                    window.chunk > self._chunk
                    or (
                        window.chunk == self._chunk
                        and offset < window.range.offset
                    )
                ):
                    raise Error("Read outside the current column chunk")
            self._advance()

    def _claim(mut self) -> Bool:
        """Add a column to request, or return False if none is left."""
        guard case .some(var column) = self._plan[].claim() else:
            return False
        self._claimed.append(column)
        self._next_chunk = 0
        self._requested = 0
        return True

    def _request(mut self):
        """Request the next window, if the plan has one."""
        while True:
            if not len(self._claimed):
                return
            var column = self._claimed[len(self._claimed) - 1]
            ref chunks = self._plan[]._columns[column]
            if self._next_chunk == len(chunks):
                if not self._claim():
                    return
                continue
            var chunk = chunks[self._next_chunk]
            if self._requested == chunk.length:
                self._next_chunk += 1
                self._requested = 0
                continue
            var offset = chunk.offset + self._requested
            # Direct reads avoid a copy if they start at a multiple of this.
            var size = self._window_bytes
            var length = min(
                size - offset % size, chunk.length - self._requested
            )
            self._next = _Window(
                column, self._next_chunk, FileRange(offset, length)
            )
            self._requested += length
            try:
                self._reader.submit(FileRange(offset, length))
            except error:
                # Keep the error until the bytes are needed.
                self._failure = error^
            return

    def _advance(mut self) raises:
        """Replace the current window by the next one, and read ahead."""
        if not self._next:
            self._request()
        guard case .some(var next) = self._next else:
            raise Error("Read past the planned column chunks")
        # Leave the bytes of a later chunk or column alone.
        var current = next.column == self._claimed[0]
        if next.column in self._claimed[1:] or (
            current and next.chunk > self._chunk
        ):
            raise Error("Read past the end of a column chunk")
        self._next = None
        self._window = None
        var failure: Optional[Error] = None
        swap(failure, self._failure)
        if not failure:
            try:
                self._reader.finish()
                self._window = next
            except error:
                failure = error^
        self._request()
        # Nobody needs the bytes of an abandoned column.
        if failure and current:
            raise failure.take()
