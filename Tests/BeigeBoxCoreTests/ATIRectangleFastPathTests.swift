import XCTest
@testable import BeigeBoxCore

final class ATIRectangleFastPathTests: XCTestCase {
    private func configure(_ video: ATIRage, code: UInt32, direction: UInt32,
                           source: UInt32, x: Int, y: Int, width: Int, height: Int) {
        video.registers[0x100 / 4] = 8 << 22
        video.registers[0x180 / 4] = 8 << 22
        video.registers[0x2D0 / 4] = code | code << 8
        video.registers[0x130 / 4] = direction
        video.registers[0x2D8 / 4] = source << 8
        video.registers[0x2D4 / 4] = 7 << 16 | 7
        video.registers[0x2C8 / 4] = .max
        video.registers[0x2C0 / 4] = 0x12345678
        video.registers[0x2C4 / 4] = 0xA1B2C3D4
        video.registers[0x2A0 / 4] = 2
        video.registers[0x2A4 / 4] = 28
        video.registers[0x2AC / 4] = 2
        video.registers[0x2B0 / 4] = 20
        video.registers[0x104 / 4] = UInt32(x)
        video.registers[0x108 / 4] = UInt32(y)
        video.registers[0x110 / 4] = UInt32(width)
        video.registers[0x114 / 4] = UInt32(height)
    }

    func testRectanglesMatchOrderedPixelReference() {
        let video = ATIRage()
        for (code, bytes): (UInt32, Int) in [(2, 1), (3, 2), (4, 2), (6, 4)] {
            for direction: UInt32 in 0..<4 {
                for source: UInt32 in [0, 1, 3] {
                    for delta in [-2, 0, 2] {
                        let xStep = direction & 1 == 0 ? -1 : 1
                        let yStep = direction & 2 == 0 ? -1 : 1
                        let x = xStep > 0 ? 1 : 30, y = yStep > 0 ? 1 : 22
                        configure(video, code: code, direction: direction, source: source,
                                  x: x, y: y, width: 31, height: 23)
                        video.registers[0x184 / 4] = UInt32(x + 2)
                        video.registers[0x188 / 4] = UInt32(y + 2)
                        video.registers[0x180 / 4] = 8 << 22 | UInt32(16 + delta)
                        for k in 0..<16384 { video.vram[k] = UInt8(truncatingIfNeeded: k * 37 + k / 71) }
                        var expected = Array(UnsafeBufferPointer(start: video.vram, count: 16384))
                        for row in 0..<23 {
                            for column in 0..<31 {
                                let dx = x + column * xStep, dy = y + row * yStep
                                guard (2...28).contains(dx), (2...20).contains(dy) else { continue }
                                let destination = (dy * 64 + dx) * bytes
                                let origin = (16 + delta) * 8 + ((dy + 2) * 64 + dx + 2) * bytes
                                let color: UInt32 = source == 0 ? 0x12345678 : 0xA1B2C3D4
                                let pixel = source == 3 ? Array(expected[origin..<(origin + bytes)])
                                    : (0..<bytes).map { UInt8(truncatingIfNeeded: color >> UInt32($0 * 8)) }
                                for b in 0..<bytes { expected[destination + b] = pixel[b] }
                            }
                        }
                        video.engineWrite(0x110)
                        XCTAssertEqual(Array(UnsafeBufferPointer(start: video.vram, count: 16384)), expected,
                                       "code=\(code), direction=\(direction), source=\(source), delta=\(delta)")
                    }
                }
            }
        }
    }

    func testOutOfBoundsSourceAndDestinationKeepScalarSemantics() {
        for source: UInt32 in [1, 3] {
            let video = ATIRage()
            configure(video, code: 6, direction: 3, source: source, x: 0, y: 0, width: 8, height: 1)
            // The offsets reach only the first 8 MiB: row 2048 of a 1024-pixel pitch carries
            // both rectangles on to the last bytes of the 16 MiB.
            video.registers[0x100 / 4] = 128 << 22 | 0xFFFFE
            video.registers[0x180 / 4] = 128 << 22 | 0xFFFFF
            video.registers[0x108 / 4] = 2048
            video.registers[0x188 / 4] = 2048
            video.registers[0x2A0 / 4] = 0
            video.registers[0x2AC / 4] = 0
            video.registers[0x2B0 / 4] = 0x3FFF
            let start = ATIRage.vramSize - 16
            for k in 0..<16 { video.vram[start + k] = UInt8(k + 1) }
            video.engineWrite(0x110)
            let expected: [UInt8] = source == 1
                ? Array(repeating: [0xD4, 0xC3, 0xB2, 0xA1], count: 4).flatMap { $0 }
                : [9, 10, 11, 12, 13, 14, 15, 16, 0, 0, 0, 0, 0, 0, 0, 0]
            XCTAssertEqual(Array(UnsafeBufferPointer(start: video.vram + start, count: 16)), expected)
        }
    }

    func testFillBenchmark() throws {
        guard ProcessInfo.processInfo.environment["BEIGEBOX_FILL_BENCHMARK"] != nil else {
            throw XCTSkip("Opt-in release fill benchmark")
        }
        let video = ATIRage()
        let gpu = try XCTUnwrap(MetalRectangle(pointer: video.vram, size: ATIRage.vramSize))
        for (width, height) in [(320, 200), (543, 390), (1920, 1080)] {
            for (code, bytes): (UInt32, Int) in [(2, 1), (4, 2), (6, 4)] {
                configure(video, code: code, direction: 3, source: 1, x: 0, y: 0, width: width, height: height)
                let pitch = (width + 7) / 8 * 8
                video.registers[0x100 / 4] = UInt32(pitch / 8) << 22
                video.registers[0x2A0 / 4] = 0
                video.registers[0x2AC / 4] = 0
                video.registers[0x2A4 / 4] = UInt32(width - 1)
                video.registers[0x2B0 / 4] = UInt32(height - 1)
                for mode in ["engine", "pattern", "GPU"] {
                    var samples: [Double] = []
                    for _ in 0..<7 {
                        let start = DispatchTime.now().uptimeNanoseconds
                        for _ in 0..<20 {
                            if mode == "engine" {
                                video.engineWrite(0x110)
                            } else if mode == "GPU" {
                                XCTAssertTrue(gpu.draw(destination: 0, destinationStride: pitch * bytes,
                                                       source: nil, sourceStride: 0, rowBytes: width * bytes,
                                                       rows: height, color: 0xA1B2C3D4, pixelBytes: bytes))
                            } else {
                                var pattern: UInt32 = bytes == 2 ? 0xC3D4C3D4 : 0xA1B2C3D4
                                for row in 0..<height {
                                    let pointer = video.vram + row * pitch * bytes
                                    if bytes == 1 { memset(pointer, 0xD4, width) }
                                    else { memset_pattern4(pointer, &pattern, width * bytes) }
                                }
                            }
                        }
                        samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 20e6)
                    }
                    XCTAssertEqual(video.vram[(height - 1) * pitch * bytes + (width - 1) * bytes], 0xD4)
                    print("FILL BENCH \(width)x\(height)x\(bytes) \(mode): \(samples.sorted()[3]) ms/fill")
                }
            }
        }
    }

    func testFullHDFillAndCopyCost() {
        let video = ATIRage()
        configure(video, code: 6, direction: 3, source: 1, x: 0, y: 0, width: 1920, height: 1080)
        video.registers[0x100 / 4] = 240 << 22
        video.registers[0x180 / 4] = 240 << 22
        video.registers[0x2A0 / 4] = 0
        video.registers[0x2AC / 4] = 0
        video.registers[0x2A4 / 4] = 1919
        video.registers[0x2B0 / 4] = 1079
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<20 { video.engineWrite(0x110) }
        let filled = DispatchTime.now().uptimeNanoseconds
        video.registers[0x2D8 / 4] = 3 << 8
        video.registers[0x188 / 4] = 1
        video.registers[0x114 / 4] = 1079
        for _ in 0..<20 { video.engineWrite(0x110) }
        let copied = DispatchTime.now().uptimeNanoseconds
        print("ATI 20 HD fills: \(Double(filled - start) / 1e6) ms; 20 scrolls: \(Double(copied - filled) / 1e6) ms")
        XCTAssertEqual(video.vram[0], 0xD4)
        XCTAssertEqual(video.vram[1920 * 1079 * 4 - 1], 0xA1)
    }
}
