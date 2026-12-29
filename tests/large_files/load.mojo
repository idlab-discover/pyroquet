"""Full materialization timer and untimed compact binary validation export."""
from std.sys import argv
from std.time import perf_counter_ns
from std.memory import bitcast
from pyroquet.io import PreadReader, WindowReader
from pyroquet.table_io import load_table


def run[Reader: WindowReader](var base: Int) raises:
    """Load as the arguments from index `base` say."""
    var args = argv()
    var workers = 1
    if len(args) > base + 1 and args[base] == "--workers":
        workers = Int(args[base + 1])
        base += 2
    if len(args) < base + 4 or workers < 1:
        raise Error(
            "Usage: load [--workers N] PATH BUDGET REPEATS OUTPUT [NAMES ...]"
        )
    var names = List[String]()
    for i in range(base + 4, len(args)):
        names.append(args[i])
    var repetitions = Int(args[base + 2])
    if repetitions < 0:
        raise Error("Negative repetitions")
    for iteration in range(repetitions + 1):
        var start = perf_counter_ns()
        var table = load_table[Reader](
            args[base],
            names.copy(),
            Int(args[base + 1]),
            workers=workers,
        )
        var elapsed = perf_counter_ns() - start
        print(
            "WARMUP" if iteration == 0 else "TIME",
            elapsed,
            table.num_rows(),
            table.num_columns(),
        )
        if args[base + 3] != "-":
            var schema = table.schema()
            comptime types = [
                DType.int8,
                DType.uint8,
                DType.int16,
                DType.uint16,
                DType.int32,
                DType.uint32,
                DType.int64,
                DType.uint64,
                DType.float32,
                DType.float64,
            ]
            for c in range(table.num_columns()):
                print("NAME " + table.column(c).name())
                print(
                    "COLUMN",
                    c,
                    table.column(c).dtype(),
                    schema.node(c + 1).nullable(),
                    table.column(c).null_count(),
                    table.column(c).size(),
                )
                comptime for t in range(len(types)):
                    comptime dtype = types[t]
                    if table.column(c).dtype() == dtype:
                        ref col = table.column(c).numeric[dtype]()
                        var file = open(
                            args[base + 3] + "/" + String(c) + ".bin", "w"
                        )
                        var bytes = List[UInt8](capacity=589824)
                        for i in range(col.size()):
                            var value = col.value(i)
                            var bits = UInt64(0)
                            if value:
                                comptime if dtype == DType.float32:
                                    bits = UInt64(
                                        bitcast[DType.uint32](value.value())
                                    )
                                elif dtype == DType.float64:
                                    bits = bitcast[DType.uint64](value.value())
                                elif dtype.is_signed():
                                    bits = UInt64(Int64(value.value()))
                                else:
                                    bits = UInt64(value.value())
                            bytes.append(UInt8(Bool(value)))
                            comptime for j in range(8):
                                bytes.append(UInt8(bits >> UInt64(j * 8)))
                            if len(bytes) >= 589824:
                                file.write_bytes(bytes)
                                bytes.clear()
                        file.write_bytes(bytes)


def main() raises:
    run[PreadReader](1)
