"""Pyroquet's reader checks with io_uring, and its absence with it blocked."""

from std.os import getenv
from std.testing import TestSuite, assert_raises
from pyroquet.io import WindowReader
from pyroquet.table_io import load_table
from pyroquet_flywheel import DirectReader, IoUringReader
from read_checks import add_checks, save_pattern_table
from temp_directory import TestDirectory


def _check_blocked[Reader: WindowReader]() raises:
    with TestDirectory() as directory:
        var path = directory + "/table.parquet"
        save_pattern_table(path, 1000, 2, 1000)
        for workers in [1, 2]:
            with assert_raises(contains="io_uring is unavailable"):
                _ = load_table[Reader](path, workers=workers)
        # The built-in reader still works.
        _ = load_table(path)


def main() raises:
    var suite = TestSuite()
    if getenv("PYROQUET_EXPECT_BLOCKED"):
        suite.test[_check_blocked[IoUringReader]]()
        suite.test[_check_blocked[DirectReader]]()
    else:
        add_checks[IoUringReader](suite)
        add_checks[DirectReader](suite)
    suite^.run()
