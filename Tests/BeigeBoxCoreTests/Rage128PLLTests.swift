import XCTest
@testable import BeigeBoxCore

final class Rage128PLLTests: XCTestCase {
    private let mmio: UInt32 = 0x9000_0000
    private let io: UInt32 = 0x1000

    private func configure(_ card: ATIRage128Pro) throws {
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 0x14, width: 4, value: io.byteSwapped)
        try card.write(offset: 4, width: 1, value: 3)
    }

    private func set(_ card: ATIRage128Pro, _ offset: UInt32, _ value: UInt32) throws {
        try card.memoryWrite(mmio + offset, width: 4, value: value.byteSwapped)
    }

    private func get(_ card: ATIRage128Pro, _ offset: UInt32 = 0x0C) throws -> UInt32 {
        try card.memoryRead(mmio + offset, width: 4).byteSwapped
    }

    func testIndependentDividersAndWriteEnable() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for index: UInt32 in 4...7 {
            try set(card, 0x08, index | 0x80)
            try set(card, 0x0C, (index - 4) << 16 | index * 100)
        }
        for index: UInt32 in 4...7 {
            try set(card, 0x08, index)
            let expected = (index - 4) << 16 | index * 100
            XCTAssertEqual(try get(card), expected)
            try set(card, 0x0C, .max) // Write-disabled data must not alter the divider.
            XCTAssertEqual(try get(card), expected)
            XCTAssertEqual(try get(card, 0x08), index)
        }
        XCTAssertEqual(card.drawCount, 0)
    }

    func testByteAndHalfwordLanesPreserveDividerSelection() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x08, 0x387)
        try card.memoryWrite(mmio + 0x0C, width: 2, value: 0x2301)
        try card.memoryWrite(mmio + 0x0E, width: 1, value: 6)
        XCTAssertEqual(try get(card), 0x0006_0123)
        for (lane, expected) in [0x23, 1, 6, 0].enumerated() {
            XCTAssertEqual(try card.memoryRead(mmio + 0x0C + UInt32(lane), width: 1), UInt32(expected))
        }
        XCTAssertEqual(try card.memoryRead(mmio + 0x0D, width: 2), 0x0106)
        try card.memoryWrite(mmio + 0x0D, width: 2, value: 0x0204)
        XCTAssertEqual(try get(card), 0x0004_0223)
        try card.memoryWrite(mmio + 0x08, width: 1, value: 0x86)
        XCTAssertEqual(try get(card, 0x08), 0x386)
        XCTAssertEqual(try get(card), 0)
        try card.memoryWrite(mmio + 0x09, width: 1, value: 1)
        XCTAssertEqual(try get(card, 0x08), 0x186)
        try card.memoryWrite(mmio + 0x08, width: 1, value: 7)
        XCTAssertEqual(try get(card), 0x0004_0223)
    }

    func testMirroredMMIOIOAndIndirectPathsSharePLLState() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try card.ioWrite(io + 8, width: 1, value: 0x87)
        try set(card, 0x200C, 0x0002_0123)
        XCTAssertEqual(try card.ioRead(io + 0x0C, width: 4), UInt32(0x0002_0123).byteSwapped)
        try set(card, 0, 0x0C)
        try card.ioWrite(io + 5, width: 1, value: 3)
        XCTAssertEqual(try get(card, 0x200C), 0x0002_0323)
        XCTAssertEqual(try get(card, 4), 0x0002_0323)
        try set(card, 0, 8)
        try set(card, 4, 0x384)
        try card.ioWrite(io + 0x0C, width: 2, value: 0x5604)
        XCTAssertEqual(try get(card), 0x456)
        XCTAssertEqual(try get(card, 0x2008), 0x384)
        try set(card, 0x2008, 7)
        XCTAssertEqual(try get(card), 0x0002_0323)
    }

    func testProgrammingSequenceAndSynchronousUpdatePolicy() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try card.setFirmwareMode(width: 640, height: 480, depth: 32)
        let display = card.displayState(), draws = card.drawCount
        // Register-level sequence patterned after X.Org R128RestorePLLRegisters.
        for (index, value): (UInt32, UInt32) in [
            (8, 0), (2, 0x0003_0001), (3, 12), (7, 0x0002_0123),
            (3, 0x800C), (4, 0x0001_0045), (3, 0x800C), (9, 0), (2, 0), (8, 3)
        ] {
            try card.memoryWrite(mmio + 8, width: 1, value: index | 0x80)
            try set(card, 0x0C, value)
            XCTAssertEqual(try get(card), index == 3 ? value & ~0x8000 : value)
        }
        try set(card, 8, 0x83)
        try card.memoryWrite(mmio + 0x0D, width: 1, value: 0x83)
        XCTAssertEqual(try get(card), 0x30C)
        XCTAssertEqual(try get(card) & 0x8000, 0)
        // Programming does not simulate clock lock, sleep, or raster timing.
        XCTAssertEqual(card.displayState(), display)
        XCTAssertEqual(card.drawCount, draws)
    }

    func testUnsupportedIndicesBitsAndSelectorsDoNotMutateState() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for index: UInt32 in [0, 1, 10, 0x2A, 0x3F] {
            try set(card, 8, index | 0x80)
            XCTAssertThrowsError(try get(card))
            XCTAssertThrowsError(try set(card, 0x0C, 0))
        }
        for (index, valid, invalid): (UInt32, UInt32, UInt32) in [
            (2, 0x30003, 4), (3, 12, 0x400), (4, 0x20123, 0x800),
            (5, 0x30123, 0x50123), (6, 0x60123, 0x80000),
            (7, 0x70123, 0x50123), (8, 0x303, 1), (8, 3, 2), (9, 0, 1)
        ] {
            try set(card, 8, index | 0x80)
            try set(card, 0x0C, valid)
            XCTAssertThrowsError(try set(card, 0x0C, invalid))
            XCTAssertEqual(try get(card), valid)
        }
        try set(card, 8, 0x387)
        for invalid: UInt32 in [0x40, 0x400, 0x8000_0000] {
            XCTAssertThrowsError(try set(card, 8, invalid))
            XCTAssertEqual(try get(card, 8), 0x387)
        }
        XCTAssertThrowsError(try card.memoryWrite(mmio + 0x0F, width: 2, value: 0xFFFF))
        XCTAssertEqual(try get(card), 0x70123)
    }

    func testResetClearsAllPLLStateAndDecodeButPreservesVRAM() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for index: UInt32 in 2...8 {
            try set(card, 8, index | 0x80)
            try set(card, 0x0C, index == 8 ? 3 : 1)
        }
        card.vram[0] = 0xA5
        card.reset()
        XCTAssertThrowsError(try get(card))
        XCTAssertFalse(card.decodesIO(io))
        try configure(card)
        XCTAssertEqual(try get(card, 8), 0)
        for index: UInt32 in 2...9 {
            try set(card, 8, index)
            XCTAssertEqual(try get(card), 0)
            try set(card, 0x0C, .max)
            XCTAssertEqual(try get(card), 0)
        }
        XCTAssertEqual(card.vram[0], 0xA5)
        XCTAssertEqual(card.drawCount, 0)
    }
}
