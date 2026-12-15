#!/usr/bin/env python3
"""Disable one Tiger Rage Pro PCI accelerator match on a mounted disposable clone.

Usage: python3 tiger-disable-ragepro.py /Volumes/CLONE
Never use on original media. Keeps backups and preserves modification timestamps
so unrelated cached framebuffer personalities remain available.
"""
import gzip
import os
from pathlib import Path
import shutil
import sys


def disable(root):
    library = Path(root) / "System/Library"
    paths = [library / "Extensions/ATIRagePro.kext/Contents/Info.plist",
             library / "Extensions.kextcache"]
    old, new = b"0x47501002", b"0xffffffff"
    changes = []
    for path in paths:
        original = path.read_bytes()
        cached = path.name == "Extensions.kextcache"
        data = gzip.decompress(original) if cached else original
        if data.count(old) != 1:
            raise ValueError(f"{path}: expected exactly one original PCI match")
        position = data.index(old)
        if b"ATIRagePro" not in data[max(0, position - 1200):position]:
            raise ValueError(f"{path}: match is not in the Rage Pro personality")
        backup = path.with_name(path.name + ".beigebox-original")
        if backup.exists():
            raise FileExistsError(backup)
        replacement = data.replace(old, new)
        encoded = gzip.compress(replacement, mtime=0) if cached else replacement
        changes.append((path, backup, encoded, path.stat()))
    for path, backup, encoded, stat in changes:
        shutil.copy2(path, backup)
        path.write_bytes(encoded)
        os.utime(path, ns=(stat.st_atime_ns, stat.st_mtime_ns))
        if path.read_bytes() != encoded:
            raise IOError(f"{path}: readback failed")
        print(f"Patched {path}; original saved as {backup}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    disable(sys.argv[1])
