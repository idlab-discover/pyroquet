"""Parallel projections preserve scalar bits, column order and failure semantics."""

from std.memory import bitcast
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_raises, assert_true
from numojo.routines.creation import empty
from pyroquet import Column, Table, Schema, SchemaNode
from pyroquet.binary_column import BinaryColumn
from pyroquet.format import inspect_column_pages
from pyroquet.format.pages import PageLimits
from pyroquet.numeric_column import NumericColumn
from pyroquet.table_io import load_table
from pyroquet.table_write import (
    save_table,
    TableWriteOptions,
    ColumnWriteOptions,
)
from temp_directory import TestDirectory


comptime ROWS = 257
comptime BITMAP = (ROWS + 7) // 8
comptime NUMERIC = 4 * ROWS + BITMAP
comptime TOTAL = 6 * NUMERIC + 8 * (ROWS + 1) + BITMAP + ROWS


def _bits(key: Int, row: Int) -> UInt32:
    # Negative zero, subnormals, distinct NaNs and ordinary values.
    if row % 4 == 0:
        return 0x80000000
    if row % 4 == 1:
        return UInt32(key + row)
    if row % 4 == 2:
        return UInt32(0x7F800001 + 257 * key + row)
    return UInt32(0x3F800000 + 257 * key + row)


def _write(path: String) raises:
    var nodes = List[SchemaNode]()
    nodes.append(SchemaNode("schema", SchemaNode.GROUP, -1))
    var columns = List[Column]()
    var settings = List[ColumnWriteOptions]()
    var codecs = [0, 0, 1, 1, 2, 6]
    for k in range(6):
        var values = empty[DType.float32]([ROWS])
        var valid = List[UInt8](length=BITMAP, fill=0)
        var nulls = 0
        for i in range(ROWS):
            values.store(i, bitcast[DType.float32](_bits(k, i)))
            if (i + k) % 7 == 0:
                nulls += 1
            else:
                valid[i // 8] |= UInt8(1) << UInt8(i % 8)
        nodes.append(SchemaNode(String("m.", k), SchemaNode.FLOAT32, 0, True))
        columns.append(
            Column(
                NumericColumn[DType.float32](
                    values^, valid^, String("m.", k), nulls
                )
            )
        )
        settings.append(
            ColumnWriteOptions(
                page_rows=13 + k,
                page_version=1 + k % 2,
                codec=codecs[k],
            )
        )
    var offsets = List[Int]()
    var data = List[UInt8]()
    offsets.append(0)
    for i in range(ROWS):
        data.append(UInt8(i))
        offsets.append(i + 1)
    nodes.append(SchemaNode("raw", SchemaNode.BINARY, 0, False))
    columns.append(Column("raw", BinaryColumn(offsets^, data^)))
    settings.append(ColumnWriteOptions(page_rows=23, page_version=2, codec=1))
    var table = Table(Schema(nodes^), columns^, ROWS)
    save_table(path, table, TableWriteOptions(row_group_rows=71), settings)


def test_order_and_budget() raises:
    with TestDirectory() as directory:
        var path = directory + "/parallel.parquet"
        _write(path)
        var projection: List[String] = [
            "m.5",
            "m.2",
            "m.1",
            "raw",
            "m.3",
            "m.0",
            "m.4",
        ]
        for n in [1, 2, 3, 17]:
            var table = load_table(path, projection.copy(), TOTAL, workers=n)
            assert_equal(table.num_rows(), ROWS)
            assert_equal(table.num_columns(), len(projection))
            var keys = [5, 2, 1, -1, 3, 0, 4]
            for j in range(len(projection)):
                ref column = table.column(j)
                assert_equal(column.name(), projection[j])
                if keys[j] < 0:
                    for i in range(ROWS):
                        assert_equal(column.binary().value(i)[0], UInt8(i))
                    continue
                ref values = column.numeric[DType.float32]()
                for i in range(ROWS):
                    var value = values.value(i)
                    var valid = (i + keys[j]) % 7 != 0
                    assert_equal(Bool(value), valid)
                    if valid:
                        assert_equal(
                            bitcast[DType.uint32](value.value()),
                            _bits(keys[j], i),
                        )
            with assert_raises():
                _ = load_table(path, projection.copy(), TOTAL - 1, workers=n)
        for workers in [0, -1]:
            with assert_raises():
                _ = load_table(path, workers=workers)
        with assert_raises():
            var duplicate: List[String] = ["m.2", "m.2"]
            _ = load_table(path, projection=duplicate^, workers=3)
        with assert_raises():
            var over: List[String] = ["m.1", "m.3"]
            _ = load_table(
                path,
                projection=over^,
                max_output_bytes=2 * NUMERIC - 1,
                workers=2,
            )
        with assert_raises():
            _ = load_table(
                path, page_limits=PageLimits(max_pages_per_chunk=1), workers=3
            )
        var empty_table = load_table(path, List[String](), 0, workers=8)
        assert_equal(empty_table.num_columns(), 0)
        assert_equal(empty_table.num_rows(), ROWS)


def test_isolated_numeric_columns_among_binary_ones() raises:
    with TestDirectory() as directory:
        var path = directory + "/mixed.parquet"
        _write(path)
        var projections: List[List[Int]] = [
            [1, -1, 2],
            [-1, 4],
            [0, 3, -1, 5],
            [2, -1, 1, 0],
            [3],
        ]
        for keys in projections:
            var names = List[String]()
            for key in keys:
                names.append("raw" if key < 0 else String("m.", key))
            for n in [1, 2, 5]:
                var table = load_table(path, names.copy(), workers=n)
                assert_equal(table.num_columns(), len(keys))
                for j in range(len(keys)):
                    ref column = table.column(j)
                    assert_equal(column.name(), names[j])
                    for i in range(ROWS):
                        if keys[j] < 0:
                            assert_equal(column.binary().value(i)[0], UInt8(i))
                            continue
                        var value = column.numeric[DType.float32]().value(i)
                        assert_equal(Bool(value), (i + keys[j]) % 7 != 0)
                        if value:
                            assert_equal(
                                bitcast[DType.uint32](value.value()),
                                _bits(keys[j], i),
                            )


def _failure(path: String, order: List[String], n: Int) raises -> String:
    try:
        _ = load_table(path, order.copy(), workers=n)
    except err:
        return String(err)
    raise Error("Expected malformed numeric projection to fail")


def test_join_and_report_first_error() raises:
    with TestDirectory() as directory:
        var path = directory + "/good.parquet"
        _write(path)
        var bytes = Path(path).read_bytes()
        # Two distinct corruptions. The first breaks a late definition
        # length and the second terminates a page header prematurely.
        var left = inspect_column_pages(path, 2, 0)
        var right = inspect_column_pages(path, 0, 1)
        for i in range(4):
            bytes[Int(left[0].payload_offset) + i] = 255
        bytes[Int(right[0].offset)] = 0
        var bad = directory + "/bad.parquet"
        var file = open(bad, "w")
        file.write_all(Span(bytes))
        _ = file^
        var forward: List[String] = ["m.5", "m.0", "m.1", "m.2"]
        var reverse: List[String] = ["m.1", "m.0", "m.2", "m.5"]
        var a = _failure(bad, forward, 1)
        var b = _failure(bad, reverse, 1)
        assert_true(a != b)
        for _ in range(4):
            assert_equal(_failure(bad, forward, 2), a)
            assert_equal(_failure(bad, reverse, 4), b)
            var valid: List[String] = ["m.2", "m.5"]
            var unaffected = load_table(bad, projection=valid^, workers=2)
            assert_equal(unaffected.num_rows(), ROWS)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
