import XCTest
import Metal
@testable import BeigeBoxCore

final class MetalRectangleTests: XCTestCase {
    private func backend(_ video: ATIRage) throws -> MetalRectangle {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        return try XCTUnwrap(MetalRectangle(pointer: video.vram, size: ATIRage.vramSize))
    }

    func testRasterThroughput() throws {
        guard ProcessInfo.processInfo.environment["BEIGEBOX_GPU_BENCHMARK"] == "1" else {
            throw XCTSkip("Set BEIGEBOX_GPU_BENCHMARK=1 for GPU timing")
        }
        let video = ATIRage(), gpu = try backend(video)
        for (width, height) in [(543, 390), (1920, 1080)] {
            var op = ATIRage.Rectangle()
            op.width = width; op.height = height; op.destinationPitch = width
            op.right = width - 1; op.bottom = height - 1; op.bytes = 4
            op.foregroundSource = 1; op.backgroundSource = 0
            op.foregroundColor = 0x12345678; op.backgroundColor = 0xABCDEF01
            op.foregroundMix = 5; op.backgroundMix = 6; op.writeMask = 0xA55AC33C
            op.monoPattern = 0xA731895EE1693C87
            video.vram.update(repeating: 0x96, count: width * height * 4)
            for _ in 0..<5 { XCTAssertTrue(gpu.draw(op)) }
            var timings: [Double] = []
            for _ in 0..<7 {
                let start = ProcessInfo.processInfo.systemUptime
                for _ in 0..<20 { XCTAssertTrue(gpu.draw(op)) }
                timings.append((ProcessInfo.processInfo.systemUptime - start) * 1000 / 20)
            }
            print("GPU raster \(width)x\(height): median \(timings.sorted()[3]) ms/rectangle (7 batches of 20)")
        }
    }

    func testRasterMatchesReferenceForOddSizesAndUnalignedPixels() throws {
        let video = ATIRage(), gpu = try backend(video)
        let width = 257, height = 259, pitch = 263
        for bytes in [1, 2, 4] {
            for offset in 0..<4 {
                for direction in [-1, 1] {
                    let length = offset + pitch * height * bytes + 16
                    var expected = (0..<length).map { UInt8(truncatingIfNeeded: $0 &* 17 ^ ($0 >> 8)) }
                    try expected.withUnsafeBufferPointer { video.vram.update(from: try XCTUnwrap($0.baseAddress), count: length) }
                    var op = ATIRage.Rectangle()
                    op.width = width; op.height = height; op.destinationPitch = pitch
                    op.destination = offset; op.bytes = bytes
                    op.xStep = direction; op.yStep = direction
                    op.x = direction > 0 ? 0 : width - 1
                    op.y = direction > 0 ? 0 : height - 1
                    op.right = width - 1; op.bottom = height - 1
                    op.foregroundSource = 1; op.backgroundSource = 0
                    op.foregroundColor = 0x12345678; op.backgroundColor = 0xABCDEF01
                    op.foregroundMix = 5; op.backgroundMix = 5; op.writeMask = 0xA55AC33C
                    let pattern: UInt64 = 0xA731895EE1693C87
                    op.monoPattern = pattern
                    for y in 0..<height {
                        for x in 0..<width {
                            let foreground = (pattern >> ((y & 7) * 8 + 7 - (x & 7))) & 1 != 0
                            let color = foreground ? op.foregroundColor : op.backgroundColor
                            for byte in 0..<bytes {
                                expected[offset + (y * pitch + x) * bytes + byte] ^=
                                    UInt8(truncatingIfNeeded: (color & op.writeMask) >> (byte * 8))
                            }
                        }
                    }
                    XCTAssertTrue(gpu.draw(op))
                    XCTAssertEqual(Array(UnsafeBufferPointer(start: video.vram, count: length)), expected,
                                   "bytes \(bytes), offset \(offset), direction \(direction)")
                }
            }
        }
        XCTAssertEqual(gpu.operations, 24)
    }

    func testRasterTruthTablesMatchEveryMixWithoutComparisonSkips() throws {
        let video = ATIRage(), gpu = try backend(video)
        let width = 257, height = 259
        func mix(_ code: UInt32, _ d: UInt32, _ s: UInt32) -> UInt32 {
            switch code {
            case 0: return ~d
            case 1: return 0
            case 2: return .max
            case 3: return d
            case 4: return ~s
            case 5: return d ^ s
            case 6: return ~d ^ s
            case 7: return s
            case 8: return ~d | ~s
            case 9: return d | ~s
            case 10: return ~d | s
            case 11: return d | s
            case 12: return d & s
            case 13: return ~d & s
            case 14: return d & ~s
            default: return ~d & ~s
            }
        }
        for bytes in [1, 2, 4] {
            for code: UInt32 in 0..<16 {
                let length = width * height * bytes
                var expected = (0..<length).map { UInt8(truncatingIfNeeded: $0 &* 17 ^ ($0 >> 8)) }
                try expected.withUnsafeBufferPointer { video.vram.update(from: try XCTUnwrap($0.baseAddress), count: length) }
                var op = ATIRage.Rectangle()
                op.width = width; op.height = height; op.destinationPitch = width
                op.right = width - 1; op.bottom = height - 1; op.bytes = bytes
                op.foregroundSource = 1; op.backgroundSource = 0
                op.foregroundColor = 0x12345678; op.backgroundColor = 0xABCDEF01
                op.foregroundMix = code; op.backgroundMix = 15 - code
                op.writeMask = code & 1 == 0 ? .max : 0xA55AC33C
                op.firstPixelAtLSB = code & 2 != 0
                let pattern: UInt64 = 0xA731895EE1693C87
                op.monoPattern = pattern
                for y in 0..<height {
                    for x in 0..<width {
                        let bit = op.firstPixelAtLSB ? x & 7 : 7 - (x & 7)
                        let foreground = (pattern >> ((y & 7) * 8 + bit)) & 1 != 0
                        let color = foreground ? op.foregroundColor : op.backgroundColor
                        for byte in 0..<bytes {
                            let address = (y * width + x) * bytes + byte
                            let old = UInt32(expected[address])
                            let mask = (op.writeMask >> (byte * 8)) & 255
                            let result = mix(foreground ? code : 15 - code, old, color >> (byte * 8))
                            expected[address] = UInt8(truncatingIfNeeded: (old & ~mask) | (result & mask))
                        }
                    }
                }
                XCTAssertTrue(gpu.draw(op))
                XCTAssertEqual(Array(UnsafeBufferPointer(start: video.vram, count: length)), expected,
                               "bytes \(bytes), mix \(code)")
            }
        }
        XCTAssertEqual(gpu.operations, 48)
    }

    func testFillsMatchCPUForEveryPixelWidthAndRowDirection() throws {
        let video = ATIRage(), length = 16384
        let gpu = try backend(video)
        for bytes in [1, 2, 4] {
            for direction in [-1, 1] {
                video.vram.update(repeating: 0xAD, count: length)
                var expected = [UInt8](repeating: 0xAD, count: length)
                let start = direction > 0 ? 19 : 19 + 23 * 256
                let color: UInt32 = 0xD1396BA5
                for row in 0..<24 {
                    for column in 0..<(31 * bytes) {
                        expected[start + row * direction * 256 + column] = UInt8(truncatingIfNeeded: color >> ((column % bytes) * 8))
                    }
                }
                XCTAssertTrue(gpu.draw(destination: start, destinationStride: direction * 256,
                                       source: nil, sourceStride: 0, rowBytes: 31 * bytes, rows: 24,
                                       color: color, pixelBytes: bytes))
                XCTAssertEqual(Array(UnsafeBufferPointer(start: video.vram, count: length)), expected)
            }
        }
        XCTAssertEqual(gpu.operations, 6)
    }

    func testCopiesMatchOrderedMemmoveIncludingCrossRowOverlap() throws {
        let video = ATIRage(), length = 16384
        let gpu = try backend(video)
        for (source, destination, stride) in [(256, 260, 256), (260, 256, 256),
                                               (256, 512, 256), (6400, 6144, -256),
                                               (6400, 6656, -256), (256, 8192, 256)] {
            var expected = (0..<length).map { UInt8(truncatingIfNeeded: $0 &* 17 ^ ($0 >> 8)) }
            try expected.withUnsafeBufferPointer { video.vram.update(from: try XCTUnwrap($0.baseAddress), count: length) }
            for row in 0..<20 {
                let copied = Array(expected[(source + row * stride)..<(source + row * stride + 192)])
                expected.replaceSubrange((destination + row * stride)..<(destination + row * stride + 192), with: copied)
            }
            XCTAssertTrue(gpu.draw(destination: destination, destinationStride: stride,
                                   source: source, sourceStride: stride, rowBytes: 192, rows: 20,
                                   color: 0, pixelBytes: 4))
            XCTAssertEqual(Array(UnsafeBufferPointer(start: video.vram, count: length)), expected)
        }
        XCTAssertEqual(gpu.operations, 6)
    }

    func testInvalidOrUnalignedCopiesLeaveMemoryUntouched() throws {
        let video = ATIRage()
        let gpu = try backend(video)
        video.vram.update(repeating: 0xA5, count: 1024)
        XCTAssertFalse(gpu.draw(destination: 1, destinationStride: 128, source: 128, sourceStride: 128,
                                rowBytes: 64, rows: 2, color: 0, pixelBytes: 1))
        XCTAssertFalse(gpu.draw(destination: -1, destinationStride: 128, source: nil, sourceStride: 0,
                                rowBytes: 64, rows: 2, color: 0, pixelBytes: 1))
        XCTAssertFalse(gpu.draw(destination: ATIRage.vramSize - 32, destinationStride: 128, source: nil, sourceStride: 0,
                                rowBytes: 64, rows: 2, color: 0, pixelBytes: 1))
        XCTAssertFalse(gpu.draw(destination: 0, destinationStride: 32, source: nil, sourceStride: 0,
                                rowBytes: 64, rows: 2, color: 0, pixelBytes: 1))
        XCTAssertEqual(Array(UnsafeBufferPointer(start: video.vram, count: 1024)), [UInt8](repeating: 0xA5, count: 1024))
        XCTAssertEqual(gpu.operations, 0)
    }

    func testEngineRasterMatchesCPUForMixesMasksPatternsAndComparisons() throws {
        let cpu = ATIRage(), gpu = ATIRage(), length = 400_000
        _ = try backend(gpu)
        XCTAssertTrue(gpu.enableMetalDrawing())
        for depth: UInt32 in [2, 4, 6] {
            for mix: UInt32 in 0..<16 {
                for direction: UInt32 in [0, 3] {
                    for video in [cpu, gpu] {
                        video.vram.update(repeating: 0x96, count: length)
                        video.registers[0x100 / 4] = 40 << 22
                        video.registers[0x2A0 / 4] = 23
                        video.registers[0x2A4 / 4] = 282
                        video.registers[0x2AC / 4] = 27
                        video.registers[0x2B0 / 4] = 281
                        video.registers[0x2C8 / 4] = 0xA55AC33C
                        video.registers[0x2D0 / 4] = depth | (mix & 1) << 24
                        video.registers[0x2D4 / 4] = mix << 16 | (15 - mix)
                        video.registers[0x2D8 / 4] = direction == 0 ? 0x10100 : 0x100
                        video.registers[0x288 / 4] = 1
                        video.registers[0x280 / 4] = 0xA731895E
                        video.registers[0x284 / 4] = 0xE1693C87
                        video.registers[0x2C0 / 4] = 0x12345678
                        video.registers[0x2C4 / 4] = 0xEFCDAB96
                        video.registers[0x308 / 4] = [0, 1, 4, 5][Int(mix & 3)] | ((mix >> 2) & 1) << 24
                        video.registers[0x300 / 4] = mix & 8 == 0 ? 0x96 : 0x78
                        video.registers[0x304 / 4] = 0xFF
                        video.registers[0x130 / 4] = direction
                        video.registers[0x104 / 4] = direction == 0 ? 290 : 11
                        video.registers[0x108 / 4] = direction == 0 ? 290 : 11
                        video.registers[0x110 / 4] = 280
                        video.registers[0x114 / 4] = 280
                        video.engineWrite(0x110)
                    }
                    XCTAssertEqual(gpu.registers, cpu.registers)
                    XCTAssertEqual(Array(UnsafeBufferPointer(start: gpu.vram, count: length)),
                                   Array(UnsafeBufferPointer(start: cpu.vram, count: length)),
                                   "depth \(depth), mix \(mix), direction \(direction)")
                }
            }
        }
        XCTAssertEqual(gpu.gpuRectangleCount, 96)
    }

    func testEngineGPUAndCPUAgreeWithClippingAndReverseCopies() throws {
        let cpu = ATIRage(), gpu = ATIRage()
        _ = try backend(gpu)
        XCTAssertTrue(gpu.enableMetalDrawing())
        for video in [cpu, gpu] {
            for k in 0..<1_000_000 { video.vram[k] = UInt8(truncatingIfNeeded: k ^ (k >> 8)) }
            video.registers[0x100 / 4] = 128 << 22 // 1024 pixel pitch
            video.registers[0x180 / 4] = 128 << 22
            video.registers[0x2A4 / 4] = 999
            video.registers[0x2B0 / 4] = 999
            video.registers[0x2C8 / 4] = .max
            video.registers[0x2D0 / 4] = 0x00020202
            video.registers[0x2D4 / 4] = 0x00070007
            video.registers[0x2D8 / 4] = 0x100
            video.registers[0x2C4 / 4] = 0x73
            video.registers[0x130 / 4] = 3
            video.registers[0x104 / 4] = 16
            video.registers[0x108 / 4] = 16
            video.registers[0x110 / 4] = 900
            video.registers[0x114 / 4] = 128
            video.registers[0x2A0 / 4] = 32
            video.engineWrite(0x110)
            // Copy upwards in memory using reverse X/Y; preserve the per-row CPU order.
            video.registers[0x2D8 / 4] = 0x300
            video.registers[0x130 / 4] = 0
            video.registers[0x104 / 4] = 931
            video.registers[0x108 / 4] = 175
            video.registers[0x184 / 4] = 915
            video.registers[0x188 / 4] = 143
            video.engineWrite(0x110)
        }
        XCTAssertEqual(gpu.gpuRectangleCount, 0) // plain fills and ordered copies stay on CPU
        XCTAssertEqual(gpu.registers, cpu.registers)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: gpu.vram, count: 1_000_000)),
                       Array(UnsafeBufferPointer(start: cpu.vram, count: 1_000_000)))
    }
}
