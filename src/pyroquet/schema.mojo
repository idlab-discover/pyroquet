"""Schema hierarchy independent of Parquet's physical representations.

Nodes reference earlier parent nodes. This represents a tree without recursive
allocation. Numeric leaf identities are independent of their physical encoding.
"""

from .storage import FrozenBuffer


struct SchemaNode(Copyable, Movable):
    comptime GROUP = 0
    comptime UINT32 = 1
    comptime INT8 = 2
    comptime UINT8 = 3
    comptime INT16 = 4
    comptime UINT16 = 5
    comptime INT32 = 6
    comptime INT64 = 7
    comptime UINT64 = 8
    comptime FLOAT32 = 9
    comptime FLOAT64 = 10
    comptime BOOLEAN = 11
    comptime BINARY = 12
    comptime FIXED_BINARY = 13
    comptime LIST = 14
    comptime STRING = 15
    comptime ENUM = 16
    comptime FLOAT16 = 17

    var _name: String
    var _kind: Int
    var _parent: Int
    var _nullable: Bool
    var _fixed_width: Int

    def __init__(
        out self,
        var name: String,
        kind: Int,
        parent: Int,
        nullable: Bool = False,
        fixed_width: Int = 0,
    ):
        self._name = name^
        self._kind = kind
        self._parent = parent
        self._nullable = nullable
        self._fixed_width = fixed_width

    def name(self) -> String:
        return self._name.copy()

    def kind(self) -> Int:
        return self._kind

    @staticmethod
    def numeric_kind[dtype: DType]() -> Int:
        comptime if dtype == DType.uint32:
            return Self.UINT32
        comptime if dtype == DType.int8:
            return Self.INT8
        comptime if dtype == DType.uint8:
            return Self.UINT8
        comptime if dtype == DType.int16:
            return Self.INT16
        comptime if dtype == DType.uint16:
            return Self.UINT16
        comptime if dtype == DType.int32:
            return Self.INT32
        comptime if dtype == DType.int64:
            return Self.INT64
        comptime if dtype == DType.uint64:
            return Self.UINT64
        comptime if dtype == DType.float16:
            return Self.FLOAT16
        comptime if dtype == DType.float32:
            return Self.FLOAT32
        comptime if dtype == DType.float64:
            return Self.FLOAT64
        return -1

    def dtype(self) raises -> DType:
        match self._kind:
            case Self.UINT32:
                return DType.uint32
            case Self.INT8:
                return DType.int8
            case Self.UINT8:
                return DType.uint8
            case Self.INT16:
                return DType.int16
            case Self.UINT16:
                return DType.uint16
            case Self.INT32:
                return DType.int32
            case Self.INT64:
                return DType.int64
            case Self.UINT64:
                return DType.uint64
            case Self.FLOAT16:
                return DType.float16
            case Self.FLOAT32:
                return DType.float32
            case Self.FLOAT64:
                return DType.float64
            case _:
                raise Error("Schema node is not numeric")

    def parent(self) -> Int:
        return self._parent

    def fixed_width(self) -> Int:
        return self._fixed_width

    def nullable(self) -> Bool:
        return self._nullable


struct Schema(Copyable, Movable, Sized):
    """Validated shared tree. Node zero is the required, parentless root group.
    """

    var _nodes: FrozenBuffer[SchemaNode]

    def __init__(
        out self, var nodes: List[SchemaNode], max_depth: Int = 64
    ) raises:
        if len(nodes) == 0:
            raise Error("Schema requires a root group")
        if max_depth < 1:
            raise Error("Schema depth limit must be positive")
        if (
            nodes[0].kind() != SchemaNode.GROUP
            or nodes[0].parent() != -1
            or nodes[0].nullable()
        ):
            raise Error("Schema root must be a required parentless group")
        var depths = List[Int]()
        depths.append(0)
        for i in range(1, len(nodes)):
            var parent = nodes[i].parent()
            if parent < 0 or parent >= i:
                raise Error("Schema parent must precede its child")
            if (
                nodes[parent].kind() != SchemaNode.GROUP
                and nodes[parent].kind() != SchemaNode.LIST
            ):
                raise Error("Primitive schema node cannot have children")
            if (
                nodes[i].kind() < SchemaNode.GROUP
                or nodes[i].kind() > SchemaNode.FLOAT16
            ):
                raise Error("Unsupported schema type")
            if nodes[i].kind() == SchemaNode.FIXED_BINARY:
                if (
                    nodes[i].fixed_width() < 1
                    or nodes[i].fixed_width() > 2147483647
                ):
                    raise Error(
                        "Fixed binary schema requires a positive i32 width"
                    )
            elif nodes[i].fixed_width() != 0:
                raise Error("Only fixed binary schema may specify byte width")
            var depth = depths[parent] + 1
            if depth > max_depth:
                raise Error("Schema nesting exceeds depth limit")
            depths.append(depth)
            for j in range(1, i):
                if (
                    nodes[j].parent() == parent
                    and nodes[j]._name == nodes[i]._name
                ):
                    raise Error("Duplicate sibling field name")
        for i in range(1, len(nodes)):
            if nodes[i].kind() == SchemaNode.LIST:
                var children = 0
                for j in range(i + 1, len(nodes)):
                    if nodes[j].parent() == i:
                        children += 1
                        if (
                            nodes[j].kind() == SchemaNode.GROUP
                            or nodes[j].kind() == SchemaNode.LIST
                        ):
                            raise Error(
                                "Only primitive LIST elements are supported"
                            )
                if children != 1:
                    raise Error("LIST requires exactly one primitive element")
        self._nodes = FrozenBuffer(nodes^)

    def __len__(self) -> Int:
        return len(self._nodes)

    def node(self, index: Int) raises -> SchemaNode:
        return self._node_ref(index).copy()

    def _node_ref(
        self, index: Int
    ) raises -> ref[origin_of(self._nodes._owner)] SchemaNode:
        if index < 0 or index >= len(self):
            raise Error("Buffer range outside initialized length")
        return self._nodes.view()[index]
