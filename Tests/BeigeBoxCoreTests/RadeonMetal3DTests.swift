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
            for i in 0..<65536 where cpu.vram[i] != gpu.vram[i] {
                XCTFail(String(format: "round %d endian %d tiled %d: byte 0x%X cpu %02X gpu %02X",
                               round, endian, tiled ? 1 : 0, i, cpu.vram[i], gpu.vram[i]))
                break
            }
        }
        XCTAssertGreaterThan(drawnOnGPU, 0)
    }

    func testTexturedTrianglesStayOnCPU() throws {
        let c = try card(endian: 0, tiled: false, gpu: true)
        c.put(0x1C38, 0x10)   // texture unit 0 enabled
        var body: [UInt32] = [0x8000_0088, 3 << 16 | 0x34]
        for (x, y) in [(Float(0), Float(0)), (40, 0), (0, 40)] {
            body += [x.bitPattern, y.bitPattern, Float(0).bitPattern, 0xFF00_FF00, x.bitPattern, y.bitPattern]
        }
        _ = try? c.drawImmediate(body)
        XCTAssertEqual(c.gpuTriangleCount, 0)
    }
}
