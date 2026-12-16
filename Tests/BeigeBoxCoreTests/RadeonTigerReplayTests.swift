import XCTest
@testable import BeigeBoxCore
/// Replays 64 PACKET3 0x25 draws captured from Tiger 10.4.11's Quartz Extreme compositor
/// (BEIGEBOX_RADEON_P3LOG, Tests/Fixtures/tiger-qe-p3.log: body plus the 3D register
/// state at dispatch) on the CPU and on Metal with the production cutoffs, and requires
/// identical VRAM. VRAM contents were not captured, so textures are seeded pseudo-randomly.
final class RadeonTigerReplayTests: XCTestCase {
    private func packets() throws -> [(body: [UInt32], registers: [(Int, UInt32)])] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/tiger-qe-p3.log")
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { line in
            let halves = line.split(separator: "|")
            let body = halves[0].split(separator: " ").drop { $0 != "body" }.dropFirst().compactMap { UInt32($0, radix: 16) }
            let registers = halves[1].split(separator: " ").compactMap { pair -> (Int, UInt32)? in
                let kv = pair.split(separator: "=")
                guard kv.count == 2, let r = Int(kv[0], radix: 16), let v = UInt32(kv[1], radix: 16) else { return nil }
                return (r, v)
            }
            return (body, registers)
        }
    }
    private func replay(_ c: ATIRadeon7000, _ list: [(body: [UInt32], registers: [(Int, UInt32)])]) throws -> TimeInterval {
        let start = Date()
        c.metalBatchDepth = 1          // one indirect buffer, as the CP delivers them
        for p in list {
            for (r, v) in p.registers { c.put(r, v) }
            try c.drawImmediate(p.body)
        }
        c.metalBatchDepth = 0
        c.flushMetal3D()
        return Date().timeIntervalSince(start)
    }
    func testTigerCompositorPacketsMatchCPUOnMetal() throws {
        let list = try packets()
        XCTAssertEqual(list.count, 64)
        func card() -> ATIRadeon7000 {
            let c = ATIRadeon7000(agp: true)
            c.put(0x148, 0x01FF_0000)
            c.put(0x1C44, 1199 << 16 | 1599)
            // PP_MISC and the stage TFACTOR were not in the capture; register 0 would make the
            // enabled alpha test "never", so use "always" to exercise every covered pixel.
            c.put(0x1C14, 7 << 8)
            var seed: UInt64 = 0x7163_0001
            for i in stride(from: 0, to: ATIRadeon7000.vramSize, by: 8) {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                UnsafeMutableRawPointer(c.vram + i).storeBytes(of: seed, as: UInt64.self)
            }
            return c
        }
        let cpu = card(), gpu = card(), untouched = card()
        try XCTSkipUnless(gpu.enableMetalDrawing(), "no Metal device")
        let cpuTime = try replay(cpu, list), gpuTime = try replay(gpu, list)
        print(String(format: "Tiger QE replay: %d packets, CPU %.1f ms, Metal %.1f ms, %d GPU triangles, %d submissions",
                     list.count, cpuTime * 1000, gpuTime * 1000, gpu.gpuTriangleCount, gpu.metal3D?.submissions ?? 0))
        XCTAssertGreaterThan(gpu.gpuTriangleCount, 0)
        XCTAssertNotEqual(memcmp(cpu.vram, untouched.vram, ATIRadeon7000.vramSize), 0, "replay drew nothing")
        gpu.syncMetal()
        XCTAssertEqual(memcmp(cpu.vram, gpu.vram, ATIRadeon7000.vramSize), 0)
    }
}
