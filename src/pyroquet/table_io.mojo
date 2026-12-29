"""Flat scalar table loading with one validated footer and ordered projection.

All schema/chunk structure and local byte ranges are validated, including those
of unselected fields. Only selected columns have their pages and values decoded;
unselected unsupported types, encodings and codecs do not prevent projection.
"""
from max.algorithm import parallelize
from compact_protocol import CompactLimits
from io_uring import SharedFile
from ._numeric_layout import NUMERIC_DTYPES, NumericLayout
from .format.metadata import FileMetadata, _read_metadata
from .format.pages import PageLimits, _column_chunks
from .io.read_ahead import (
    ChunkReader,
    ReadAhead,
    ReadPlan,
)
from .io.source import FileSource
from .numojo_io import _matches_numeric, _load_numeric_column
from .schema import Schema, SchemaNode
from .table import Table, Column
from .binary_io import _binary_kind, _binary_overhead, _load_binary_column


def _numeric_column(
    mut reader: ChunkReader[_],
    mut workspace: List[UInt8],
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
                _load_numeric_column[dtype](
                    reader, workspace, metadata, index, leaf, budget, limits
                )
            )
    raise Error("Expected a numeric column")


def _load_group(
    file: SharedFile,
    direct: Bool,
    metadata: FileMetadata,
    indices: ImmSpan[Int, _],
    leaves: ImmSpan[Int, _],
    budget: Int,
    limits: PageLimits,
    workers: Int,
    mut columns: List[Column],
) raises:
    """Load one consecutive projection of fixed-size numeric leaves.

    Every worker reads ahead for itself, through its own queue, and claims a
    column when it has nothing left to request.
    """
    var count = len(indices)
    var readers = min(workers, count)
    var ahead = ReadAhead.direct() if direct else ReadAhead.buffered(readers)
    # The decoder's work grows with what it unpacks more than with what is read.
    var costs = List[Int]()
    for leaf in leaves:
        var bytes = Int64(0)
        for group in metadata.row_groups:
            bytes += group.columns[leaf].total_uncompressed_size
        costs.append(Int(bytes))
    var plan = ReadPlan(
        [_column_chunks(metadata, leaf) for leaf in leaves], costs
    )
    var results = List[Optional[Column]](capacity=count)
    var errors = List[Optional[Error]](capacity=count)
    for _ in range(count):
        results.append(None)
        errors.append(None)
    var failures = List[Optional[Error]](capacity=readers)
    for _ in range(readers):
        failures.append(None)
    var claimed = Pointer(to=plan)
    var dst = results.unsafe_ptr()
    var failed = errors.unsafe_ptr()
    var stopped = failures.unsafe_ptr()

    # SAFETY: the plan gives each column to one worker, and each worker has
    # its own slot in failures. All of them join before any list is read,
    # resized or destroyed. Catch all errors here since the MAX worker
    # boundary cannot propagate exceptions.
    def work(worker: Int) {imm}:
        try:
            var reader = ChunkReader(file, claimed, ahead=ahead)
            var workspace = List[UInt8]()
            while case .some(var i) = reader.next_column():
                try:
                    dst.unsafe_offset(i)[] = _numeric_column(
                        reader,
                        workspace,
                        metadata,
                        indices[i],
                        leaves[i],
                        budget,
                        limits,
                    )
                except error:
                    failed.unsafe_offset(i)[] = error^
        except error:
            stopped.unsafe_offset(worker)[] = error^

    parallelize(work, readers, readers)
    # Preserve projection order, including which malformed column wins.
    for i in range(count):
        if errors[i]:
            raise errors[i].take()
    for worker in range(readers):
        if failures[worker]:
            raise failures[worker].take()
    for i in range(count):
        columns.append(results[i].take())


def load_table(
    path: String,
    var projection: Optional[List[String]] = None,
    max_output_bytes: Int = 1073741824,
    page_limits: PageLimits = PageLimits(),
    metadata_limits: CompactLimits = CompactLimits(),
    *,
    workers: Int = 1,
    direct: Bool = False,
) raises -> Table:
    """Load all fields, or literal names in the requested order.

    Missing/repeated selections raise. An explicit empty selection retains the
    file row count. The aggregate output budget covers selected values and packed
    validity, separately from bounded footer/page workspaces. Consecutive
    numeric columns may decode concurrently, up to workers (default 1).
    Variable arenas are charged serially. All workers join before returning or
    raising.

    Read-ahead holds at most 2 MiB for up to 8 workers, and 256 KiB for each
    further one, however large the chunks are.
    Besides that, budget for one stored and one decoded page per worker.

    Set direct to bypass the page cache with O_DIRECT, for a large file that
    isn't cached and won't be read again soon. Read-ahead then holds up to
    2.5 MiB per worker. This raises if the filesystem doesn't support it, or if
    the system blocks io_uring.
    """
    if workers < 1:
        raise Error("Expected a positive worker count")
    if max_output_bytes < 0:
        raise Error("Negative output budget")
    page_limits.validate()
    var source = FileSource(path)
    var metadata = _read_metadata(source, path, metadata_limits)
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
    var file = source^.share()
    var columns = List[Column](capacity=len(indices))
    # Decode numeric columns in parallel if there are several in a row. One reader
    # on this thread handles everything between those.
    var numeric = [
        _binary_kind(metadata.schema[index]) < 0 for index in indices
    ]
    var parallel = List[Bool](capacity=len(indices))
    for i in range(len(indices)):
        parallel.append(
            workers > 1
            and numeric[i]
            and (
                (i > 0 and numeric[i - 1])
                or (i + 1 < len(indices) and numeric[i + 1])
            )
        )
    var i = 0
    while i < len(indices):
        var end = i + 1
        while end < len(indices) and parallel[end] == parallel[i]:
            end += 1
        if parallel[i]:
            _load_group(
                file,
                direct,
                metadata,
                Span(indices)[i:end],
                Span(leaves)[i:end],
                max_output_bytes,
                page_limits,
                workers,
                columns,
            )
            i = end
            continue
        var plan = ReadPlan(
            [_column_chunks(metadata, leaf) for leaf in leaves[i:end]]
        )
        var ahead = ReadAhead.direct() if direct else ReadAhead.buffered(1)
        var reader = ChunkReader(file, Pointer(to=plan), ahead=ahead)
        var workspace = List[UInt8]()
        while reader.next_column():
            var index = indices[i]
            if numeric[i]:
                columns.append(
                    _numeric_column(
                        reader,
                        workspace,
                        metadata,
                        index,
                        leaves[i],
                        max_output_bytes,
                        page_limits,
                    )
                )
                i += 1
                continue
            var kind = _binary_kind(metadata.schema[index])
            var overhead = _binary_overhead(
                Int(metadata.num_rows), kind, max_output_bytes
            )
            var column = _load_binary_column(
                reader,
                workspace,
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
    return Table(Schema(nodes^), columns^, Int(metadata.num_rows))
