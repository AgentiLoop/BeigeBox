#!/usr/bin/env python3
"""Look at and compare BeigeBox screenshots without a GUI.

    inspect.py map   SHOT.png [rows cols]        ASCII luminance map + commonest colours
    inspect.py crop  SHOT.png X Y W H OUT.png [scale]   crop (and upscale, for OCR)
    inspect.py diff  A.png B.png [X0 Y0 X1 Y1]   differing pixels, clustered in 32x32 blocks
    inspect.py row   SHOT.png Y [X0 X1]          colour run-lengths along one row

Guest coordinates: y = 0 is the TOP of the guest screen, where the Mac OS menu bar is.

`sips -s format bmp` writes a BMP whose height field is NEGATIVE, which means its rows are
stored top-down, the opposite of the usual bottom-up BMP. Reading it the wrong way up turns
the Control Strip at the bottom of the screen into what looks like a quarter-width menu bar
at the top, so everything here goes through `pixel()`.
"""
import subprocess, struct, sys, collections

def load(path, tag="0"):
    bmp = "/tmp/_inspect%s.bmp" % tag
    subprocess.run(["sips", "-s", "format", "bmp", path, "--out", bmp], capture_output=True)
    d = open(bmp, "rb").read()
    start = struct.unpack("<I", d[10:14])[0]
    width, height = struct.unpack("<ii", d[18:26])
    bits = struct.unpack("<H", d[28:30])[0]
    rows, stride, step = abs(height), (width * bits // 8 + 3) // 4 * 4, bits // 8
    topDown = height < 0
    def pixel(x, y):
        line = y if topDown else rows - 1 - y
        i = start + line * stride + x * step
        return (d[i + 2], d[i + 1], d[i])
    return width, rows, pixel

SHADES = " .:-=+*#%@"
def shade(c):
    return SHADES[min(9, (c[0] * 299 + c[1] * 587 + c[2] * 114) // 1000 // 26)]

def asciiMap(path, rows=30, cols=80):
    w, h, pixel = load(path)
    print("%s %dx%d" % (path, w, h))
    seen = collections.Counter(pixel(x, y) for y in range(0, h, 13) for x in range(0, w, 11))
    print(" commonest colours:", seen.most_common(5))
    for y in range(0, h, max(1, h // rows)):
        print("".join(shade(pixel(x, y)) for x in range(0, w, max(1, w // cols))))

def crop(path, x0, y0, cw, chh, out, scale=1):
    _, _, pixel = load(path)
    stride = (cw * 3 + 3) // 4 * 4
    body = bytearray()
    for y in range(chh - 1, -1, -1):          # bottom-up output rows
        line = bytearray()
        for x in range(cw):
            r, g, b = pixel(x0 + x, y0 + y)
            line += bytes((b, g, r))
        body += line + b"\0" * (stride - len(line))
    header = b"BM" + struct.pack("<IHHI", 54 + len(body), 0, 0, 54) \
        + struct.pack("<IiiHHIIiiII", 40, cw, chh, 1, 24, 0, len(body), 2835, 2835, 0, 0)
    open("/tmp/_inspectcrop.bmp", "wb").write(header + bytes(body))
    subprocess.run(["sips", "-s", "format", "png", "-z", str(chh * scale), str(cw * scale),
                    "/tmp/_inspectcrop.bmp", "--out", out], capture_output=True)
    print("wrote %s (%dx%d, scaled %dx)" % (out, cw, chh, scale))

def diff(a, b, box=None):
    w, h, pa = load(a, "a")
    _, _, pb = load(b, "b")
    x0, y0, x1, y1 = box or (0, 0, w, h)
    points = [(x, y) for y in range(y0, y1) for x in range(x0, x1) if pa(x, y) != pb(x, y)]
    print("%s vs %s in x %d..%d y %d..%d: %d differing pixels" % (a, b, x0, x1, y0, y1, len(points)))
    if not points:
        return
    blocks = collections.Counter((x // 32 * 32, y // 32 * 32) for x, y in points)
    for (bx, by), n in sorted(blocks.items(), key=lambda kv: -kv[1])[:12]:
        print("  block x=%4d y=%4d: %d" % (bx, by, n))
    for x, y in points[:6]:
        print("  (%4d,%4d) %s -> %s" % (x, y, pa(x, y), pb(x, y)))

def row(path, y, x0=0, x1=None):
    w, _, pixel = load(path)
    x1 = x1 or w
    previous = None
    for x in range(x0, x1):
        c = pixel(x, y)
        if c != previous:
            print("  x=%4d %s" % (x, c))
            previous = c

if __name__ == "__main__":
    what = sys.argv[1]
    if what == "map":
        asciiMap(sys.argv[2], *(int(v) for v in sys.argv[3:5]))
    elif what == "crop":
        crop(sys.argv[2], *(int(v) for v in sys.argv[3:7]), sys.argv[7],
             int(sys.argv[8]) if len(sys.argv) > 8 else 1)
    elif what == "diff":
        diff(sys.argv[2], sys.argv[3],
             tuple(int(v) for v in sys.argv[4:8]) if len(sys.argv) > 7 else None)
    elif what == "row":
        row(sys.argv[2], int(sys.argv[3]), *(int(v) for v in sys.argv[4:6]))
    else:
        print(__doc__)
