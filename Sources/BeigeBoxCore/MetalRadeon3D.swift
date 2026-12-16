import Metal

/// RV100 triangle rasterization on the host GPU, writing straight into the card's VRAM
/// (a shared no-copy buffer). It evaluates the same edge functions, top-left rule,
/// barycentric colour, alpha test, blend and plane mask as the CPU path in
/// ATIRadeon7000+3D.swift, in the same IEEE single-precision order with contraction
/// off, so results are byte-identical (RadeonMetal3DTests). Each covered pixel is written
/// once per triangle, so pixels run in parallel. Commands are synchronous: the emulation
/// thread owns VRAM until the GPU finishes.
///
/// Scope today: untextured triangles with no combiner stages into a 32-bit target,
/// untiled or macro-tiled, any COLORENDIAN. Everything else stays on the CPU path.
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

    private let memory: MTLBuffer
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private(set) var triangles = 0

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
        return float4(float((p >> 16) & 255), float((p >> 8) & 255), float(p & 255), float(p >> 24)) / 255.0f;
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

    kernel void radeonTriangle(device uchar *v [[buffer(0)]], constant Edges &f [[buffer(1)]],
                               constant Setup &u [[buffer(2)]], uint2 g [[thread_position_in_grid]]) {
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
        float4 color = f.ca * l0 + f.cb * l1 + f.cc * l2;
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
    """

    init?(pointer: UnsafeMutablePointer<UInt8>, size: Int) {
        let options = MTLCompileOptions()
        if #available(macOS 15.0, *) { options.mathMode = .safe } else { options.fastMathEnabled = false }
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let memory = device.makeBuffer(bytesNoCopy: pointer, length: size, options: .storageModeShared, deallocator: nil),
              let library = try? device.makeLibrary(source: Self.source, options: options),
              let function = library.makeFunction(name: "radeonTriangle"),
              let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
        self.memory = memory
        self.queue = queue
        self.pipeline = pipeline
    }

    func draw(_ edges: Edges, _ setup: Setup) {
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
            preconditionFailure("Metal command allocation failed")
        }
        var e = edges, s = setup
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(memory, offset: 0, index: 0)
        encoder.setBytes(&e, length: MemoryLayout<Edges>.stride, index: 1)
        encoder.setBytes(&s, length: MemoryLayout<Setup>.stride, index: 2)
        encoder.dispatchThreads(MTLSize(width: Int(setup.width), height: Int(setup.height), depth: 1),
                                threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 4, depth: 1))
        encoder.endEncoding()
        command.commit()
        command.waitUntilCompleted()
        precondition(command.status == .completed, "Metal triangle failed: \(String(describing: command.error))")
        triangles += 1
    }
}
