import XCTest
@testable import BeigeBoxCore
/// The Metal 2D engine path must write exactly the bytes the CPU path writes.
final class RadeonMetal2DTests: XCTestCase {
    private func card(gpu: Bool) throws -> ATIRadeon7000 {
        let c = ATIRadeon7000(agp: true)
        c.put(0x148, 0x01FF_0000)
        c.put(0x16E8, 0x3FFF_3FFF)
        if gpu {
            try XCTSkipUnless(c.enableMetalDrawing(), "no Metal device")
            c.metal2DMinimumPixels = 0
            c.metal2DMinimumFillPixels = 0
        }
        return c
    }
    /// Random ROP3s, brushes, write masks, scissors, depths, tiling, source byte orders
    /// and overlapping screen-to-screen copies in both directions.
    func testGPURectanglesMatchCPUBytes() throws {
        var seed: UInt64 = 0x2D2D_0001
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 11 }
        func pick<T>(_ v: [T]) -> T { v[Int(next() % UInt64(v.count))] }
        let cpu = try card(gpu: false), gpu = try card(gpu: true)
        for i in 0..<0x10_0000 { let b = UInt8(truncatingIfNeeded: next()); cpu.vram[i] = b; gpu.vram[i] = b }
        for round in 0..<300 {
            let datatype = pick([UInt32(2), 3, 4, 6])
            let rop = pick([UInt32(0xCC), 0xF0, 0x66, 0x5A, 0xAA, 0x00, 0xFF, 0x88, UInt32(next() & 0xFF)])
            let brush = pick([UInt32(13), 0, 15])
            let clip = next() % 3 == 0
            let clipBit: UInt32 = clip ? 8 : 0
            var master: UInt32 = 3 | clipBit | brush << 4 | datatype << 8
            master |= 3 << 12 | rop << 16 | 2 << 24 | 1 << 28
            if next() & 1 == 0 { master |= 1 << 30 }
            let dstTiled = next() & 1 == 0, srcTiled = next() & 1 == 0
            let dst = UInt32(0x10000 >> 10) | 16 << 22 | (dstTiled ? 1 << 30 : 0)
            let srcBase = pick([UInt32(0x10000), 0x40000])
            let src = srcBase >> 10 | 16 << 22 | (srcTiled ? 1 << 30 : 0)
            let registers: [(Int, UInt32)] = [
                (0x146C, master), (0x142C, dst), (0x1428, src), (0x16CC, UInt32(truncatingIfNeeded: next())),
                (0x147C, UInt32(truncatingIfNeeded: next())), (0x1478, UInt32(truncatingIfNeeded: next())),
                (0x1480, UInt32(truncatingIfNeeded: next())), (0x1484, UInt32(truncatingIfNeeded: next())),
                (0x15D4, UInt32(next() % 4)),
                (0x16EC, UInt32(next() % 40) << 16 | UInt32(next() % 60)), (0x16F0, UInt32(20 + next() % 60) << 16 | UInt32(30 + next() % 200)),
                (0x1414, UInt32(next() % 100)), (0x1418, UInt32(next() % 60)),
                (0x141C, UInt32(next() % 100)), (0x1420, UInt32(next() % 60)),
                (0x140C, UInt32(1 + next() % 150)), (0x1410, UInt32(1 + next() % 60)),
            ]
            for c in [cpu, gpu] { for (r, v) in registers { c.put(r, v) } }
            let cpuError = Result { try cpu.drawRectangle() }, gpuError = Result { try gpu.drawRectangle() }
            XCTAssertEqual(String(describing: cpuError), String(describing: gpuError), "round \(round)")
            XCTAssertFalse(gpu.metal3D?.hasPendingWork ?? true)
            gpu.syncMetal()
            for i in 0..<0x10_0000 where cpu.vram[i] != gpu.vram[i] {
                XCTFail(String(format: "round %d master %08X: byte 0x%X cpu %02X gpu %02X", round, master, i, cpu.vram[i], gpu.vram[i]))
                return
            }
        }
        XCTAssertGreaterThan(gpu.metal3D?.rectangles ?? 0, 200)
    }
    /// 3D triangles, an overlapping 2D copy of their output and a blended triangle on top
    /// share one Metal command buffer and match the CPU.
    func testIndirectBufferQueues2DBetween3DWithoutFlushing() throws {
        func ib(_ c: ATIRadeon7000) throws {
            c.put(0x704, 2 << 16)
            c.put(0x1C3C, 6 << 10 | 1); c.put(0x1C20, 0x2721_0000)
            c.put(0x1C48, 64); c.put(0x1C44, 255 << 16 | 255)
            func quad(_ x0: Float, _ y0: Float, _ size: Float, _ color: [Float]) -> [UInt32] {
                var body: [UInt32] = [6, 4 << 16 | 0x35]
                for (x, y) in [(x0, y0), (x0 + size, y0), (x0 + size, y0 + size), (x0, y0 + size)] {
                    body += [x.bitPattern, y.bitPattern] + color.map(\.bitPattern)
                }
                return [3 << 30 | UInt32(body.count - 1) << 16 | 0x25 << 8] + body
            }
            func regs(_ first: Int, _ values: [UInt32]) -> [UInt32] { [UInt32(values.count - 1) << 16 | UInt32(first / 4)] + values }
            var words = quad(2, 2, 50, [0.8, 0.2, 0.1, 1])
            words += regs(0x146C, [3 | 6 << 8 | 3 << 12 | 0xCC << 16 | 2 << 24 | 1 << 28 | 1 << 30])
            words += regs(0x1428, [4 << 22]) + regs(0x142C, [4 << 22]) + regs(0x16E8, [0x3FFF_3FFF])
            words += regs(0x1434, [10 << 16 | 8]) + regs(0x1438, [20 << 16 | 30]) + regs(0x143C, [40 << 16 | 40])
            words += quad(16, 6, 44, [0.1, 0.5, 0.9, 0.5])
            let base = 0x10_0000
            for (n, w) in words.enumerated() { for k in 0..<4 { c.vram[base + n * 4 + k] = UInt8(truncatingIfNeeded: w >> (24 - 8 * k)) } }
            try c.runIndirectBuffer(base: UInt32(base), dwords: words.count)
        }
        let cpu = try card(gpu: false), gpu = try card(gpu: true)
        gpu.metal2DMinimumPixels = .max   // only the queued-work rule sends it to the GPU
        gpu.metal3DMinimumPixels = 1000
        try ib(cpu); try ib(gpu)
        let metal = try XCTUnwrap(gpu.metal3D)
        XCTAssertEqual(metal.rectangles, 1)
        XCTAssertEqual(metal.triangles, 4)
        XCTAssertEqual(metal.submissions, 1)
        gpu.syncMetal()
        XCTAssertEqual((0..<0x10000).filter { cpu.vram[$0] != gpu.vram[$0] }.count, 0)
    }

    /// A rectangle the GPU cannot take (aliasing pitch-0 rows) first flushes queued
    /// triangles, so it copies their pixels rather than stale memory.
    func testCPURectangleFlushesQueuedTriangles() throws {
        func run(_ gpu: Bool) throws -> ATIRadeon7000 {
            let c = ATIRadeon7000(agp: true)
            c.put(0x148, 0x01FF_0000); c.put(0x16E8, 0x3FFF_3FFF); c.put(0x1C3C, 6 << 10); c.put(0x1C48, 64); c.put(0x1C44, 255 << 16 | 255)
            if gpu { try XCTSkipUnless(c.enableMetalDrawing()); c.metal3DMinimumPixels = 0 }
            c.metalBatchDepth = 1
            var body: [UInt32] = [6, 3 << 16 | 0x34]
            for (x, y) in [(Float(0), Float(0)), (60, 0), (0, 60)] { body += [x, y, 1, 0, 0, 1].map(\.bitPattern) }
            try c.drawImmediate(body)
            c.put(0x146C, 3 | 6 << 8 | 3 << 12 | 0xCC << 16 | 2 << 24 | 1 << 28 | 1 << 30); c.put(0x1428, 4 << 22); c.put(0x142C, 32)
            c.put(0x1414, 0); c.put(0x1418, 0); c.put(0x141C, 0); c.put(0x1420, 0); c.put(0x140C, 8); c.put(0x1410, 4)
            try c.drawRectangle()
            c.metalBatchDepth = 0; c.flushMetal3D()
            XCTAssertEqual(c.vram[0x8002], 255)
            return c
        }
        let a = try run(false), b = try run(true)
        b.syncMetal()
        XCTAssertEqual((0..<0x9000).filter { a.vram[$0] != b.vram[$0] }.count, 0)
    }

    private func agp(_ c: ATIRadeon7000, bulk: Bool = false) {
        c.put(0x14C, 0x10FF_1000)               // AGP aperture 0x1000_0000...0x10FF_FFFF
        c.agpTranslate = { $0 }
        let word: (UInt32) -> UInt32 = { a in (a &* 2654435761) ^ (a >> 7) }
        c.systemMemory = { a in word(a) }
        // The same memory a page run at a time, byte k of each word as its big-endian lane k.
        if bulk {
            c.systemCopy = { physical, destination, count in
                for i in 0..<count {
                    let a = physical + UInt32(i)
                    destination.storeBytes(of: UInt8(truncatingIfNeeded: word(a & ~3) >> ((3 - (a & 3)) * 8)),
                                           toByteOffset: i, as: UInt8.self)
                }
            }
        }
    }
    /// Copies from AGP memory: random depths, ROPs, masks, scissors, source byte orders
    /// and unaligned starts, against the CPU's system-memory reads.
    func testGPUSystemMemoryCopiesMatchCPUBytes() throws { try systemMemoryCopies(bulk: false) }
    /// The same copies with the source read as raw page runs and assembled into pixels on the GPU.
    func testGPUAssembledSystemMemoryCopiesMatchCPUBytes() throws { try systemMemoryCopies(bulk: true) }
    private func systemMemoryCopies(bulk: Bool) throws {
        var seed: UInt64 = 0xA6A6_0001
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 11 }
        func pick<T>(_ v: [T]) -> T { v[Int(next() % UInt64(v.count))] }
        let cpu = try card(gpu: false), gpu = try card(gpu: true)
        agp(cpu); agp(gpu, bulk: bulk)
        for round in 0..<200 {
            let datatype = pick([UInt32(2), 3, 4, 6])
            let rop = pick([UInt32(0xCC), 0x66, 0x88, 0xEE, UInt32(next() & 0xFF)])
            let clip = next() % 3 == 0
            let clipBit: UInt32 = clip ? 8 : 0
            var master: UInt32 = 3 | clipBit | 13 << 4 | datatype << 8
            master |= 3 << 12 | rop << 16 | 2 << 24 | 1 << 28
            if next() & 1 == 0 { master |= 1 << 30 }
            let source = UInt32(0x1000_0000 + Int(next() % 64) * 1024) >> 10 | UInt32(4 + next() % 20) << 22
            let registers: [(Int, UInt32)] = [
                (0x146C, master), (0x142C, UInt32(0x10000 >> 10) | 16 << 22 | (next() & 1 == 0 ? 1 << 30 : 0)), (0x1428, source),
                (0x16CC, UInt32(truncatingIfNeeded: next())), (0x147C, UInt32(truncatingIfNeeded: next())), (0x15D4, UInt32(next() % 4)),
                (0x16EC, UInt32(next() % 40) << 16 | UInt32(next() % 60)), (0x16F0, UInt32(20 + next() % 60) << 16 | UInt32(30 + next() % 200)),
                (0x1414, UInt32(next() % 100)), (0x1418, UInt32(next() % 60)),
                (0x141C, UInt32(next() % 100)), (0x1420, UInt32(next() % 60)),
                (0x140C, UInt32(1 + next() % 150)), (0x1410, UInt32(1 + next() % 60)),
            ]
            for c in [cpu, gpu] { for (r, v) in registers { c.put(r, v) } }
            let a = Result { try cpu.drawRectangle() }, b = Result { try gpu.drawRectangle() }
            XCTAssertEqual(String(describing: a), String(describing: b), "round \(round)")
            gpu.syncMetal()
            for i in 0..<0x10_0000 where cpu.vram[i] != gpu.vram[i] {
                XCTFail(String(format: "round %d master %08X: byte 0x%X cpu %02X gpu %02X", round, master, i, cpu.vram[i], gpu.vram[i]))
                return
            }
        }
        XCTAssertGreaterThan(gpu.metal3D?.uploadedRectangles ?? 0, 150)
    }
    /// An AGP upload between triangles (Quartz Extreme's backing-store update) joins the
    /// same Metal command buffer instead of forcing a wait.
    func testIndirectBufferQueuesSystemMemoryCopyBetween3D() throws {
        func ib(_ c: ATIRadeon7000) throws {
            agp(c)
            c.put(0x704, 2 << 16)
            c.put(0x1C3C, 6 << 10 | 1); c.put(0x1C20, 0x2721_0000)
            c.put(0x1C48, 64); c.put(0x1C44, 255 << 16 | 255)
            func quad(_ x0: Float, _ y0: Float, _ size: Float, _ color: [Float]) -> [UInt32] {
                var body: [UInt32] = [6, 4 << 16 | 0x35]
                for (x, y) in [(x0, y0), (x0 + size, y0), (x0 + size, y0 + size), (x0, y0 + size)] {
                    body += [x.bitPattern, y.bitPattern] + color.map(\.bitPattern)
                }
                return [3 << 30 | UInt32(body.count - 1) << 16 | 0x25 << 8] + body
            }
            func regs(_ first: Int, _ values: [UInt32]) -> [UInt32] { [UInt32(values.count - 1) << 16 | UInt32(first / 4)] + values }
            var words = quad(2, 2, 50, [0.8, 0.2, 0.1, 1])
            words += regs(0x146C, [3 | 6 << 8 | 3 << 12 | 0xCC << 16 | 2 << 24 | 1 << 28 | 1 << 30])
            words += regs(0x1428, [UInt32(0x1000_0000 >> 10) | 4 << 22]) + regs(0x142C, [4 << 22]) + regs(0x16E8, [0x3FFF_3FFF])
            words += regs(0x1434, [0]) + regs(0x1438, [20 << 16 | 30]) + regs(0x143C, [40 << 16 | 40])
            words += quad(16, 6, 44, [0.1, 0.5, 0.9, 0.5])
            let base = 0x10_0000
            for (n, w) in words.enumerated() { for k in 0..<4 { c.vram[base + n * 4 + k] = UInt8(truncatingIfNeeded: w >> (24 - 8 * k)) } }
            try c.runIndirectBuffer(base: UInt32(base), dwords: words.count)
        }
        let cpu = try card(gpu: false), gpu = try card(gpu: true)
        gpu.metal2DMinimumPixels = .max
        gpu.metal3DMinimumPixels = 1000
        try ib(cpu); try ib(gpu)
        let metal = try XCTUnwrap(gpu.metal3D)
        XCTAssertEqual(metal.uploadedRectangles, 1)
        XCTAssertEqual(metal.triangles, 4)
        XCTAssertEqual(metal.submissions, 1)
        gpu.syncMetal()
        XCTAssertEqual((0..<0x10000).filter { cpu.vram[$0] != gpu.vram[$0] }.count, 0)
    }
}
