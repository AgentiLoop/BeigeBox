import XCTest
import Metal
@testable import BeigeBoxCore

final class MetalWindowCopyTests: XCTestCase {
    func testPumaDragSavesPixelsWithNegativeScissorOrigins() throws {
        for accelerated in [false, true] {
            let video = ATIRage()
            if accelerated {
                guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
                XCTAssertTrue(video.enableMetalDrawing())
            }
            func set(_ offset: Int, _ value: UInt32) {
                video.registers[offset / 4] = value
                video.engineWrite(offset)
            }
            for pixel in 0..<(1280 * 960) {
                let color = UInt32(pixel) &* 0x10203 | 0xFF000000
                UnsafeMutableRawPointer(video.vram + 0xC00 + pixel * 4).storeBytes(of: color.littleEndian, as: UInt32.self)
            }
            // Puma's first screen-to-offscreen copy during a Finder window drag.
            set(0x100, 0x16096180)
            set(0x180, 0x28000180)
            set(0x2D0, 0x60606)
            set(0x1B4, 0)
            set(0x2D8, 0x300)
            set(0x2D4, 0x70003)
            set(0x2C8, .max)
            set(0x2A8, 0x1FFFFFFF)
            set(0x2B4, 0x3FFFFFFF)
            set(0x130, 3)
            set(0x18C, 0x01700092)
            set(0x190, 0x21F)
            set(0x10C, 0x0076002E)
            set(0x118, 0x021F0186)
            let mismatch = (0..<(543 * 390)).first { pixel in
                let x = pixel % 543, y = pixel / 543
                let sourcePixel = (146 + y) * 1280 + 368 + x
                let expected = UInt32(sourcePixel) &* 0x10203 | 0xFF000000
                let destination = 0x4B0C00 + ((46 + y) * 704 + 118 + x) * 4
                return UnsafeRawPointer(video.vram + destination).load(as: UInt32.self).littleEndian != expected
            }
            XCTAssertNil(mismatch, "GPU \(accelerated), first mismatch \(String(describing: mismatch))")
            XCTAssertTrue(video.unsupportedDraws.isEmpty)
        }
    }

    func testPumaBlitCopiesCPUWrittenOffscreenSurface() throws {
        for accelerated in [false, true] {
            let video = ATIRage()
            if accelerated {
                guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
                XCTAssertTrue(video.enableMetalDrawing())
            }
            try video.write(offset: 0x10, width: 4, value: UInt32(0x8100_0000).byteSwapped)
            try video.write(offset: 0x18, width: 4, value: UInt32(0x8080_0000).byteSwapped)
            try video.write(offset: 0x04, width: 2, value: 0x0200)
            func set(_ offset: UInt32, _ value: UInt32) throws {
                try video.memoryWrite(0x8080_0400 + offset, width: 4, value: value.byteSwapped)
            }
            try set(0x00, 159 << 16)
            try set(0x08, 959 << 16)
            try set(0x14, 0x28100180)
            try set(0x1C, 0x02000600)
            try set(0xB0, 0x08651A7F)
            for pixel in 0..<(1280 * 960) {
                let color = UInt32(pixel) &* 0x10203 | 0xFF000000
                try video.memoryWrite(0x81800000 + 0x4B0C00 + UInt32(pixel * 4), width: 4, value: color)
            }
            try set(0x100, 0x28000180)
            try set(0x180, 0x28096180)
            try set(0x130, 2)
            try set(0x1B4, 0)
            try set(0x2D0, 0x60606)
            try set(0x2D4, 0x70003)
            try set(0x2D8, 0x300)
            try set(0x2C8, .max)
            try set(0x2A8, 1279 << 16)
            try set(0x2B4, 959 << 16)
            try set(0x10C, 0x04FF0000)
            try set(0x18C, 0x04FF0000)
            try set(0x118, 0x050003C0)
            let mismatch = try (0..<(1280 * 960)).first { pixel in
                try video.memoryRead(0x81800C00 + UInt32(pixel * 4), width: 4)
                    != (UInt32(pixel) &* 0x10203 | 0xFF000000)
            }
            XCTAssertNil(mismatch, "GPU \(accelerated), first mismatching pixel \(String(describing: mismatch))")
            XCTAssertTrue(video.unsupportedDraws.isEmpty)
        }
    }

    func testWindowCopyBenchmark() throws {
        guard ProcessInfo.processInfo.environment["BEIGEBOX_COPY_BENCHMARK"] != nil else {
            throw XCTSkip("Opt-in release copy benchmark")
        }
        let video = ATIRage()
        let gpu = try XCTUnwrap(MetalRectangle(pointer: video.vram, size: ATIRage.vramSize))
        video.vram.update(repeating: 0x73, count: ATIRage.vramSize)
        for (width, rows, sourceStride, destinationStride) in [(2172, 390, 5120, 2816), (5120, 960, 5120, 5120)] {
            for accelerated in [false, true] {
                var samples: [Double] = []
                for _ in 0..<7 {
                    let start = ProcessInfo.processInfo.systemUptime
                    for _ in 0..<30 {
                        if accelerated {
                            XCTAssertTrue(gpu.draw(destination: 0x4B0C00, destinationStride: destinationStride,
                                                   source: 0xC00, sourceStride: sourceStride,
                                                   rowBytes: width, rows: rows, color: 0, pixelBytes: 4))
                        } else {
                            for row in 0..<rows {
                                memmove(video.vram + 0x4B0C00 + row * destinationStride,
                                        video.vram + 0xC00 + row * sourceStride, width)
                            }
                        }
                    }
                    samples.append((ProcessInfo.processInfo.systemUptime - start) / 30 * 1000)
                }
                XCTAssertEqual(video.vram[0x4B0C00 + (rows - 1) * destinationStride + width - 1], 0x73)
                print("COPY BENCH \(width)x\(rows) GPU \(accelerated) median \(samples.sorted()[3]) ms/copy")
            }
        }
    }

    func testWindowSizedCopiesMatchOrderedRows() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        let video = ATIRage()
        let gpu = try XCTUnwrap(MetalRectangle(pointer: video.vram, size: ATIRage.vramSize))
        let length = ATIRage.vramSize
        for (source, destination, sourceStride, destinationStride) in [
            (0x4B0C00, 0xC00, 5120, 5120),
            (0xC00, 0x4B0C00, 5120, 5120),
            (0xC00, 0xC00 + 5120 * 20 + 40, 5120, 5120),
            (0xC00 + 5120 * 850, 0xC00 + 5120 * 870 + 40, -5120, -5120),
            (0x4B0C00, 0xC00, 4480, 5120)
        ] {
            var expected = (0..<length).map { UInt8(truncatingIfNeeded: $0 &* 17 ^ ($0 >> 8) ^ ($0 >> 16)) }
            try expected.withUnsafeBufferPointer { video.vram.update(from: try XCTUnwrap($0.baseAddress), count: length) }
            for row in 0..<800 {
                let from = source + row * sourceStride, to = destination + row * destinationStride
                let pixels = Array(expected[from..<(from + 4400)])
                expected.replaceSubrange(to..<(to + 4400), with: pixels)
            }
            XCTAssertTrue(gpu.draw(destination: destination, destinationStride: destinationStride,
                                   source: source, sourceStride: sourceStride,
                                   rowBytes: 4400, rows: 800, color: 0, pixelBytes: 4))
            let mismatch = (0..<length).first { video.vram[$0] != expected[$0] }
            XCTAssertNil(mismatch, "first mismatch \(String(describing: mismatch)); source \(source), destination \(destination)")
        }
    }
}