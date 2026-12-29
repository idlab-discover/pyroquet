"""Read-ahead: window boundaries, its memory bound, read errors, early exits."""

from std.os import getenv
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_raises, assert_true
from flywheel import BatchReader
from io_uring import FileRange, SharedFile
from numojo.routines.creation import empty
from pyroquet.compression import compress
from pyroquet.format import (
    PageHeader,
    inspect_column_pages,
    inspect_metadata,
)
from pyroquet.format.flat_pages import _page_body
from pyroquet.format.pages import PageLimits, PageLocation
from pyroquet.io.read_ahead import (
    ChunkReader,
    ReadAhead,
    ReadPlan,
)
from pyroquet.io.source import FileSource
from pyroquet.numeric_column import NumericColumn
from pyroquet.numojo_io import load_numeric
from pyroquet.numojo_write import NumericWriteOptions, save_numeric
from pyroquet.schema import Schema, SchemaNode
from pyroquet.table import Column, Table
from pyroquet.table_io import _load_group, load_table
from pyroquet.table_write import (
    ColumnWriteOptions,
    TableWriteOptions,
    save_table,
)
from temp_directory import TestDirectory

comptime WINDOW_BYTES = 128 * 1024
comptime SMALL = ReadAhead(WINDOW_BYTES, bypass_cache=False)
"""The smallest windows, which make most pages cross them."""
comptime BIG = 9 * WINDOW_BYTES + 77
"""The size of a chunk that no reader can hold at once."""


def _byte(offset: Int) -> UInt8:
    """Give neighboring windows different bytes."""
    return UInt8((offset * 7 + offset // 251 + offset // WINDOW_BYTES) & 255)


def _write_bytes(path: String, bytes: List[UInt8]) raises:
    var file = open(path, "w")
    file.write_all(Span(bytes))


def _write_pattern(path: String, size: Int) raises:
    _write_bytes(path, [_byte(i) for i in range(size)])


def _check(bytes: Span[UInt8, _], offset: Int, length: Int) raises:
    assert_equal(len(bytes), length)
    for i in range(length):
        if bytes[i] != _byte(offset + i):
            raise Error("Wrong byte at offset ", offset + i)


def _value(column: Int, row: Int) -> UInt32:
    return UInt32(row * 2654435761 + column * 40503)


def _table(rows: Int, columns: Int) raises -> Table:
    var nodes = List[SchemaNode]()
    nodes.append(SchemaNode("schema", SchemaNode.GROUP, -1))
    var loaded = List[Column]()
    for c in range(columns):
        var values = empty[DType.uint32]([rows])
        for i in range(rows):
            values.store(i, _value(c, i))
        nodes.append(SchemaNode(String("c", c), SchemaNode.UINT32, 0, False))
        loaded.append(
            Column(
                NumericColumn[DType.uint32](
                    values^, List[UInt8](), String("c", c), 0
                )
            )
        )
    return Table(Schema(nodes^), loaded^, rows)


def _save(
    path: String, rows: Int, columns: Int, page_rows: Int, codec: Int = 0
) raises:
    var settings = List[ColumnWriteOptions]()
    for _ in range(columns):
        settings.append(
            ColumnWriteOptions(
                page_rows=page_rows, codec=codec, max_page_bytes=4194304
            )
        )
    save_table(
        path,
        _table(rows, columns),
        TableWriteOptions(row_group_rows=rows),
        settings,
    )


def _check_table(table: Table, rows: Int, columns: Int) raises:
    assert_equal(table.num_rows(), rows)
    assert_equal(table.num_columns(), columns)
    for c in range(columns):
        ref column = table.column(c).numeric[DType.uint32]()
        assert_equal(column.size(), rows)
        for i in range(rows):
            if column.value(i).value() != _value(c, i):
                raise Error("Wrong value in column ", c, " row ", i)


def _has_ring() -> Bool:
    """Return whether this process may use io_uring."""
    try:
        _ = BatchReader([], method=.uring)
        return True
    except:
        return False


def test_method() raises:
    """Fail if reads don't use the method that the environment names."""
    with TestDirectory() as directory:
        var path = directory + "/bytes"
        _write_pattern(path, BIG)
        var plan = ReadPlan([[FileRange(0, BIG)]])
        var reader = ChunkReader(
            FileSource(path).share(), Pointer(to=plan), ahead=SMALL
        )
        print("read method:", reader.method())
        var expected = getenv("PYROQUET_EXPECT_READ_METHOD")
        if expected:
            assert_equal(String(reader.method()), expected)
        # One window has nothing to overlap, so it doesn't need a ring.
        var single = ReadPlan([[FileRange(0, 100)], [FileRange(100, 200)]])
        var small = ChunkReader(
            FileSource(path).share(), Pointer(to=single), ahead=SMALL
        )
        assert_equal(String(small.method()), "pread")


def test_direct_needs_a_ring() raises:
    if _has_ring():
        return
    with TestDirectory() as directory:
        var path = directory + "/table.parquet"
        _save(path, 1000, 2, 1000)
        for workers in [1, 2]:
            with assert_raises(contains="io_uring is unavailable"):
                _ = load_table(path, workers=workers, direct=True)


def test_ranges_across_windows() raises:
    with TestDirectory() as directory:
        var path = directory + "/bytes"
        _write_pattern(path, BIG + 1000)
        # An unaligned chunk, and one that ends at the end of the file.
        for start in [0, 5, 1000]:
            for step in [1000, 65536, 100001, WINDOW_BYTES, 3 * WINDOW_BYTES]:
                var plan = ReadPlan([[FileRange(start, BIG)]])
                var reader = ChunkReader(
                    FileSource(path).share(), Pointer(to=plan), ahead=SMALL
                )
                assert_equal(reader.next_column().value(), 0)
                reader.next_chunk()
                var at = 0
                while at < BIG:
                    var head = min(200, BIG - at)
                    _check(reader.peek(start + at, head), start + at, head)
                    var count = min(step, BIG - at)
                    _check(reader.take(start + at, count), start + at, count)
                    at += count
                assert_equal(len(reader.take(start + BIG, 0)), 0)
                with assert_raises():
                    _ = reader.take(start + BIG, 1)
                assert_true(not reader.next_column())


def test_peek_and_take_at_every_boundary_offset() raises:
    with TestDirectory() as directory:
        var path = directory + "/bytes"
        _write_pattern(path, BIG)
        for back in range(0, 41):
            var plan = ReadPlan([[FileRange(3, BIG - 3)]])
            var reader = ChunkReader(
                FileSource(path).share(), Pointer(to=plan), ahead=SMALL
            )
            _ = reader.next_column()
            reader.next_chunk()
            var offset = 2 * WINDOW_BYTES - back
            # A header that crosses the boundary, or ends exactly at it.
            _check(reader.peek(offset, 40), offset, 40)
            # A longer look, and one longer than a window.
            for length in [WINDOW_BYTES // 2, WINDOW_BYTES // 2 + 1, 600000]:
                _check(reader.peek(offset, length), offset, length)
            _check(reader.take(offset, 40), offset, 40)
            _check(reader.take(offset + 40, 70000), offset + 40, 70000)


def test_bound_does_not_grow_with_the_chunk() raises:
    with TestDirectory() as directory:
        var path = directory + "/bytes"
        _write_pattern(path, 4 * BIG)
        assert_true(BIG > SMALL.bytes())
        var aheads: List[ReadAhead] = [SMALL]
        if _has_ring():
            aheads.append(ReadAhead.direct())
        for ahead in aheads:
            var chunks = List[List[FileRange]]()
            for i in range(4):
                chunks.append([FileRange(i * BIG, BIG)])
            var plan = ReadPlan(chunks^)
            var reader = ChunkReader(
                FileSource(path).share(), Pointer(to=plan), ahead=ahead
            )
            while case .some(var c) = reader.next_column():
                reader.next_chunk()
                for at in range(0, BIG - 30000, 30000):
                    _check(
                        reader.take(c * BIG + at, 30000), c * BIG + at, 30000
                    )
                    assert_true(
                        reader._reader.batch_bytes() <= ahead.window_bytes
                    )
                    assert_true(reader._page.capacity() <= 30000)


def test_read_ahead_is_shared_between_readers() raises:
    for readers in range(1, 200):
        var ahead = ReadAhead.buffered(readers)
        assert_true(ahead.bytes() >= 256 * 1024)
        assert_true(
            readers * ahead.bytes()
            <= 2 * 1024 * 1024 + max(0, readers - 8) * 256 * 1024
        )
    # Small chunks get small buffers.
    with TestDirectory() as directory:
        var path = directory + "/bytes"
        _write_pattern(path, 1000)
        var plan = ReadPlan([[FileRange(0, 300)], [FileRange(300, 700)]])
        var reader = ChunkReader(FileSource(path).share(), Pointer(to=plan))
        for expected in [0, 300]:
            _ = reader.next_column()
            reader.next_chunk()
            _check(reader.take(expected, 300), expected, 300)
            assert_equal(reader._reader.batch_bytes(), 700)


def test_page_buffers_have_the_exact_size() raises:
    with TestDirectory() as directory:
        var path = directory + "/bytes"
        _write_pattern(path, BIG)
        var plan = ReadPlan([[FileRange(0, BIG)]])
        var reader = ChunkReader(
            FileSource(path).share(), Pointer(to=plan), ahead=SMALL
        )
        _ = reader.next_column()
        reader.next_chunk()
        var at = 0
        for length in [200_000, 210_000, 210_001]:
            _check(reader.take(at, length), at, length)
            assert_true(reader._page.capacity() <= 210_001)
            at += length
    var workspace = List[UInt8]()
    for length in [100_000, 100_001, 5]:
        var body = List[UInt8](length=length, fill=7)
        var stored = compress(1, body, 1_000_000)
        var header = PageHeader()
        header.page_type = 0
        header.compressed_page_size = len(stored)
        header.uncompressed_page_size = length
        assert_equal(len(_page_body(stored[:], header, 1, workspace)), length)
        assert_true(workspace.capacity() <= 100_001)


def test_abandoned_columns_leave_later_ones_intact() raises:
    with TestDirectory() as directory:
        var path = directory + "/bytes"
        _write_pattern(path, 6 * BIG)
        for used in [0, 1, 1000, WINDOW_BYTES + 9]:
            var chunks = List[List[FileRange]]()
            for i in range(6):
                chunks.append([FileRange(i * BIG, BIG)])
            var plan = ReadPlan(chunks^)
            var reader = ChunkReader(
                FileSource(path).share(), Pointer(to=plan), ahead=SMALL
            )
            while case .some(var c) = reader.next_column():
                reader.next_chunk()
                _check(reader.take(c * BIG, used), c * BIG, used)
        # Fail while every buffer is still in flight. The next column is fine.
        for _ in range(20):
            var plan = ReadPlan(
                [[FileRange(100 * BIG, BIG)], [FileRange(0, BIG)]]
            )
            var reader = ChunkReader(
                FileSource(path).share(), Pointer(to=plan), ahead=SMALL
            )
            _ = reader.next_column()
            reader.next_chunk()
            with assert_raises():
                _ = reader.take(100 * BIG, 10)
            assert_equal(reader.next_column().value(), 1)
            reader.next_chunk()
            _check(reader.take(0, 1000), 0, 1000)


def test_drop_with_reads_in_flight() raises:
    with TestDirectory() as directory:
        var path = directory + "/bytes"
        _write_pattern(path, 4 * BIG)
        for i in range(50):
            var plan = ReadPlan([[FileRange(0, 4 * BIG)]])
            var reader = ChunkReader(
                FileSource(path).share(),
                Pointer(to=plan),
                ahead=ReadAhead.direct() if _has_ring() else SMALL,
            )
            _ = reader.next_column()
            reader.next_chunk()
            _check(reader.take(0, i), 0, i)


def test_misuse_raises() raises:
    with TestDirectory() as directory:
        var path = directory + "/bytes"
        _write_pattern(path, BIG)
        var plan = ReadPlan([[FileRange(100, 50), FileRange(500, 50)]])
        var reader = ChunkReader(
            FileSource(path).share(), Pointer(to=plan), ahead=SMALL
        )
        _ = reader.next_column()
        reader.next_chunk()
        with assert_raises():
            _ = reader.take(90, 5)
        with assert_raises():
            _ = reader.take(140, 20)
        reader.next_chunk()
        _check(reader.take(500, 50), 500, 50)
        with assert_raises():
            _ = reader.take(550, 1)


def _crosses(start: Int64, end: Int64) -> Bool:
    """Return whether bytes [start, end) lie in several windows of any load.

    The windows of a lone worker are the largest, and smaller ones divide them.
    """
    var window = ReadAhead.buffered(1).window_bytes
    return Int(start) // window != (Int(end) - 1) // window


def test_page_headers_and_bodies_across_windows() raises:
    comptime ROWS = 400_000
    with TestDirectory() as directory:
        var header = False
        # Small pages, until a header crosses. It takes about a tenth of them.
        for page_rows in range(40, 140):
            var path = String(directory, "/small-", page_rows, ".parquet")
            _save(path, ROWS, 1, page_rows)
            var crossed = False
            for page in inspect_column_pages(path, 0, 0):
                crossed |= _crosses(page.offset, page.payload_offset)
            if not crossed:
                continue
            header = True
            _check_table(load_table(path), ROWS, 1)
            if _has_ring():
                _check_table(load_table(path, direct=True), ROWS, 1)
            break
        assert_true(header)
        # Pages of 1.2 MB are larger than all windows of one of two workers.
        assert_true(1_200_000 > ReadAhead.buffered(2).bytes())
        for codec in [0, 1]:
            for page_rows in [30_011, 300_000]:
                var path = String(
                    directory, "/", codec, "-", page_rows, ".parquet"
                )
                _save(path, ROWS, 2, page_rows, codec)
                var body = False
                for page in inspect_column_pages(path, 0, 1):
                    body |= _crosses(page.payload_offset, page.next_offset)
                assert_true(body)
                for workers in [1, 2]:
                    _check_table(load_table(path, workers=workers), ROWS, 2)
                ref column = load_numeric[DType.uint32](path, "c1")
                assert_equal(
                    column.value(ROWS - 1).value(), _value(1, ROWS - 1)
                )


def test_direct_reads_return_the_same_values() raises:
    if not _has_ring():
        return
    with TestDirectory() as directory:
        var path = directory + "/table.parquet"
        _save(path, 400_000, 3, 30_011, 1)
        for workers in [1, 3]:
            _check_table(
                load_table(path, workers=workers, direct=True), 400_000, 3
            )


def test_truncated_files() raises:
    with TestDirectory() as directory:
        var path = directory + "/whole.parquet"
        _save(path, 100_000, 3, 9000)
        var bytes = Path(path).read_bytes()
        var cut = directory + "/cut.parquet"
        for length in [0, 3, 4, 11, 12, WINDOW_BYTES, len(bytes) - 1]:
            _write_bytes(cut, List(bytes[:length]))
            for workers in [1, 3]:
                with assert_raises():
                    _ = load_table(cut, workers=workers)


def _load_from(
    path: String, whole: String, leaves: List[Int], workers: Int
) raises -> List[Column]:
    """Load columns of one file with the metadata of another."""
    var metadata = inspect_metadata(whole)
    var columns = List[Column]()
    _load_group(
        FileSource(path).share(),
        False,
        metadata,
        [leaf + 1 for leaf in leaves],
        leaves,
        Int.max,
        PageLimits(),
        workers,
        columns,
    )
    return columns^


def _error(
    path: String, whole: String, leaves: List[Int], workers: Int
) raises -> String:
    try:
        _ = _load_from(path, whole, leaves, workers)
    except error:
        return String(error)
    raise Error("Expected a read error")


def test_read_errors_with_several_workers() raises:
    """Shrink the file after its footer was read, so that reads fail."""
    with TestDirectory() as directory:
        var whole = directory + "/whole.parquet"
        _save(whole, 200_000, 6, 9000)
        var metadata = inspect_metadata(whole)
        # Columns 0 to 2 remain, 3 is cut in half, and 4 and 5 are gone.
        ref half = metadata.row_groups[0].columns[3]
        var bytes = Path(whole).read_bytes()
        var cut = directory + "/cut.parquet"
        var end = half.data_page_offset + half.total_compressed_size // 2
        _write_bytes(cut, List(bytes[: Int(end)]))
        var orders: List[List[Int]] = [
            [0, 1, 2, 3, 4, 5],
            [5, 4, 3, 2, 1, 0],
            [2, 5, 0, 3],
        ]
        for order in orders:
            # The first failing column of the projection is reported.
            var first = 0
            while order[first] < 3:
                first += 1
            ref chunk = metadata.row_groups[0].columns[order[first]]
            for _ in range(10):
                for workers in [1, 2, 4, 8]:
                    var error = _error(cut, whole, order, workers)
                    var offset = Int(error.split("offset ")[1].split(",")[0])
                    assert_true(offset >= Int(chunk.data_page_offset))
                    assert_true(
                        offset
                        < Int(
                            chunk.data_page_offset + chunk.total_compressed_size
                        )
                    )
        # The columns that are still there load, also after failed ones.
        for workers in [1, 2, 8]:
            var columns = _load_from(cut, whole, [2, 0, 1], workers)
            var keys = [2, 0, 1]
            for i in range(3):
                ref column = columns[i].numeric[DType.uint32]()
                for row in range(200_000):
                    if column.value(row).value() != _value(keys[i], row):
                        raise Error("Wrong value after a truncation")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
