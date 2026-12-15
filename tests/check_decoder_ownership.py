"""Check that page decoders cannot escape or survive list reallocation."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PRELUDE = """from pyroquet.format.delta import _DeltaDecoder, _delta_decoder
from pyroquet.format.hybrid import _HybridDecoder
from pyroquet.format.nested_levels import _NestedLevels
from pyroquet.format.pages import PageHeader


def header() -> PageHeader:
    var h = PageHeader()
    h.page_type = 3
    h.num_values = 1
    h.num_rows = 1
    h.num_nulls = 0
    h.repetition_levels_byte_length = 2
    h.definition_levels_byte_length = 2
    return h
"""
DECODERS = {
    "delta": (
        [128, 1, 4, 1, 0],
        "_delta_decoder[32](data, 0, len(data), 1)",
        "_DeltaDecoder[32, ImmStaticOrigin]",
    ),
    "hybrid": (
        [2, 1],
        "_HybridDecoder(data[:], 0, len(data), 1, 1)",
        "_HybridDecoder[ImmStaticOrigin]",
    ),
    "nested": (
        [2, 0, 2, 1],
        "_NestedLevels(data[:], header(), 1, 1)",
        "_NestedLevels[ImmStaticOrigin]",
    ),
}


def main():
    (ROOT / "build").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        for name, (data, constructor, static_type) in DECODERS.items():
            for case, diagnostic in (
                ("valid", None),
                ("append", "invalidated interior reference"),
                ("escape", "cannot implicitly convert"),
            ):
                if case == "escape":
                    source = f"""
def escape() raises -> {static_type}:
    var data: List[UInt8] = {data}
    return {constructor}

def main() raises:
    var decoder = escape()
    _ = decoder.next()
    decoder.finish()
"""
                else:
                    source = f"""
def main() raises:
    var data: List[UInt8] = {data}
    var decoder = {constructor}
    {"data.append(1)" if case == "append" else ""}
    _ = decoder.next()
    decoder.finish()
"""
                path = Path(directory) / f"{name}_{case}.mojo"
                path.write_text(PRELUDE + source)
                result = subprocess.run(
                    ["pixi", "run", "mojo", "build", "-I", "src", str(path),
                     "-o", str(path.with_suffix(""))],
                    cwd=ROOT, capture_output=True, text=True,
                )
                if diagnostic is None:
                    if result.returncode:
                        raise RuntimeError(result.stderr)
                    subprocess.run(["pixi", "run", str(path.with_suffix(""))], cwd=ROOT, check=True)
                elif not result.returncode or diagnostic not in result.stderr:
                    raise RuntimeError(f"{path.stem}: expected {diagnostic}\n{result.stderr}")
                print("PASS", path.stem)


if __name__ == "__main__":
    main()
