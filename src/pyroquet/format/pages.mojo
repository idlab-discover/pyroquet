"""Bounded plaintext PageHeader parsing and column-page inspection.

Page bodies are skipped, not decompressed or decoded. CRC is exposed but not
verified. V1 and V2 sizes exclude the serialized header. Unknown page types are
rejected until their corresponding header semantics are supported.
"""
from compact_protocol import CompactReader, CompactLimits, CompactType
from io_uring import FileRange
from ..io.source import FileSource, PageSource
from .footer import _expect
from .codes import CompressionCodec, Encoding, PageHeaderField, PageType
from .metadata import (
    ColumnChunk,
    FileMetadata,
    _seen,
    _i32,
    _nonnegative,
    _add,
    _read_metadata,
)


struct PageLimits(ImplicitlyCopyable):
    var max_header_bytes: Int
    var max_page_bytes: Int
    var max_pages_per_chunk: Int

    def __init__(
        out self,
        max_header_bytes: Int = 65536,
        max_page_bytes: Int = 268435456,
        max_pages_per_chunk: Int = 100000,
    ):
        self.max_header_bytes = max_header_bytes
        self.max_page_bytes = max_page_bytes
        self.max_pages_per_chunk = max_pages_per_chunk

    def validate(self) raises:
        if (
            self.max_header_bytes <= 0
            or self.max_page_bytes < 0
            or self.max_pages_per_chunk < 0
        ):
            raise Error("Invalid page inspection limits")


struct PageHeader(ImplicitlyCopyable):
    var page_type: Int
    var uncompressed_page_size: Int
    var compressed_page_size: Int
    var header_size: Int
    var has_crc: Bool
    var crc: Int32
    var num_values: Int
    var encoding: Int
    var definition_level_encoding: Int
    var repetition_level_encoding: Int
    var num_nulls: Int
    var num_rows: Int
    var definition_levels_byte_length: Int
    var repetition_levels_byte_length: Int
    var is_compressed: Bool
    var has_is_sorted: Bool
    var is_sorted: Bool

    def __init__(out self):
        self.page_type = -1
        self.uncompressed_page_size = -1
        self.compressed_page_size = -1
        self.header_size = 0
        self.has_crc = False
        self.crc = 0
        self.num_values = -1
        self.encoding = -1
        self.definition_level_encoding = -1
        self.repetition_level_encoding = -1
        self.num_nulls = -1
        self.num_rows = -1
        self.definition_levels_byte_length = -1
        self.repetition_levels_byte_length = -1
        self.is_compressed = True
        self.has_is_sorted = False
        self.is_sorted = False


@fieldwise_init
struct PageLocation(ImplicitlyCopyable):
    var header: PageHeader
    var offset: Int64
    var payload_offset: Int64
    var next_offset: Int64


def _is_level_encoding(encoding: Int) -> Bool:
    match encoding:
        case Encoding.RLE | Encoding.BIT_PACKED:
            return True
        case _:
            return False


def _specific_header(mut r: CompactReader, kind: Int, mut h: PageHeader) raises:
    r.begin_struct()
    var seen = 0
    while True:
        var f = r.next_field()
        if f.kind == CompactType.STOP:
            break
        _seen(seen, f, 8)
        match (kind, f.field_id):
            case (PageHeaderField.INDEX_PAGE, _):
                # IndexPageHeader is an empty struct in the current specification.
                r.skip_field(f)
            case (_, 1):
                h.num_values = Int(_nonnegative(r, f, False))
            case (PageHeaderField.DATA_PAGE_V2, 2):
                h.num_nulls = Int(_nonnegative(r, f, False))
            case (PageHeaderField.DATA_PAGE_V2, 3):
                h.num_rows = Int(_nonnegative(r, f, False))
            case (PageHeaderField.DATA_PAGE_V2, 4):
                h.encoding = Int(_nonnegative(r, f, False))
            case (PageHeaderField.DATA_PAGE_V2, 5):
                h.definition_levels_byte_length = Int(_nonnegative(r, f, False))
            case (PageHeaderField.DATA_PAGE_V2, 6):
                h.repetition_levels_byte_length = Int(_nonnegative(r, f, False))
            case (PageHeaderField.DATA_PAGE_V2, 7):
                h.is_compressed = f.boolean()
            case (PageHeaderField.DATA_PAGE_V2, _):
                r.skip_field(f)
            case (_, 2):
                h.encoding = Int(_nonnegative(r, f, False))
            case (PageHeaderField.DATA_PAGE, 3):
                h.definition_level_encoding = Int(_nonnegative(r, f, False))
            case (PageHeaderField.DATA_PAGE, 4):
                h.repetition_level_encoding = Int(_nonnegative(r, f, False))
            case (PageHeaderField.DICTIONARY_PAGE, 3):
                h.is_sorted = f.boolean()
                h.has_is_sorted = True
            case _:
                r.skip_field(f)
    r.end_struct()
    # Bit i of `seen` is field id i; the masks are each struct's required ids.
    var required = 0
    match kind:
        case PageHeaderField.DATA_PAGE:
            required = 30  # 1-4
        case PageHeaderField.DICTIONARY_PAGE:
            required = 6  # 1-2
        case PageHeaderField.DATA_PAGE_V2:
            required = 126  # 1-6
        case _:
            pass
    if (seen & required) != required:
        raise Error("Missing required page-specific header fields")


def parse_page_header(
    var bytes: List[UInt8], limits: PageLimits = PageLimits()
) raises -> PageHeader:
    """Parse one header prefix; header_size identifies the first payload byte.

    Trailing bytes are allowed because page headers have no length prefix.
    The provided lookahead buffer must fit max_header_bytes.
    """
    limits.validate()
    var compact_limits = CompactLimits(
        max_bytes=limits.max_header_bytes,
        max_binary_bytes=limits.max_header_bytes,
    )
    var r = CompactReader(bytes^, compact_limits)
    var h = PageHeader()
    var seen = 0
    var specific = -1
    r.begin_struct()
    while True:
        var f = r.next_field()
        if f.kind == CompactType.STOP:
            break
        _seen(seen, f, 8)
        match f.field_id:
            case 1:
                h.page_type = _i32(r, f)
            case 2:
                h.uncompressed_page_size = Int(_nonnegative(r, f, False))
            case 3:
                h.compressed_page_size = Int(_nonnegative(r, f, False))
            case 4:
                _expect(f, CompactType.I32)
                h.crc = r.read_i32()
                h.has_crc = True
            case (
                PageHeaderField.DATA_PAGE
                | PageHeaderField.INDEX_PAGE
                | PageHeaderField.DICTIONARY_PAGE
                | PageHeaderField.DATA_PAGE_V2
            ):
                if specific != -1:
                    raise Error("Multiple page-specific headers")
                _expect(f, CompactType.STRUCT)
                specific = f.field_id
                _specific_header(r, specific, h)
            case _:
                r.skip_field(f)
    r.end_struct()
    h.header_size = r.position()
    # Do not finish(): the lookahead may also contain payload or later pages.
    if (seen & 14) != 14:
        raise Error("Missing required PageHeader fields")
    if h.page_type < 0 or h.page_type > 3:
        raise Error("Unsupported Parquet page type")
    if specific != h.page_type + PageHeaderField.DATA_PAGE:
        raise Error("Page type disagrees with its specific header")
    if (
        h.compressed_page_size > limits.max_page_bytes
        or h.uncompressed_page_size > limits.max_page_bytes
    ):
        raise Error("Page size exceeds configured limit")
    match h.page_type:
        case PageType.DATA_PAGE:
            if not _is_level_encoding(
                h.definition_level_encoding
            ) or not _is_level_encoding(h.repetition_level_encoding):
                raise Error("Invalid V1 level encoding")
        case PageType.DATA_PAGE_V2:
            h.definition_level_encoding = Encoding.RLE
            h.repetition_level_encoding = Encoding.RLE
            if h.num_nulls > h.num_values or h.num_rows > h.num_values:
                raise Error("Invalid V2 value/null/row counts")
            var levels = Int64(h.definition_levels_byte_length) + Int64(
                h.repetition_levels_byte_length
            )
            if levels > Int64(h.compressed_page_size) or levels > Int64(
                h.uncompressed_page_size
            ):
                raise Error("V2 levels exceed page payload")
            if (
                not h.is_compressed
                and h.compressed_page_size != h.uncompressed_page_size
            ):
                raise Error("Uncompressed V2 payload sizes disagree")
        case _:
            pass
    return h


def read_page_header[
    Source: PageSource, //
](
    mut source: Source,
    offset: Int64,
    chunk_end: Int64,
    limits: PageLimits = PageLimits(),
) raises -> PageLocation:
    """Read bounded lookahead from an already validated plaintext chunk range.

    Looks at no more than max_header_bytes, possibly including some payload.
    Caller must supply bounds validated for this file.
    """
    limits.validate()
    if offset < 4 or chunk_end <= offset or chunk_end > Int64(Int.max):
        raise Error("Invalid page/chunk range")
    var limit = Int(min(Int64(limits.max_header_bytes), chunk_end - offset))
    var header = _parse_growing_prefix(source, Int(offset), limit, limits)
    var payload = offset + Int64(header.header_size)
    if Int64(header.compressed_page_size) > chunk_end - payload:
        raise Error("Page payload exceeds column chunk")
    var end = payload + Int64(header.compressed_page_size)
    return PageLocation(header, offset, payload, end)


def _parse_growing_prefix[
    Source: PageSource, //
](
    mut source: Source, offset: Int, limit: Int, limits: PageLimits
) raises -> PageHeader:
    """Parse a header whose length is unknown until it has been parsed.

    Most take a few dozen bytes, but statistics can make them much longer. A
    prefix that parses is complete, so only the longest one decides an error.
    """
    var count = min(256, limit)
    while count < limit:
        var prefix = source.peek(offset, count)
        try:
            return parse_page_header(prefix^, limits)
        except:
            count = min(count * 16, limit)
    return parse_page_header(source.peek(offset, limit), limits)


def _chunk_range(col: ColumnChunk) -> FileRange:
    """Return the validated bytes of a chunk, starting at its first page."""
    var offset = col.data_page_offset
    if col.dictionary_page_offset != -1:
        offset = col.dictionary_page_offset
    return FileRange(Int(offset), Int(col.total_compressed_size))


def _column_chunks(metadata: FileMetadata, column: Int) -> List[FileRange]:
    """Return the chunks of one leaf column in every row group."""
    return [
        _chunk_range(group.columns[column]) for group in metadata.row_groups
    ]


struct _ColumnPages(Movable):
    """Internal streaming cursor over an already validated column range.

    Drain next() through None to validate final totals. Discard on any error.
    """

    var codec: Int
    var expected_first_data: Int64
    var expected_dictionary: Int64
    var expected_values: Int64
    var expected_uncompressed: Int64
    var offset: Int64
    var end: Int64
    var page_count: Int
    var values: Int64
    var uncompressed: Int64
    var first_data: Int64
    var dictionary: Int64
    var v2_rows: Int64
    var all_v2: Bool
    var num_rows: Int64
    var max_repetition: Int
    var limits: PageLimits

    def __init__(
        out self,
        col: ColumnChunk,
        num_rows: Int64,
        max_repetition: Int,
        limits: PageLimits,
    ):
        var chunk = _chunk_range(col)
        self.offset = Int64(chunk.offset)
        self.end = Int64(chunk.offset + chunk.length)
        self.codec = col.codec
        self.expected_first_data = col.data_page_offset
        self.expected_dictionary = col.dictionary_page_offset
        self.expected_values = col.num_values
        self.expected_uncompressed = col.total_uncompressed_size
        self.page_count = 0
        self.values = 0
        self.uncompressed = 0
        self.first_data = -1
        self.dictionary = -1
        self.v2_rows = 0
        self.all_v2 = True
        self.num_rows = num_rows
        self.max_repetition = max_repetition
        self.limits = limits

    def next[
        Source: PageSource, //
    ](mut self, mut source: Source) raises -> Optional[PageLocation]:
        if self.offset == self.end:
            self._finish()
            return None
        if self.page_count >= self.limits.max_pages_per_chunk:
            raise Error("Page count exceeds configured limit")
        var page = read_page_header(source, self.offset, self.end, self.limits)
        var h = page.header
        match h.page_type:
            case PageType.DICTIONARY_PAGE:
                if self.page_count != 0 or self.dictionary != -1:
                    raise Error(
                        "Dictionary must be the first and only dictionary page"
                    )
                self.dictionary = self.offset
            case PageType.DATA_PAGE | PageType.DATA_PAGE_V2:
                if self.first_data == -1:
                    self.first_data = self.offset
                self.values = _add(self.values, Int64(h.num_values))
                if h.page_type == PageType.DATA_PAGE:
                    self.all_v2 = False
                else:
                    self.v2_rows = _add(self.v2_rows, Int64(h.num_rows))
                    if self.max_repetition == 0 and h.num_rows != h.num_values:
                        raise Error("Non-repeated V2 row/value counts disagree")
            case _:
                pass
        if (
            self.codec == CompressionCodec.UNCOMPRESSED
            and h.compressed_page_size != h.uncompressed_page_size
        ):
            raise Error("UNCOMPRESSED codec has inconsistent page sizes")
        self.uncompressed = _add(
            self.uncompressed,
            Int64(h.header_size) + Int64(h.uncompressed_page_size),
        )
        self.offset = page.next_offset
        self.page_count += 1
        return page

    def _finish(self) raises:
        if self.dictionary != self.expected_dictionary:
            raise Error("Dictionary page offset disagrees with footer")
        if (
            self.first_data != -1
            and self.first_data != self.expected_first_data
        ):
            raise Error("First data page offset disagrees with footer")
        if (
            self.values != self.expected_values
            or self.uncompressed != self.expected_uncompressed
        ):
            raise Error("Page totals disagree with column metadata")
        if self.all_v2 and self.v2_rows != self.num_rows:
            raise Error("V2 page row total disagrees with row group")


def inspect_column_pages(
    path: String,
    row_group: Int,
    column: Int,
    limits: PageLimits = PageLimits(),
    metadata_limits: CompactLimits = CompactLimits(),
) raises -> List[PageLocation]:
    """Inspect one column using one open file; skip bodies and check page totals.
    """
    limits.validate()
    var source = FileSource(path)
    var metadata = _read_metadata(source, path, metadata_limits)
    if row_group < 0 or row_group >= len(metadata.row_groups):
        raise Error("Row-group index out of range")
    if column < 0 or column >= len(metadata.row_groups[row_group].columns):
        raise Error("Column index out of range")
    ref group = metadata.row_groups[row_group]
    ref col = group.columns[column]
    var cursor = _ColumnPages(
        col,
        group.num_rows,
        metadata.schema[col.schema_index].max_repetition_level,
        limits,
    )
    var pages = List[PageLocation]()
    while True:
        var next = cursor.next(source)
        if not next:
            break
        pages.append(next.value())
    return pages^
