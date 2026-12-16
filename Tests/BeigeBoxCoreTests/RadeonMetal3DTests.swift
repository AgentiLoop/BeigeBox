import XCTest
@testable import BeigeBoxCore

/// The Metal triangle rasterizer must write exactly the bytes the CPU path writes.
final class RadeonMetal3DTests: XCTestCase {
    private func card(endian: UInt32, tiled: Bool, gpu: Bool) throws -> ATIRadeon7000 {
        let c = ATIRadeon7000(agp: true)
        c.put(0x148, 0x01FF_0000)
        c.put(0x1C3C, 6 << 10)
        c.put(0x1C48, 64 | endian << 18 | (tiled ? 1 << 16 : 0))
        c.put(0x1C44, 63 << 16 | 63)
        if gpu {
            try XCTSkipUnless(c.enableMetalDrawing(), "no Metal device")
            c.metal3DMinimumPixels = 0
            c.metal3DMinimumTexturedPixels = 0
        }
        return c
    }

    func testGPUTrianglesMatchCPUBytes() throws {
        var seed: UInt64 = 0x5EED_1234
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 11 }
        func unit() -> Float { Float(next() % 10_000) / 10_000 }
        let blends: [UInt32] = [0x2721_0000, 0x2622_0000, 0x2823_0000, 0x2A24_0000, 0x2025_0000, 0x2921_1000, 0x2422_2000]
        var drawnOnGPU = 0
        for round in 0..<48 {
            let endian = UInt32(round % 4), tiled = round & 4 != 0
            let cpu = try card(endian: endian, tiled: tiled, gpu: false)
            let gpu = try card(endian: endian, tiled: tiled, gpu: true)
            for i in 0..<65536 { let b = UInt8(truncatingIfNeeded: next()); cpu.vram[i] = b; gpu.vram[i] = b }
            var cntl: UInt32 = 6 << 10
            if round % 3 != 0 { cntl |= 1 }
            if round % 5 == 1 { cntl |= 2 }
            let pp: UInt32 = round % 7 == 3 ? 0x80_0000 : 0
            for c in [cpu, gpu] {
                c.put(0x1C3C, cntl)
                c.put(0x1C20, blends[round % blends.count])
                c.put(0x1D84, 0x00FF_F0F0)
                c.put(0x1C38, pp)
                c.put(0x1C14, UInt32(round % 8) << 8 | 0x80)
                c.put(0x1C4C, round & 8 != 0 ? 1 << 27 : 0)
                c.put(0x26C0, UInt32(round % 3) << 16 | UInt32(round % 5))
            }
            for _ in 0..<6 {
                var body: [UInt32] = [6, 3 << 16 | 0x34]
                for _ in 0..<3 {
                    let x = unit() * 80 - 8, y = unit() * 80 - 8
                    body += [x.bitPattern, y.bitPattern] + (0..<4).map { _ in unit().bitPattern }
                }
                try cpu.drawImmediate(body)
                try gpu.drawImmediate(body)
            }
            drawnOnGPU = gpu.gpuTriangleCount
            XCTAssertEqual(cpu.gpuTriangleCount, 0)
            gpu.syncMetal()
            for i in 0..<65536 where cpu.vram[i] != gpu.vram[i] {
                XCTFail(String(format: "round %d endian %d tiled %d: byte 0x%X cpu %02X gpu %02X",
                               round, endian, tiled ? 1 : 0, i, cpu.vram[i], gpu.vram[i]))
                break
            }
        }
        XCTAssertGreaterThan(drawnOnGPU, 0)
    }

    /// Two texture units in VRAM, every texel format, byte orders, address modes, filters,
    /// perspective and random two-stage combiner setups.
    func testGPUTexturedTrianglesMatchCPUBytes() throws {
        var seed: UInt64 = 0x7E57_0001
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 11 }
        func pick<T>(_ v: [T]) -> T { v[Int(next() % UInt64(v.count))] }
        func unit() -> Float { Float(next() % 10_000) / 10_000 }
        let colorArgs: [UInt32] = [0, 2, 3, 4, 5, 8, 9, 10, 11, 12, 13], alphaArgs: [UInt32] = [0, 1, 2, 4, 5, 6]
        var textured = 0
        for round in 0..<64 {
            let endian = UInt32(round % 4), tiled = round & 4 != 0
            let cpu = try card(endian: endian, tiled: tiled, gpu: false)
            let gpu = try card(endian: endian, tiled: tiled, gpu: true)
            for i in 0..<0x80000 { let b = UInt8(truncatingIfNeeded: next()); cpu.vram[i] = b; gpu.vram[i] = b }
            var registers: [(Int, UInt32)] = []
            for u in 0..<2 {
                let format = UInt32(pick([0, 1, 2, 3, 4, 5, 6, 7, 8]))
                let fmt = format | (next() & 1 == 0 ? 0x40 : 0) | UInt32(3 + next() % 4) << 8 | UInt32(3 + next() % 4) << 12
                    | (next() & 1 == 0 ? 0x8000_0000 : 0) | UInt32(next() % 4) << 26
                let filter = UInt32(next() & 1) | pick([UInt32(0), 1, 2, 4]) << 23 | pick([UInt32(0), 1, 2, 4]) << 27
                let offset = UInt32(0x40000 + u * 0x20000) | (next() & 1 == 0 ? 4 : 0) | UInt32(next() % 4)
                registers += [(0x1C58 + u * 0x18, fmt), (0x1C54 + u * 0x18, filter), (0x1C5C + u * 0x18, offset),
                              (0x1D40 + u * 4, UInt32(truncatingIfNeeded: next()))]
                func word(_ args: [UInt32], _ shift: UInt32) -> UInt32 {
                    var w = pick(args) | pick(args) << shift | pick(args) << (2 * shift)
                    w |= UInt32(next() % 8) << 15 | UInt32(next() % 4) << 18 | UInt32(next() % 3) << 21
                    return w
                }
                registers += [(0x1C60 + u * 0x18, word(colorArgs, 5)), (0x1C64 + u * 0x18, word(alphaArgs, 4)),
                              (0x1C68 + u * 0x18, UInt32(truncatingIfNeeded: next()))]
            }
            let pp: UInt32 = 0x30 | (round % 3 == 0 ? 0x1000 : 0x3000) | (round % 5 == 2 ? 0x80_0000 : 0)
            registers += [(0x1C38, pp), (0x1C50, UInt32(next() % 4) << 8), (0x1C14, UInt32(round % 8) << 8 | 0x60),
                          (0x1C3C, 6 << 10 | (round % 2 == 0 ? 1 : 0)), (0x1C20, pick([UInt32(0x2721_0000), 0x2622_0000, 0x2A24_0000])),
                          (0x1C4C, round & 8 != 0 ? 1 << 27 : 0)]
            for c in [cpu, gpu] { for (r, v) in registers { c.put(r, v) } }
            for _ in 0..<4 {
                var body: [UInt32] = [0x4386, 3 << 16 | 0x34]
                for _ in 0..<3 {
                    body += [unit() * 72 - 4, unit() * 72 - 4].map(\.bitPattern)
                    body += (0..<4).map { _ in unit().bitPattern }
                    body += [unit() * 2 - 0.5, unit() * 2 - 0.5, 0.5 + unit() * 1.5].map(\.bitPattern)
                    body += [unit() * 2 - 0.5, unit() * 2 - 0.5, 0.5 + unit() * 1.5].map(\.bitPattern)
                }
                try cpu.drawImmediate(body)
                try gpu.drawImmediate(body)
            }
            textured = gpu.metal3D?.texturedTriangles ?? 0
            gpu.syncMetal()
            for i in 0..<0x80000 where cpu.vram[i] != gpu.vram[i] {
                XCTFail(String(format: "round %d: byte 0x%X cpu %02X gpu %02X", round, i, cpu.vram[i], gpu.vram[i]))
                break
            }
        }
        XCTAssertGreaterThan(textured, 0)
    }
    func testTextureOverlappingTargetStaysOnCPU() throws {
        let c = try card(endian: 0, tiled: false, gpu: true)
        c.put(0x1C38, 0x10)   // texture unit 0 enabled, read from the target's own rows
        c.put(0x1C58, 6 | 6 << 8 | 6 << 12)
        var body: [UInt32] = [0x8000_0088, 3 << 16 | 0x34]
        for (x, y) in [(Float(0), Float(0)), (40, 0), (0, 40)] {
            body += [x.bitPattern, y.bitPattern, Float(0).bitPattern, 0xFF00_FF00, Float(0.5).bitPattern, Float(0.5).bitPattern]
        }
        try c.drawImmediate(body)
        XCTAssertEqual(c.gpuTriangleCount, 0)
    }
    func testAGPTextureStaysOnCPU() throws {
        let c = try card(endian: 0, tiled: false, gpu: true)
        c.put(0x1C38, 0x10)
        c.put(0x1C58, 6 | 3 << 8 | 3 << 12)
        c.put(0x1C5C, 0x4000_0000)   // outside the frame buffer: AGP/GART memory
        var body: [UInt32] = [0x8000_0088, 3 << 16 | 0x34]
        for (x, y) in [(Float(0), Float(0)), (40, 0), (0, 40)] {
            body += [x.bitPattern, y.bitPattern, Float(0).bitPattern, 0xFF00_FF00, Float(0.5).bitPattern, Float(0.5).bitPattern]
        }
        _ = try? c.drawImmediate(body)
        XCTAssertEqual(c.gpuTriangleCount, 0)
    }

    /// An indirect buffer's GPU triangles share one command buffer: a small triangle and a
    /// 3D state write in the middle join the queue instead of flushing it.
    func testIndirectBufferBatchesGPUTrianglesAndFlushesBeforeCPUWork() throws {
        func ib(_ c: ATIRadeon7000) throws {
            c.put(0x704, 2 << 16)           // BUF_SWAP_32BIT: big-endian command dwords
            c.put(0x1C3C, 6 << 10 | 1)
            c.put(0x1C20, 0x2721_0000)      // src + dst * (1 - src alpha)
            func quad(_ x0: Float, _ y0: Float, _ size: Float, _ color: [Float]) -> [UInt32] {
                var body: [UInt32] = [6, 4 << 16 | 0x35]
                for (x, y) in [(x0, y0), (x0 + size, y0), (x0 + size, y0 + size), (x0, y0 + size)] {
                    body += [x.bitPattern, y.bitPattern] + color.map(\.bitPattern)
                }
                return [3 << 30 | UInt32(body.count - 1) << 16 | 0x25 << 8] + body
            }
            var words: [UInt32] = []
            words += quad(2, 2, 50, [0.8, 0.2, 0.1, 1])
            words += quad(10, 6, 44, [0.1, 0.5, 0.9, 0.5])
            words += quad(20, 20, 6, [0.3, 0.9, 0.3, 0.75])     // small, but joins the queued batch
            words += [0x1C20 / 4, 0x2622_0000]                    // type-0 3D state latch
            words += quad(4, 12, 48, [0.6, 0.6, 0.2, 0.25])
            let base = 0x10_0000
            for (n, w) in words.enumerated() { for k in 0..<4 { c.vram[base + n * 4 + k] = UInt8(truncatingIfNeeded: w >> (24 - 8 * k)) } }
            try c.runIndirectBuffer(base: UInt32(base), dwords: words.count)
        }
        let cpu = try card(endian: 0, tiled: false, gpu: false)
        let gpu = try card(endian: 0, tiled: false, gpu: true)
        gpu.metal3DMinimumPixels = 1000
        try ib(cpu)
        try ib(gpu)
        let metal = try XCTUnwrap(gpu.metal3D)
        XCTAssertEqual(metal.triangles, 8)
        XCTAssertEqual(metal.submissions, 1)
        XCTAssertFalse(metal.hasPendingWork)
        gpu.syncMetal()
        XCTAssertEqual((0..<0x10000).filter { cpu.vram[$0] != gpu.vram[$0] }.count, 0)
    }

    /// GPU work is committed without waiting; a guest frame-buffer store into pixels the
    /// queued triangle draws must wait for it, so the guest's value wins exactly as on the
    /// CPU, while a store elsewhere in VRAM does not wait.
    func testGuestStoresWaitOnlyForOverlappingGPUWork() throws {
        func run(_ gpu: Bool) throws -> ATIRadeon7000 {
            let c = try card(endian: 0, tiled: false, gpu: gpu)
            try c.write(offset: 0x10, width: 4, value: UInt32(0x9000_0000).byteSwapped)
            try c.write(offset: 4, width: 4, value: UInt32(2).byteSwapped)
            c.put(0x1C3C, 6 << 10 | 1); c.put(0x1C20, 0x2721_0000)
            var body: [UInt32] = [6, 3 << 16 | 0x34]
            for (x, y) in [(Float(0), Float(0)), (60, 0), (0, 60)] { body += [x, y, 0.2, 0.4, 0.6, 0.5].map(\.bitPattern) }
            try c.drawImmediate(body)
            try c.memoryWrite(0x9100_0000, width: 4, value: 0x0102_0304)        // far away: no wait
            if gpu { XCTAssertEqual(c.gpuWaits, 0) }
            try c.memoryWrite(0x9000_0000 + 10 * 256 + 40, width: 4, value: 0xCAFE_F00D)   // inside the triangle
            _ = try c.memoryRead(0x9000_0000 + 20 * 256 + 20, width: 4)
            c.syncMetal()
            return c
        }
        let cpu = try run(false), gpu = try run(true)
        XCTAssertEqual(gpu.gpuTriangleCount, 1)
        XCTAssertEqual(memcmp(cpu.vram, gpu.vram, 0x20_0000), 0)
    }
}
