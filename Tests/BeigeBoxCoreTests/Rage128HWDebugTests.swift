import XCTest
@testable import BeigeBoxCore

final class Rage128HWDebugTests: XCTestCase {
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

    func testCacheFixLanesMirrorsAndIndirectIO() throws {
        let card = ATIRage128Pro()
        try configure(card)
        XCTAssertEqual(try get(card, 0x128), 0)
        for offset: UInt32 in [0x128, 0x2128] {
            for width in [1, 2, 4] {
                let busValue: UInt32 = 8 << ((width - 1) * 8)
                try card.memoryWrite(mmio + offset, width: width, value: busValue)
                XCTAssertEqual(try card.memoryRead(mmio + offset, width: width), busValue)
                for lane: UInt32 in 1...3 {
                    try card.memoryWrite(mmio + offset + lane, width: 1, value: 0)
                    XCTAssertEqual(try get(card, 0x128), 8)
                }
                try card.memoryWrite(mmio + offset, width: width, value: 0)
            }
        }
        try set(card, 0, 0x128)
        try card.ioWrite(io + 4, width: 1, value: 8)
        XCTAssertEqual(try get(card, 0x2128), 8)
        XCTAssertEqual(try card.ioRead(io + 4, width: 2), 0x0800)
        try set(card, 4, 0)
        XCTAssertEqual(try get(card, 0x128), 0)
    }

    func testCapturedTigerWriteRetainsOpaqueCompatibilityBits() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for previous: UInt32 in [0, 8] {
            try set(card, 0x128, previous)
            try card.memoryWrite(mmio + 0x128, width: 4, value: 0x0800_6900)
            XCTAssertEqual(try get(card, 0x128), 0x0069_0008)
            XCTAssertEqual(try card.memoryRead(mmio + 0x2128, width: 4), 0x0800_6900)
        }
        for bit in 0..<32 where ![3, 16, 19, 21, 22].contains(bit) {
            XCTAssertThrowsError(try set(card, 0x128, 0x0069_0008 | UInt32(1) << bit))
            XCTAssertEqual(try get(card, 0x128), 0x0069_0008)
        }
    }

    func testIndirectRejectionPreservesPendingPIO() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x128, 8)
        try set(card, 0x704, 0x1000_0000)
        try set(card, 0x1000, 0x147C / 4)
        try set(card, 0, 0x128)
        try card.ioWrite(io + 6, width: 1, value: 0x69)
        XCTAssertEqual(try get(card, 0x128), 0x0069_0008)
        XCTAssertThrowsError(try card.ioWrite(io + 6, width: 1, value: 0x6B)) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("offset=0x012A width=1"), message)
            XCTAssertTrue(message.contains("busValue=0x0000006B mergedWord=0x006B0008"), message)
            XCTAssertTrue(message.contains("previousWord=0x00690008 unsupportedBits=0x00020000 indirect=1"), message)
        }
        for value: UInt32 in [0, 8, 0x0069_0008] {
            try set(card, 0x128, value)
            XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
            XCTAssertThrowsError(try set(card, 0x700, 0x1000))
            XCTAssertThrowsError(try set(card, 0x704, 0x2000_0000))
            XCTAssertThrowsError(try set(card, 0x714, 1))
        }
        try set(card, 0x1004, 0x1234_5678)
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
        XCTAssertEqual(try get(card, 0x7B8), 192)
        XCTAssertEqual(card.drawCount, 0)
    }

    func testOpaqueBitsIndependentlySetAndClearThroughHalfwordLanes() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for bit in [16, 19, 21, 22] {
            let value = UInt32(1) << bit
            try set(card, 0x128, value | 8)
            XCTAssertEqual(try get(card, 0x128), value | 8)
            try card.memoryWrite(mmio + 0x212A, width: 2, value: 0)
            XCTAssertEqual(try get(card, 0x128), 8)
        }
        try set(card, 0, 0x128)
        try card.ioWrite(io + 6, width: 2, value: 0x6900)
        XCTAssertEqual(try get(card, 4), 0x0069_0008)
        try card.ioWrite(io + 4, width: 2, value: 0)
        XCTAssertEqual(try get(card, 0x128), 0x0069_0000)
    }

    func testGUIResetRetentionAndCardReset() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x128, 0x0069_0008)
        try set(card, 0xF0, 1)
        XCTAssertEqual(try get(card, 0x128), 0x0069_0008)
        try set(card, 0xF0, 0)
        XCTAssertEqual(try get(card, 0x128), 0x0069_0008)
        card.reset()
        XCTAssertThrowsError(try get(card, 0x128))
        try configure(card)
        XCTAssertEqual(try get(card, 0x128), 0)
    }
}
