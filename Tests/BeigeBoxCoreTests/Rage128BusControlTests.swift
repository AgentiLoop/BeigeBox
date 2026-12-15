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
        for bit in [1, 2, 3, 4, 5, 7, 12, 22] {
            XCTAssertThrowsError(try set(card, 0x30, 0x40 | (UInt32(1) << bit)))
            XCTAssertEqual(try get(card, 0x30), 0x40)
        }
        for (lane, value) in [(UInt32(0), UInt32(2)), (1, 0x10), (2, 0x40)] {
            XCTAssertThrowsError(try card.memoryWrite(mmio + 0x30 + lane, width: 1, value: value))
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
        XCTAssertThrowsError(try card.memoryWrite(mmio + 5, width: 1, value: 0x10)) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("offset=0x0031 width=1"), message)
            XCTAssertTrue(message.contains("busValue=0x00000010 mergedWord=0x00001040"), message)
            XCTAssertTrue(message.contains("previousWord=0x00000040 indirect=1"), message)
        }
        XCTAssertEqual(try get(card, 0x30), 0x40)
        XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
        try set(card, 0x1004, 0x1234_5678)
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
    }

    func testTransactionPolicyBitsReadBackIndependently() throws {
        let card = ATIRage128Pro()
        try configure(card)
        let bits = [0, 6] + Array(8...11) + Array(13...21) + Array(23...31)
        for bit in bits {
            let value = UInt32(1) << bit
            try set(card, 0x30, value)
            XCTAssertEqual(try get(card, 0x30), value)
            try set(card, 0x30, 0)
            XCTAssertEqual(try get(card, 0x30), 0)
        }
    }

    func testCapturedTigerBusWriteRetainsDecodedPolicy() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try card.memoryWrite(mmio + 0x30, width: 4, value: 0x40A3_B371)
        XCTAssertEqual(try get(card, 0x30), 0x71B3_A340)
        XCTAssertEqual(try card.memoryRead(mmio + 0x2030, width: 4), 0x40A3_B371)
        try set(card, 0x30, get(card, 0x30) & ~0x40)
        XCTAssertEqual(try get(card, 0x30), 0x71B3_A300)
    }

    func testPolicyByteAndHalfwordLanesThroughIndirectIO() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0, 0x30)
        for (lane, value) in [UInt32(0x40), 0xA3, 0xB3, 0x71].enumerated() {
            try card.ioWrite(io + 4 + UInt32(lane), width: 1, value: value)
        }
        XCTAssertEqual(try get(card, 0x30), 0x71B3_A340)
        try card.memoryWrite(mmio + 0x2032, width: 2, value: 0xBFFF)
        XCTAssertEqual(try get(card, 4), 0xFFBF_A340)
        try card.ioWrite(io + 4, width: 2, value: 0x41EF)
        XCTAssertEqual(try get(card, 0x30), 0xFFBF_EF41)
    }

    func testPolicySurvivesGUIResetButNotCardReset() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x30, 0x71B3_A340)
        try set(card, 0xF0, 1)
        XCTAssertEqual(try get(card, 0x30), 0x71B3_A340)
        try set(card, 0xF0, 0)
        XCTAssertEqual(try get(card, 0x30), 0x71B3_A340)
        card.reset()
        try configure(card)
        XCTAssertEqual(try get(card, 0x30), 0)
    }

    func testBusControl1CapturedWriteAndIndependentBits() throws {
        let card = ATIRage128Pro()
        try configure(card)
        XCTAssertEqual(try get(card, 0x34), 0)
        try card.memoryWrite(mmio + 0x34, width: 4, value: 0x1F00_0000)
        XCTAssertEqual(try get(card, 0x34), 0x1F)
        for bit in 0...4 {
            try set(card, 0x34, UInt32(1) << bit)
            XCTAssertEqual(try get(card, 0x34), UInt32(1) << bit)
        }
        try set(card, 0x34, 0)
        XCTAssertEqual(try get(card, 0x34), 0)
    }

    func testBusControl1LanesMirrorsAndIndirectIO() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for offset: UInt32 in [0x34, 0x2034] {
            for width in [1, 2, 4] {
                let value: UInt32 = 0x1F << ((width - 1) * 8)
                try card.memoryWrite(mmio + offset, width: width, value: value)
                XCTAssertEqual(try card.memoryRead(mmio + offset, width: width), value)
                for lane: UInt32 in 1...3 {
                    try card.memoryWrite(mmio + offset + lane, width: 1, value: 0)
                    XCTAssertEqual(try get(card, 0x34), 0x1F)
                }
                try card.memoryWrite(mmio + offset, width: width, value: 0)
            }
        }
        try set(card, 0, 0x34)
        try set(card, 4, 0x1F)
        XCTAssertEqual(try card.ioRead(io + 4, width: 1), 0x1F)
        try card.ioWrite(io + 4, width: 2, value: 0x1000)
        XCTAssertEqual(try get(card, 0x2034), 0x10)
        try card.ioWrite(io + 0x34, width: 1, value: 0xF)
        XCTAssertEqual(try get(card, 4), 0xF)
    }

    func testBusControl1ReservedBitsRejectAtomicallyWithDiagnostics() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x34, 0x1F)
        for bit in 5..<32 {
            XCTAssertThrowsError(try set(card, 0x34, 0x1F | (UInt32(1) << bit)))
            XCTAssertEqual(try get(card, 0x34), 0x1F)
        }
        try set(card, 0, 0x34)
        XCTAssertThrowsError(try card.ioWrite(io + 5, width: 1, value: 1)) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("BUS_CNTL1 write offset=0x0035 width=1"), message)
            XCTAssertTrue(message.contains("busValue=0x00000001 mergedWord=0x0000011F"), message)
            XCTAssertTrue(message.contains("previousWord=0x0000001F indirect=1"), message)
        }
        XCTAssertEqual(try get(card, 0x34), 0x1F)
    }

    func testBusControl1ResetAndPendingPIOIsolation() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x30, 0x71B3_A340)
        try set(card, 0x704, 0x1000_0000)
        try set(card, 0x1000, 0x147C / 4)
        for value: UInt32 in [0x1F, 0] {
            try set(card, 0x34, value)
            XCTAssertThrowsError(try set(card, 0x700, 0x1000))
            XCTAssertThrowsError(try set(card, 0x704, 0x2000_0000))
            XCTAssertThrowsError(try set(card, 0x714, 1))
            XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
            XCTAssertEqual(try get(card, 0x30), 0x71B3_A340)
        }
        XCTAssertThrowsError(try set(card, 0x34, 0x20))
        XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
        try set(card, 0x1004, 0x1234_5678)
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
        XCTAssertEqual(card.drawCount, 0)
        try set(card, 0x34, 0x1F)
        try set(card, 0xF0, 1)
        XCTAssertEqual(try get(card, 0x34), 0x1F)
        try set(card, 0xF0, 0)
        XCTAssertEqual(try get(card, 0x34), 0x1F)
        card.reset()
        XCTAssertThrowsError(try get(card, 0x34))
        try configure(card)
        XCTAssertEqual(try get(card, 0x34), 0)
    }

    func testControlDoesNotEnableDMAOrDiscardPIO() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x704, 0x1000_0000)
        try set(card, 0x1000, 0x147C / 4)
        for control: UInt32 in [0x40, 0, 0x71B3_A340, 0xFFBF_EF41] {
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
