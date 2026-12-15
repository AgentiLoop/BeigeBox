import XCTest
@testable import BeigeBoxCore

final class Rage128HostPathTests: XCTestCase {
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

    func testCapturedWriteAndSupportedFields() throws {
        let card = ATIRage128Pro()
        try configure(card)
        XCTAssertEqual(try get(card, 0x130), 0)
        try card.memoryWrite(mmio + 0x130, width: 4, value: 0x5420_0000)
        XCTAssertEqual(try get(card, 0x130), 0x2054)
        for bit in Array(0...6) + [8, 9, 12, 13, 14] {
            let value = UInt32(1) << bit
            try set(card, 0x130, value)
            XCTAssertEqual(try get(card, 0x130), value)
        }
        for arbitration: UInt32 in 0...2 {
            let value = 0x707F | arbitration << 8
            try set(card, 0x130, value)
            XCTAssertEqual(try get(card, 0x130), value)
        }
    }

    func testLanesMirrorsAndIndirectIO() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for offset: UInt32 in [0x130, 0x2130] {
            for width in [1, 2, 4] {
                try set(card, 0x130, 0)
                let value: UInt32 = 0x54 << ((width - 1) * 8)
                try card.memoryWrite(mmio + offset, width: width, value: value)
                XCTAssertEqual(try card.memoryRead(mmio + offset, width: width), value)
                try card.memoryWrite(mmio + offset + 1, width: 1, value: 0x20)
                XCTAssertEqual(try get(card, 0x130), 0x2054)
                for lane: UInt32 in 2...3 {
                    try card.memoryWrite(mmio + offset + lane, width: 1, value: 0)
                    XCTAssertEqual(try get(card, 0x130), 0x2054)
                }
            }
        }
        try set(card, 0, 0x130)
        XCTAssertEqual(try card.ioRead(io + 4, width: 2), 0x5420)
        try card.ioWrite(io + 4, width: 2, value: 0x7F72)
        XCTAssertEqual(try get(card, 0x2130), 0x727F)
        try card.ioWrite(io + 5, width: 1, value: 0x71)
        XCTAssertEqual(try get(card, 4), 0x717F)
    }

    func testUnsupportedFieldsRejectAtomically() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x130, 0x2054)
        for bit in [7, 10, 11] + Array(15...31) {
            XCTAssertThrowsError(try set(card, 0x130, 0x2054 | UInt32(1) << bit))
            XCTAssertEqual(try get(card, 0x130), 0x2054)
        }
        XCTAssertThrowsError(try set(card, 0x130, 0x2354))
        try set(card, 0, 0x130)
        XCTAssertThrowsError(try card.ioWrite(io + 5, width: 1, value: 0x23)) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("HOST_PATH_CNTL write offset=0x0131 width=1"), message)
            XCTAssertTrue(message.contains("busValue=0x00000023 mergedWord=0x00002354"), message)
            XCTAssertTrue(message.contains("previousWord=0x00002054 indirect=1"), message)
        }
        XCTAssertEqual(try get(card, 0x130), 0x2054)
    }

    func testResetAndPendingPIOIsolation() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x704, 0x1000_0000)
        try set(card, 0x1000, 0x147C / 4)
        for value: UInt32 in [0x2054, 0x727F, 0] {
            try set(card, 0x130, value)
            XCTAssertThrowsError(try set(card, 0x700, 0x1000))
            XCTAssertThrowsError(try set(card, 0x704, 0x2000_0000))
            XCTAssertThrowsError(try set(card, 0x714, 1))
            XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
        }
        XCTAssertThrowsError(try set(card, 0x130, 0x8000_0000))
        XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
        try set(card, 0x1004, 0x1234_5678)
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
        XCTAssertEqual(card.drawCount, 0)
        try set(card, 0x130, 0x2054)
        try set(card, 0xF0, 1)
        XCTAssertEqual(try get(card, 0x130), 0x2054)
        try set(card, 0xF0, 0)
        XCTAssertEqual(try get(card, 0x130), 0x2054)
        card.reset()
        XCTAssertThrowsError(try get(card, 0x130))
        try configure(card)
        XCTAssertEqual(try get(card, 0x130), 0)
    }
}
