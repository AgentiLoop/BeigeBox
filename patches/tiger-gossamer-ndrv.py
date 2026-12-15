#!/usr/bin/env python3
"""Make Tiger's ATIUtils NDRV callbacks safe on a Beige G3 (Gossamer) disposable clone.

Usage: python3 tiger-gossamer-ndrv.py /Volumes/CLONE
Never use on original media.

Tiger 10.4's IONDRVSupport exports three ATIUtils functions to the ATI NDRV that
dereference physical Gossamer/Heathrow addresses as kernel virtual addresses:
ATISetMBRES (0xF3000038), ATISetMonitorTermination (0xF3000034) and ATIIsAllInOne
(0xFF000004, then 0xF3000032/33). Tiger maps none of them, so the NDRV's open path
takes a kernel DSI and panics ("copyin/out has no recovery point"). XPostFacto's
GossamerNDRVSupport replaces the same three functions; this patch is the minimal
desktop-G3 equivalent: ATIIsAllInOne returns false and the two Heathrow writes are
skipped (XPostFacto performs them through Heathrow's safe-write platform functions).

Only the IONDRVSupport executable is changed (it is not in Extensions.mkext). The
original is backed up and the file and kext-folder timestamps are preserved.
"""
import os
from pathlib import Path
import shutil
import sys

TEXT_FILE_OFFSET = 896  # __TEXT,__text offset in Tiger 10.4 IONDRVSupport 1.4
BLR = bytes.fromhex("4e800020")
LI_R3_0 = bytes.fromhex("38600000")
# (text address, original bytes, replacement bytes)
EDITS = [
    (0xD6D0, bytes.fromhex("7c631b79"), BLR),                    # _ATISetMBRES
    (0xD70C, bytes.fromhex("3c40f300"), BLR),                    # _ATISetMonitorTermination
    (0xD744, bytes.fromhex("3c40ff0060420004"), LI_R3_0 + BLR),  # _ATIIsAllInOne
]


def patch(root):
    kext = Path(root) / "System/Library/Extensions/IONDRVSupport.kext"
    path = kext / "IONDRVSupport"
    backup = kext / "IONDRVSupport.beigebox-original"
    if backup.exists():
        raise FileExistsError(backup)
    data = bytearray(path.read_bytes())
    if b"_ATIIsAllInOne" not in data:
        raise ValueError(f"{path}: not an IONDRVSupport with ATIUtils exports")
    for address, old, new in EDITS:
        offset = TEXT_FILE_OFFSET + address
        if data[offset:offset + len(old)] != old:
            raise ValueError(f"{path}: unexpected bytes at text 0x{address:X}")
        data[offset:offset + len(new)] = new
    stat, folder = path.stat(), kext.stat()
    shutil.copy2(path, backup)
    path.write_bytes(bytes(data))
    os.utime(path, ns=(stat.st_atime_ns, stat.st_mtime_ns))
    os.utime(kext, ns=(folder.st_atime_ns, folder.st_mtime_ns))
    if path.read_bytes() != bytes(data):
        raise IOError(f"{path}: readback failed")
    print(f"Patched {path}; original saved as {backup}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    patch(sys.argv[1])
