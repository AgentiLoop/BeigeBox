import XCTest
@testable import BeigeBoxCore

final class Rage128ResetTests: XCTestCase {
    private let mmio: UInt32 = 0x9000_0000
    private let io: UInt32 = 0x1000
    private let framebuffer: UInt32 = 0x8000_0000

    private func configure(_ card: ATIRage128Pro) throws {
        try card.write(offset: 0x10, width: 4, value: framebuffer.byteSwapped)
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

    private func setupFill(_ card: ATIRage128Pro) throws {
        for (offset, value): (UInt32, UInt32) in [
            (0x1408, 1), (0x16C4, 0x0D06), (0x16C8, 0x00F0_0000),
            (0x16CC, .max), (0x16C0, 3), (0x1644, 7), (0x164C, 7),
            (0x147C, 0x1234_5678), (0x1410, 1)
        ] {
            try set(card, offset, value)
        }
    }

    func testDriverStyleResetPreservesCompletedDrawingAndDisplay() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try card.setFirmwareMode(width: 8, height: 8, depth: 32)
        try setupFill(card)
        try set(card, 0x140C, 2)
        try set(card, 0x1D44, 0xABCDEF)
        try set(card, 0x08, 0x38F)
        try set(card, 0x0C, 0x10000)
        let pixels = Array(UnsafeBufferPointer(start: card.vram, count: 256))
        let display = card.displayState(), draws = card.drawCount
        // X.Org R128EngineReset: flush, save, force clocks, assert/release, restore.
        try set(card, 0x184, 0xFF)
        XCTAssertEqual(try get(card, 0x184), 0)
        let savedIndex = try get(card, 0x08)
        try set(card, 0x08, 15)
        let savedClock = try get(card, 0x0C), savedReset = try get(card, 0xF0)
        try set(card, 0x08, 0x8F)
        try set(card, 0x0C, savedClock | 0x30000)
        try set(card, 0xF0, savedReset | 1)
        XCTAssertEqual(try get(card, 0xF0), 1)
        XCTAssertEqual(card.displayState(), display)
        try set(card, 0xF0, savedReset & ~1)
        XCTAssertEqual(try get(card, 0xF0), 0)
        try set(card, 0x0C, savedClock)
        try set(card, 0x08, savedIndex)
        try set(card, 0xF0, savedReset)
        XCTAssertEqual(try get(card, 0x08), savedIndex)
        XCTAssertEqual(try get(card, 0x0C), savedClock)
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
        XCTAssertEqual(try get(card, 0x1D44), 0xABCDEF)
        XCTAssertEqual(try get(card, 0x140C), 2)
        XCTAssertEqual(card.displayState(), display)
        XCTAssertEqual(card.drawCount, draws)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 256)), pixels)
        XCTAssertEqual(Array(pixels.prefix(8)), [0x78, 0x56, 0x34, 0x12, 0x78, 0x56, 0x34, 0x12])
        try set(card, 0x140C, 3)
        XCTAssertEqual(card.drawCount, draws + 1)
        XCTAssertEqual(card.vram[8], 0x78)
    }

    func testResetCancelsPartialPacketAndReleaseAcceptsFreshPacket() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try setupFill(card)
        try set(card, 0x0704, 0x1000_0000)
        // A three-word packet has received its header and first payload only.
        try set(card, 0x1000, 0x10000 | 0x1478 / 4)
        try set(card, 0x1004, 0xDEADBEEF)
        XCTAssertEqual(try get(card, 0x07B8), 192 | 1 << 16)
        try set(card, 0xF0, 1)
        XCTAssertEqual(try get(card, 0x07B8), 192)
        XCTAssertEqual(try get(card, 0x1478), 0)
        XCTAssertEqual(try get(card, 0x0704), 0x1000_0000)
        XCTAssertThrowsError(try set(card, 0x1004, 2))
        try set(card, 0xF0, 1)
        try set(card, 0xF0, 0)
        try set(card, 0x1000, 0x140C / 4)
        XCTAssertEqual(try get(card, 0x07B8), 192 | 1 << 16)
        try set(card, 0x1004, 2)
        XCTAssertEqual(try get(card, 0x07B8), 192)
        XCTAssertEqual(card.drawCount, 1)
        XCTAssertEqual(card.vram[4], 0x78)
        // Reset is not an accepted PM4 register-packet destination.
        try set(card, 0x1000, 0xF0 / 4)
        XCTAssertThrowsError(try set(card, 0x1004, 1))
        XCTAssertEqual(try get(card, 0xF0), 0)
    }

    func testHeldResetRejectsEngineWritesThroughEverySubmissionRoute() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try setupFill(card)
        try set(card, 0x0704, 0x1000_0000)
        try set(card, 0xF0, 1)
        for offset: UInt32 in [0x147C, 0x140C, 0x1D44, 0x1000, 0x1004, 0x0704] {
            XCTAssertThrowsError(try set(card, offset, 0))
            XCTAssertThrowsError(try set(card, offset + 0x2000, 0))
            try set(card, 0, offset)
            XCTAssertThrowsError(try set(card, 4, 0))
            XCTAssertThrowsError(try card.ioWrite(io + 4, width: 4, value: 0))
        }
        XCTAssertEqual(try get(card, 0x147C), 0x1234_5678)
        XCTAssertEqual(try get(card, 0x0704), 0x1000_0000)
        XCTAssertEqual(card.drawCount, 0)
        XCTAssertEqual(card.vram[0], 0)
        // GUI reset does not prohibit direct CPU framebuffer writes.
        try card.memoryWrite(framebuffer + 32, width: 1, value: 0xA5)
        XCTAssertEqual(card.vram[32], 0xA5)
        try set(card, 0xF0, 0)
        try set(card, 0x140C, 1)
        XCTAssertEqual(card.vram[0], 0x78)
        XCTAssertEqual(card.drawCount, 2)
    }

    func testResetLanesMirrorsAndDirectIndirectIO() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for offset: UInt32 in [0xF0, 0x20F0, 4, 0x2004] {
            try set(card, 0, 0xF0)
            for width in [1, 2, 4] {
                try card.memoryWrite(mmio + offset, width: width, value: 1 << ((width - 1) * 8))
                XCTAssertEqual(try get(card, 0xF0), 1)
                for lane: UInt32 in 1...3 {
                    try card.memoryWrite(mmio + offset + lane, width: 1, value: 0)
                    XCTAssertEqual(try get(card, 0xF0), 1)
                }
                try card.memoryWrite(mmio + offset, width: width, value: 0)
                XCTAssertEqual(try get(card, 0x20F0), 0)
            }
        }
        for offset: UInt32 in [0xF0, 4] {
            for width in [1, 2, 4] {
                let value: UInt32 = 1 << ((width - 1) * 8)
                try card.ioWrite(io + offset, width: width, value: value)
                XCTAssertEqual(try card.ioRead(io + offset, width: width), value)
                XCTAssertEqual(try get(card, 0xF0), 1)
                try card.ioWrite(io + offset, width: width, value: 0)
            }
        }
        XCTAssertThrowsError(try card.memoryWrite(mmio + 0xF3, width: 2, value: 0))
        XCTAssertEqual(try get(card, 0xF0), 0)
    }

    func testInvalidResetBitsDoNotCancelPartialPacketOrReleaseReset() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x0704, 0x1000_0000)
        try set(card, 0x1000, 0x147C / 4)
        for bit in 1...31 {
            XCTAssertThrowsError(try set(card, 0xF0, (UInt32(1) << bit) | 1))
            XCTAssertEqual(try get(card, 0xF0), 0)
            XCTAssertEqual(try get(card, 0x07B8), 192 | 1 << 16)
        }
        try set(card, 0x1004, 0x12345678)
        XCTAssertEqual(try get(card, 0x147C), 0x12345678)
        try set(card, 0xF0, 1)
        for bit in 1...31 {
            XCTAssertThrowsError(try set(card, 0xF0, UInt32(1) << bit))
            XCTAssertEqual(try get(card, 0xF0), 1)
        }
        try set(card, 0, 0xF0)
        XCTAssertThrowsError(try card.ioWrite(io + 5, width: 1, value: 1))
        XCTAssertEqual(try get(card, 0xF0), 1)
    }

    func testMCLKWriteEnableMasksAndIndependentPixelPLL() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x08, 0x84)
        try set(card, 0x0C, 0x10055)
        try set(card, 0x08, 15)
        try set(card, 0x0C, .max)
        XCTAssertEqual(try get(card, 0x0C), 0)
        try set(card, 0x08, 0x8F)
        for value: UInt32 in [0, 0x10000, 0x20000, 0x30000] {
            try set(card, 0x0C, value)
            XCTAssertEqual(try get(card, 0x0C), value)
        }
        for bit in 0...31 where bit != 16 && bit != 17 {
            XCTAssertThrowsError(try set(card, 0x0C, (UInt32(1) << bit) | 0x30000))
            XCTAssertEqual(try get(card, 0x0C), 0x30000)
        }
        try set(card, 0x08, 4)
        XCTAssertEqual(try get(card, 0x0C), 0x10055)
    }

    func testMCLKByteHalfwordMirroredAndIndirectLanes() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try card.ioWrite(io + 8, width: 1, value: 0x8F)
        try card.memoryWrite(mmio + 0x200E, width: 1, value: 3)
        XCTAssertEqual(try get(card, 0x0C), 0x30000)
        try card.ioWrite(io + 0x0E, width: 2, value: 0x0100)
        XCTAssertEqual(try get(card, 0x200C), 0x10000)
        try set(card, 0, 0x0C)
        try card.ioWrite(io + 6, width: 1, value: 2)
        XCTAssertEqual(try get(card, 4), 0x20000)
        try card.memoryWrite(mmio + 0x2006, width: 2, value: 0x0300)
        XCTAssertEqual(try card.ioRead(io + 6, width: 2), 0x0300)
        XCTAssertThrowsError(try card.ioWrite(io + 7, width: 1, value: 1))
        XCTAssertEqual(try get(card, 0x0C), 0x30000)
    }

    func testFullResetAndPCIDecodeGates() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x08, 0x8F)
        try set(card, 0x0C, 0x30000)
        try set(card, 0xF0, 1)
        card.vram[0] = 0xA5
        try card.write(offset: 4, width: 1, value: 0)
        XCTAssertThrowsError(try get(card, 0xF0))
        XCTAssertThrowsError(try set(card, 0xF0, 0))
        XCTAssertThrowsError(try card.ioWrite(io + 0xF0, width: 1, value: 0))
        XCTAssertThrowsError(try card.ioRead(io + 0x0C, width: 4))
        try card.write(offset: 4, width: 1, value: 3)
        XCTAssertEqual(try get(card, 0xF0), 1)
        XCTAssertEqual(try get(card, 0x0C), 0x30000)
        card.reset()
        XCTAssertFalse(card.decodes(mmio))
        XCTAssertFalse(card.decodesIO(io))
        try configure(card)
        XCTAssertEqual(try get(card, 0xF0), 0)
        XCTAssertEqual(try get(card, 0x08), 0)
        try set(card, 0x08, 15)
        XCTAssertEqual(try get(card, 0x0C), 0)
        XCTAssertEqual(card.vram[0], 0xA5)
        XCTAssertEqual(card.drawCount, 0)
    }
}
