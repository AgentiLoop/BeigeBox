#!/usr/bin/env python3
"""Give a truncated Mac OS 8.5 CD image a readable Desktop Database.

usage: empty_desktop_db.py SOURCE.iso DONOR-HD.img OUTPUT.iso

The Mac OS 8.5 CD image this project was tested with ends 704,512 bytes early: the last
files on its HFS volume, "Desktop DF" and "Desktop DB", lie past the end of the file. Every
read of them fails with a drive error, and the Mac OS installer then crashes near the end of
an installation (it skips reading Finder comments from the source disc, and later uses the
uninitialised comment handles).

The original contents cannot be recovered. This writes a copy of the image padded to its
partition size, with "Desktop DB" replaced by an EMPTY B-tree (the header node of a Desktop DB
that Mac OS itself created on DONOR-HD.img, with its counts and node map reset) and "Desktop DF"
zero-filled. The Finder therefore finds no icons or comments for the disc. Nothing else changes.
"""
import os, struct, subprocess, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from hfs import HFS

def hfs_partition(path):
    with open(path, 'rb') as f:
        k = 1
        while True:
            f.seek(512 * k); e = f.read(512)
            if e[:2] != b'PM': raise SystemExit(path + ': no Apple_HFS partition')
            if e[48:57] == b'Apple_HFS': return struct.unpack('>II', e[8:16])
            k += 1

src, donor_path, dst = sys.argv[1:4]
start, count = hfs_partition(src)
cd = HFS(src, start)
db, df = cd.find(b'Desktop DB')[0], cd.find(b'Desktop DF')[0]
assert db['dext'][2:] == (0, 0, 0, 0) and db['dlen'] % 512 == 0, 'unexpected Desktop DB layout'
donor = HFS(donor_path, hfs_partition(donor_path)[0])
node = bytearray(donor.data(donor.find(b'Desktop DB')[0])[:512])
assert node[8] == 1 and struct.unpack('>4H', node[504:512]) == (0x1F8, 0xF8, 0x78, 0x0E), 'unexpected donor header node'
nodes = db['dlen'] // 512
node[14:32] = struct.pack('>HIIII', 0, 0, 0, 0, 0)   # depth, root, leaf records, first and last leaf
node[36:44] = struct.pack('>II', nodes, nodes - 1)   # total and free nodes
node[248:504] = b'\x80' + bytes(255)                 # node map: only the header node is used
subprocess.check_call(['cp', '-c', src, dst])
end = (start + count) * 512
end += -end % 2048
with open(dst, 'r+b') as g:
    size = os.path.getsize(dst)
    g.seek(size); g.write(bytes(max(0, end - size)))
    for x in (db, df):
        g.seek(cd.base + x['dext'][0] * cd.absz); g.write(bytes(x['dext'][1] * cd.absz))
    g.seek(cd.base + db['dext'][0] * cd.absz); g.write(node)
print(dst, os.path.getsize(dst), 'bytes')
