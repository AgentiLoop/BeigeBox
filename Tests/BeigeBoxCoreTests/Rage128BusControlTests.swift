import XCTest
@testable import BeigeBoxCore

final class Rage128BusControlTests: XCTestCase {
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

    func testDriverReadModifyWriteAndReset() throws {
        let card = ATIRage128Pro()
        try configure(card)
        XCTAssertEqual(try get(card, 0x30), 0)
        try set(card, 0x30, 0x40)
        try set(card, 0x30, get(card, 0x30) & ~0x40)
        XCTAssertEqual(try get(card, 0x30), 0)
        try set(card, 0x30, 0x40)
        try set(card, 0xF0, 1)
        XCTAssertEqual(try get(card, 0x30), 0x40)
        try set(card, 0x30, 0)
        try set(card, 0xF0, 0)
        try set(card, 0x30, 0x40)
        card.reset()
        XCTAssertThrowsError(try get(card, 0x30))
        try configure(card)
        XCTAssertEqual(try get(card, 0x30), 0)
    }

    func testLanesMirrorsAndIndirectIO() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for offset: UInt32 in [0x30, 0x2030] {
            for width in [1, 2, 4] {
                try card.memoryWrite(mmio + offset, width: width, value: 0x40 << ((width - 1) * 8))
                XCTAssertEqual(try get(card, 0x30), 0x40)
                XCTAssertEqual(try card.memoryRead(mmio + offset, width: width), 0x40 << ((width - 1) * 8))
                try card.memoryWrite(mmio + offset, width: width, value: 0)
            }
        }
        try set(card, 0, 0x30)
        try set(card, 4, 0x40)
        XCTAssertEqual(try get(card, 4), 0x40)
        try card.ioWrite(io + 4, width: 1, value: 0)
        XCTAssertEqual(try get(card, 0x2030), 0)
        try card.ioWrite(io + 4, width: 1, value: 0x40)
        XCTAssertEqual(try card.ioRead(io + 4, width: 1), 0x40)
    }

    func testUnsupportedControlsRejectAtomically() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x30, 0x40)
        for bit in 0..<32 where bit != 6 {
            XCTAssertThrowsError(try set(card, 0x30, 0x40 | (UInt32(1) << bit)))
            XCTAssertEqual(try get(card, 0x30), 0x40)
        }
        for lane: UInt32 in 1...3 {
            XCTAssertThrowsError(try card.memoryWrite(mmio + 0x30 + lane, width: 1, value: 1))
            try card.memoryWrite(mmio + 0x30 + lane, width: 1, value: 0)
            XCTAssertEqual(try get(card, 0x30), 0x40)
        }
    }

    func testRejectedWriteReportsBusAndMergedValues() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x30, 0x40)
        XCTAssertThrowsError(try set(card, 0x30, 0x40A3_B371)) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("offset=0x0030 width=4"), message)
            XCTAssertTrue(message.contains("busValue=0x71B3A340 mergedWord=0x40A3B371"), message)
            XCTAssertTrue(message.contains("previousWord=0x00000040 indirect=0"), message)
        }
        XCTAssertEqual(try get(card, 0x30), 0x40)
    }

    func testRejectedIndirectLaneReportsMergedStateWithoutDiscardingPIO() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x30, 0x40)
        try set(card, 0x704, 0x1000_0000)
        try set(card, 0x1000, 0x147C / 4)
        try set(card, 0, 0x30)
        XCTAssertThrowsError(try card.memoryWrite(mmio + 5, width: 1, value: 1)) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("offset=0x0031 width=1"), message)
            XCTAssertTrue(message.contains("busValue=0x00000001 mergedWord=0x00000140"), message)
            XCTAssertTrue(message.contains("previousWord=0x00000040 indirect=1"), message)
        }
        XCTAssertEqual(try get(card, 0x30), 0x40)
        XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
        try set(card, 0x1004, 0x1234_5678)
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
    }

    func testControlDoesNotEnableDMAOrDiscardPIO() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x704, 0x1000_0000)
        try set(card, 0x1000, 0x147C / 4)
        for control: UInt32 in [0x40, 0] {
            try set(card, 0x30, control)
            XCTAssertThrowsError(try set(card, 0x700, 0x1000))
            XCTAssertThrowsError(try set(card, 0x714, 1))
            XCTAssertThrowsError(try set(card, 0x704, 0x2000_0000))
            XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
        }
        try set(card, 0x1004, 0x1234_5678)
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
        XCTAssertEqual(try get(card, 0x7B8), 192)
        XCTAssertEqual(card.drawCount, 0)
    }
}
