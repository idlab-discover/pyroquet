"""Run a command with io_uring_setup blocked, as many containers do.

A seccomp filter makes the call fail with EPERM in the command and its children.
Usage: python integrations/flywheel/tests/without_io_uring.py COMMAND [ARGUMENT ...]
"""

import ctypes
import os
import platform
import struct
import sys

IO_URING_SETUP = 425
EPERM = 1
PR_SET_NO_NEW_PRIVS = 38
PR_SET_SECCOMP = 22
SECCOMP_MODE_FILTER = 2
SECCOMP_RET_ALLOW = 0x7FFF0000
SECCOMP_RET_ERRNO = 0x00050000


class Program(ctypes.Structure):
    _fields_ = [("length", ctypes.c_ushort), ("filter", ctypes.c_char_p)]


def block():
    if platform.system() != "Linux" or platform.machine() not in ("x86_64", "aarch64"):
        raise SystemExit("This needs Linux on x86-64 or AArch64")
    # The call has the same number on both. Load it, compare, and return.
    code = b"".join(
        struct.pack("HBBI", *instruction)
        for instruction in (
            (0x20, 0, 0, 0),
            (0x15, 0, 1, IO_URING_SETUP),
            (0x06, 0, 0, SECCOMP_RET_ERRNO | EPERM),
            (0x06, 0, 0, SECCOMP_RET_ALLOW),
        )
    )
    program = Program(len(code) // 8, code)
    libc = ctypes.CDLL(None, use_errno=True)
    libc.prctl.argtypes = [ctypes.c_int] + [ctypes.c_ulong] * 4
    address = ctypes.addressof(program)
    if libc.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) or libc.prctl(
        PR_SET_SECCOMP, SECCOMP_MODE_FILTER, address, 0, 0
    ):
        raise OSError(ctypes.get_errno(), "Could not install the seccomp filter")
    libc.syscall.restype = ctypes.c_long
    if libc.syscall(IO_URING_SETUP, 1, None) != -1 or ctypes.get_errno() != EPERM:
        raise SystemExit("io_uring_setup is not blocked")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    block()
    os.execvp(sys.argv[1], sys.argv[1:])
