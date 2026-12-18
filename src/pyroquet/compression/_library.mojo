"""Load each Linux codec with its own implementation of internal calls."""

from std.ffi import OwnedDLHandle, RTLD
from std.sys import CompilationTarget


def open_codec(name: String) raises -> OwnedDLHandle:
    # MAX 26.8's libLLVMSupport exports its own zlib and ZSTD symbols.
    # An unversioned call such as deflateInit2_ -> deflateReset can otherwise
    # pass a private state allocation between incompatible implementations.
    # Use glibc's RTLD_DEEPBIND and keep the codec out of the global scope.
    comptime DEEPBIND = 0x8 if CompilationTarget.is_linux() else 0
    return OwnedDLHandle(name, flags=RTLD.NOW | RTLD.LOCAL | DEEPBIND)
