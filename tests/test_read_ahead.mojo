"""The built-in reader, which needs no package besides Pyroquet's own."""

from std.testing import TestSuite, assert_equal, assert_true
from pyroquet.io.read_ahead import ChunkReader, ReadPlan
from pyroquet.io.source import FileRange, FileSource, PreadReader
from read_checks import add_checks, write_pattern
from temp_directory import TestDirectory


def test_windows_are_shared_between_readers() raises:
    for readers in range(1, 200):
        var bytes = PreadReader.window_bytes(readers)
        assert_true(bytes >= 128 * 1024)
        assert_true(
            readers * bytes <= 1024 * 1024 + max(0, readers - 8) * 128 * 1024
        )


def test_small_chunks_get_small_buffers() raises:
    with TestDirectory() as directory:
        var path = directory + "/bytes"
        write_pattern(path, 1000)
        var plan = ReadPlan([[FileRange(0, 300)], [FileRange(300, 700)]])
        var reader = ChunkReader[PreadReader](
            FileSource(path).share(), Pointer(to=plan)
        )
        for expected in [0, 300]:
            _ = reader.next_column()
            reader.next_chunk()
            assert_equal(len(reader.take(expected, 300)), 300)
            assert_equal(reader._reader._bytes.capacity(), 700)


def main() raises:
    var suite = TestSuite.discover_tests[__functions_in_module()]()
    add_checks[PreadReader](suite)
    suite^.run()
