import XCTest
@testable import BeigeBoxCore

final class Rage128BrushTests: XCTestCase {
    private let mmio: UInt32 = 0x9400_0000
    private let rows: [UInt8] = [0x01, 0x12, 0x24, 0x48, 0x90, 0xA5, 0x5A, 0x81]
    private let foreground: UInt32 = 0xA1B2_C3D4
    private let background: UInt32 = 0x1234_5678

    private func set(_ card: ATIRage128Pro, _ offset: UInt32, _ value: UInt32) throws {
        try card.memoryWrite(mmio + offset, width: 4, value: value.byteSwapped)
    }

    private func get(_ card: ATIRage128Pro, _ offset: UInt32) throws -> UInt32 {
        try card.memoryRead(mmio + offset, width: 4).byteSwapped
    }

    private func configured(depth: UInt32 = 6, transparent: Bool = false, lsb: Bool = true,
                            rop: UInt32 = 0xF0) throws -> ATIRage128Pro {
        let card = ATIRage128Pro()
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 0x14, width: 4, value: UInt32(0x1000).byteSwapped)
        try card.write(offset: 4, width: 1, value: 3)
        try set(card, 0x16E4, 2)
        try set(card, 0x16E8, 0x000F_000F)
        let master: UInt32 = 0x7200_3000 | depth << 8 | rop << 16
        try set(card, 0x146C, master | (transparent ? 0x10 : 0) | (lsb ? 0x4000 : 0))
        try set(card, 0x147C, foreground)
        try set(card, 0x1478, background)
        for half in 0..<2 {
            let word = (0..<4).reduce(UInt32(0)) { $0 | UInt32(rows[half * 4 + $1]) << ($1 * 8) }
            try set(card, UInt32(0x1480 + half * 4), word)
        }
        return card
    }

    private func load(_ card: ATIRage128Pro, _ index: Int, bytes: Int = 4) -> UInt32 {
        (0..<bytes).reduce(UInt32(0)) { $0 | UInt32(card.vram[index * bytes + $1]) << ($1 * 8) }
    }

    func testOpaquePatternAtEveryDepthBitOrderAndPhase() throws {
        for (depth, bytes): (UInt32, Int) in [(2, 1), (3, 2), (4, 2), (6, 4)] {
            let mask: UInt32 = bytes == 4 ? .max : (1 << (bytes * 8)) - 1
            for lsb in [false, true] {
                let card = try configured(depth: depth, lsb: lsb)
                for oy in 0..<8 { for ox in 0..<8 {
                    try set(card, 0x1474, UInt32(oy << 8 | ox))
                    try set(card, 0x143C, 16 << 16 | 16)
                    for y in 0..<16 { for x in 0..<16 {
                        let column = (x + ox) % 8
                        let bit = lsb ? column : 7 - column
                        let on = rows[(y + oy) % 8] & (1 << bit) != 0
                        XCTAssertEqual(load(card, y * 16 + x, bytes: bytes), (on ? foreground : background) & mask)
                    } }
                } }
                XCTAssertEqual(card.drawCount, 64)
            }
        }
    }

    func testTransparentPatternClippingDirectionsROPAndWriteMask() throws {
        for direction: UInt32 in 0...3 {
            let card = try configured(transparent: true, rop: 0x5A) // Pattern XOR destination.
            card.vram.update(repeating: 0x55, count: 16 * 16 * 4)
            try set(card, 0x1474, 0x0503)
            try set(card, 0x16EC, 2 << 16 | 3)
            try set(card, 0x16F0, 11 << 16 | 12)
            try set(card, 0x16CC, 0x00FF_00FF)
            try set(card, 0x16C0, direction)
            let x: UInt32 = direction & 1 == 0 ? 15 : 0
            let y: UInt32 = direction & 2 == 0 ? 15 : 0
            try set(card, 0x1438, y << 16 | x)
            try set(card, 0x143C, 16 << 16 | 16)
            for py in 0..<16 { for px in 0..<16 {
                let on = rows[(py + 5) % 8] & (1 << ((px + 3) % 8)) != 0
                let changed = on && (3...12).contains(px) && (2...11).contains(py)
                let expected: UInt32 = changed ? 0x5555_5555 ^ (foreground & 0x00FF_00FF) : 0x5555_5555
                XCTAssertEqual(load(card, py * 16 + px), expected)
            } }
        }
    }

    func testTransparencyStillAppliesToPatternIndependentROPAndSourceComparison() throws {
        let card = try configured(depth: 2, transparent: true, rop: 0xCC)
        try set(card, 0x15AC, 0x1000)
        for x in 0..<16 { card.vram[0x1000 + x] = x == 8 ? 0x42 : 0x23 }
        try set(card, 0x15C4, 0x23)
        try set(card, 0x15C0, 0x0100_0004)
        try set(card, 0x143C, 1 << 16 | 16)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 16)), [0x23] + Array(repeating: 0, count: 15))
        // Opaque brush bits are irrelevant to a source-copy ROP.
        try set(card, 0x16C4, 0x4003_0002)
        try set(card, 0x15C0, 0)
        try set(card, 0x143C, 1 << 16 | 16)
        for x in 0..<16 { XCTAssertEqual(card.vram[x], x == 8 ? 0x42 : 0x23) }
    }

    func testMirrorIndirectIOPM4PartialWriteRejectionAndReset() throws {
        let card = try configured(depth: 2)
        try set(card, 0x3474, 0x0102)
        try card.ioWrite(0x1000, width: 4, value: UInt32(0x1480).byteSwapped)
        try card.ioWrite(0x1004, width: 4, value: UInt32.max)
        try set(card, 0x0704, 0x1000_0000)
        for word: UInt32 in [0x1484 / 4, .max] { try set(card, 0x1000, word) }
        XCTAssertEqual(try get(card, 0x1474), 0x0102)
        XCTAssertEqual(try get(card, 0x3480), .max)
        XCTAssertEqual(try get(card, 0x1484), .max)
        for word: UInt32 in [0x143C / 4, 8 << 16 | 8] { try set(card, 0x1004, word) }
        for y in 0..<8 { for x in 0..<8 { XCTAssertEqual(card.vram[y * 16 + x], 0xD4) } }
        for offset: UInt32 in [0x1474, 0x1478, 0x147C, 0x1480, 0x1484] {
            let old = try get(card, offset)
            XCTAssertThrowsError(try card.memoryWrite(mmio + offset, width: 1, value: 0))
            XCTAssertEqual(try get(card, offset), old)
        }
        card.reset()
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 4, width: 1, value: 2)
        for offset: UInt32 in [0x1474, 0x1478, 0x147C, 0x1480, 0x1484] { XCTAssertEqual(try get(card, offset), 0) }
        XCTAssertEqual(card.vram[0], 0xD4)
        XCTAssertEqual(card.drawCount, 0)
    }

    func testUnsupportedBrushOffsetsAndSurfacesRejectAtomicallyThenRecover() throws {
        let card = try configured(depth: 2)
        for (offset, invalid, restored): (UInt32, UInt32, UInt32) in [
            (0x1474, 8, 0), (0x1474, 0x800, 0), (0x1474, .max, 0),
            (0x16C4, 0x4003_0A02, 0x4003_0002),
            (0x1408, 0x10002, 2), (0x1404, UInt32(ATIRage128Pro.vramSize - 16), 0)
        ] {
            try set(card, offset, invalid)
            XCTAssertThrowsError(try set(card, 0x143C, 8 << 16 | 8))
            XCTAssertEqual(try get(card, 0x143C), 0)
            XCTAssertEqual(card.drawCount, 0)
            XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 256)), Array(repeating: 0, count: 256))
            try set(card, offset, restored)
        }
        try set(card, 0x143C, 1 << 16 | 2)
        XCTAssertEqual(card.vram[0], 0xD4)
        XCTAssertEqual(card.vram[1], 0x78)
        XCTAssertEqual(card.drawCount, 1)
    }

    func testNegativeOriginClippingAndZeroMask() throws {
        let card = try configured(depth: 2)
        try set(card, 0x1438, 0x3FFF_3FFE) // (-2, -1), clipped to the surface.
        try set(card, 0x143C, 4 << 16 | 5)
        for y in 0..<3 { for x in 0..<3 {
            XCTAssertEqual(card.vram[y * 16 + x], rows[y] & (1 << x) != 0 ? 0xD4 : 0x78)
        } }
        let before = Array(UnsafeBufferPointer(start: card.vram, count: 256))
        try set(card, 0x16CC, 0)
        try set(card, 0x147C, 0)
        try set(card, 0x1478, 0)
        try set(card, 0x143C, 4 << 16 | 5)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 256)), before)
    }
}
