import XCTest
import Metal
@testable import BeigeBoxCore

final class MetalRectangleTests: XCTestCase {
    private func backend(_ video: ATIRage) throws -> MetalRectangle {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        return try XCTUnwrap(MetalRectangle(pointer: video.vram, size: ATIRage.vramSize))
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
            expected.withUnsafeBufferPointer { video.vram.update(from: $0.baseAddress!, count: length) }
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
        XCTAssertEqual(gpu.gpuRectangleCount, 2)
        XCTAssertEqual(gpu.registers, cpu.registers)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: gpu.vram, count: 1_000_000)),
                       Array(UnsafeBufferPointer(start: cpu.vram, count: 1_000_000)))
    }
}
