import os
import runpy
import struct
import sys

_real = os.fchmod


def _qnap_fchmod(fd, mode):
    _real(fd, mode)
    try:
        b = bytearray(os.getxattr(fd, "system.posix_acl_access"))
    except OSError:
        return
    for off in range(4, len(b), 8):
        tag, perm, xid = struct.unpack_from("<HHI", b, off)
        if tag == 0x04:
            struct.pack_into("<HHI", b, off, tag, (mode >> 3) & 7, xid)
    os.setxattr(fd, "system.posix_acl_access", bytes(b))


_real_chown = os.fchown


def _checked_fchown(fd, uid, gid):
    try:
        b = os.getxattr(fd, "system.posix_acl_access")
    except OSError:
        raise PermissionError("ACL 還沒設好就交出擁有權")
    for off in range(4, len(b), 8):
        tag, perm, xid = struct.unpack_from("<HHI", b, off)
        if tag == 0x04 and perm != 0:
            raise PermissionError("交出擁有權時 group:: 不是 ---")
    _real_chown(fd, uid, gid)


os.fchmod = _qnap_fchmod
os.fchown = _checked_fchown
script = sys.argv[1]
sys.argv = sys.argv[1:]
runpy.run_path(script, run_name="__main__")
