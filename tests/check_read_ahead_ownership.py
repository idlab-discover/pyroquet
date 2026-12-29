"""Compile-time gates for bytes borrowed from a chunk reader."""

from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PRELUDE = """from pyroquet.io.read_ahead import ChunkReader, ReadPlan
from pyroquet.io.source import FileRange, FileSource, PreadReader

"""
SETUP = """
def main() raises:
    var plan = ReadPlan([[FileRange(0, 100)], [FileRange(100, 100)]])
    var reader = ChunkReader[PreadReader](FileSource("file").share(), Pointer(to=plan))
    _ = reader.next_column()
    reader.next_chunk()
    var bytes = reader.take(0, 10)
"""
CASES = {
    "valid": (True, SETUP + """
    print(bytes[0])
    print(reader.take(10, 10)[0])
"""),
    "use_after_take": (False, SETUP + """
    _ = reader.take(10, 10)
    print(bytes[0])
"""),
    "use_after_peek": (False, SETUP + """
    _ = reader.peek(10, 10)
    print(bytes[0])
"""),
    "use_after_next_column": (False, SETUP + """
    _ = reader.next_column()
    print(bytes[0])
"""),
    "use_after_reader": (False, """
def consume(var reader: ChunkReader[_, _]):
    print(reader._requested)
""" + SETUP + """
    consume(reader^)
    print(bytes[0])
"""),
    "escape_borrow": (False, """
def escape() raises -> ImmSpan[UInt8, ImmStaticOrigin]:
    var plan = ReadPlan([[FileRange(0, 100)]])
    var reader = ChunkReader[PreadReader](FileSource("file").share(), Pointer(to=plan))
    return reader.take(0, 10)

def main() raises:
    print(escape()[0])
"""),
    "write_borrowed": (False, SETUP + """
    bytes[0] = 1
"""),
    "plan_outlived": (False, """
def escape() raises -> ChunkReader[PreadReader, ImmStaticOrigin]:
    var plan = ReadPlan([[FileRange(0, 100)]])
    return ChunkReader[PreadReader](FileSource("file").share(), Pointer(to=plan))

def main() raises:
    print(escape()._requested)
"""),
}


def main():
    build = ROOT / "build"
    build.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="ownership-", dir=build) as directory:
        for name, (should_compile, source) in CASES.items():
            path = Path(directory) / (name + ".mojo")
            path.write_text(PRELUDE + source)
            result = subprocess.run(
                ["pixi", "run", "mojo", "build", "-I", "src", str(path),
                 "-o", str(Path(directory) / name)],
                cwd=ROOT, capture_output=True, text=True,
            )
            if (result.returncode == 0) != should_compile:
                raise RuntimeError(name + "\n" + result.stdout + result.stderr)
            if not should_compile and "error:" not in result.stderr:
                raise RuntimeError("Compiler did not report a source error: " + result.stderr)
            print("PASS", name)


if __name__ == "__main__":
    main()
