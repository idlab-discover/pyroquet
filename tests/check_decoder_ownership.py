"""Check that page decoders cannot escape or survive list reallocation."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PRELUDE = """from pyroquet.format.delta import _DeltaDecoder, _delta_decoder
"""
DECODERS = {
    "delta": ("_delta_decoder[32](data, 0, len(data), 1)", "_DeltaDecoder[32, ImmStaticOrigin]"),
}


def main():
    (ROOT / "build").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ROOT / "build") as directory:
        for name, (constructor, static_type) in DECODERS.items():
            for case, diagnostic in (
                ("valid", None),
                ("append", "invalidated interior reference"),
                ("escape", "cannot implicitly convert"),
            ):
                if case == "escape":
                    source = f"""
def escape() raises -> {static_type}:
    var data: List[UInt8] = [128, 1, 4, 1, 0]
    return {constructor}

def main() raises:
    var decoder = escape()
    print(decoder.next())
"""
                else:
                    source = f"""
def main() raises:
    var data: List[UInt8] = [128, 1, 4, 1, 0]
    var decoder = {constructor}
    {"data.append(1)" if case == "append" else ""}
    print(decoder.next())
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
                elif not result.returncode or diagnostic not in result.stderr:
                    raise RuntimeError(f"{path.stem}: expected {diagnostic}\n{result.stderr}")
                print("PASS", path.stem)


if __name__ == "__main__":
    main()
