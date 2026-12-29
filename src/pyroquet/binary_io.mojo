"""Flat Boolean, raw binary and validated UTF-8 string materialization."""

from .format.metadata import FileMetadata, SchemaElement
from .io.read_ahead import ChunkReader
from .format.pages import PageLimits, PageHeader, _ColumnPages
from .format.hybrid import _HybridDecoder
from .format.binary_values import decode_plain_binary, _PlainBinaryValues
from .format.boolean_values import _decode_boolean_at
from .format.flat_pages import _page_body, _flat_page_values
from .binary_column import BinaryColumn, BinaryBuilder
from .string_column import StringColumn, _validate_string_binary
from .enum_column import EnumBuilder, _enum_overhead
from .boolean_column import BooleanColumn
from .table import Column
from .schema import SchemaNode
from .format.codes import Encoding, PageType


def _binary_kind(node: SchemaElement) -> Int:
    if node.parent != 0 or node.max_repetition_level != 0:
        return -1
    return _binary_leaf_kind(node)


def _binary_leaf_kind(node: SchemaElement) -> Int:
    # LogicalType is authoritative; ConvertedType is a legacy fallback only.
    if node.logical_type == 1 or (
        node.logical_type == -1 and node.converted_type == 0
    ):
        return SchemaNode.STRING if node.physical_type == 6 else -1
    if node.logical_type == 4 or (
        node.logical_type == -1 and node.converted_type == 4
    ):
        return SchemaNode.ENUM if node.physical_type == 6 else -1
    if node.logical_type != -1 or node.converted_type != -1:
        return -1
    if node.physical_type == 0:
        return SchemaNode.BOOLEAN
    if node.physical_type == 6:
        return SchemaNode.BINARY
    if node.physical_type == 7 and node.type_length > 0:
        return SchemaNode.FIXED_BINARY
    return -1


def _load_binary_column(
    mut reader: ChunkReader[_, _],
    mut workspace: List[UInt8],
    metadata: FileMetadata,
    selected: Int,
    column_index: Int,
    max_output_bytes: Int,
    page_limits: PageLimits,
) raises -> Column:
    """Decode the column that reader has moved to, using validated metadata."""
    ref node = metadata.schema[selected]
    var kind = _binary_kind(node)
    if kind < 0 or max_output_bytes < 0:
        raise Error("Unsupported Boolean/binary schema or output budget")
    var rows = Int(metadata.num_rows)
    var overhead = _binary_overhead(rows, kind, max_output_bytes)
    var bitmap_size = rows // 8 + Int(rows % 8 != 0)
    var validity = List[UInt8]()
    validity.resize(bitmap_size, 0)
    var bits = List[UInt8]()
    if kind == SchemaNode.BOOLEAN:
        bits.resize(bitmap_size, 0)
    var width = node.type_length if kind == SchemaNode.FIXED_BINARY else 0
    var builder = BinaryBuilder(max_output_bytes - overhead, width)
    var enums = EnumBuilder(
        rows if kind == SchemaNode.ENUM else 0,
        max_output_bytes if kind == SchemaNode.ENUM else 8,
    )
    var output = 0
    for group in metadata.row_groups:
        var dictionary = BinaryColumn([0], [])
        var has_dictionary = False
        ref col = group.columns[column_index]
        reader.next_chunk()
        var cursor = _ColumnPages(col, group.num_rows, 0, page_limits)
        while True:
            var next = cursor.next(reader)
            if not next:
                break
            var page = next.value()
            var h = page.header
            var data = _page_body(
                reader.take(Int(page.payload_offset), h.compressed_page_size),
                h,
                col.codec,
                workspace,
            )
            if h.page_type == PageType.DICTIONARY_PAGE:
                if kind == SchemaNode.BOOLEAN or (
                    h.encoding != Encoding.PLAIN
                    and h.encoding != Encoding.PLAIN_DICTIONARY
                ):
                    raise Error("Unsupported dictionary encoding/type")
                # Include offsets as well as bytes in the dictionary arena budget.
                if (
                    h.num_values < 0
                    or h.num_values >= page_limits.max_page_bytes // 8
                ):
                    raise Error("Binary dictionary offset budget exceeded")
                dictionary = decode_plain_binary(
                    data,
                    h.num_values,
                    width,
                    page_limits.max_page_bytes - (h.num_values + 1) * 8,
                )
                if kind == SchemaNode.STRING or kind == SchemaNode.ENUM:
                    _validate_string_binary(dictionary)
                has_dictionary = True
                continue
            if h.num_values < 0 or h.num_values > rows - output:
                raise Error("Data page exceeds output rows")
            var framing = _flat_page_values(
                data, h, node.nullable(), validity, output
            )
            var start = framing[0]
            var present = framing[1]
            if not node.nullable():
                for i in range(h.num_values):
                    var row = output + i
                    validity[row // 8] |= UInt8(1) << UInt8(row % 8)
            var payload = data[start:]
            if kind == SchemaNode.BOOLEAN:
                var decoded = _decode_boolean_at(
                    data, start, present, h.encoding
                )
                var used = 0
                for i in range(h.num_values):
                    var row = output + i
                    if validity[row // 8] & (UInt8(1) << UInt8(row % 8)):
                        if decoded.value(used).value():
                            bits[row // 8] |= UInt8(1) << UInt8(row % 8)
                        used += 1
            else:
                var indexed = (
                    h.encoding == Encoding.PLAIN_DICTIONARY
                    or h.encoding == Encoding.RLE_DICTIONARY
                )
                var plain = _PlainBinaryValues(payload, width)
                var ids = _HybridDecoder(data, 0, 0, 0, 0)
                match h.encoding:
                    case Encoding.PLAIN_DICTIONARY | Encoding.RLE_DICTIONARY:
                        if not has_dictionary or len(payload) == 0:
                            raise Error(
                                "Missing binary dictionary or ID bit width"
                            )
                        ids = _HybridDecoder(
                            data,
                            start + 1,
                            len(data),
                            Int(payload[0]),
                            present,
                        )
                    case Encoding.PLAIN:
                        _ = plain.validate(present, page_limits.max_page_bytes)
                    case _:
                        raise Error("Unsupported binary value encoding")
                for i in range(h.num_values):
                    var row = output + i
                    if validity[row // 8] & (UInt8(1) << UInt8(row % 8)):
                        if indexed:
                            var index = Int(ids.next())
                            if index >= len(dictionary):
                                raise Error("Binary dictionary ID out of range")
                            if kind == SchemaNode.ENUM:
                                enums.append_bytes(dictionary.value(index))
                            else:
                                builder.append(dictionary.value(index))
                        else:
                            if kind == SchemaNode.ENUM:
                                enums.append_bytes(plain.next())
                            else:
                                builder.append(plain.next())
                    else:
                        if kind == SchemaNode.ENUM:
                            enums.append_null()
                        else:
                            builder.append_null()
                if indexed:
                    ids.finish()
            output += h.num_values
    if output != rows:
        raise Error("Decoded binary row count mismatch")
    if kind == SchemaNode.BOOLEAN:
        return Column(node.name.copy(), BooleanColumn(rows, bits^, validity^))
    if kind == SchemaNode.STRING:
        return Column(node.name.copy(), StringColumn(builder^.freeze()))
    if kind == SchemaNode.ENUM:
        return Column(node.name.copy(), enums^.freeze())
    return Column(node.name.copy(), builder^.freeze())


def _binary_overhead(rows: Int, kind: Int, max_output_bytes: Int) raises -> Int:
    if kind == SchemaNode.ENUM:
        return _enum_overhead(rows, max_output_bytes)
    if rows < 0 or max_output_bytes < 0:
        raise Error("Invalid binary budget")
    var bitmap_size = rows // 8 + Int(rows % 8 != 0)
    var overhead = bitmap_size
    if kind == SchemaNode.BOOLEAN:
        if bitmap_size > max_output_bytes - overhead:
            raise Error("Boolean output budget exceeded")
        overhead += bitmap_size
    else:
        if (
            overhead > max_output_bytes
            or rows >= (max_output_bytes - overhead) // 8
        ):
            raise Error("Binary offset output budget exceeded")
        overhead += (rows + 1) * 8
    if overhead > max_output_bytes:
        raise Error("Binary output budget exceeded")
    return overhead
