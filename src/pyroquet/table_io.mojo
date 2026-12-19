"""Flat scalar table loading with one validated footer and ordered projection.

All schema/chunk structure and local byte ranges are validated, including those
of unselected fields. Only selected columns have their pages and values decoded;
unselected unsupported types, encodings and codecs do not prevent projection.
"""
from std.experimental.sync import Mutex
from std.atomic import Atomic
from std.io.file import FileHandle
from max.algorithm import parallelize
from compact_protocol import CompactLimits
from ._numeric_layout import NUMERIC_DTYPES, NumericLayout
from .format.footer import _read_footer_bytes_from_file
from .format.metadata import FileMetadata, parse_metadata, validate_file_ranges
from .format.pages import PageLimits
from .numojo_io import _matches_numeric, _load_numeric_from_file
from .schema import Schema, SchemaNode
from .table import Table, Column
from .binary_io import _binary_kind, _binary_overhead, _load_binary_from_file


def _numeric_column(
    source: MutPointer[Mutex[FileHandle], _],
    metadata: FileMetadata,
    index: Int,
    leaf: Int,
    budget: Int,
    limits: PageLimits,
) raises -> Column:
    comptime for t in range(len(NUMERIC_DTYPES)):
        comptime dtype = NUMERIC_DTYPES[t]
        if _matches_numeric[dtype](metadata.schema[index]):
            return Column(
                _load_numeric_from_file[dtype](
                    source, metadata, index, leaf, budget, limits
                )
            )
    raise Error("Expected a numeric column")


def _load_group(
    source: MutPointer[Mutex[FileHandle], _],
    metadata: FileMetadata,
    indices: ImmSpan[Int, _],
    leaves: ImmSpan[Int, _],
    budget: Int,
    limits: PageLimits,
    workers: Int,
    mut columns: List[Column],
) raises:
    """Load one consecutive projection of fixed-size numeric leaves."""
    var count = len(indices)
    if workers == 1 or count == 1:
        for i in range(count):
            columns.append(
                _numeric_column(
                    source, metadata, indices[i], leaves[i], budget, limits
                )
            )
        return

    var results = List[Optional[Column]](capacity=count)
    var errors = List[Optional[Error]](capacity=count)
    for _ in range(count):
        results.append(None)
        errors.append(None)
    var dst = results.unsafe_ptr()
    var failed = errors.unsafe_ptr()

    # SAFETY: parallelize assigns each slot once and joins before either
    # list is read, resized or destroyed. The file stays open and access
    # to its seek position is serialized for each page. Catch all errors
    # here since the MAX worker boundary cannot propagate exceptions.
    def decode(i: Int) {imm}:
        try:
            dst.unsafe_offset(i)[] = _numeric_column(
                source, metadata, indices[i], leaves[i], budget, limits
            )
        except error:
            failed.unsafe_offset(i)[] = error^

    if count <= workers:
        parallelize(decode, count, count)
    else:
        var next = Int64(workers)
        var ptr = Pointer(to=next)

        def consume(worker: Int) {imm}:
            var i = worker
            while i < count:
                decode(i)
                # The counter assigns unique slots. The join publishes writes.
                i = Int(Atomic[Int64].fetch_add[ordering=.relaxed](ptr, 1))

        parallelize(consume, workers, workers)
    # Preserve projection order, including which malformed column wins.
    for i in range(count):
        if errors[i]:
            raise errors[i].take()
        columns.append(results[i].take())


def load_table(
    path: String,
    var projection: Optional[List[String]] = None,
    max_output_bytes: Int = 1073741824,
    page_limits: PageLimits = PageLimits(),
    metadata_limits: CompactLimits = CompactLimits(),
    *,
    workers: Int = 1,
) raises -> Table:
    """Load all fields, or literal names in the requested order.

    Missing/repeated selections raise. An explicit empty selection retains the
    file row count. The aggregate output budget covers selected values and packed
    validity, separately from bounded footer/page workspaces. Consecutive
    numeric columns may decode concurrently, up to workers (default 1).
    Budget for one page and codec workspace per active worker. Variable
    arenas are charged serially. All workers join before returning or raising.
    """
    if workers < 1:
        raise Error("Expected a positive worker count")
    if max_output_bytes < 0:
        raise Error("Negative output budget")
    page_limits.validate()
    var file = open(path, "r")
    var envelope = _read_footer_bytes_from_file(file, path, metadata_limits)
    var footer_offset = envelope.offset
    var metadata = parse_metadata(envelope^.take_bytes(), metadata_limits)
    validate_file_ranges(metadata, footer_offset)
    var names = List[String]()
    if projection:
        names = projection.take()
    else:
        for node in metadata.schema:
            if node.parent == 0:
                names.append(node.name)
    var indices = List[Int]()
    var leaves = List[Int]()
    var selected_names = Dict[String, Bool]()
    for name in names:
        if name in selected_names:
            raise Error("Repeated projection name: " + name)
        selected_names[name] = True
        var selected = -1
        var leaf_index = 0
        for i in range(1, len(metadata.schema)):
            if (
                metadata.schema[i].parent == 0
                and metadata.schema[i].name == name
            ):
                selected = i
                leaves.append(leaf_index)
            if not metadata.schema[i].is_group():
                leaf_index += 1
        if selected == -1:
            raise Error("Top-level column not found: " + name)
        indices.append(selected)
    var budget = max_output_bytes
    # Preflight fixed output storage; charge variable arenas as they materialize.
    var nodes = List[SchemaNode]()
    nodes.append(SchemaNode("schema", SchemaNode.GROUP, -1))
    for i in range(len(indices)):
        var index = indices[i]
        var matched = False
        comptime for t in range(len(NUMERIC_DTYPES)):
            comptime dtype = NUMERIC_DTYPES[t]
            if (
                _matches_numeric[dtype](metadata.schema[index])
                and metadata.schema[index].max_repetition_level == 0
            ):
                nodes.append(
                    SchemaNode(
                        names[i],
                        SchemaNode.numeric_kind[dtype](),
                        0,
                        metadata.schema[index].nullable(),
                    )
                )
                matched = True
                comptime width = NumericLayout[dtype].native_bytes
                if metadata.num_rows > Int64(budget // width):
                    raise Error("Table exceeds aggregate output budget")
                var rows = Int(metadata.num_rows)
                budget -= rows * width
                if metadata.schema[index].nullable():
                    var bitmap = rows // 8 + Int(rows % 8 != 0)
                    if bitmap > budget:
                        raise Error(
                            "Table validity exceeds aggregate output budget"
                        )
                    budget -= bitmap
        var kind = _binary_kind(metadata.schema[index])
        if kind >= 0:
            var width = (
                metadata.schema[index].type_length if kind
                == SchemaNode.FIXED_BINARY else 0
            )
            nodes.append(
                SchemaNode(
                    names[i], kind, 0, metadata.schema[index].nullable(), width
                )
            )
            budget -= _binary_overhead(Int(metadata.num_rows), kind, budget)
            matched = True
        if not matched:
            raise Error("Selected field is not a supported flat column")
    var source = Mutex[FileHandle](file^)
    var columns = List[Column](capacity=len(indices))
    var i = 0
    while i < len(indices):
        var index = indices[i]
        var kind = _binary_kind(metadata.schema[index])
        if kind >= 0:
            var overhead = _binary_overhead(
                Int(metadata.num_rows), kind, max_output_bytes
            )
            var locked = source.lock()
            var column = _load_binary_from_file(
                locked[],
                metadata,
                index,
                leaves[i],
                budget + overhead,
                page_limits,
            )
            if kind == SchemaNode.ENUM:
                # The empty label dictionary's terminal offset was preflighted.
                budget -= column.enumeration().dictionary_byte_size() - 8
            elif kind != SchemaNode.BOOLEAN:
                budget -= column._binary_storage().byte_size()
            columns.append(column^)
            i += 1
            continue
        var end = i + 1
        while (
            end < len(indices)
            and _binary_kind(metadata.schema[indices[end]]) < 0
        ):
            end += 1
        _load_group(
            Pointer(to=source),
            metadata,
            Span(indices)[i:end],
            Span(leaves)[i:end],
            max_output_bytes,
            page_limits,
            workers,
            columns,
        )
        i = end
    return Table(Schema(nodes^), columns^, Int(metadata.num_rows))
