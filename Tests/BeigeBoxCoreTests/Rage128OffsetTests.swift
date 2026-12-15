import XCTest
@testable import BeigeBoxCore

final class Rage128OffsetTests: XCTestCase {
    private let mmio: UInt32 = 0x9400_0000
    private let io: UInt32 = 0x1000

    private func configured() throws -> ATIRage128Pro {
        let card = ATIRage128Pro()
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 0x14, width: 4, value: io.byteSwapped)
        try card.write(offset: 4, width: 1, value: 3)
        try card.setFirmwareMode(width: 64, height: 32, depth: 32)
        return card
    }

    private func set(_ card: ATIRage128Pro, _ offset: UInt32, _ value: UInt32) throws {
        try card.memoryWrite(mmio + offset, width: 4, value: value.byteSwapped)
    }

    private func get(_ card: ATIRage128Pro, _ offset: UInt32) throws -> UInt32 {
        try card.memoryRead(mmio + offset, width: 4).byteSwapped
    }

    func testLockedOffsetKeepsScanoutAndEitherAliasUnlocks() throws {
        let card = try configured()
        for unlock: UInt32 in [0x224, 0x228] {
            try set(card, 0x224, 0x1000)
            let original = try XCTUnwrap(card.displayState())
            try set(card, 0x224, 0x8000_2007)
            XCTAssertEqual(try get(card, 0x224), 0xC000_2000)
            XCTAssertEqual(try get(card, 0x228), 0xC000_0000)
            XCTAssertEqual(card.displayState(), original)
            try set(card, unlock, try get(card, unlock) & 0x7FFF_FFFF)
            XCTAssertEqual(card.displayState()?.start, 0x2000)
            XCTAssertEqual(try get(card, 0x224), 0x2000)
            XCTAssertEqual(try get(card, 0x228), 0)
            XCTAssertEqual(original.start, 0x1000)
        }
    }

    func testControlLockWithoutOffsetWriteAndReadOnlyPendingBit() throws {
        let card = try configured()
        try set(card, 0x228, 0xC000_0000)
        XCTAssertEqual(try get(card, 0x224), 0x8000_0000)
        XCTAssertEqual(try get(card, 0x228), 0x8000_0000)
        XCTAssertEqual(card.displayState()?.start, 0)
        try card.memoryWrite(mmio + 0x224, width: 2, value: 0x0030)
        XCTAssertEqual(try get(card, 0x224), 0xC000_3000)
        try card.memoryWrite(mmio + 0x22B, width: 1, value: 0x80)
        XCTAssertEqual(try get(card, 0x228), 0xC000_0000, "pending is not software-clearable")
        try set(card, 0x228, 0x4000_0000)
        XCTAssertEqual(try get(card, 0x228), 0)
        XCTAssertEqual(card.displayState()?.start, 0x3000)
        try set(card, 0x224, 0x4000_4007)
        XCTAssertEqual(try get(card, 0x224), 0x4000)
        XCTAssertEqual(card.displayState()?.start, 0x4000)
    }

    func testMirrorsIndirectIOAndPartialWritesShareLatch() throws {
        let card = try configured()
        try set(card, 0x2228, 0x8000_0000)
        try card.ioWrite(io, width: 4, value: UInt32(0x224).byteSwapped)
        try card.ioWrite(io + 4, width: 2, value: 0x7856)
        try card.ioWrite(io + 6, width: 1, value: 0x12)
        XCTAssertEqual(try get(card, 0x2224), 0xC012_5678)
        XCTAssertEqual(try card.ioRead(io + 6, width: 2), 0x12C0)
        XCTAssertEqual(card.displayState()?.start, 0)
        try card.ioWrite(io, width: 4, value: UInt32(0x228).byteSwapped)
        try card.ioWrite(io + 7, width: 1, value: 0)
        XCTAssertEqual(card.displayState()?.start, 0x125678)
        XCTAssertEqual(try get(card, 0x2228), 0)
        XCTAssertEqual(try get(card, 0x224), 0x125678)
    }

    func testBoundsUseActiveOffsetAndUnsupportedControlsStillGateDisplay() throws {
        let card = try configured()
        let end = UInt32(ATIRage128Pro.vramSize - 64 * 32 * 4)
        try set(card, 0x224, end)
        XCTAssertNotNil(card.displayState())
        try set(card, 0x224, 0x8000_0000 | (end + 8))
        XCTAssertEqual(card.displayState()?.start, Int(end))
        try set(card, 0x228, 0)
        XCTAssertNil(card.displayState())
        try set(card, 0x224, 0)
        for control: UInt32 in [1, 0x8000, 0x10000, 0x20000] {
            try set(card, 0x228, control)
            XCTAssertNil(card.displayState())
        }
        try set(card, 0x228, 0)
        XCTAssertNotNil(card.displayState())
    }

    func testRejectedTransactionsAndDecodeDoNotChangePendingOffset() throws {
        let card = try configured()
        try set(card, 0x224, 0x8000_5000)
        for width in [0, 3, 8] {
            XCTAssertThrowsError(try card.memoryWrite(mmio + 0x224, width: width, value: 0))
        }
        XCTAssertThrowsError(try card.memoryWrite(mmio + 0x227, width: 2, value: 0))
        try card.write(offset: 4, width: 1, value: 0)
        XCTAssertThrowsError(try set(card, 0x228, 0))
        XCTAssertThrowsError(try card.ioWrite(io, width: 4, value: 0))
        try card.write(offset: 4, width: 1, value: 3)
        XCTAssertEqual(try get(card, 0x224), 0xC000_5000)
        XCTAssertEqual(card.displayState()?.start, 0)
        try set(card, 0x228, 0)
        XCTAssertEqual(card.displayState()?.start, 0x5000)
    }

    func testGUIResetPreservesLatchWhileFullResetAndFirmwareSetupClearIt() throws {
        let card = try configured()
        card.vram[0x6000] = 0xA5
        let count = card.drawCount
        try set(card, 0x224, 0x8000_6000)
        try set(card, 0xF0, 1)
        XCTAssertEqual(try get(card, 0x224), 0xC000_6000)
        XCTAssertEqual(card.displayState()?.start, 0)
        try set(card, 0x228, 0)
        XCTAssertEqual(card.displayState()?.start, 0x6000)
        XCTAssertEqual(card.drawCount, count)
        XCTAssertEqual(card.vram[0x6000], 0xA5)
        try set(card, 0x224, 0x8000_7000)
        try card.setFirmwareMode(width: 64, height: 32, depth: 16)
        XCTAssertEqual(try get(card, 0x224), 0)
        XCTAssertEqual(try get(card, 0x228), 0)
        XCTAssertEqual(card.displayState()?.start, 0)
        try set(card, 0x224, 0x8000_8000)
        card.reset()
        XCTAssertNil(card.displayState())
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 4, width: 1, value: 2)
        XCTAssertEqual(try get(card, 0x224), 0)
        XCTAssertEqual(try get(card, 0x228), 0)
        try card.setFirmwareMode(width: 64, height: 32, depth: 32)
        XCTAssertEqual(card.displayState()?.start, 0)
        XCTAssertEqual(card.vram[0x6000], 0xA5)
    }
}
