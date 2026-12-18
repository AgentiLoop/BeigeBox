import XCTest
@testable import BeigeBoxCore

final class Radeon3DTests: XCTestCase {
    private func card(endian: UInt32 = 2, tiled: Bool = false) -> ATIRadeon7000 {
        let c = ATIRadeon7000(agp: true)
        c.put(0x148, 0x01FF_0000)
        c.put(0x1C3C, 6 << 10)
        c.put(0x1C48, 64 | endian << 18 | (tiled ? 1 << 16 : 0))
        c.put(0x1C44, 63 << 16 | 63)
        c.put(0x1C4C, 1 << 27)
        return c
    }

    private func quad(_ c: ATIRadeon7000, color: UInt32, textured: Bool = false) throws {
        var body: [UInt32] = [0x8000_0008 | (textured ? 0x80 : 0), 4 << 16 | 0x35]
        for (x, y) in [(Float(0), Float(0)), (4, 0), (4, 4), (0, 4)] {
            body += [x.bitPattern, y.bitPattern, Float(0).bitPattern, color]
            if textured { body += [x.bitPattern, y.bitPattern] }
        }
        try c.drawImmediate(body)
    }

    private func pixelBytes(_ c: ATIRadeon7000, x: Int, y: Int, tiled: Bool = false) -> [UInt8] {
        let linear = y * 256 + x * 4
        let offset = tiled ? ATIRadeon7000.macroTiled(linear, pitch: 256) : linear
        return (0..<4).map { c.vram[offset + $0] }
    }

    func testTiledRenderTargetRelocationDoesNotChangePixelsOrTouchNeighbors() throws {
        // Tiger captures use this base with both 1600- and 832-pixel row pitches.
        // Neither base is an integral tile-row offset at those pitches.
        for pitch in [6400, 3328] {
            let c = card(endian: 0, tiled: true)
            let base = 0x599000
            c.put(0x1C40, UInt32(base))
            c.put(0x1C48, UInt32(pitch / 4) | 1 << 16)
            for i in (base - 32768)..<(base + 32768) { c.vram[i] = 0xED }
            try quad(c, color: 0xFF12_3456)
            var expected = [UInt8](repeating: 0xED, count: 65536)
            for y in 0..<4 { for x in 0..<4 {
                // First tile: 256-byte rows, independently of the allocation base.
                let relative = y * 256 + x * 4
                for (k, byte) in [UInt8(0x56), 0x34, 0x12, 0xFF].enumerated() {
                    expected[32768 + relative + k] = byte
                }
            } }
            let actual = (base - 32768..<base + 32768).map { c.vram[$0] }
            XCTAssertEqual(actual == expected, true, "relocated render target, pitch \(pitch)")
        }
    }

    func testTiled2DCopyUsesIndependentSurfaceOrigins() throws {
        let c = card(endian: 0)
        let source = 0x599000, destination = 0x799000, pitch = 3328
        c.put(0x146C, 0x42CC_36F3)
        c.put(0x16E8, 0x3FFF_3FFF)
        c.put(0x1428, UInt32(source / 1024) | UInt32(pitch / 64) << 22 | 1 << 30)
        c.put(0x142C, UInt32(destination / 1024) | UInt32(pitch / 64) << 22 | 1 << 30)
        for y in 0..<4 { for x in 0..<4 {
            for k in 0..<4 { c.vram[source + y * 256 + x * 4 + k] = UInt8(1 + y * 16 + x * 4 + k) }
        } }
        c.put(0x140C, 4); c.put(0x1410, 4)
        try c.drawRectangle()
        for y in 0..<4 { for x in 0..<4 { for k in 0..<4 {
            XCTAssertEqual(c.vram[destination + y * 256 + x * 4 + k], UInt8(1 + y * 16 + x * 4 + k))
        } } }
    }

    /// COLORENDIAN does not swap the 3D engine's own VRAM writes: Tiger renders with a
    /// 32-bit swap and reads the result back by unswapped copy and texture.
    func testColorBufferEndianDoesNotSwapEngineWrites() throws {
        let expected = [[UInt8]](repeating: [0x33, 0x22, 0x11, 0xFF], count: 4)
        for endian in UInt32(0)...3 {
            for tiled in [false, true] {
                let c = card(endian: endian, tiled: tiled)
                try quad(c, color: 0xFF11_2233)
                for y in 0..<4 { for x in 0..<4 {
                    XCTAssertEqual(pixelBytes(c, x: x, y: y, tiled: tiled), expected[Int(endian)])
                } }
                XCTAssertEqual(pixelBytes(c, x: 4, y: 0, tiled: tiled), [0, 0, 0, 0])
            }
        }
    }

    func testTriangleCoverageMatchesEdgeReference() throws {
        let shapes: [[SIMD2<Float>]] = [
            [SIMD2(1, 1), SIMD2(12, 1), SIMD2(1, 12)],
            [SIMD2(2.25, 1.75), SIMD2(13.5, 5.25), SIMD2(4.75, 14.5)],
            [SIMD2(-4, -2), SIMD2(15, 3), SIMD2(7, 15)],
        ]
        for points in shapes { for reversed in [false, true] { for halfCenter in [false, true] {
            for clipped in [false, true] {
                let c = card(endian: 0)
                let a = points[0], b = points[reversed ? 2 : 1], d = points[reversed ? 1 : 2]
                let left = clipped ? 3 : 0, top = clipped ? 4 : 0
                let right = clipped ? 9 : 15, bottom = clipped ? 10 : 15
                c.put(0x26C0, UInt32(top << 16 | left))
                c.put(0x1C44, UInt32(bottom << 16 | right))
                c.put(0x1C4C, halfCenter ? 1 << 27 : 0)
                var body: [UInt32] = [8, 3 << 16 | 0x34]
                for p in [a, b, d] { body += [p.x.bitPattern, p.y.bitPattern, 0xFFFF_0000] }
                try c.drawImmediate(body)
                let area = (b.x - a.x) * (d.y - a.y) - (b.y - a.y) * (d.x - a.x)
                let sign: Float = area > 0 ? 1 : -1
                func inside(_ p: SIMD2<Float>, _ q: SIMD2<Float>, _ x: Float, _ y: Float) -> Bool {
                    let edge = ((q.x - p.x) * (y - p.y) - (q.y - p.y) * (x - p.x)) * sign
                    let dy = (q.y - p.y) * sign, dx = (q.x - p.x) * sign
                    return edge > 0 || (edge == 0 && (dy < 0 || (dy == 0 && dx > 0)))
                }
                for y in 0..<16 { for x in 0..<16 {
                    let px = Float(x) + (halfCenter ? 0.5 : 0), py = Float(y) + (halfCenter ? 0.5 : 0)
                    let covered = x >= left && x <= right && y >= top && y <= bottom
                        && inside(b, d, px, py) && inside(d, a, px, py) && inside(a, b, px, py)
                    XCTAssertEqual(pixelBytes(c, x: x, y: y), covered ? [0, 0, 255, 255] : [0, 0, 0, 0],
                                   "points=\(points) reversed=\(reversed) half=\(halfCenter) clip=\(clipped) pixel=\(x),\(y)")
                } }
            }
        } } }
    }

    func testTriangleInterpolatedColorsMatchDirectEdgeReference() throws {
        let positions: [SIMD2<Float>] = [SIMD2(-2.25, 1.75), SIMD2(14.5, 4.25), SIMD2(3.75, 15.5)]
        let colors: [SIMD4<Float>] = [SIMD4(0.125, 0.75, 0.25, 1), SIMD4(0.875, 0.25, 0.5, 0.75), SIMD4(0.5, 0.125, 1, 0.25)]
        for reversed in [false, true] { for halfCenter in [false, true] {
            let c = card(endian: 0)
            c.put(0x26C0, 2 << 16 | 1); c.put(0x1C44, 13 << 16 | 12)
            c.put(0x1C4C, halfCenter ? 1 << 27 : 0)
            let order = reversed ? [0, 2, 1] : [0, 1, 2]
            let p = order.map { positions[$0] }, color = order.map { colors[$0] }
            var body: [UInt32] = [6, 3 << 16 | 0x34]
            for i in 0..<3 {
                body += [p[i].x.bitPattern, p[i].y.bitPattern]
                body += (0..<4).map { color[i][$0].bitPattern }
            }
            try c.drawImmediate(body)
            let area = (p[1].x - p[0].x) * (p[2].y - p[0].y) - (p[1].y - p[0].y) * (p[2].x - p[0].x)
            let sign: Float = area > 0 ? 1 : -1, inverse = 1 / (area * sign)
            for y in 0..<16 { for x in 0..<16 {
                let px = Float(x) + (halfCenter ? 0.5 : 0), py = Float(y) + (halfCenter ? 0.5 : 0)
                var weights: [Float] = [], covered = x >= 1 && x <= 12 && y >= 2 && y <= 13
                for (i, j) in [(1, 2), (2, 0), (0, 1)] {
                    let edge = ((p[j].x - p[i].x) * (py - p[i].y) - (p[j].y - p[i].y) * (px - p[i].x)) * sign
                    let dy = (p[j].y - p[i].y) * sign, dx = (p[j].x - p[i].x) * sign
                    covered = covered && (edge > 0 || (edge == 0 && (dy < 0 || (dy == 0 && dx > 0))))
                    weights.append(edge * inverse)
                }
                let value = color[0] * weights[0] + color[1] * weights[1] + color[2] * (1 - weights[0] - weights[1])
                let expected: [UInt8] = covered ? [2, 1, 0, 3].map { UInt8((min(max(value[$0], 0), 1) * 255).rounded()) } : [0, 0, 0, 0]
                XCTAssertEqual(pixelBytes(c, x: x, y: y), expected,
                               "reversed=\(reversed) half=\(halfCenter) pixel=\(x),\(y)")
            } }
        } }
    }

    func testBlendingReadsDestinationAsWritten() throws {
        let c = card()
        try quad(c, color: 0xFF20_4060)
        c.put(0x1C3C, 6 << 10 | 1)
        c.put(0x1C20, 0x2721_0000) // premultiplied source + destination * (1 - source alpha)
        try quad(c, color: 0x8000_0000)
        XCTAssertEqual(pixelBytes(c, x: 1, y: 1), [48, 32, 16, 255])
        XCTAssertEqual(pixelBytes(c, x: 2, y: 2), [48, 32, 16, 255]) // shared edge is drawn once
    }

    func testSeparatePitchPreservesNinetySixByteRows() throws {
        let c = card(endian: 0)
        c.put(0x146C, 0x42CC_36F3)
        c.put(0x16E8, 0x3FFF_3FFF)
        c.put(0x1428, 1 << 22 | 0x40) // source at 64 KiB
        c.put(0x142C, 1 << 22)
        for (offset, value) in [(0x15B0, UInt32(96)), (0x1408, 96)] {
            try c.writeRegister(offset, width: 4, value: value.byteSwapped)
            XCTAssertEqual(c.engineAlias(offset), value)
        }
        for y in 0..<3 { for x in 0..<24 {
            let p = 0x10000 + y * 96 + x * 4
            c.vram[p] = UInt8(y * 24 + x + 1)
            c.vram[p + 3] = 255
        } }
        c.put(0x140C, 24); c.put(0x1410, 3)
        try c.drawRectangle()
        for y in 0..<3 { for x in 0..<24 {
            XCTAssertEqual(c.vram[y * 96 + x * 4], UInt8(y * 24 + x + 1))
        } }
        // CP packed writes replace the separate pitch, not just its high bits.
        c.put(0x1428, 2 << 22 | 0x40)
        c.put(0x142C, 2 << 22)
        XCTAssertEqual(c.engineAlias(0x15B0), 128)
        XCTAssertEqual(c.engineAlias(0x1408), 128)
    }

    /// Reports host time per covered pixel for the 3D paths Quartz Extreme uses.
    /// Prints only; no timing assertion, so it cannot flake.
    func testReportsPixelPipelineThroughput() throws {
        func run(_ name: String, textured: Bool, blend: Bool) throws {
            let c = card(endian: 0)
            if textured {
                c.put(0x1C38, 1 << 4 | 1 << 12)
                c.put(0x1C50, 1 << 8)
                c.put(0x1C58, 0xC6); c.put(0x1C5C, 0x10000)
                c.put(0x1D04, 3 << 16 | 3); c.put(0x1D08, 0)
                c.put(0x1C60, 10 << 10 | 1 << 23); c.put(0x1C64, 5 << 8 | 1 << 23)
            }
            if blend { c.put(0x1C3C, 6 << 10 | 1); c.put(0x1C20, 0x2726_0000) }  // SRC_ALPHA, 1-SRC_ALPHA
            var body: [UInt32] = [0x8000_0008 | (textured ? 0x80 : 0), 4 << 16 | 0x35]
            for (x, y) in [(Float(0), Float(0)), (64, 0), (64, 64), (0, 64)] {
                body += [x.bitPattern, y.bitPattern, Float(0).bitPattern, 0x8040_20A0]
                if textured { body += [(x / 16).bitPattern, (y / 16).bitPattern] }
            }
            let iterations = 6000
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<iterations { try c.drawImmediate(body) }
            let ns = Double(DispatchTime.now().uptimeNanoseconds - start)
            print(String(format: "RADEON3D-THROUGHPUT %@: %.1f ns/pixel", name, ns / Double(iterations * 64 * 64)))
        }
        try run("flat", textured: false, blend: false)
        try run("blend", textured: false, blend: true)
        try run("textured", textured: true, blend: false)
        try run("textured+blend", textured: true, blend: true)
    }

    func testTextureAndTargetHaveIndependentByteOrders() throws {
        let c = card()
        c.put(0x1C38, 1 << 4 | 1 << 12)
        c.put(0x1C50, 1 << 8)
        c.put(0x1C58, 0xC6) // NPOT ARGB8888 with alpha
        c.put(0x1C5C, 0x10000)
        c.put(0x1D04, 3 << 16 | 3)
        c.put(0x1D08, 0) // 32 bytes per row
        c.put(0x1C60, 10 << 10 | 1 << 23) // C = texture color
        c.put(0x1C64, 5 << 8 | 1 << 23)  // C = texture alpha
        for y in 0..<4 { for x in 0..<4 {
            let p = 0x10000 + y * 32 + x * 4
            for (k, byte) in [UInt8(0x33), 0x22, 0x11, 0xFF].enumerated() { c.vram[p + k] = byte }
        } }
        try quad(c, color: 0xFFFF_FFFF, textured: true)
        XCTAssertEqual(pixelBytes(c, x: 1, y: 1), [0x33, 0x22, 0x11, 0xFF])
    }

    func testBlitSourceEndianDoesNotSwapDestinationLanes() throws {
        let lanes = [0, 1, 3, 2]
        for system in [false, true] { for srcEndian in 0..<4 { for control in 0..<4 {
            let c = card(endian: 0)
            c.put(0x146C, 0x42CC_36F3)
            c.put(0x16E8, 0x3FFF_3FFF)
            c.put(0x1428, 1 << 22 | (system ? 0x1000_0000 : 0x10000) >> 10)
            c.put(0x142C, 1 << 22)
            c.put(0x15D4, UInt32(srcEndian)); c.put(0x15D0, UInt32(control))
            c.put(0x14C, 0x1000_1000)
            c.agpTranslate = { $0 }
            c.systemMemory = { _ in 0x1122_3344 }
            for k in 0..<4 { c.vram[0x10000 + k] = UInt8((k + 1) * 0x11) }
            c.put(0x140C, 1); c.put(0x1410, 1)
            try c.drawRectangle()
            for k in 0..<4 {
                // DP_SRC_ENDIAN swaps bus (AGP) sources only, never VRAM-to-VRAM copies.
                XCTAssertEqual(c.vram[k], UInt8(((k ^ (system ? lanes[srcEndian] : 0)) + 1) * 0x11))
            }
        } } }
    }

    func testSolidFillAndMaskedCopyPreserveDestinationColorLanes() throws {
        let c = card(endian: 0)
        c.put(0x16E8, 0x3FFF_3FFF)
        c.put(0x142C, 1 << 22)
        c.put(0x15D0, 2)
        c.put(0x146C, 0x52F0_36D2)
        c.put(0x147C, 0xFF12_3456)
        c.put(0x140C, 1); c.put(0x1410, 1)
        try c.drawRectangle()
        XCTAssertEqual((0..<4).map { c.vram[$0] }, [0x56, 0x34, 0x12, 0xFF])
        c.put(0x146C, 0x12F0_36D2)
        c.put(0x16CC, 0x0000_FF00)
        c.put(0x147C, 0xFFAA_BBCC)
        try c.drawRectangle()
        XCTAssertEqual((0..<4).map { c.vram[$0] }, [0x56, 0xBB, 0x12, 0xFF])
    }
    func testNarrowRowUploadAndOverlappingRedrawFeedTextureWithoutColorCorruption() throws {
        let c = card(endian: 0)
        c.put(0x146C, 0x42CC_36F3)
        c.put(0x16E8, 0x3FFF_3FFF)
        c.put(0x1428, 0x80 | 1 << 22)
        c.put(0x142C, 0x40 | 1 << 22)
        for offset in [0x15B0, 0x1408] {
            try c.writeRegister(offset, width: 4, value: UInt32(96).byteSwapped)
        }
        c.put(0x15D4, 2)
        for y in 0..<4 { for x in 0..<4 {
            let p = 0x20000 + y * 96 + x * 4
            // Already in card byte order: VRAM-to-VRAM copies ignore DP_SRC_ENDIAN.
            for (k, byte) in [UInt8(96), UInt8(64 + y * 16), UInt8(32 + x * 16), UInt8(255)].enumerated() {
                c.vram[p + k] = byte
            }
        } }
        c.put(0x140C, 4); c.put(0x1410, 4)
        try c.drawRectangle()
        // Redraw three pixels one position right inside the uploaded backing store.
        c.put(0x1428, 0x40 | 1 << 22)
        try c.writeRegister(0x15B0, width: 4, value: UInt32(96).byteSwapped)
        c.put(0x15D4, 0)
        c.put(0x141C, 1); c.put(0x140C, 3)
        try c.drawRectangle()
        c.put(0x1C38, 1 << 4 | 1 << 12)
        c.put(0x1C50, 1 << 8)
        c.put(0x1C58, 0xC6)
        c.put(0x1C5C, 0x10000)
        c.put(0x1D04, 3 << 16 | 3)
        c.put(0x1D08, 64) // 96-byte texture rows.
        c.put(0x1C60, 10 << 10 | 1 << 23)
        c.put(0x1C64, 5 << 8 | 1 << 23)
        try quad(c, color: 0xFFFF_FFFF, textured: true)
        for y in 0..<4 {
            for x in 0..<4 {
                let sourceX = max(0, x - 1)
                XCTAssertEqual(pixelBytes(c, x: x, y: y),
                               [96, UInt8(64 + y * 16), UInt8(32 + sourceX * 16), 255])
            }
            XCTAssertEqual(pixelBytes(c, x: 4, y: y), [0, 0, 0, 0])
            XCTAssertEqual((16..<96).map { c.vram[0x10000 + y * 96 + $0] },
                           [UInt8](repeating: 0, count: 80))
        }
    }
    func testTextureFormatEndianPreservesColorAndAlphaDuringBlending() throws {
        // PP_TXFORMAT endian bits 27:26: none, 16-bit, 32-bit, half-dword.
        let lanes = [0, 1, 3, 2]
        for endian in 0..<4 {
            let c = card()
            try quad(c, color: 0xFF20_4060)
            c.put(0x1C38, 1 << 4 | 1 << 12)
            c.put(0x1C50, 1 << 8)
            c.put(0x1C58, 0xC6 | UInt32(endian) << 26)
            c.put(0x1C5C, 0x10000) // TXOFFSET endian remains zero.
            c.put(0x1D04, 3 << 16 | 3)
            c.put(0x1D08, 0)
            c.put(0x1C60, 10 << 10 | 1 << 23)
            c.put(0x1C64, 5 << 8 | 1 << 23)
            c.put(0x1C3C, 6 << 10 | 1)
            c.put(0x1C20, 0x2721_0000)
            for y in 0..<4 { for x in 0..<4 {
                let p = 0x10000 + y * 32 + x * 4
                for (k, byte) in [UInt8(0x30), 0x20, 0x10, 0x80].enumerated() {
                    c.vram[p + (k ^ lanes[endian])] = byte
                }
            } }
            try quad(c, color: 0xFFFF_FFFF, textured: true)
            for y in 0..<4 { for x in 0..<4 {
                XCTAssertEqual(pixelBytes(c, x: x, y: y), [96, 64, 32, 255], "endian \(endian), pixel \(x),\(y)")
            } }
        }
    }
    func testUploadedRGBXTextureIsOpaqueUnlessAlphaInMapIsEnabled() throws {
        for alphaInMap in [false, true] {
            let c = card(endian: 0)
            try quad(c, color: 0xFF20_4060)
            // Upload big-endian window pixels with the 2D source byte swap.
            c.put(0x146C, 0x42CC_36F3)
            c.put(0x16E8, 0x3FFF_3FFF)
            c.put(0x1428, 0x80 | 1 << 22)
            c.put(0x142C, 0x40 | 1 << 22)
            c.put(0x15D4, 2)
            for y in 0..<4 { for x in 0..<4 {
                let p = 0x20000 + y * 64 + x * 4
                for (k, byte) in [UInt8(0x30), 0x20, 0x10, UInt8(x * 64)].enumerated() {
                    c.vram[p + k] = byte
                }
            } }
            c.put(0x140C, 4); c.put(0x1410, 4)
            try c.drawRectangle()
            c.put(0x1C38, 1 << 4 | 1 << 12)
            c.put(0x1C50, 1 << 8)
            c.put(0x1C58, 0x86 | (alphaInMap ? 0x40 : 0))
            c.put(0x1C5C, 0x10000)
            c.put(0x1D04, 3 << 16 | 3)
            c.put(0x1D08, 32)
            c.put(0x1C60, 10 << 10 | 1 << 23)
            c.put(0x1C64, 5 << 8 | 1 << 23)
            c.put(0x1C3C, 6 << 10 | 1)
            c.put(0x1C20, 0x2721_0000)
            try quad(c, color: 0xFFFF_FFFF, textured: true)
            for y in 0..<4 { for x in 0..<4 {
                let alpha = alphaInMap ? x * 64 : 255
                let source: [Float] = [48, 32, 16], under: [Float] = [96, 64, 32]
                let weight = Float(255 - alpha) / 255
                var expected: [UInt8] = (0..<3).map { k -> UInt8 in UInt8((source[k] + under[k] * weight).rounded()) }
                expected.append(255)
                XCTAssertEqual(pixelBytes(c, x: x, y: y), expected, "alpha in map \(alphaInMap), pixel \(x),\(y)")
            } }
            XCTAssertEqual(pixelBytes(c, x: 4, y: 0), [0, 0, 0, 0])
        }
    }

    func testThirdTextureUnitComposites2DUploadsWithIndependentCoordinates() throws {
        for tiled in [false, true] {
            for enabled: UInt32 in [4, 7] {
                let c = card(endian: 0)
                c.put(0x16E8, 0x3FFF_3FFF)
                c.put(0x146C, 0x42CC_36F3)
                c.put(0x15D4, 2)
                for unit in 0..<3 {
                    let base = (unit + 1) * 0x10000
                    c.put(0x1428, 0x100 | 4 << 22)
                    c.put(0x142C, UInt32(base / 1024) | 4 << 22 | (tiled ? 1 << 30 : 0))
                    for y in 0..<4 { for x in 0..<4 {
                        let bgra: [UInt8] = unit == 0 ? [128, 255, 255, 255]
                            : unit == 1 ? [255, 128, 255, 255]
                            : [UInt8(32 + x * 16), UInt8(64 + y * 16), 96, UInt8(128 + x * 16)]
                        for k in 0..<4 { c.vram[0x40000 + y * 256 + x * 4 + k] = bgra[k] }
                    } }
                    c.put(0x140C, 4); c.put(0x1410, 4)
                    try c.drawRectangle()
                    c.put(0x1C58 + unit * 0x18, 0x8000_00C6)
                    c.put(0x1C5C + unit * 0x18, UInt32(base) | (tiled ? 4 : 0))
                    c.put(0x1D04 + unit * 8, 3 << 16 | 3)
                    c.put(0x1D08 + unit * 8, 224)
                    let first = unit == 0 || enabled == 4
                    c.put(0x1C60 + unit * 0x18, first ? UInt32(10 + unit * 2) << 10 | 1 << 23
                          : 2 | UInt32(10 + unit * 2) << 5 | 1 << 23)
                    c.put(0x1C64 + unit * 0x18, first ? UInt32(5 + unit) << 8 | 1 << 23
                          : 1 | UInt32(5 + unit) << 4 | 1 << 23)
                }
                c.put(0x1C38, enabled << 4 | enabled << 12)
                c.put(0x1C50, 7 << 8)
                var body: [UInt32] = [0x8000_0D88, 4 << 16 | 0x35]
                for (x, y) in [(Float(0), Float(0)), (4, 0), (4, 4), (0, 4)] {
                    body += [x.bitPattern, y.bitPattern, Float(0).bitPattern, 0xFFFF_FFFF,
                             x.bitPattern, y.bitPattern, x.bitPattern, y.bitPattern,
                             (2 * y).bitPattern, (2 * x).bitPattern, Float(2).bitPattern]
                }
                try c.drawImmediate(body)
                for y in 0..<4 { for x in 0..<4 {
                    let scale: Float = enabled == 7 ? 128.0 / 255 : 1
                    let expected: [UInt8] = [UInt8((Float(32 + y * 16) * scale).rounded()),
                                            UInt8((Float(64 + x * 16) * scale).rounded()), 96, UInt8(128 + y * 16)]
                    XCTAssertEqual(pixelBytes(c, x: x, y: y), expected,
                                   "units \(enabled), tiled \(tiled), pixel \(x),\(y)")
                } }
                XCTAssertEqual(pixelBytes(c, x: 4, y: 0), [0, 0, 0, 0])
                XCTAssertEqual(pixelBytes(c, x: 0, y: 4), [0, 0, 0, 0])
            }
        }
    }

    func testTextureScratchPreservesDisabledUnitsAcrossDraws() throws {
        let c = card(endian: 0)
        c.put(0x1C50, 7 << 8)
        for unit in 0..<3 {
            c.put(0x1C58 + unit * 0x18, 0xC6)
            c.put(0x1C5C + unit * 0x18, UInt32((unit + 1) * 0x10000))
            c.put(0x1D04 + unit * 8, 3 << 16 | 3)
            c.put(0x1D08 + unit * 8, 0)
            for y in 0..<4 { for x in 0..<4 {
                let address = (unit + 1) * 0x10000 + y * 32 + x * 4
                let bytes = [UInt8(16 + x * 8), UInt8(32 + y * 8), UInt8(64 + unit * 16), UInt8(128 + x * 8)]
                for k in 0..<4 { c.vram[address + k] = bytes[k] }
            } }
        }
        var body: [UInt32] = [0x8000_0588, 4 << 16 | 0x35]
        for (x, y) in [(Float(0), Float(0)), (4, 0), (4, 4), (0, 4)] {
            body += [x.bitPattern, y.bitPattern, Float(0).bitPattern, 0xFFFF_FFFF,
                     x.bitPattern, y.bitPattern, x.bitPattern, y.bitPattern, x.bitPattern, y.bitPattern]
        }
        for enabled in stride(from: 7, through: 0, by: -1) {
            for selected in 0..<3 {
                c.put(0x1C38, UInt32(enabled) << 4 | 1 << 12)
                c.put(0x1C60, UInt32(10 + selected * 2) << 10 | 1 << 23)
                c.put(0x1C64, UInt32(5 + selected) << 8 | 1 << 23)
                try c.drawImmediate(body)
                for y in 0..<4 { for x in 0..<4 {
                    let expected: [UInt8] = enabled & (1 << selected) == 0 ? [0, 0, 0, 255]
                        : [UInt8(16 + x * 8), UInt8(32 + y * 8), UInt8(64 + selected * 16), UInt8(128 + x * 8)]
                    XCTAssertEqual(pixelBytes(c, x: x, y: y), expected,
                                   "enabled \(enabled), selected \(selected), pixel \(x),\(y)")
                } }
                XCTAssertEqual(pixelBytes(c, x: 4, y: 0), [0, 0, 0, 0])
            }
        }
    }

    func testEnabledTextureUnitsKeepIndependentCoordinates() throws {
        let c = card(endian: 0)
        c.put(0x1C50, 7 << 8)
        for unit in 0..<3 {
            c.put(0x1C58 + unit * 0x18, 0xC6)
            c.put(0x1C5C + unit * 0x18, UInt32((unit + 1) * 0x10000))
            c.put(0x1D04 + unit * 8, 3 << 16 | 3)
            c.put(0x1D08 + unit * 8, 0)
            for y in 0..<4 { for x in 0..<4 {
                let address = (unit + 1) * 0x10000 + y * 32 + x * 4
                for (k, byte) in [UInt8(x * 32), UInt8(y * 32), UInt8(64 + unit * 32), UInt8(255)].enumerated() {
                    c.vram[address + k] = byte
                }
            } }
        }
        var body: [UInt32] = [0x588, 4 << 16 | 0x35]
        for (x, y) in [(Float(0), Float(0)), (4, 0), (4, 4), (0, 4)] {
            body += [x.bitPattern, y.bitPattern, 0xFFFF_FFFF,
                     x.bitPattern, y.bitPattern, y.bitPattern, x.bitPattern,
                     (4 - x).bitPattern, (4 - y).bitPattern]
        }
        for enabled in 0..<8 { for selected in 0..<3 {
            c.put(0x1C38, UInt32(enabled) << 4 | 1 << 12)
            c.put(0x1C60, UInt32(10 + selected * 2) << 10)
            c.put(0x1C64, UInt32(5 + selected) << 8)
            try c.drawImmediate(body)
            for y in 0..<4 { for x in 0..<4 {
                let tx = selected == 0 ? x : selected == 1 ? y : 3 - x
                let ty = selected == 0 ? y : selected == 1 ? x : 3 - y
                let expected: [UInt8] = enabled & (1 << selected) == 0 ? [0, 0, 0, 255]
                    : [UInt8(tx * 32), UInt8(ty * 32), UInt8(64 + selected * 32), 255]
                XCTAssertEqual(pixelBytes(c, x: x, y: y), expected,
                               "enabled=\(enabled) selected=\(selected) pixel=\(x),\(y)")
            } }
        } }
    }

    func testCombinerSetupTracksStageMasksAndRegisterChanges() throws {
        let c = card(endian: 0)
        for pass in 0..<2 {
            for enabled in 0..<8 {
                var expected: UInt32 = 0xA123_4567
                for stage in 0..<3 {
                    let factor = UInt32(0x8040_2010) + UInt32(stage * 0x10101010 + pass * 0x08080808)
                    c.put(0x1C68 + stage * 0x18, factor)
                    // First pass selects the factor; second selects its complement.
                    c.put(0x1C60 + stage * 0x18, 8 << 10 | UInt32(pass) << 17)
                    c.put(0x1C64 + stage * 0x18, 4 << 8 | UInt32(pass) << 17)
                    if enabled & (1 << stage) != 0 { expected = pass == 0 ? factor : ~factor }
                }
                c.put(0x1C38, UInt32(enabled) << 12)
                try quad(c, color: 0xA123_4567)
                let bytes = (0..<4).map { UInt8(truncatingIfNeeded: expected >> (8 * $0)) }
                for y in 0..<4 { for x in 0..<4 {
                    XCTAssertEqual(pixelBytes(c, x: x, y: y), bytes,
                                   "pass \(pass), stages \(enabled), pixel \(x),\(y)")
                } }
                XCTAssertEqual(pixelBytes(c, x: 4, y: 0), [0, 0, 0, 0])
            }
        }
    }

    func testRenderTargetFormatsPreserveMaskedAndBlendedPixels() throws {
        for format: UInt32 in [3, 4, 6, 15] {
            let bytes = format == 6 ? 4 : 2
            let fullMask: UInt32 = bytes == 4 ? .max : 0xFFFF
            func packed(_ color: UInt32) -> UInt32 {
                func q(_ shift: UInt32, _ bits: UInt32) -> UInt32 {
                    UInt32((Float(color >> shift & 255) / 255 * Float((1 << bits) - 1)).rounded())
                }
                switch format {
                case 3: return (color >> 24 >= 128 ? 0x8000 : 0) | q(16, 5) << 10 | q(8, 5) << 5 | q(0, 5)
                case 4: return q(16, 5) << 11 | q(8, 6) << 5 | q(0, 5)
                case 15: return q(24, 4) << 12 | q(16, 4) << 8 | q(8, 4) << 4 | q(0, 4)
                default: return color
                }
            }
            for endian in UInt32(0)...3 { for tiled in [false, true] {
                let c = card(endian: endian, tiled: tiled)
                let base = 1024, pitch = 64 * bytes, lane = 0 // COLORENDIAN does not swap 3D engine writes
                c.put(0x1C40, UInt32(base))
                let initial = (0..<8192).map { UInt8(truncatingIfNeeded: $0 * 37 + 19) }
                for mask: UInt32 in [.max, fullMask, 0x5AC3, 0] {
                    for blend in [false, true] {
                        for i in initial.indices { c.vram[i] = initial[i] }
                        c.put(0x1C3C, format << 10 | 2 | (blend ? 1 : 0))
                        c.put(0x1D84, mask)
                        // ZERO source + ONE destination must preserve the packed target.
                        c.put(0x1C20, 0x2120_0000)
                        try quad(c, color: 0xB76D_39E1)
                        var expected = initial
                        for y in 0..<4 { for x in 0..<4 {
                            let relative = y * pitch + x * bytes
                            let address = base + (tiled ? ATIRadeon7000.macroTiled(relative, pitch: pitch) : relative)
                            for k in 0..<bytes {
                                let at = (address + k) ^ lane
                                let bits = UInt8(truncatingIfNeeded: mask >> (8 * k))
                                let value = UInt8(truncatingIfNeeded: packed(0xB76D_39E1) >> (8 * k))
                                if !blend { expected[at] = value & bits | initial[at] & ~bits }
                            }
                        } }
                        XCTAssertEqual((0..<8192).map { c.vram[$0] }, expected,
                                       "format \(format), endian \(endian), tiled \(tiled), mask \(mask), blend \(blend)")
                    }
                }
            } }
        }
    }

    func test32BitRenderTargetStoresAtVRAMEndPreserveNeighbors() throws {
        let end = ATIRadeon7000.vramSize
        let initial = (0..<32).map { UInt8($0 * 7 + 3) }
        for endian: UInt32 in 0...3 {
            let c = card(endian: endian)
            let lane = 0 // COLORENDIAN does not swap 3D engine writes
            for base in [end - 16, end - 15] {
                c.put(0x1C40, UInt32(base))
                for mask: UInt32 in [.max, 0x5AC3_96E1, 0] {
                    for blend in [false, true] {
                        for i in initial.indices { c.vram[end - 32 + i] = initial[i] }
                        c.put(0x1C3C, 6 << 10 | 2 | (blend ? 1 : 0))
                        c.put(0x1D84, mask)
                        c.put(0x1C20, 0x2120_0000) // ZERO source + ONE destination.
                        try quad(c, color: 0xB76D_39E1)
                        var expected = initial
                        for x in 0..<4 {
                            let address = base + x * 4
                            guard address + 4 <= end else { continue }
                            for k in 0..<4 {
                                let at = ((address + k) ^ lane) - (end - 32)
                                let bits = UInt8(truncatingIfNeeded: mask >> (8 * k))
                                let value = UInt8(truncatingIfNeeded: UInt32(0xB76D_39E1) >> (8 * k))
                                if !blend { expected[at] = value & bits | initial[at] & ~bits }
                            }
                        }
                        XCTAssertEqual((0..<32).map { c.vram[end - 32 + $0] }, expected,
                                       "base=\(base) endian=\(endian) mask=\(mask) blend=\(blend)")
                    }
                }
            }
        }
    }

    func testBlended32BitTargetReadsDestinationAtVRAMEnd() throws {
        let end = ATIRadeon7000.vramSize
        let initial = (0..<32).map { UInt8($0 * 5 + 17) }
        let source: [UInt8] = [0xA0, 0x20, 0x40, 0x80] // B, G, R, A
        for endian: UInt32 in 0...3 {
            let c = card(endian: endian)
            let lane = 0 // COLORENDIAN does not swap 3D engine writes
            c.put(0x1C3C, 6 << 10 | 1)
            c.put(0x1C20, 0x2121_0000) // ONE source + ONE destination
            c.put(0x1C40, UInt32(end - 16))
            for i in initial.indices { c.vram[end - 32 + i] = initial[i] }
            try quad(c, color: 0x8040_20A0)
            var expected = initial
            for x in 0..<4 { for k in 0..<4 {
                let at = 16 + x * 4 + (k ^ lane)
                expected[at] = UInt8(min(255, Int(source[k]) + Int(initial[at])))
            } }
            XCTAssertEqual((0..<32).map { c.vram[end - 32 + $0] }, expected, "endian=\(endian)")
            // ZERO source + ONE destination: every covered pixel is unchanged.
            c.put(0x1C20, 0x2120_0000)
            try quad(c, color: 0)
            XCTAssertEqual((0..<32).map { c.vram[end - 32 + $0] }, expected, "no-op blend, endian=\(endian)")
        }
    }

    func testVRAMTextureMatchesAGPForEverySupportedFormatAndByteOrder() throws {
        let local = card(endian: 0), remote = card(endian: 0)
        let data = (0..<2048).map { UInt8(truncatingIfNeeded: $0 * 37 + ($0 >> 3)) }
        for c in [local, remote] {
            c.put(0x148, 0x81FF_8000) // Relocated framebuffer, including the target.
            c.put(0x1C40, 0x8000_0000)
            c.put(0x1C38, 1 << 4 | 1 << 12)
            c.put(0x1C50, 1 << 8)
            c.put(0x1D04, 3 << 16 | 3); c.put(0x1D08, 224)
            c.put(0x1C60, 10 << 10 | 1 << 23); c.put(0x1C64, 5 << 8 | 1 << 23)
        }
        for i in data.indices { local.vram[0x10000 + i] = data[i] }
        remote.put(0x14C, 0x1000_1000)
        remote.agpTranslate = { _ in 0x3000 }
        remote.systemMemory = { address in
            (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(data[Int(address & 0xFFF) + $1]) }
        }
        for format: UInt32 in 0...8 { for formatEndian: UInt32 in 0...3 {
            for offsetEndian: UInt32 in 0...3 { for tiled in [false, true] {
                for linear in [false, true] {
                    for c in [local, remote] {
                        c.put(0x1C58, 0xC0 | format | formatEndian << 26)
                        c.put(0x1C54, linear ? 1 : 0)
                    }
                    local.put(0x1C5C, 0x8001_0000 | offsetEndian | (tiled ? 4 : 0))
                    remote.put(0x1C5C, 0x1000_0000 | offsetEndian | (tiled ? 4 : 0))
                    try quad(local, color: .max, textured: true)
                    try quad(remote, color: .max, textured: true)
                    XCTAssertEqual((0..<1024).map { local.vram[$0] }, (0..<1024).map { remote.vram[$0] },
                                   "format \(format), format endian \(formatEndian), offset endian \(offsetEndian), tiled \(tiled), linear \(linear)")
                }
            } }
        } }
    }

    func testTextureAddressModesMatchCoordinateReference() throws {
        let c = card(endian: 0)
        c.put(0x1C38, 1 << 4 | 1 << 12); c.put(0x1C50, 1 << 8)
        c.put(0x1C58, 0xC6); c.put(0x1C5C, 0x10000)
        c.put(0x1D40, 0xFF11_2233)
        c.put(0x1C60, 10 << 10); c.put(0x1C64, 5 << 8)
        func coordinate(_ value: Int, _ size: Int, _ mode: Int) -> Int? {
            switch mode {
            case 0: return ((value % size) + size) % size
            case 1:
                let p = ((value % (size * 2)) + size * 2) % (size * 2)
                return p < size ? p : size * 2 - 1 - p
            case 4, 5: return value < 0 || value >= size ? nil : value
            default: return min(max(value, 0), size - 1)
            }
        }
        for size in [1, 3, 4] {
            c.put(0x1D04, UInt32((size - 1) << 16 | (size - 1))); c.put(0x1D08, 0)
            for y in 0..<size { for x in 0..<size {
                let address = 0x10000 + y * 32 + x * 4
                for (k, byte) in [UInt8(32 + x * 16), UInt8(64 + y * 16), UInt8(128), UInt8(255)].enumerated() {
                    c.vram[address + k] = byte
                }
            } }
            for modeS in 0..<8 { for modeT in 0..<8 {
                c.put(0x1C54, UInt32(modeS << 23 | modeT << 27))
                for (s, t) in [(-9, 9), (-1, 0), (0, -1), (0, 0), (size - 1, size - 1), (size, size), (9, -9),
                               (-2 * size - 1, 2 * size + 1), (-2 * size, 2 * size), (-size, size),
                               (2 * size - 1, -2 * size + 1), (-1025, 1025)] {
                    var body: [UInt32] = [0x88, 4 << 16 | 0x35]
                    for (x, y) in [(Float(0), Float(0)), (4, 0), (4, 4), (0, 4)] {
                        body += [x.bitPattern, y.bitPattern, 0xFFFF_FFFF,
                                 (Float(s) + 0.25).bitPattern, (Float(t) + 0.25).bitPattern]
                    }
                    try c.drawImmediate(body)
                    var expected: [UInt8] = [0x33, 0x22, 0x11, 255]
                    if let tx = coordinate(s, size, modeS), let ty = coordinate(t, size, modeT) {
                        expected = [UInt8(32 + tx * 16), UInt8(64 + ty * 16), 128, 255]
                    }
                    XCTAssertEqual(pixelBytes(c, x: 1, y: 1), expected,
                                   "size=\(size) modes=\(modeS),\(modeT) coordinates=\(s),\(t)")
                }
            } }
        }
    }

    func testTextureFetchTracksFramebufferRelocationBetweenDraws() throws {
        let c = card(endian: 0)
        c.put(0x1C38, 1 << 4 | 1 << 12); c.put(0x1C50, 1 << 8)
        c.put(0x1C58, 0xC6); c.put(0x1C5C, 0x8001_0000)
        c.put(0x1D04, 3 << 16 | 3); c.put(0x1D08, 0)
        c.put(0x1C60, 10 << 10); c.put(0x1C64, 5 << 8)
        c.put(0x14C, 0x8001_8001)
        c.agpTranslate = { _ in 0x3000 }
        var reads = 0
        c.systemMemory = { _ in reads += 1; return 0x1122_3344 }
        for y in 0..<4 { for x in 0..<4 {
            for (k, byte) in [UInt8(0x55), 0x66, 0x77, 0x88].enumerated() {
                c.vram[0x10000 + y * 32 + x * 4 + k] = byte
            }
        } }
        for linear in [false, true] {
            c.put(0x1C54, linear ? 1 : 0)
            for local in [true, false, true] {
                c.put(0x148, local ? 0x81FF_8000 : 0x01FF_0000)
                c.put(0x1C40, local ? 0x8000_0000 : 0)
                reads = 0
                try quad(c, color: .max, textured: true)
                for y in 0..<4 { for x in 0..<4 {
                    XCTAssertEqual(pixelBytes(c, x: x, y: y),
                                   local ? [0x55, 0x66, 0x77, 0x88] : [0x11, 0x22, 0x33, 0x44],
                                   "local=\(local) linear=\(linear) pixel=\(x),\(y)")
                } }
                XCTAssertEqual(reads, local ? 0 : linear ? 64 : 16)
            }
        }
    }

    func test32BitTextureFetchAtFinalVRAMWordMatchesByteReference() throws {
        for system in [false, true] {
        let c = card(endian: 0)
        let base = system ? 0x1000_0FE0 : ATIRadeon7000.vramSize - 32
        c.put(0x1C38, 1 << 4 | 1 << 12); c.put(0x1C50, 1 << 8)
        c.put(0x1D04, 7); c.put(0x1D08, 0)
        c.put(0x1C60, 10 << 10); c.put(0x1C64, 5 << 8)
        let data = (0..<32).map { UInt8($0 * 7 + 3) }
        var reads = 0
        if system {
            c.put(0x14C, 0x1000_1000)
            c.agpTranslate = { _ in 0x3000 }
            c.systemMemory = { address in
                reads += 1
                XCTAssertEqual(address & 3, 0)
                XCTAssertTrue(address >= 0x3FE0 && address <= 0x3FFC)
                return (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(data[Int(address & 31) + $1]) }
            }
        } else {
            for i in data.indices { c.vram[base + i] = data[i] }
        }
        for format: UInt32 in [6, 7] { for formatEndian in 0..<4 {
            for offsetEndian in 0..<4 { for linear in [false, true] {
                c.put(0x1C58, 0xC0 | format | UInt32(formatEndian) << 26)
                c.put(0x1C5C, UInt32(base) | UInt32(offsetEndian))
                c.put(0x1C54, linear ? 1 : 0)
                for tx in [0, 7] {
                    var body: [UInt32] = [0x88, 4 << 16 | 0x35]
                    for (x, y) in [(Float(0), Float(0)), (4, 0), (4, 4), (0, 4)] {
                        body += [x.bitPattern, y.bitPattern, 0xFFFF_FFFF,
                                 (Float(tx) + 0.5).bitPattern, Float(0.5).bitPattern]
                    }
                    reads = 0
                    try c.drawImmediate(body)
                    XCTAssertEqual(reads, system ? (linear ? 64 : 16) : 0)
                    let lanes = [0, 1, 3, 2]
                    let offsetLane = offsetEndian == 1 ? 3 : offsetEndian >= 2 ? 2 : 0
                    let bytes = (0..<4).map { data[tx * 4 + ($0 ^ lanes[formatEndian] ^ offsetLane)] }
                    let expected = format == 6 ? bytes : [bytes[1], bytes[2], bytes[3], bytes[0]]
                    for y in 0..<4 { for x in 0..<4 {
                        XCTAssertEqual(pixelBytes(c, x: x, y: y), expected,
                                       "system=\(system) format=\(format) endian=\(formatEndian),\(offsetEndian) linear=\(linear) tx=\(tx)")
                    } }
                }
            } }
        } }
    }

    }

    func testTextureFetchCrossesFramebufferAndVRAMEnds() throws {
        for beyondVRAM in [false, true] {
            let c = card(endian: 0)
            let end = ATIRadeon7000.vramSize
            // Either the next row is AGP, or it is still in the framebuffer
            // aperture but beyond physical VRAM and must read as zero.
            c.put(0x148, beyondVRAM ? 0x83FF_8000 : 0x81FF_8000)
            c.put(0x1C40, 0x8000_0000)
            c.put(0x1C38, 1 << 4 | 1 << 12); c.put(0x1C50, 1 << 8)
            c.put(0x1C58, 0xC6); c.put(0x1C5C, 0x81FF_FFE0)
            c.put(0x1D04, 3 << 16 | 3); c.put(0x1D08, 0)
            c.put(0x1C60, 10 << 10 | 1 << 23); c.put(0x1C64, 5 << 8 | 1 << 23)
            for i in (end - 32)..<end { c.vram[i] = 0x55 }
            c.put(0x14C, 0x8200_8200)
            c.agpTranslate = { _ in 0x3000 }
            var reads = 0
            c.systemMemory = { _ in reads += 1; return 0x1122_3344 }
            try quad(c, color: .max, textured: true)
            for y in 0..<4 { for x in 0..<4 {
                let expected: [UInt8] = y == 0 ? [0x55, 0x55, 0x55, 0x55]
                    : beyondVRAM ? [0, 0, 0, 0] : [0x11, 0x22, 0x33, 0x44]
                XCTAssertEqual(pixelBytes(c, x: x, y: y), expected)
            } }
            XCTAssertEqual(reads, beyondVRAM ? 0 : 12)
        }
    }

    func testAGPTextureEndianAcrossNoncontiguousPagesAndTexelSizes() throws {
        for (format, bytes) in [(UInt32(0), 1), (1, 2), (6, 4)] {
            for endian in 0..<4 {
                let c = card()
                c.put(0x14C, 0x1000_1000)
                c.put(0x170, 0x2000_0000)
                c.put(0x1C38, 1 << 4 | 1 << 12)
                c.put(0x1C50, 1 << 8)
                c.put(0x1C58, 0xC0 | format | UInt32(endian) << 26)
                c.put(0x1C5C, 0x1000_0FE0)
                c.put(0x1D04, 3 << 16 | 3)
                c.put(0x1D08, 64) // 96-byte rows cross an AGP page after row zero.
                c.put(0x1C60, 10 << 10 | 1 << 23)
                c.put(0x1C64, 5 << 8 | 1 << 23)
                var memory: [UInt32: UInt8] = [:]
                var expected: [[UInt8]] = []
                for y in 0..<4 { for x in 0..<4 {
                    let intensity = UInt8(24 + y * 16 + x * 3)
                    let alpha = bytes == 1 ? intensity : UInt8(128 + y * 8 + x)
                    let texel: [UInt8] = bytes == 1 ? [intensity]
                        : bytes == 2 ? [intensity, alpha]
                        : [intensity, intensity + 16, intensity + 32, alpha]
                    expected.append(bytes == 4 ? [intensity, intensity + 16, intensity + 32, alpha]
                                    : [intensity, intensity, intensity, alpha])
                    for k in 0..<bytes {
                        let offset = 0xFE0 + ((y * 96 + x * bytes + k) ^ [0, 1, 3, 2][endian])
                        let physical = UInt32(offset < 4096 ? 0x9000 : 0x3000) + UInt32(offset & 0xFFF)
                        memory[physical] = texel[k]
                    }
                } }
                var translated: Set<UInt32> = []
                c.agpTranslate = { address in
                    translated.insert(address)
                    XCTAssertTrue(address == 0x2000_0000 || address == 0x2000_1000)
                    return address == 0x2000_0000 ? 0x9000 : 0x3000
                }
                var reads = 0
                c.systemMemory = { address in
                    reads += 1
                    XCTAssertEqual(address & 3, 0)
                    return (0..<4).reduce(UInt32(0)) { word, k in
                        word << 8 | UInt32(memory[address + UInt32(k)] ?? 0xED)
                    }
                }
                try quad(c, color: 0xFFFF_FFFF, textured: true)
                XCTAssertEqual(reads, 16)
                XCTAssertEqual(translated, [0x2000_0000, 0x2000_1000])
                for y in 0..<4 { for x in 0..<4 {
                    XCTAssertEqual(pixelBytes(c, x: x, y: y), expected[y * 4 + x],
                                   "format \(format), endian \(endian), pixel \(x),\(y)")
                } }
                XCTAssertEqual(pixelBytes(c, x: 4, y: 0), [0, 0, 0, 0])
                XCTAssertEqual(pixelBytes(c, x: 0, y: 4), [0, 0, 0, 0])
                // A later draw must fetch changed memory rather than reuse texel data.
                for address in Array(memory.keys) { memory[address] = 0 }
                reads = 0
                try quad(c, color: .max, textured: true)
                XCTAssertEqual(reads, 16)
                for y in 0..<4 { for x in 0..<4 {
                    XCTAssertEqual(pixelBytes(c, x: x, y: y), [0, 0, 0, 0])
                } }
            }
        }
    }
}
