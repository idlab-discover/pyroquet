"""Bounded Parquet RLE/bit-packed integers, excluding any framing prefix."""
from std.sys.info import Endian

# Specialize common dictionary widths. The scalar reservoir accepts
# every legal width, unaligned tail and incomplete destination batch.
comptime _PACKED_WIDTHS = [1, 3, 6, 8, 9, 12, 13, 14, 15, 16, 17, 18, 19]


struct _HybridDecoder[origin: ImmOrigin](Movable):
    """Stream exactly count integers without allocating from wire run lengths.

    Call next or next_batch on the borrowed stream, then finish.
    Only a final packed group may contain up to seven unused values. Framing
    (dictionary width byte or V1 level length) belongs to the caller.
    """

    var _pos: Int
    var _width: Int
    var _left: Int
    var _run_left: Int
    var _packed: Bool
    var _value: UInt32
    var _byte_pos: Int
    var _buffer: UInt64
    var _bits: Int
    var _data: Span[UInt8, Self.origin]

    def __init__(
        out self,
        data: Span[UInt8, Self.origin],
        start: Int,
        end: Int,
        bit_width: Int,
        count: Int,
    ) raises:
        if (
            start < 0
            or end < start
            or end > len(data)
            or bit_width < 0
            or bit_width > 32
            or count < 0
        ):
            raise Error("invalid hybrid stream bounds, width or count")
        self._pos = 0
        self._data = data[start:end]
        self._width = bit_width
        self._left = count
        self._run_left = 0
        self._packed = False
        self._value = 0
        self._byte_pos = 0
        self._buffer = 0
        self._bits = 0

    def _start_run(mut self) raises:
        var header = UInt32(0)
        var done = False
        for i in range(5):
            if self._pos >= len(self._data):
                raise Error("truncated hybrid run header")
            var byte = self._data[self._pos]
            self._pos += 1
            if i == 4 and byte > 15:
                raise Error("overflowing hybrid run header")
            header |= UInt32(byte & 127) << UInt32(i * 7)
            if byte & 128 == 0:
                done = True
                break
        if not done:
            raise Error("overflowing hybrid run header")
        var length = Int(header >> 1)
        if length == 0:
            raise Error("empty hybrid run")
        self._packed = header & 1 != 0
        if self._packed:
            if length > 2147483647 // 8:
                raise Error("overflowing hybrid packed run length")
            self._run_left = length * 8
            if self._run_left > self._left and self._run_left - self._left > 7:
                raise Error("hybrid packed run exceeds value count")
            # One group of eight values occupies exactly width bytes.
            var size = length * self._width
            if size > len(self._data) - self._pos:
                raise Error("truncated hybrid packed run")
            self._byte_pos = self._pos
            self._buffer = 0
            self._bits = 0
            self._pos += size
            if self._run_left > self._left and self._pos != len(self._data):
                raise Error("hybrid padding precedes trailing data")
        else:
            if length > self._left:
                raise Error("hybrid RLE run exceeds value count")
            self._run_left = length
            var size = (self._width + 7) // 8
            if size > len(self._data) - self._pos:
                raise Error("truncated hybrid repeated value")
            self._value = 0
            for i in range(size):
                self._value |= UInt32(self._data[self._pos + i]) << UInt32(
                    8 * i
                )
            self._pos += size
            if self._width < 32 and (self._value >> UInt32(self._width)) != 0:
                raise Error("hybrid repeated value exceeds bit width")

    def _prepare(mut self) raises:
        if self._left == 0:
            raise Error("hybrid value count exhausted")
        if self._run_left == 0:
            self._start_run()

    # Preserve inlining of the packed extraction formerly inside next.
    @always_inline
    def _packed_value(mut self) -> UInt32:
        var value = self._buffer
        if self._bits < self._width:
            var low = self._bits
            if Endian.native() == .little and self._pos - self._byte_pos >= 8:
                self._buffer = (
                    self._data.unsafe_ptr()
                    .unsafe_offset(self._byte_pos)
                    .unsafe_bitcast[UInt64]()
                    .unsafe_load[alignment=1]()
                )
                self._byte_pos += 8
                self._bits = 64
            else:
                self._buffer = 0
                self._bits = 0
                # _start_run validated the complete packed payload. Do not
                # read a following run or outside this bounded substream.
                while self._byte_pos < self._pos and self._bits < 56:
                    self._buffer |= UInt64(
                        self._data[self._byte_pos]
                    ) << UInt64(self._bits)
                    self._byte_pos += 1
                    self._bits += 8
            var take = self._width - low
            value |= self._buffer << UInt64(low)
            self._buffer >>= UInt64(take)
            self._bits -= take
        else:
            self._buffer >>= UInt64(self._width)
            self._bits -= self._width
        return UInt32(value & ((UInt64(1) << UInt64(self._width)) - 1))

    @always_inline
    def next(mut self) raises -> UInt32:
        self._prepare()
        var value = self._value
        if self._packed:
            value = self._packed_value()
        self._run_left -= 1
        self._left -= 1
        return value

    def _packed_groups[
        width: Int, O: MutOrigin
    ](mut self, destination: Span[UInt32, O], count: Int) -> Int:
        comptime assert width in _PACKED_WIDTHS
        # Called only at an eight-value group boundary. Reconstruct the logical
        # cursor, discarding any reservoir prefetch from a preceding scalar call.
        var offset = self._pos - (self._run_left // 8) * width
        var written = 0
        # Exact byte lanes and widths 1 and 3 fit one group. For the other
        # widths the last lane's unaligned UInt32 load needs extra lookahead.
        comptime byte_lanes = width == 8 or width == 16
        comptime required = (
            width if byte_lanes or width <= 3 else (7 * width) // 8 + 4
        )
        while count - written >= 8 and self._pos - offset >= required:
            var ids = SIMD[DType.uint32, 8]()
            comptime if byte_lanes:
                comptime dtype = DType.uint8 if width == 8 else DType.uint16
                ids = (
                    self._data.unsafe_ptr()
                    .unsafe_offset(offset)
                    .unsafe_bitcast[Scalar[dtype]]()
                    .unsafe_load[width=8, alignment=1]()
                    .cast[DType.uint32]()
                )
            else:
                var shifts = SIMD[DType.uint32, 8]()
                comptime if width <= 3:
                    comptime assert width * 8 <= 32
                    var group = UInt32(0)
                    comptime for byte in range(width):
                        group |= UInt32(self._data[offset + byte]) << UInt32(
                            8 * byte
                        )
                    ids = group
                    comptime for lane in range(8):
                        shifts[lane] = UInt32(lane * width)
                else:
                    comptime for lane in range(8):
                        comptime assert lane * width % 8 + width <= 32
                        ids[lane] = (
                            self._data.unsafe_ptr()
                            .unsafe_offset(offset + lane * width // 8)
                            .unsafe_bitcast[UInt32]()
                            .unsafe_load[alignment=1]()
                        )
                        shifts[lane] = UInt32(lane * width % 8)
                ids = (ids >> shifts) & UInt32((1 << width) - 1)
            destination.unsafe_ptr().unsafe_offset(written).unsafe_store(ids)
            offset += width
            written += 8
        # The fallback and the next scalar call resume at the exact next bit.
        self._byte_pos = offset
        self._buffer = 0
        self._bits = 0
        return written

    def next_batch[
        O: MutOrigin
    ](
        mut self,
        destination: Span[UInt32, O],
        limit: Int,
    ) raises -> Tuple[
        Int, Bool
    ]:
        """Consume one run portion, returning (count, repeated).

        Repeated batches put one ID in destination[0] and may consume up to
        limit values. Packed batches write count IDs, bounded by limit, the
        destination length and 64. No allocation depends on a wire run length.
        Scalar and batch calls may be interleaved without alignment constraints.
        """
        if limit <= 0 or len(destination) == 0:
            raise Error("hybrid batch requires positive capacity and limit")
        self._prepare()
        var count = min(limit, min(self._left, self._run_left))
        if self._packed:
            count = min(count, min(len(destination), 64))
            var written = 0
            if count >= 8 and self._run_left % 8 == 0:
                comptime for i in range(len(_PACKED_WIDTHS)):
                    comptime width = _PACKED_WIDTHS[i]
                    comptime if width <= 3 or width == 8 or Endian.native() == .little:
                        if self._width == width:
                            written = self._packed_groups[width](
                                destination, count
                            )
            while written < count:
                destination[written] = self._packed_value()
                written += 1
        else:
            destination[0] = self._value
        self._run_left -= count
        self._left -= count
        return (count, not self._packed)

    def finish(self) raises:
        if self._left != 0:
            raise Error("hybrid stream has unconsumed values")
        if self._pos != len(self._data):
            raise Error("hybrid stream has trailing data")
        if self._run_left != 0 and (not self._packed or self._run_left > 7):
            raise Error("invalid hybrid final padding")
