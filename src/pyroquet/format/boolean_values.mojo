"""Boolean physical value payloads independent of definition-level validity."""

from ..boolean_column import BooleanColumn
from .hybrid import _HybridDecoder
from .codes import Encoding


def decode_boolean_values(
    data: List[UInt8], count: Int, encoding: Int = 0
) raises -> BooleanColumn:
    return _decode_boolean_at(data, 0, count, encoding)


def _decode_boolean_at(
    data: List[UInt8], start: Int, count: Int, encoding: Int
) raises -> BooleanColumn:
    if start < 0 or start > len(data):
        raise Error("Boolean payload start outside page")
    if count < 0:
        raise Error("Negative Boolean present count")
    var size = count // 8 + Int(count % 8 != 0)
    if encoding == Encoding.PLAIN:
        if len(data) - start != size:
            raise Error("Boolean PLAIN length mismatch")
        var values = List[UInt8]()
        values.extend(Span(data)[start:])
        if count % 8 != 0:
            values[size - 1] &= (UInt8(1) << UInt8(count % 8)) - 1
        return BooleanColumn(count, values^)
    if encoding != Encoding.RLE:
        raise Error("Unsupported Boolean value encoding")
    if len(data) - start < 4:
        raise Error("Truncated Boolean RLE length")
    var length = UInt32(0)
    for i in range(4):
        length |= UInt32(data[start + i]) << UInt32(i * 8)
    if Int(length) != len(data) - start - 4:
        raise Error("Boolean RLE length mismatch")
    var decoder = _HybridDecoder(data[:], start + 4, len(data), 1, count)
    var values = List[UInt8]()
    for _ in range(size):
        values.append(0)
    for i in range(count):
        if decoder.next() != 0:
            values[i // 8] |= UInt8(1) << UInt8(i % 8)
    decoder.finish()
    return BooleanColumn(count, values^)


def encode_plain_boolean(
    column: BooleanColumn, start: Int, count: Int
) raises -> List[UInt8]:
    if (
        start < 0
        or count < 0
        or start > len(column)
        or count > len(column) - start
    ):
        raise Error("Boolean encoding row range outside column")
    var result = List[UInt8]()
    var present = 0
    for i in range(start, start + count):
        var value = column.value(i)
        if not value:
            continue
        if present % 8 == 0:
            result.append(0)
        if value.value():
            result[present // 8] |= UInt8(1) << UInt8(present % 8)
        present += 1
    return result^
