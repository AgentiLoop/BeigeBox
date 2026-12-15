import XCTest
@testable import BeigeBoxCore

final class Rage128CacheTests: XCTestCase {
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

    private func get(_ card: ATIRage128Pro, _ offset: UInt32 = 0x184) throws -> UInt32 {
        try card.memoryRead(mmio + offset, width: 4).byteSwapped
    }

    private func setupFill(_ card: ATIRage128Pro) throws {
        for (offset, value): (UInt32, UInt32) in [
            (0x1408, 1), (0x16C4, 0x0D06), (0x16C8, 0x00F0_0000),
            (0x16CC, .max), (0x16C0, 3), (0x1644, 7), (0x164C, 7),
            (0x147C, 0x1234_5678), (0x1410, 1)
        ] {
            try set(card, offset, value)
        }
    }
    func testGUIFlushPreservesCompletedDrawingAndPartialPacket() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try setupFill(card)
        try set(card, 0x140C, 2)
        let pixels = Array(UnsafeBufferPointer(start: card.vram, count: 256))
        let draws = card.drawCount
        try set(card, 0x704, 0x1000_0000)
        try set(card, 0x1000, 0x147C / 4)
        for request: UInt32 in 0...255 {
            try set(card, 0x1748, request)
            XCTAssertEqual(try get(card, 0x1748), 0)
            XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
        }
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 256)), pixels)
        XCTAssertEqual(card.drawCount, draws)
        try set(card, 0x1004, 0xABCD_EF01)
        XCTAssertEqual(try get(card, 0x147C), 0xABCD_EF01)
        XCTAssertEqual(try get(card, 0x7B8), 192)
    }

    func testGUIFlushLanesMirrorsAndIndirectAccess() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for offset: UInt32 in [0x1748, 0x3748] {
            for width in [1, 2, 4] {
                for lane in 0...(4 - width) {
                    let value: UInt32 = lane == 0 ? 0xFF << ((width - 1) * 8) : 0
                    try card.memoryWrite(mmio + offset + UInt32(lane), width: width, value: value)
                    XCTAssertEqual(try card.memoryRead(mmio + offset + UInt32(lane), width: width), 0)
                }
            }
        }
        try set(card, 0, 0x1748)
        try set(card, 4, 0xFF)
        XCTAssertEqual(try get(card, 4), 0)
        try card.ioWrite(io + 4, width: 4, value: UInt32(0xFF).byteSwapped)
        XCTAssertEqual(try card.ioRead(io + 4, width: 4), 0)
        XCTAssertEqual(try get(card, 0x1748), 0)
    }

    func testGUIFlushRejectsUnsupportedControlsWithoutDiscardingPacket() throws {
        let card = ATIRage128Pro()
        try configure(card)
        card.vram[0] = 0xA5
        try set(card, 0x704, 0x1000_0000)
        try set(card, 0x1000, 0x147C / 4)
        try set(card, 0, 0x1748)
        for bit in 8...31 {
            XCTAssertThrowsError(try set(card, 0x1748, (UInt32(1) << bit) | 0xFF))
            XCTAssertThrowsError(try set(card, 4, UInt32(1) << bit))
        }
        for lane: UInt32 in 1...3 {
            XCTAssertThrowsError(try card.memoryWrite(mmio + 0x3748 + lane, width: 1, value: 1))
            XCTAssertThrowsError(try card.ioWrite(io + 4 + lane, width: 1, value: 1))
        }
        XCTAssertEqual(try get(card, 0x1748), 0)
        XCTAssertEqual(try get(card, 0x7B8), 192 | 1 << 16)
        XCTAssertEqual(card.vram[0], 0xA5)
        XCTAssertEqual(card.drawCount, 0)
        try set(card, 0x1004, 0x1234_5678)
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
    }

    func testGUIFlushResetDecodeAndPacketDestinationGates() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0xF0, 1)
        try set(card, 0x1748, 0xFF)
        XCTAssertEqual(try get(card, 0x1748), 0)
        try set(card, 0xF0, 0)
        try set(card, 0x704, 0x1000_0000)
        try set(card, 0x1000, 0x1748 / 4)
        XCTAssertThrowsError(try set(card, 0x1004, 0xFF))
        card.reset()
        XCTAssertThrowsError(try get(card, 0x1748))
        try configure(card)
        XCTAssertEqual(try get(card, 0x1748), 0)
        XCTAssertEqual(try get(card, 0x7B8), 192)
    }



    func testDriverStyleFlushPreservesCompletedDrawingAndState() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try card.setFirmwareMode(width: 8, height: 8, depth: 32)
        try setupFill(card)
        try set(card, 0x140C, 2)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 8)),
                       [0x78, 0x56, 0x34, 0x12, 0x78, 0x56, 0x34, 0x12])
        let pixels = Array(UnsafeBufferPointer(start: card.vram, count: 256))
        let draws = card.drawCount, display = card.displayState()
        // X.Org R128EngineFlush performs this read/modify/write then polls BUSY.
        try set(card, 0x184, (try get(card) & ~0xFF) | 0xFF)
        XCTAssertEqual(try get(card) & 0x8000_0000, 0)
        for request: UInt32 in 0...255 {
            try set(card, 0x184, request)
            XCTAssertEqual(try get(card), 0)
        }
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 256)), pixels)
        XCTAssertEqual(card.drawCount, draws)
        XCTAssertEqual(card.displayState(), display)
        XCTAssertEqual(try get(card, 0x1740), 64)
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
        XCTAssertEqual(try get(card, 0x140C), 2)
    }

    func testByteHalfwordAndMirroredRegisterLanes() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for offset: UInt32 in [0x184, 0x2184] {
            for width in [1, 2, 4] {
                for lane in 0...(4 - width) {
                    // Only the register's low byte accepts nonzero request bits.
                    let value: UInt32 = lane == 0 ? 0xFF << ((width - 1) * 8) : 0
                    try card.memoryWrite(mmio + offset + UInt32(lane), width: width, value: value)
                    XCTAssertEqual(try card.memoryRead(mmio + offset + UInt32(lane), width: width), 0)
                    XCTAssertEqual(try get(card), 0)
                }
            }
        }
        XCTAssertThrowsError(try card.memoryWrite(mmio + 0x187, width: 2, value: 0))
        XCTAssertThrowsError(try card.memoryRead(mmio + 0x187, width: 2))
        XCTAssertEqual(card.drawCount, 0)
    }

    func testIndirectMMIOAndIOShareFlushBehavior() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x2000, 0x184)
        try set(card, 0x2004, 0xFF)
        XCTAssertEqual(try get(card, 4), 0)
        for width in [1, 2, 4] {
            for lane in 0...(4 - width) {
                let value: UInt32 = lane == 0 ? 0x7F << ((width - 1) * 8) : 0
                try card.ioWrite(io + 4 + UInt32(lane), width: width, value: value)
                XCTAssertEqual(try card.ioRead(io + 4 + UInt32(lane), width: width), 0)
                XCTAssertEqual(try get(card, 0x2184), 0)
            }
        }
        XCTAssertEqual(try get(card, 0), 0x184)
        XCTAssertThrowsError(try card.ioRead(io + 0x184, width: 4))
        XCTAssertEqual(card.drawCount, 0)
    }

    func testUnsupportedControlsRejectWithoutMutatingPixelsOrEngine() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try setupFill(card)
        card.vram[0] = 0xA5
        try set(card, 0, 0x184)
        for bit in 8...31 {
            XCTAssertThrowsError(try set(card, 0x184, (UInt32(1) << bit) | 0xFF))
            XCTAssertThrowsError(try set(card, 0x2004, UInt32(1) << bit))
        }
        for lane: UInt32 in 1...3 {
            XCTAssertThrowsError(try card.memoryWrite(mmio + 0x2184 + lane, width: 1, value: 1))
            XCTAssertThrowsError(try card.ioWrite(io + 4 + lane, width: 1, value: 1))
        }
        XCTAssertThrowsError(try card.memoryWrite(mmio + 0x184, width: 2, value: 0xFF01))
        XCTAssertEqual(card.vram[0], 0xA5)
        XCTAssertEqual(card.drawCount, 0)
        XCTAssertEqual(try get(card), 0)
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
        try set(card, 0x184, 0xFF)
        try set(card, 0x140C, 1)
        XCTAssertEqual(card.vram[0], 0x78)
        XCTAssertEqual(card.drawCount, 1)
    }

    func testFlushPreservesPartialPM4AndDoesNotExpandPacketDestinations() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try setupFill(card)
        try set(card, 0x0704, 0x1000_0000)
        try set(card, 0x1000, 0x140C / 4) // Packet 0, one width write; payload still missing.
        XCTAssertEqual(try get(card, 0x07B8), 192 | 1 << 16)
        try set(card, 0x184, 0xFF)
        XCTAssertThrowsError(try set(card, 0x184, 0x100))
        XCTAssertEqual(try get(card), 0)
        XCTAssertEqual(try get(card, 0x07B8), 192 | 1 << 16)
        XCTAssertEqual(try get(card, 0x0704), 0x1000_0000)
        XCTAssertEqual(card.drawCount, 0)
        XCTAssertEqual(card.vram[0], 0)
        try set(card, 0x1004, 2)
        XCTAssertEqual(try get(card, 0x07B8), 192)
        XCTAssertEqual(card.drawCount, 1)
        XCTAssertEqual(card.vram[4], 0x78)
        try set(card, 0x1000, 0x184 / 4)
        XCTAssertThrowsError(try set(card, 0x1004, 0xFF))
        XCTAssertEqual(try get(card, 0x07B8), 192)
        try set(card, 0x1000, 0x147C / 4)
        try set(card, 0x1004, 0xABCDEF)
        XCTAssertEqual(try get(card, 0x147C), 0xABCDEF)
        XCTAssertEqual(card.drawCount, 1)
    }

    func testResetAndPCIDecodeGates() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x184, 0xFF)
        card.vram[0] = 0xA5
        try set(card, 0, 0x184)
        try card.write(offset: 4, width: 1, value: 0)
        XCTAssertThrowsError(try get(card))
        XCTAssertThrowsError(try set(card, 0x184, 0xFF))
        XCTAssertThrowsError(try card.ioRead(io + 4, width: 4))
        XCTAssertThrowsError(try card.ioWrite(io + 4, width: 1, value: 0xFF))
        card.reset()
        XCTAssertFalse(card.decodes(mmio + 0x184))
        XCTAssertFalse(card.decodesIO(io))
        try configure(card)
        XCTAssertEqual(try get(card), 0)
        try set(card, 0x184, 0xFF)
        XCTAssertEqual(try get(card), 0)
        XCTAssertEqual(card.vram[0], 0xA5)
        XCTAssertEqual(card.drawCount, 0)
    }
}
