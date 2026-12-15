import XCTest
@testable import BeigeBoxCore

final class Rage128WaitUntilTests: XCTestCase {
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

    private func get(_ card: ATIRage128Pro, _ offset: UInt32) throws -> UInt32 {
        try card.memoryRead(mmio + offset, width: 4).byteSwapped
    }

    func testCapturedZeroWriteMirrorsAndIndirectAccess() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for offset: UInt32 in [0x1720, 0x3720] {
            XCTAssertEqual(try get(card, offset), 0)
            try set(card, offset, 0)
            XCTAssertEqual(try get(card, offset), 0)
        }
        try set(card, 0, 0x1720)
        try set(card, 4, 0)
        try card.ioWrite(io + 4, width: 4, value: 0)
        XCTAssertEqual(try card.ioRead(io + 4, width: 4), 0)
        XCTAssertEqual(card.drawCount, 0)
    }

    func testNonzeroTriggersAndSubwordAccessReject() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for bit in 0..<32 {
            XCTAssertThrowsError(try set(card, 0x1720, UInt32(1) << bit))
            XCTAssertEqual(try get(card, 0x1720), 0)
        }
        for offset: UInt32 in [0x1720, 0x3720] {
            for lane: UInt32 in 0..<4 {
                XCTAssertThrowsError(try card.memoryWrite(mmio + offset + lane, width: 1, value: 0))
                XCTAssertThrowsError(try card.memoryRead(mmio + offset + lane, width: 1))
            }
            for lane: UInt32 in [0, 2] {
                XCTAssertThrowsError(try card.memoryWrite(mmio + offset + lane, width: 2, value: 0))
                XCTAssertThrowsError(try card.memoryRead(mmio + offset + lane, width: 2))
            }
        }
        try set(card, 0, 0x1720)
        XCTAssertThrowsError(try card.ioWrite(io + 4, width: 4, value: 0x0100_0000)) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("WAIT_UNTIL write offset=0x1720 width=4"), message)
            XCTAssertTrue(message.contains("decodedWord=0x00000001 indirect=1"), message)
        }
    }

    func testZeroAndRejectedWaitPreservePendingPacket() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x704, 0x1000_0000)
        try set(card, 0x1000, 0x147C / 4)
        try set(card, 0x1720, 0)
        XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
        XCTAssertThrowsError(try set(card, 0x1720, 1 << 9))
        XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
        try set(card, 0x1004, 0x1234_5678)
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
        XCTAssertEqual(try get(card, 0x7B8), 192)
        XCTAssertEqual(card.drawCount, 0)
    }

    func testResetPolicyAndDefaultReadback() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0xF0, 1)
        XCTAssertThrowsError(try set(card, 0x1720, 0))
        try set(card, 0xF0, 0)
        try set(card, 0x1720, 0)
        card.reset()
        XCTAssertThrowsError(try get(card, 0x1720))
        try configure(card)
        XCTAssertEqual(try get(card, 0x1720), 0)
    }
}