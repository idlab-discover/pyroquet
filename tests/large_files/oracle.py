"""Equivalent full materialization; validation is a separate command/process."""

import gc
import json
import sys
import time

import duckdb
import pyarrow as pa
import pyarrow.parquet as pq

c = json.load(open("benchmarks/large-files/manifest.json"))["cases"][int(sys.argv[2])]
engine = sys.argv[1]
names = c["selected_names"]
path = c["path"]
workers = int(sys.argv[3]) if len(sys.argv) > 3 else 1
pa.set_cpu_count(workers)
pa.set_io_thread_count(1)
for i in range(2):
    start = time.perf_counter_ns()
    if engine == "arrow":
        with pq.ParquetFile(path, pre_buffer=False) as f:
            table = f.read(columns=names, use_threads=workers > 1)
    else:
        con = duckdb.connect()
        con.execute("SET threads=" + str(workers))
        con.execute("SET preserve_insertion_order=true")
        table = con.execute(
            "SELECT "
            + ",".join('"' + n.replace('"', '""') + '"' for n in names)
            + " FROM read_parquet(?)",
            [path],
        ).to_arrow_table()
        con.close()
    elapsed = time.perf_counter_ns() - start
    print("WARMUP" if i == 0 else "TIME", elapsed, table.num_rows, table.num_columns, flush=True)
    del table
    gc.collect()
