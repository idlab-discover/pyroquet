"""Compile gates for heterogeneous table ownership and immutable typed borrows."""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
PRELUDE = '''from pyroquet import Column, Schema, SchemaNode, Table
from pyroquet.numeric_column import NumericColumn
from numojo.routines.creation import empty

def table() raises -> Table:
    var values = empty[DType.uint64]([1])
    values.unsafe_ptr()[unsafe_offset=0] = UInt64.MAX
    var column = Column(NumericColumn(values^, List[UInt8](), "x", 0))
    return Table(Schema([SchemaNode("root", SchemaNode.GROUP, -1),
                        SchemaNode("x", SchemaNode.UINT64, 0)]), [column^], 1)
'''
CASES = {
    "valid": (True, '''def main() raises:
    var t = table()
    print(t.column(0).numeric[DType.uint64]().value(0).value())
'''),
    "mutate_values": (False, '''def main() raises:
    var t = table()
    t.column(0).numeric[DType.uint64]().values().unsafe_ptr()[unsafe_offset=0] = 7
'''),
    "mutate_validity": (False, '''def main() raises:
    var t = table()
    var bitmap = t.column(0).numeric[DType.uint64]().validity()
    bitmap[0] = 0
'''),
    "escape_values": (False, '''def escape() raises -> Pointer[UInt64, ImmStaticOrigin]:
    var t = table()
    return t.column(0).numeric[DType.uint64]().values().unsafe_ptr()
def main() raises:
    print(escape()[unsafe_offset=0])
'''),
    "mutate_schema_node": (False, '''def main() raises:
    var owner = Schema([SchemaNode("root", SchemaNode.GROUP, -1)])
    owner._node_ref(0)._name = "replaced"
'''),
    "escape_schema_node": (False, '''def escape() raises -> ref[ImmStaticOrigin] SchemaNode:
    var owner = Schema([SchemaNode("root", SchemaNode.GROUP, -1)])
    return owner._node_ref(0)
def main() raises:
    print(escape().kind())
'''),
    "escape_footer_name": (False, '''from pyroquet.nested_write import _nested_field
from pyroquet.format.flat_writer import _WrittenField

def escape() raises -> _WrittenField[ImmStaticOrigin]:
    var owner = Schema([SchemaNode("root", SchemaNode.GROUP, -1)])
    return _nested_field(owner._node_ref(0), 0)
def main() raises:
    print(escape().name[])
'''),
    "escape_column": (False, '''def escape() raises -> ref[ImmStaticOrigin] NumericColumn[DType.uint64]:
    var t = table()
    return t.column(0).numeric[DType.uint64]()
def main() raises:
    print(escape().size())
'''),
    "move_borrowed_column": (False, '''def main() raises:
    var t = table()
    var c = t.column(0).numeric[DType.uint64]()^
    print(c.size())
'''),
    "copy_table": (False, '''def main() raises:
    var t = table()
    var other = t.copy()
    print(other.num_rows())
'''),
    "copy_column": (False, '''def main() raises:
    var t = table()
    var other = t.column(0).copy()
    print(other.size())
'''),
}


def main():
    out = ROOT / "build/table-ownership"
    out.mkdir(parents=True, exist_ok=True)
    for name, (valid, source) in CASES.items():
        path = out / (name + ".mojo")
        path.write_text(PRELUDE + "\n" + source)
        result = subprocess.run(
            ["pixi", "run", "--locked", "mojo", "build", "-I", "src",
             str(path), "-o", str(out / name)],
            cwd=ROOT, text=True, capture_output=True,
        )
        (out / (name + ".log")).write_text(result.stdout + result.stderr)
        assert (result.returncode == 0) == valid, (name, result.stderr)
        if not valid:
            assert "error:" in result.stderr
        if name == "escape_schema_node":
            assert "cannot return reference with incompatible origin" in result.stderr
        if name == "escape_footer_name":
            assert "cannot implicitly convert" in result.stderr
            assert "_WrittenField[ImmStaticOrigin]" in result.stderr
        if name == "mutate_schema_node":
            assert "expression must be mutable in assignment" in result.stderr
        print("PASS", name, flush=True)


if __name__ == "__main__":
    main()
