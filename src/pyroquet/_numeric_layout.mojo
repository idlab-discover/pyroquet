"""Compile-time storage and Parquet layout for supported numeric leaves."""

from std.sys import size_of

comptime NUMERIC_DTYPES = [
    DType.int8,
    DType.uint8,
    DType.int16,
    DType.uint16,
    DType.int32,
    DType.uint32,
    DType.int64,
    DType.uint64,
    DType.float16,
    DType.float32,
    DType.float64,
]


def _physical_type[dtype: DType]() -> Int:
    comptime assert dtype in NUMERIC_DTYPES, "Unsupported numeric dtype"
    comptime if dtype == DType.float16:
        return 7  # FIXED_LEN_BYTE_ARRAY
    elif dtype == DType.float32:
        return 4  # FLOAT
    elif dtype == DType.float64:
        return 5  # DOUBLE
    elif dtype == DType.int64 or dtype == DType.uint64:
        return 2  # INT64
    else:
        return 1  # INT32, including narrow integers


struct NumericLayout[dtype: DType]:
    comptime native_bytes = size_of[Scalar[Self.dtype]]()
    comptime physical_type = _physical_type[Self.dtype]()
    comptime plain_bytes = 2 if Self.dtype == DType.float16 else max(
        4, Self.native_bytes
    )
    comptime integer_width = Self.native_bytes * 8 if Self.dtype.is_integral() else 0
