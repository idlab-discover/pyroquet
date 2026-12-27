"""Insert phase probes in a separate, checksum-verified loader snapshot."""

import argparse
import json
import shutil
from pathlib import Path

from build import build_loader, source_hashes


def replace(text, old, new, count=1):
    if text.count(old) != count:
        raise ValueError(f"Phase probe source changed near {old!r}")
    return text.replace(old, new)


def measure(text, start, end, label):
    indent = start[: len(start) - len(start.lstrip())]
    text = replace(text, start, f"{indent}var {label}_start = perf_counter_ns()\n{start}")
    return replace(
        text, end, f'{indent}print("PHASE {label}", perf_counter_ns() - {label}_start)\n{end}'
    )


def page_times(text):
    """Time the PLAIN/dictionary and delta return paths separately."""
    at = text.index("def _decode_numeric_page_impl[")
    end = text.index("def _decode_numeric_page[", at)
    segment = text[at:end]
    out = []
    total = 0
    decoding = False
    for line in segment.splitlines(keepends=True):
        stripped = line.lstrip()
        indent = line[: len(line) - len(stripped)]
        if line.startswith("def "):
            decoding = stripped.startswith(
                ("def _decode_numeric_page_impl[", "def _decode_delta_page[")
            )
        if not decoding:
            out.append(line)
            continue
        if stripped.startswith("var framing = _flat_page_values("):
            out.append(indent + "var levels_start = perf_counter_ns()\n")
            out.append(line)
            out.append(indent + "var levels_ns = perf_counter_ns() - levels_start\n")
            out.append(indent + "var values_start = perf_counter_ns()\n")
            continue
        if stripped.startswith("return "):
            nulls = stripped[len("return ") :].strip()
            if nulls not in ("0", "nulls", "h.num_values - framing[1]"):
                raise ValueError(f"Unknown decode path near {line}")
            out.append(
                indent + 'print("PHASE page", h.num_values, levels_ns, '
                f"perf_counter_ns() - values_start, {nulls}, h.encoding)\n"
            )
            total += 1
        out.append(line)
    if total != 4:
        raise ValueError("Missing page decode return path")
    return text[:at] + "".join(out) + text[end:]


def instrument(source):
    package = source / "src/pyroquet"
    timer = "from std.time import perf_counter_ns\n"
    path = package / "numojo_io.mojo"
    text = page_times(path.read_text())
    text = replace(
        text,
        "from numojo.routines.creation import empty",
        timer + "from numojo.routines.creation import empty",
    )
    text = measure(
        text,
        "            var next = cursor.next(reader)",
        "            if not next:\n                break",
        "header",
    )
    text = measure(
        text,
        "            var bytes = _page_body(",
        "            if header.page_type == PageType.DICTIONARY_PAGE:\n                dictionary",
        "codec",
    )
    text = measure(
        text,
        "                dictionary = _plain_dictionary[",
        "                has_dictionary = True",
        "dictionary",
    )
    text = replace(
        text,
        "    var values = empty[dtype]([rows])",
        """    var alloc_start = perf_counter_ns()
    var values = empty[dtype]([rows])
    var value_ns = perf_counter_ns() - alloc_start
    alloc_start = perf_counter_ns()""",
    )
    text = replace(
        text,
        "    var output = 0\n    var null_count = 0",
        """    print("PHASE allocation", value_ns, perf_counter_ns() - alloc_start)
    var output = 0
    var null_count = 0""",
    )
    path.write_text(text)
    path = package / "numeric_column.mojo"
    text = replace(path.read_text(), "from numojo.core.ndarray", timer + "from numojo.core.ndarray")
    text = measure(
        text,
        "        _check_numeric[Self.dtype]()",
        "        self._values = values^",
        "publication",
    )
    path.write_text(text)
    path = package / "table_io.mojo"
    text = replace(
        path.read_text(),
        "from compact_protocol import CompactLimits",
        timer + "from compact_protocol import CompactLimits",
    )
    text = measure(
        text, "    var source = FileSource(path)", "    var names = List[String]()", "metadata"
    )
    path.write_text(text)
    # Waiting happens inside the header and codec phases, which include it.
    path = package / "io/read_ahead.mojo"
    text = replace(path.read_text(), "from std.atomic", timer + "from std.atomic")
    text = replace(
        text,
        """        guard case .some(var done) = self._queue.wait() else:
            raise Error("A requested window is missing")
""",
        """        var read_start = perf_counter_ns()
        var waited = self._queue.wait()
        print("PHASE read", perf_counter_ns() - read_start)
        guard case .some(var done) = waited^ else:
            raise Error("A requested window is missing")
""",
    )
    path.write_text(text)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--build", type=Path, default=Path("build/large-files"))
    folder = cli.parse_args().build.resolve()
    identity = json.loads((folder / "identity.json").read_text())
    if identity["returncode"] or source_hashes(folder / "source") != identity["sha256"]:
        raise SystemExit("Require the original successful build snapshot")
    tree = folder / "instrumented"
    shutil.copytree(folder / "source", tree)
    instrument(tree)
    build_loader(folder, tree, profile=True)
