import XCTest
@testable import BeigeBoxCore

final class Rage128FlushTests: XCTestCase {
    private let base: UInt32 = 0x9400_0000

    private func card() throws -> ATIRage128Pro {
        let card = ATIRage128Pro()
        try card.write(offset: 0x18, width: 4, value: base.byteSwapped)
        try card.write(offset: 4, width: 2, value: 0x0300)
        return card
    }

    private func write(_ card: ATIRage128Pro, _ offset: UInt32, _ value: UInt32) throws {
        try card.memoryWrite(base + offset, width: 4, value: value.byteSwapped)
    }

    private func read(_ card: ATIRage128Pro, _ offset: UInt32) throws -> UInt32 {
        try card.memoryRead(base + offset, width: 4).byteSwapped
    }

    func testEmptyListFlushAndReadbackAliases() throws {
        let card = try card()
        XCTAssertEqual(try read(card, 0x714), 0)
        let draws = card.drawCount
        try write(card, 0x714, 0x8000_0000)
        XCTAssertEqual(try read(card, 0x2714), 0x8000_0000)
        XCTAssertEqual(try card.memoryRead(base + 0x717, width: 1), 0x80)
        try write(card, 0, 0x714)
        XCTAssertEqual(try read(card, 4), 0x8000_0000)
        try write(card, 4, 0)
        XCTAssertEqual(try read(card, 0x714), 0)
        XCTAssertEqual(try read(card, 0x7B8), 192)
        XCTAssertEqual(card.drawCount, draws)
    }

    func testRejectsPointersReservedBitsAndPartialWritesAtomically() throws {
        let card = try card()
        try write(card, 0x714, 0x8000_0000)
        for value: UInt32 in [1, 0x0080_0000, 0x4000_0000, 0x8000_0001, .max] {
            XCTAssertThrowsError(try write(card, 0x714, value))
            XCTAssertEqual(try read(card, 0x714), 0x8000_0000)
        }
        for width in [1, 2] {
            XCTAssertThrowsError(try card.memoryWrite(base + 0x714, width: width, value: 0))
        }
        XCTAssertEqual(try read(card, 0x714), 0x8000_0000)
    }

    func testFlushDoesNotCompleteOrDiscardPartialPacket() throws {
        let card = try card()
        try write(card, 0x704, 0x1000_0000)
        try write(card, 0x1000, 0x147C / 4)
        XCTAssertThrowsError(try write(card, 0x714, 0x8000_0000))
        XCTAssertEqual(try read(card, 0x714), 0)
        XCTAssertNotEqual(try read(card, 0x7B8) & 0x10000, 0)
        try write(card, 0x1004, 0x1234_5678)
        XCTAssertEqual(try read(card, 0x147C), 0x1234_5678)
        try write(card, 0x714, 0x8000_0000)
        XCTAssertEqual(try read(card, 0x7B8), 192)
    }

    func testResetAndDecodingGates() throws {
        let card = try card()
        try write(card, 0xF0, 1)
        XCTAssertThrowsError(try write(card, 0x714, 0x8000_0000))
        try write(card, 0xF0, 0)
        try write(card, 0x714, 0x8000_0000)
        card.reset()
        XCTAssertThrowsError(try read(card, 0x714))
        try card.write(offset: 0x18, width: 4, value: base.byteSwapped)
        try card.write(offset: 4, width: 2, value: 0x0200)
        XCTAssertEqual(try read(card, 0x714), 0)
    }
}
