"""The loader of tests/large_files with a reader of this package.

Usage: load (--io-uring | --direct) [--workers N] PATH BUDGET REPEATS OUTPUT
[NAMES ...]
"""

from std.sys import argv
from load import run
from pyroquet_flywheel import DirectReader, IoUringReader


def main() raises:
    var args = argv()
    if len(args) > 1 and args[1] == "--io-uring":
        run[IoUringReader](2)
    elif len(args) > 1 and args[1] == "--direct":
        run[DirectReader](2)
    else:
        raise Error("Choose --io-uring or --direct")
