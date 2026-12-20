"""Read Pyroquet's uncompressed, required INT32 pages through Flywheel."""

from std.testing import assert_equal
from flywheel import FileWindows
from numojo.routines.creation import empty
from pyroquet.format import inspect_column_pages
from pyroquet.numojo_io import NumericColumn
from pyroquet.numojo_write import NumericWriteOptions, save_numeric
from temp_directory import TestDirectory


def main() raises:
    with TestDirectory() as directory:
        var path = directory + "/pages.parquet"
        var values = empty[DType.int32]([9])
        for i in range(9):
            values.store(i, Int32(0x01020300 + i))
        var column = NumericColumn[DType.int32](values^, List[UInt8](), "x", 0)
        save_numeric(
            path, column, NumericWriteOptions(nullable=False, page_rows=4)
        )
        var pages = inspect_column_pages(path, 0, 0)
        assert_equal(len(pages), 3)
        var source = FileWindows(path, method="pread", window_bytes=16)
        for i in range(len(pages)):
            var offset = Int(pages[i].payload_offset)
            var size = Int(pages[i].header.compressed_page_size)
            assert_equal(size, 4 if i == 2 else 16)
            source.select(offset, minimum=size)
            var payload = source.view(offset)
            for j in range(size // 4):
                var expected = Int(column.values().load(4 * i + j))
                for k in range(4):
                    assert_equal(payload[4 * j + k], UInt8(expected >> (8 * k)))
