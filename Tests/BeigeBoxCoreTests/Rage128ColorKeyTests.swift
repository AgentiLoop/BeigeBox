import XCTest
@testable import BeigeBoxCore

final class Rage128ColorKeyTests: XCTestCase {
    private let mmio: UInt32 = 0x9400_0000
    private let io: UInt32 = 0x1000
    private let source = 0x1000

    private func set(_ card: ATIRage128Pro, _ offset: UInt32, _ value: UInt32) throws {
        try card.memoryWrite(mmio + offset, width: 4, value: value.byteSwapped)
    }

    private func get(_ card: ATIRage128Pro, _ offset: UInt32) throws -> UInt32 {
        try card.memoryRead(mmio + offset, width: 4).byteSwapped
    }

    private func configured(depth: UInt32 = 6, rop: UInt32 = 0xCC) throws -> ATIRage128Pro {
        let card = ATIRage128Pro()
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 0x14, width: 4, value: io.byteSwapped)
        try card.write(offset: 4, width: 1, value: 3)
        try set(card, 0x16E4, 2) // Sixteen pixels per row.
        try set(card, 0x16E8, 0x000F_000F)
        try set(card, 0x146C, 0x7200_30D0 | depth << 8 | rop << 16)
        try set(card, 0x15AC, UInt32(source))
        return card
    }

    private func store(_ card: ATIRage128Pro, _ address: Int, _ value: UInt32, bytes: Int = 4) {
        for lane in 0..<bytes { card.vram[address + lane] = UInt8(truncatingIfNeeded: value >> (lane * 8)) }
    }

    private func load(_ card: ATIRage128Pro, _ address: Int, bytes: Int = 4) -> UInt32 {
        (0..<bytes).reduce(UInt32(0)) { $0 | UInt32(card.vram[address + $1]) << ($1 * 8) }
    }

    func testEqualityInequalityDisabledAndMaskedComparisonAtEveryDepth() throws {
        for (depth, bytes): (UInt32, Int) in [(2, 1), (3, 2), (4, 2), (6, 4)] {
            let card = try configured(depth: depth)
            let pixelMask: UInt32 = bytes == 1 ? 0xFF : bytes == 2 ? 0xFFFF : .max
            let key: UInt32 = 0xABCD_1234 & pixelMask
            let values: [UInt32] = [key, key ^ 1, key ^ 0x80, key ^ 0x10]
            for (index, value) in values.enumerated() { store(card, source + index * bytes, value, bytes: bytes) }
            try set(card, 0x15C4, key)
            for mask: UInt32 in [pixelMask, 0x0F, 0] {
                try set(card, 0x15CC, mask)
                for control: UInt32 in [0, 0x0100_0004, 0x0100_0005] {
                    try set(card, 0x15C0, control)
                    for index in 0..<4 { store(card, index * bytes, 0x55, bytes: bytes) }
                    try set(card, 0x143C, 1 << 16 | 4)
                    for (index, value) in values.enumerated() {
                        let equal = value & mask == key & mask
                        let passes = control == 0 || equal == (control & 7 == 4)
                        XCTAssertEqual(load(card, index * bytes, bytes: bytes), passes ? value : 0x55,
                                       "depth \(depth), mask \(mask), control \(control), pixel \(index)")
                    }
                }
            }
            XCTAssertEqual(card.drawCount, 9)
        }
    }

    func testComparisonPrecedesROPAndWriteMaskWithClippedSourceCoordinates() throws {
        let card = try configured(rop: 0x66) // Source XOR destination.
        let key: UInt32 = 0x1122_3344, background: UInt32 = 0xA5A5_5A5A
        for x in 0..<8 {
            store(card, source + x * 4, x % 2 == 0 ? key : key ^ 0x10)
            store(card, x * 4, background)
        }
        try set(card, 0x1434, 1)
        try set(card, 0x1438, 2)
        try set(card, 0x16EC, 3)
        try set(card, 0x16F0, 5)
        try set(card, 0x15C4, key)
        try set(card, 0x15C0, 0x0100_0005)
        try set(card, 0x16CC, 0x00FF_00FF)
        try set(card, 0x143C, 1 << 16 | 6)
        for x in 0..<8 {
            let expected = x == 4 ? (background & ~UInt32(0x00FF_00FF)) | ((background ^ (key ^ 0x10)) & 0x00FF_00FF) : background
            XCTAssertEqual(load(card, x * 4), expected)
        }
    }

    func testSourceIndependentROPStillUsesSourceForComparison() throws {
        let card = try configured(depth: 2, rop: 0xF0)
        card.vram[source] = 7; card.vram[source + 1] = 8
        try set(card, 0x147C, 0x42)
        try set(card, 0x15C4, 7)
        try set(card, 0x15C0, 0x0100_0004)
        try set(card, 0x143C, 1 << 16 | 2)
        XCTAssertEqual(card.vram[0], 0x42)
        XCTAssertEqual(card.vram[1], 0)
        // An invalid source must still reject before any solid-brush write.
        try set(card, 0x15AC, UInt32(ATIRage128Pro.vramSize))
        XCTAssertThrowsError(try set(card, 0x143C, 1 << 16 | 3))
        XCTAssertEqual(card.drawCount, 1)
        XCTAssertEqual(try get(card, 0x143C), 1 << 16 | 2)
    }

    func testKeyedOverlapInAllFourDirections() throws {
        let card = try configured(depth: 2)
        try set(card, 0x15AC, 0)
        try set(card, 0x15C4, 7)
        try set(card, 0x15C0, 0x0100_0005)
        for (sx, sy, dx, dy, direction): (Int, Int, Int, Int, UInt32) in [
            (0, 0, 2, 0, 3), (7, 0, 9, 0, 2),
            (0, 2, 0, 0, 3), (0, 3, 0, 5, 1)
        ] {
            // First case deliberately exercises forward writes into overlapping source.
            for i in 0..<128 { card.vram[i] = i % 3 == 0 ? 7 : UInt8(i) }
            var expected = Array(UnsafeBufferPointer(start: card.vram, count: 128))
            let stepX = direction & 1 != 0 ? 1 : -1
            let stepY = direction & 2 != 0 ? 1 : -1
            let width = stepY < 0 || sy != dy ? 2 : 8
            let height = sy != dy ? 3 : 1
            for row in 0..<height { for col in 0..<width {
                let value = expected[(sy + row * stepY) * 16 + sx + col * stepX]
                if value != 7 { expected[(dy + row * stepY) * 16 + dx + col * stepX] = value }
            } }
            try set(card, 0x1434, UInt32(sy << 16 | sx))
            try set(card, 0x1438, UInt32(dy << 16 | dx))
            try set(card, 0x16C0, direction)
            try set(card, 0x143C, UInt32(height << 16 | width))
            XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 128)), expected)
        }
    }

    func testMirrorsIndirectIOPM4AndResetShareComparisonRegisters() throws {
        let card = try configured(depth: 2)
        try set(card, 0x35C4, 0x12)
        try card.ioWrite(io, width: 4, value: UInt32(0x15CC).byteSwapped)
        try card.ioWrite(io + 4, width: 4, value: UInt32(0xFF).byteSwapped)
        try set(card, 0x0704, 0x1000_0000)
        for word: UInt32 in [0x15C0 / 4, 0x0100_0005] { try set(card, 0x1000, word) }
        XCTAssertEqual(try get(card, 0x15C4), 0x12)
        XCTAssertEqual(try get(card, 0x35C0), 0x0100_0005)
        XCTAssertEqual(try card.ioRead(io + 4, width: 4).byteSwapped, 0xFF)
        card.vram[source] = 0x12; card.vram[source + 1] = 0x34
        for word: UInt32 in [0x143C / 4, 1 << 16 | 2] { try set(card, 0x1004, word) }
        XCTAssertEqual(card.vram[0], 0)
        XCTAssertEqual(card.vram[1], 0x34)
        XCTAssertThrowsError(try card.memoryWrite(mmio + 0x15C4, width: 2, value: .max))
        XCTAssertEqual(try get(card, 0x15C4), 0x12)
        card.reset()
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 4, width: 1, value: 2)
        for offset: UInt32 in [0x15C0, 0x15C4, 0x15C8, 0x15CC] { XCTAssertEqual(try get(card, offset), 0) }
        XCTAssertEqual(card.vram[1], 0x34)
    }

    func testUnsupportedComparisonAndInvalidSourceRejectAtomicallyThenRecover() throws {
        let card = try configured(depth: 2)
        card.vram[source] = 0x23
        for control: UInt32 in [1, 4, 5, 0x0100_0000, 0x0100_0006, 0x0100_0105, 0x0200_0005, .max] {
            try set(card, 0x15C0, control)
            XCTAssertThrowsError(try set(card, 0x143C, 1 << 16 | 4))
            XCTAssertEqual(try get(card, 0x143C), 0)
            XCTAssertEqual(card.vram[0], 0)
            XCTAssertEqual(card.drawCount, 0)
        }
        try set(card, 0x15C0, 0x0100_0005)
        for (offset, invalid, restored): (UInt32, UInt32, UInt32) in [
            (0x15AC, UInt32(ATIRage128Pro.vramSize - 16), UInt32(source)),
            (0x15B0, 0x10002, 2), (0x16C8, 0x00CC_0300, 0x00CC_0200),
            (0x16C4, 0x0000_0D02, 0x0003_0D02)
        ] {
            try set(card, offset, invalid)
            XCTAssertThrowsError(try set(card, 0x143C, 2 << 16 | 4))
            XCTAssertEqual(card.vram[0], 0)
            XCTAssertEqual(card.drawCount, 0)
            try set(card, offset, restored)
        }
        try set(card, 0x143C, 1 << 16 | 1)
        XCTAssertEqual(card.vram[0], 0x23)
        XCTAssertEqual(card.drawCount, 1)
        // The master control's comparison-disable side effect still clears the key mode.
        try set(card, 0x146C, 0x72CC_32D0)
        XCTAssertEqual(try get(card, 0x15C0), 0)
    }
}
