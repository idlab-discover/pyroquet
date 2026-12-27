"""Internal bounded Parquet codec seam; page framing stays with the caller."""
from mojo_snappy import (
    compress as snappy_compress,
    decompress_into as snappy_decompress_into,
    max_compressed_length as snappy_max_compressed_length,
    uncompressed_length as snappy_uncompressed_length,
)
from .gzip import decode_gzip, encode_gzip
from .zstd import decode_zstd, encode_zstd
from ..format.codes import CompressionCodec


def _check_start(data: List[UInt8], start: Int) raises:
    if start < 0 or start > len(data):
        raise Error("Invalid Snappy source start")


def validate_codec(codec: Int) raises:
    match codec:
        case (
            CompressionCodec.UNCOMPRESSED
            | CompressionCodec.SNAPPY
            | CompressionCodec.GZIP
            | CompressionCodec.ZSTD
        ):
            pass
        case _:
            raise Error(
                "Only UNCOMPRESSED, SNAPPY, GZIP and ZSTD columns are supported"
            )


def decompress(
    codec: Int, data: Span[UInt8, _], expected: Int, mut output: List[UInt8]
) raises:
    """Append a compressed section, which must decode to its declared size.

    Reusing output between pages saves an allocation. The caller applies page
    budgets first, and discards output after an error. Codec workspace is
    transient and separate from page and retained column output budgets.
    """
    if expected < 0:
        raise Error("Negative decoded page size")
    if codec == CompressionCodec.SNAPPY:
        # Don't grow output for a size that this input can't produce: three
        # bytes decode to at most 64.
        if snappy_uncompressed_length(data) != expected:
            raise Error("Snappy decoded length mismatch")
        if UInt64(expected) * 3 > UInt64(len(data)) * 64:
            raise Error("Snappy declared length exceeds maximum expansion")
    var start = len(output)
    # Resizing alone could double the capacity.
    output.reserve(start + expected)
    output.resize(unsafe_uninit_length=start + expected)
    # Every decoder below fills this span completely, or raises.
    var target = Span(output)[start:]
    match codec:
        case CompressionCodec.SNAPPY:
            _ = snappy_decompress_into(data, target)
        case CompressionCodec.GZIP:
            decode_gzip(data, target)
        case CompressionCodec.ZSTD:
            decode_zstd(data, target)
        case _:
            raise Error("Expected a supported compressed codec")


def compress(
    codec: Int,
    data: List[UInt8],
    limit: Int,
    start: Int = 0,
    allow_expansion: Bool = False,
) raises -> List[UInt8]:
    """Encode a page section. V2 may stage bounded expansion before fallback."""
    match codec:
        case CompressionCodec.SNAPPY:
            var bound = limit
            if allow_expansion:
                bound = snappy_max_compressed_length(len(data) - start)
            _check_start(data, start)
            var encoded = snappy_compress(data[start:])
            if len(encoded) > bound:
                raise Error("Snappy encoded output exceeds limit")
            return encoded^
        case CompressionCodec.GZIP:
            return encode_gzip(data, limit, start, allow_expansion)
        case CompressionCodec.ZSTD:
            return encode_zstd(data, limit, start, allow_expansion)
        case _:
            raise Error("Expected a supported compressed codec")
