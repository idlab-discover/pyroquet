"""Bounded physical binary payloads; no logical text conversion."""

from ..binary_column import BinaryColumn, BinaryBuilder


def decode_plain_binary(
    data: List[UInt8],
    count: Int,
    fixed_width: Int = 0,
    max_bytes: Int = 1073741824,
) raises -> BinaryColumn:
    """Materialize independent storage for callers and dictionary pages."""
    var values = _PlainBinaryValues(Span(data), fixed_width)
    var total = values.validate(count, max_bytes)
    var builder = BinaryBuilder(max_bytes, fixed_width, byte_capacity=total)
    for _ in range(count):
        builder.append(values.next())
    return builder^.freeze()


struct _PlainBinaryValues[origin: ImmOrigin](Copyable, Movable):
    """Borrow consecutive values from one bounded PLAIN page section."""

    var _data: Span[UInt8, Self.origin]
    var _width: Int
    var _pos: Int

    def __init__(out self, data: Span[UInt8, Self.origin], fixed_width: Int):
        self._data = data
        self._width = fixed_width
        self._pos = 0

    def validate(self, count: Int, max_bytes: Int) raises -> Int:
        """Check exact framing and return the arena size before copying."""
        if count < 0 or self._width < 0 or max_bytes < 0:
            raise Error("Invalid binary payload limits")
        if count >= Int.MAX // 8:
            raise Error("Binary offset allocation overflow")
        var size = len(self._data)
        if self._width != 0:
            if count > size // self._width or count * self._width != size:
                raise Error("Fixed binary payload length mismatch")
            if size > max_bytes:
                raise Error("Binary byte budget exceeded")
            return size
        var check = self.copy()
        var total = 0
        for _ in range(count):
            var width = len(check.next())
            if width > max_bytes - total:
                raise Error("Binary byte budget exceeded")
            total += width
        if check._pos != size:
            raise Error("Trailing binary payload bytes")
        return total

    def next(mut self) raises -> Span[UInt8, Self.origin]:
        var width = self._width
        if width == 0:
            width = _length(self._data, self._pos)
            self._pos += 4
        if width > len(self._data) - self._pos:
            raise Error("Truncated binary value")
        var start = self._pos
        self._pos += width
        return self._data[start : self._pos]


def _length(data: Span[UInt8, _], pos: Int) raises -> Int:
    if pos < 0 or pos > len(data) or len(data) - pos < 4:
        raise Error("Truncated binary length prefix")
    var result = UInt32(0)
    for i in range(4):
        result |= UInt32(data[pos + i]) << UInt32(8 * i)
    # BYTE_ARRAY lengths cannot exceed the signed i32 page-size domain.
    if result > 2147483647:
        raise Error("Binary value length exceeds signed page size")
    return Int(result)


def encode_plain_binary(
    column: BinaryColumn,
    start: Int,
    count: Int,
    max_bytes: Int,
) raises -> List[UInt8]:
    """Skip null rows; reject values/pages larger than the explicit byte budget.
    """
    if (
        start < 0
        or count < 0
        or start > len(column)
        or count > len(column) - start
        or max_bytes < 0
    ):
        raise Error("Invalid binary encoding range or budget")
    var total = 0
    for i in range(start, start + count):
        if column.is_valid(i):
            var width = len(column.value(i))
            var prefix = 4 if column.fixed_width() == 0 else 0
            if width > 2147483647 or prefix > max_bytes - total:
                raise Error("Binary page byte budget exceeded")
            total += prefix
            if width > max_bytes - total:
                raise Error("Binary page byte budget exceeded")
            total += width
    var result = List[UInt8]()
    result.reserve(total)
    for i in range(start, start + count):
        if not column.is_valid(i):
            continue
        var bytes = column.value(i)
        if column.fixed_width() == 0:
            var width = UInt32(len(bytes))
            for j in range(4):
                result.append(UInt8((width >> UInt32(j * 8)) & 255))
        for byte in bytes:
            result.append(byte)
    return result^
