import Metal

/// RV100 triangle rasterization on the host GPU, writing straight into the card's VRAM
/// (a shared no-copy buffer). It evaluates the same edge functions, top-left rule,
/// barycentric colour, alpha test, blend and plane mask as the CPU path in
/// ATIRadeon7000+3D.swift, in the same IEEE single-precision order with contraction
/// off, so results are byte-identical (RadeonMetal3DTests). Each covered pixel is written
/// once per triangle, so pixels run in parallel. Commands are synchronous: the emulation
/// thread owns VRAM until the GPU finishes.
///
/// Scope today: triangles into a 32-bit target (untiled or macro-tiled, any COLORENDIAN)
/// with up to three texture units whose texels lie wholly in VRAM, every TXFORMAT the CPU
/// path decodes, wrap/mirror/clamp/border, point and bilinear filtering, perspective
/// division and the R100 combiner. AGP/GART textures and other targets stay on the CPU.
final class MetalRadeon3D {
    struct Edges {
        var ax: Float = 0, ay: Float = 0, bx: Float = 0, by: Float = 0, cx: Float = 0, cy: Float = 0
        var center: Float = 0, sign: Float = 0, inverse: Float = 0
        var dAx: Float = 0, dAy: Float = 0, dBx: Float = 0, dBy: Float = 0, dCx: Float = 0, dCy: Float = 0
        var ref: Float = 0
        var ca = SIMD4<Float>(), cb = SIMD4<Float>(), cc = SIMD4<Float>()
    }
    struct Setup {
        var minX: Int32 = 0, minY: Int32 = 0, width: Int32 = 0, height: Int32 = 0
        var pitch: Int32 = 0, tiled: Int32 = 0, endian: Int32 = 0, blend: Int32 = 0
        var blendCntl: UInt32 = 0, mask: UInt32 = 0
        var alphaTest: Int32 = 0, alphaOp: Int32 = 0, ownA: Int32 = 0, ownB: Int32 = 0, ownC: Int32 = 0, pad: Int32 = 0
        var base: Int64 = 0, vramSize: Int64 = 0
    }
    /// One texture unit; `offset` is the texture base relative to VRAM start.
    struct Tex {
        var offset: Int64 = 0
        var width: Int32 = 1, height: Int32 = 1, pitch: Int32 = 0, format: Int32 = 0, bytes: Int32 = 4
        var tiled: Int32 = 0, endian: Int32 = 0, formatEndian: Int32 = 0, clampS: Int32 = 0, clampT: Int32 = 0
        var linear: Int32 = 0, nonParametric: Int32 = 0, perspective: Int32 = 0, alphaInMap: Int32 = 0
        var border: UInt32 = 0, pad: Int32 = 0
    }
    struct Stage {
        var factor = SIMD4<Float>()
        var cb: UInt32 = 0, ab: UInt32 = 0, pad0: UInt32 = 0, pad1: UInt32 = 0
    }
    /// Per-vertex texture coordinates (s, t, q, unused) and stage setup, indexed by unit.
    struct Texturing {
        var ta = (SIMD4<Float>(), SIMD4<Float>(), SIMD4<Float>())
        var tb = (SIMD4<Float>(), SIMD4<Float>(), SIMD4<Float>())
        var tc = (SIMD4<Float>(), SIMD4<Float>(), SIMD4<Float>())
        var stages = (Stage(), Stage(), Stage())
        var tex = (Tex(), Tex(), Tex())
        var enabled: Int32 = 0, stageCount: Int32 = 0, pad0: Int32 = 0, pad1: Int32 = 0
    }

    private let memory: MTLBuffer
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private(set) var triangles = 0
    private(set) var texturedTriangles = 0
    private let sourcePipeline: MTLComputePipelineState
    private let rectanglePipeline: MTLComputePipelineState
    private let systemSourcePipeline: MTLComputePipelineState
    /// Source snapshot for 2D copies (one UInt32 per pixel), so overlapping copies read
    /// every source pixel before any destination pixel is written, as the CPU path does.
    private let scratch: MTLBuffer
    static let scratchPixels = 4 << 20
    /// 2D engine rectangles run on the GPU.
    private(set) var rectangles = 0
    /// 2D rectangle in pixels; `col0`/`row0` offset the clipped range from DST_X/Y.
    struct Rect2D {
        var dst: Int64 = 0, src: Int64 = 0, vramSize: Int64 = 0
        var pitch: Int32 = 0, srcPitch: Int32 = 0, bpp: Int32 = 4, tiled: Int32 = 0, srcTiled: Int32 = 0, srcEndian: Int32 = 0
        var x0: Int32 = 0, y0: Int32 = 0, sx: Int32 = 0, sy: Int32 = 0
        var col0: Int32 = 0, row0: Int32 = 0, cols: Int32 = 0, rows: Int32 = 0
        var rop: UInt32 = 0, mask: UInt32 = 0, needsS: UInt32 = 0, needsP: UInt32 = 0, needsD: UInt32 = 0
        var brushType: UInt32 = 0, fg: UInt32 = 0, bg: UInt32 = 0, pat0: UInt32 = 0, pat1: UInt32 = 0
    }

    static let source = """
    #include <metal_stdlib>
    using namespace metal;
    #pragma METAL fp contract(off)

    struct Edges {
        float ax, ay, bx, by, cx, cy, center, sign, inverse, dAx, dAy, dBx, dBy, dCx, dCy, ref;
        float4 ca, cb, cc;
    };
    struct Setup {
        int minX, minY, width, height, pitch, tiled, endian, blend;
        uint blendCntl, mask;
        int alphaTest, alphaOp, ownA, ownB, ownC, pad;
        long base, vramSize;
    };

    static float4 unpackARGB(uint p) {
        float4 c = float4(float((p >> 16) & 255), float((p >> 8) & 255), float(p & 255), float(p >> 24));
        return float4(precise::divide(c.x, 255.0f), precise::divide(c.y, 255.0f), precise::divide(c.z, 255.0f), precise::divide(c.w, 255.0f));
    }

    static float4 factor(uint code, float4 src, float4 dst) {
        switch (code) {
        case 32: return float4(0);
        case 33: return float4(1);
        case 34: return src;
        case 35: return float4(1) - src;
        case 36: return dst;
        case 37: return float4(1) - dst;
        case 38: return float4(src.w);
        case 39: return float4(1 - src.w);
        case 40: return float4(dst.w);
        case 41: return float4(1 - dst.w);
        default: { float s = min(src.w, 1 - dst.w); return float4(s, s, s, 1); }   // 42
        }
    }

    static bool passes(float a, float ref, int op) {
        switch (op) {
        case 0: return false;
        case 1: return a < ref;
        case 2: return a <= ref;
        case 3: return a == ref;
        case 4: return a >= ref;
        case 5: return a > ref;
        case 6: return a != ref;
        default: return true;
        }
    }

    static long macroTiled(long linear, long pitch) {
        if (pitch % 256 != 0) return linear;
        long y = linear / pitch, x = linear % pitch;
        return (y / 8) * pitch * 8 + (x / 256) * 2048 + (y % 8) * 256 + x % 256;
    }

    static uint q8(float v) { return uint(round(v * 255.0f)); }

    struct Tex {
        long offset;
        int width, height, pitch, format, bytes, tiled, endian, formatEndian, clampS, clampT;
        int linear, nonParametric, perspective, alphaInMap;
        uint border;
        int pad;
    };
    struct Stage { float4 factor; uint cb, ab, pad0, pad1; };
    struct Texturing {
        float4 ta[3], tb[3], tc[3];
        Stage stages[3];
        Tex tex[3];
        int enabled, stageCount, pad0, pad1;
    };

    static float unit(uint v, uint bits) { return precise::divide(float(v), float((1u << bits) - 1)); }

    static bool wrapCoord(int c, int size, int mode, thread int &out) {
        if (c >= 0 && c < size) { out = c; return true; }
        switch (mode) {
        case 0: { int r = c % size; out = r < 0 ? r + size : r; return true; }
        case 1: { int period = 2 * size, r = c % period; int p = r < 0 ? r + period : r;
                  out = p < size ? p : 2 * size - 1 - p; return true; }
        case 4: case 5: return false;
        default: out = min(max(c, 0), size - 1); return true;
        }
    }

    static float4 texel(device const uchar *v, constant Tex &t, int x, int y) {
        int tx, ty;
        if (!wrapCoord(x, t.width, t.clampS, tx) || !wrapCoord(y, t.height, t.clampT, ty)) return unpackARGB(t.border);
        long linear = long(ty) * t.pitch + long(tx) * t.bytes;
        if (t.tiled != 0) linear = macroTiled(linear & ~3L, t.pitch) | (linear & 3);
        long word = t.offset + (linear & ~3L);
        uint raw = 0;
        for (int k = 0; k < t.bytes; ++k) raw |= uint(v[word + (((linear + k) & 3) ^ t.formatEndian)]) << (8 * k);
        if (t.endian == 1) raw = t.bytes == 4 ? (raw >> 24 | (raw >> 8 & 0xFF00) | (raw << 8 & 0xFF0000) | raw << 24)
                               : t.bytes == 2 ? ((raw & 255) << 8 | (raw >> 8 & 255)) : raw;
        else if (t.endian >= 2 && t.bytes == 4) raw = raw << 16 | raw >> 16;
        float4 c;
        switch (t.format) {
        case 0: case 8: { float i = unit(raw & 255, 8); c = float4(i, i, i, t.format == 8 ? 1 : i); break; }
        case 1: { float i = unit(raw & 255, 8); c = float4(i, i, i, unit(raw >> 8 & 255, 8)); break; }
        case 2: c = float4(unit(raw >> 5 & 7, 3), unit(raw >> 2 & 7, 3), unit(raw & 3, 2), 1); break;
        case 3: c = float4(unit(raw >> 10 & 31, 5), unit(raw >> 5 & 31, 5), unit(raw & 31, 5), (raw & 0x8000) != 0 ? 1 : 0); break;
        case 4: c = float4(unit(raw >> 11 & 31, 5), unit(raw >> 5 & 63, 6), unit(raw & 31, 5), 1); break;
        case 5: c = float4(unit(raw >> 8 & 15, 4), unit(raw >> 4 & 15, 4), unit(raw & 15, 4), unit(raw >> 12 & 15, 4)); break;
        case 7: c = float4(unit(raw >> 24 & 255, 8), unit(raw >> 16 & 255, 8), unit(raw >> 8 & 255, 8), unit(raw & 255, 8)); break;
        default: c = unpackARGB(raw);
        }
        if (t.alphaInMap == 0 && t.format != 0) c.w = 1;
        return c;
    }

    static float4 sample(device const uchar *v, constant Tex &t, float4 c) {
        float s = c.x, u = c.y;
        if (t.perspective != 0 && c.z != 0) { s = precise::divide(s, c.z); u = precise::divide(u, c.z); }
        if (t.nonParametric == 0) { s *= float(t.width); u *= float(t.height); }
        if (t.linear != 0) {
            float fx = s - 0.5f, fy = u - 0.5f;
            int x0 = int(floor(fx)), y0 = int(floor(fy));
            float ax = fx - float(x0), ay = fy - float(y0);
            float4 a = texel(v, t, x0, y0), b = texel(v, t, x0 + 1, y0);
            float4 cc = texel(v, t, x0, y0 + 1), d = texel(v, t, x0 + 1, y0 + 1);
            return (a * (1 - ax) + b * ax) * (1 - ay) + (cc * (1 - ax) + d * ax) * ay;
        }
        return texel(v, t, int(floor(s)), int(floor(u)));
    }

    static float3 colorArg(uint sel, float4 cur, float4 dif, float4 fac, thread const float4 *tx) {
        switch (sel) {
        case 2: return cur.xyz;
        case 3: return float3(cur.w);
        case 4: return dif.xyz;
        case 5: return float3(dif.w);
        case 8: return fac.xyz;
        case 9: return float3(fac.w);
        case 10: case 12: case 14: return tx[(sel - 10) / 2].xyz;
        case 11: case 13: case 15: return float3(tx[(sel - 11) / 2].w);
        default: return float3(0);
        }
    }

    static float alphaArg(uint sel, float4 cur, float4 dif, float4 fac, thread const float4 *tx) {
        switch (sel) {
        case 1: return cur.w;
        case 2: return dif.w;
        case 4: return fac.w;
        case 5: case 6: case 7: return tx[sel - 5].w;
        default: return 0;
        }
    }

    template <typename T> static T combineOp(T a, T b, T c, uint word) {
        T r;
        switch (word >> 18 & 7) {
        case 0: r = a * b + c; break;
        case 1: r = a * b - c; break;
        case 2: r = a * b + c - T(0.5f); break;
        default: r = a * c + b * (T(1) - c); break;
        }
        r *= float(1 << (word >> 21 & 3));
        return clamp(r, T(0), T(1));
    }

    template <typename T> static T complement(T v, int bit, uint word) { return (word >> bit & 1) != 0 ? T(1) - v : v; }

    static float4 combine(constant Stage &s, float4 cur, float4 dif, thread const float4 *tx) {
        uint cb = s.cb, ab = s.ab;
        float3 ca = complement(colorArg(cb & 31, cur, dif, s.factor, tx), 15, cb);
        float3 cbb = complement(colorArg(cb >> 5 & 31, cur, dif, s.factor, tx), 16, cb);
        float3 cc = complement(colorArg(cb >> 10 & 31, cur, dif, s.factor, tx), 17, cb);
        float aa = complement(alphaArg(ab & 15, cur, dif, s.factor, tx), 15, ab);
        float abb = complement(alphaArg(ab >> 4 & 15, cur, dif, s.factor, tx), 16, ab);
        float ac = complement(alphaArg(ab >> 8 & 15, cur, dif, s.factor, tx), 17, ab);
        return float4(combineOp(ca, cbb, cc, cb), combineOp(aa, abb, ac, ab));
    }

    kernel void radeonTriangle(device uchar *v [[buffer(0)]], constant Edges &f [[buffer(1)]],
                               constant Setup &u [[buffer(2)]], constant Texturing &tx [[buffer(3)]],
                               uint2 g [[thread_position_in_grid]]) {
        if (int(g.x) >= u.width || int(g.y) >= u.height) return;
        int x = u.minX + int(g.x), y = u.minY + int(g.y);
        float py = float(y) + f.center;
        float rowA = f.dAx * (py - f.by), rowB = f.dBx * (py - f.cy), rowC = f.dCx * (py - f.ay);
        float px = float(x) + f.center;
        float w0 = (rowA - f.dAy * (px - f.bx)) * f.sign;
        float w1 = (rowB - f.dBy * (px - f.cx)) * f.sign;
        float w2 = (rowC - f.dCy * (px - f.ax)) * f.sign;
        if (!(w0 > 0 || (w0 == 0 && u.ownA != 0))) return;
        if (!(w1 > 0 || (w1 == 0 && u.ownB != 0))) return;
        if (!(w2 > 0 || (w2 == 0 && u.ownC != 0))) return;
        float l0 = w0 * f.inverse, l1 = w1 * f.inverse, l2 = 1 - l0 - l1;
        float4 diffuse = f.ca * l0 + f.cb * l1 + f.cc * l2;
        float4 texels[3] = { float4(0, 0, 0, 1), float4(0, 0, 0, 1), float4(0, 0, 0, 1) };
        for (int k = 0; k < 3; ++k)
            if ((tx.enabled >> k & 1) != 0) texels[k] = sample(v, tx.tex[k], tx.ta[k] * l0 + tx.tb[k] * l1 + tx.tc[k] * l2);
        float4 color = diffuse;
        for (int k = 0; k < tx.stageCount; ++k) color = combine(tx.stages[k], color, diffuse, texels);
        if (u.alphaTest != 0 && !passes(color.w, f.ref, u.alphaOp)) return;
        long relative = long(y) * u.pitch + long(x) * 4;
        if (u.tiled != 0) relative = macroTiled(relative & ~3L, u.pitch) | (relative & 3);
        long linear = u.base + relative;
        if (linear < 0 || linear + 4 > u.vramSize) return;
        uint old = 0;
        if (u.blend != 0 || u.mask != 0xFFFFFFFFu)
            for (int k = 0; k < 4; ++k) old |= uint(v[(linear + k) ^ u.endian]) << (8 * k);
        float4 out = color;
        if (u.blend != 0) {
            float4 dst = unpackARGB(old);
            float4 s = color * factor((u.blendCntl >> 16) & 63, color, dst);
            float4 d = dst * factor((u.blendCntl >> 24) & 63, color, dst);
            out = ((u.blendCntl >> 12) & 2) != 0 ? s - d : s + d;
        }
        out = clamp(out, float4(0), float4(1));
        uint value = q8(out.w) << 24 | q8(out.x) << 16 | q8(out.y) << 8 | q8(out.z);
        value = (value & u.mask) | (old & ~u.mask);
        for (int k = 0; k < 4; ++k) v[(linear + k) ^ u.endian] = uchar(value >> (8 * k));
    }
    struct Rect2D {
        long dst, src, vramSize;
        int pitch, srcPitch, bpp, tiled, srcTiled, srcEndian;
        int x0, y0, sx, sy, col0, row0, cols, rows;
        uint rop, mask, needsS, needsP, needsD, brushType, fg, bg, pat0, pat1;
    };
    static long surfaceAddress(long base, long pitch, int tiled, long x, long y, long bpp) {
        long relative = y * pitch + x * bpp;
        return base + (tiled != 0 ? macroTiled(relative, pitch) : relative);
    }
    kernel void radeon2DSource(device const uchar *v [[buffer(0)]], constant Rect2D &r [[buffer(1)]],
                               device uint *scratch [[buffer(2)]], uint2 g [[thread_position_in_grid]]) {
        if (int(g.x) >= r.cols || int(g.y) >= r.rows) return;
        long a = surfaceAddress(r.src, r.srcPitch, r.srcTiled, long(r.sx) + r.col0 + g.x, long(r.sy) + r.row0 + g.y, r.bpp);
        uint value = 0;
        for (int k = 0; k < r.bpp; ++k) {
            long lane = (a + k) ^ long(r.srcEndian);
            if (lane >= 0 && lane < r.vramSize) value |= uint(v[lane]) << (8 * k);
        }
        scratch[g.y * uint(r.cols) + g.x] = value;
    }
    struct Upload { long rowStart; int pitch, bpp, endian, stride, cols, rows; };
    // A pixel of system memory as the 2D engine reads it over the bus: byte k of the pixel
    // is lane ((address & 3) + k) ^ endian of the big-endian word holding it.
    kernel void radeon2DSystemSource(device const uchar *raw [[buffer(0)]], constant Upload &u [[buffer(1)]],
                                     device uint *out [[buffer(2)]], uint2 g [[thread_position_in_grid]]) {
        if (int(g.x) >= u.cols || int(g.y) >= u.rows) return;
        long row = u.rowStart + long(g.y) * u.pitch;
        long a = row + long(g.x) * u.bpp;
        long word = long(g.y) * u.stride + ((a & ~3L) - (row & ~3L));
        uint value = 0;
        for (int k = 0; k < u.bpp; ++k) value |= uint(raw[word + (((a & 3) + k) ^ u.endian)]) << (8 * k);
        out[g.y * uint(u.cols) + g.x] = value;
    }
    static uint rop3(uint rop, uint p, uint s, uint d) {
        uint result = 0;
        for (int i = 0; i < 8; ++i)
            if ((rop >> i & 1) != 0) result |= ((i & 4) != 0 ? p : ~p) & ((i & 2) != 0 ? s : ~s) & ((i & 1) != 0 ? d : ~d);
        return result;
    }
    kernel void radeon2DRectangle(device uchar *v [[buffer(0)]], constant Rect2D &r [[buffer(1)]],
                                  device const uint *scratch [[buffer(2)]], uint2 g [[thread_position_in_grid]]) {
        if (int(g.x) >= r.cols || int(g.y) >= r.rows) return;
        long x = long(r.x0) + r.col0 + g.x, y = long(r.y0) + r.row0 + g.y;
        long a = surfaceAddress(r.dst, r.pitch, r.tiled, x, y, r.bpp);
        if (a < 0 || a + r.bpp > r.vramSize) return;
        uint d = 0;
        if (r.needsD != 0) for (int k = 0; k < r.bpp; ++k) d |= uint(v[a + k]) << (8 * k);
        uint p = 0;
        if (r.needsP != 0) {
            if (r.brushType == 13) p = r.fg;
            else {
                uint row = (((y & 7) >> 2) == 0 ? r.pat0 : r.pat1) >> ((y & 3) * 8);
                p = ((row >> (x & 7)) & 1) != 0 ? r.fg : r.bg;
            }
        }
        uint s = r.needsS != 0 ? scratch[g.y * uint(r.cols) + g.x] : 0;
        uint value = (rop3(r.rop, p, s, d) & r.mask) | (d & ~r.mask);
        for (int k = 0; k < r.bpp; ++k) v[a + k] = uchar(value >> (8 * k));
    }
    """

    init?(pointer: UnsafeMutablePointer<UInt8>, size: Int) {
        let options = MTLCompileOptions()
        if #available(macOS 15.0, *) { options.mathMode = .safe } else { options.fastMathEnabled = false }
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let memory = device.makeBuffer(bytesNoCopy: pointer, length: size, options: .storageModeShared, deallocator: nil),
              let library = try? device.makeLibrary(source: Self.source, options: options),
              let function = library.makeFunction(name: "radeonTriangle"),
              let pipeline = try? device.makeComputePipelineState(function: function),
              let sourceFunction = library.makeFunction(name: "radeon2DSource"),
              let sourcePipeline = try? device.makeComputePipelineState(function: sourceFunction),
              let rectangleFunction = library.makeFunction(name: "radeon2DRectangle"),
              let rectanglePipeline = try? device.makeComputePipelineState(function: rectangleFunction),
              let systemSourceFunction = library.makeFunction(name: "radeon2DSystemSource"),
              let systemSourcePipeline = try? device.makeComputePipelineState(function: systemSourceFunction),
              let scratch = device.makeBuffer(length: Self.scratchPixels * 4, options: .storageModePrivate) else { return nil }
        self.sourcePipeline = sourcePipeline
        self.rectanglePipeline = rectanglePipeline
        self.systemSourcePipeline = systemSourcePipeline
        self.scratch = scratch
        self.memory = memory
        self.queue = queue
        self.pipeline = pipeline
    }

    private var pending: (command: MTLCommandBuffer, encoder: MTLComputeCommandEncoder)?
    /// Command buffers committed (one per flush that had work).
    private(set) var submissions = 0
    var hasPendingWork: Bool { pending != nil }
    /// Encodes one triangle. Dispatches in one serial compute encoder run in order, so a
    /// later triangle sees earlier pixels; VRAM is only valid for the CPU after `flush()`.
    private func encoder() -> MTLComputeCommandEncoder {
        if let pending { return pending.encoder }
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
            preconditionFailure("Metal command allocation failed")
        }
        encoder.setBuffer(memory, offset: 0, index: 0)
        pending = (command, encoder)
        return encoder
    }
    /// Encodes one 2D engine rectangle (already clipped, destination pixels distinct).
    func rectangle(_ rect: Rect2D) {
        let encoder = encoder()
        var r = rect
        let grid = MTLSize(width: Int(rect.cols), height: Int(rect.rows), depth: 1)
        encoder.setBytes(&r, length: MemoryLayout<Rect2D>.stride, index: 1)
        encoder.setBuffer(scratch, offset: 0, index: 2)
        if rect.needsS != 0 {
            encoder.setComputePipelineState(sourcePipeline)
            encoder.dispatchThreads(grid, threadsPerThreadgroup: MTLSize(width: sourcePipeline.threadExecutionWidth, height: 4, depth: 1))
        }
        encoder.setComputePipelineState(rectanglePipeline)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: MTLSize(width: rectanglePipeline.threadExecutionWidth, height: 4, depth: 1))
        rectangles += 1
    }
    /// Encodes a 2D rectangle whose source pixels were gathered by the CPU (system memory
    /// through AGP/GART, which queued GPU work cannot change), clipped range, row-major.
    func rectangle(_ rect: Rect2D, source: [UInt32]) {
        precondition(rect.needsS != 0 && source.count == Int(rect.cols) * Int(rect.rows))
        guard let buffer = memory.device.makeBuffer(bytes: source, length: source.count * 4, options: .storageModeShared) else {
            preconditionFailure("Metal source buffer allocation failed")
        }
        let encoder = encoder()
        var r = rect
        encoder.setBytes(&r, length: MemoryLayout<Rect2D>.stride, index: 1)
        encoder.setBuffer(buffer, offset: 0, index: 2)
        encoder.setComputePipelineState(rectanglePipeline)
        encoder.dispatchThreads(MTLSize(width: Int(rect.cols), height: Int(rect.rows), depth: 1),
                                threadsPerThreadgroup: MTLSize(width: rectanglePipeline.threadExecutionWidth, height: 4, depth: 1))
        rectangles += 1
        uploadedRectangles += 1
    }
    /// Source rows copied from system memory as raw bus bytes; the GPU turns them into
    /// pixels (`radeon2DSystemSource`). `rowStart` is the bus address of the first pixel of
    /// the first row; each row of `raw` starts at that row's address rounded down to a word,
    /// `stride` bytes after the previous one.
    struct Upload {
        var rowStart: Int64 = 0
        var pitch: Int32 = 0, bpp: Int32 = 0, endian: Int32 = 0, stride: Int32 = 0, cols: Int32 = 0, rows: Int32 = 0
    }
    /// Encodes a 2D rectangle whose source is raw system-memory bytes: the byte-lane
    /// swapping and pixel assembly the processor did per pixel run here, one thread a pixel.
    func rectangle(_ rect: Rect2D, raw: [UInt8], upload: Upload) {
        precondition(rect.needsS != 0 && upload.cols == rect.cols && upload.rows == rect.rows)
        let device = memory.device
        guard let input = device.makeBuffer(bytes: raw, length: max(4, raw.count), options: .storageModeShared),
              let pixels = device.makeBuffer(length: max(4, Int(rect.cols) * Int(rect.rows) * 4), options: .storageModePrivate) else {
            preconditionFailure("Metal source buffer allocation failed")
        }
        let encoder = encoder()
        let grid = MTLSize(width: Int(rect.cols), height: Int(rect.rows), depth: 1)
        var u = upload
        encoder.setBuffer(input, offset: 0, index: 0)
        encoder.setBytes(&u, length: MemoryLayout<Upload>.stride, index: 1)
        encoder.setBuffer(pixels, offset: 0, index: 2)
        encoder.setComputePipelineState(systemSourcePipeline)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: MTLSize(width: systemSourcePipeline.threadExecutionWidth, height: 4, depth: 1))
        var r = rect
        encoder.setBuffer(memory, offset: 0, index: 0)
        encoder.setBytes(&r, length: MemoryLayout<Rect2D>.stride, index: 1)
        encoder.setComputePipelineState(rectanglePipeline)
        encoder.dispatchThreads(grid, threadsPerThreadgroup: MTLSize(width: rectanglePipeline.threadExecutionWidth, height: 4, depth: 1))
        rectangles += 1
        uploadedRectangles += 1
    }
    /// 2D rectangles whose source came from system memory.
    private(set) var uploadedRectangles = 0
    func draw(_ edges: Edges, _ setup: Setup, _ texturing: Texturing = Texturing()) {
        let encoder = encoder()
        encoder.setComputePipelineState(pipeline)
        var e = edges, s = setup, t = texturing
        encoder.setBytes(&e, length: MemoryLayout<Edges>.stride, index: 1)
        encoder.setBytes(&s, length: MemoryLayout<Setup>.stride, index: 2)
        encoder.setBytes(&t, length: MemoryLayout<Texturing>.stride, index: 3)
        encoder.dispatchThreads(MTLSize(width: Int(setup.width), height: Int(setup.height), depth: 1),
                                threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 4, depth: 1))
        triangles += 1
        if texturing.enabled != 0 { texturedTriangles += 1 }
    }
    /// Runs every encoded triangle and waits, handing VRAM back to the emulation thread.
    /// Commits the queued work without waiting: the GPU draws while the emulated CPU keeps
    /// running. One queue executes command buffers in order, so later work sees earlier pixels.
    func flush() {
        guard let (command, encoder) = pending else { return }
        pending = nil
        encoder.endEncoding()
        command.commit()
        inFlight = command
        submissions += 1
    }
    /// Commits queued work and waits for everything committed: VRAM is then the CPU's.
    func sync() {
        flush()
        guard let command = inFlight else { return }
        inFlight = nil
        touched = (Int.max, Int.min)
        if command.status != .completed { command.waitUntilCompleted(); waits += 1 }
        precondition(command.status == .completed, "Metal drawing failed: \(String(describing: command.error))")
    }
    /// Copies the VRAM byte ranges [low, high) into `target` at the same offsets, on this
    /// queue: after every triangle and rectangle already queued, so the copy shows the
    /// drawing finished, and without the emulation thread waiting or copying. The ranges are
    /// marked touched, so a CPU write to them waits for the copy (`overlaps`). `completed`
    /// runs on a Metal thread once `target` holds the copy. False if `target` belongs to
    /// another device; nothing is then queued.
    func snapshot(_ ranges: [(low: Int, high: Int)], into target: MTLBuffer,
                  completed: @escaping @Sendable () -> Void) -> Bool {
        guard target.device === memory.device, target.length >= memory.length else { return false }
        flush()
        guard let command = queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() else { return false }
        for range in ranges {
            // Buffer copies on macOS move whole 32-bit words.
            let low = max(0, range.low) & ~3, high = min(memory.length, (range.high + 3) & ~3)
            guard high > low else { continue }
            blit.copy(from: memory, sourceOffset: low, to: target, destinationOffset: low, size: high - low)
            touch(low, high)
        }
        blit.endEncoding()
        command.addCompletedHandler { _ in completed() }
        command.commit()
        inFlight = command
        submissions += 1
        return true
    }
    /// Last committed command buffer (the queue is serial, so it completes last).
    private var inFlight: MTLCommandBuffer?
    /// True while any GPU work is queued or still running on VRAM.
    var busy: Bool { pending != nil || inFlight != nil }
    /// VRAM byte range [low, high) that queued or running work may read or write.
    private var touched = (low: Int.max, high: Int.min)
    func touch(_ low: Int, _ high: Int) { touched = (min(touched.low, low), max(touched.high, high)) }
    /// Whether CPU access to [low, high) must wait for the GPU.
    func overlaps(_ low: Int, _ high: Int) -> Bool {
        if pending == nil, let command = inFlight, command.status == .completed {
            inFlight = nil
            touched = (Int.max, Int.min)
        }
        return busy && low < touched.high && high > touched.low
    }
    /// Times the emulation thread actually had to block on the GPU.
    private(set) var waits = 0
}
