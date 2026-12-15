import XCTest
@testable import BeigeBoxCore

final class Rage128IndirectVRAMTests: XCTestCase {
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

    func testWidthsAndLanesMatchApertureZeroForEveryEndianMode() throws {
        let card = ATIRage128Pro()
        try configure(card)
        for endian: UInt32 in 0...2 {
            // Give aperture 1 a different selector so it cannot silently control MM_DATA.
            try set(card, 0xE0, endian | ((endian + 1) % 3) << 2)
            for width in [1, 2, 4] {
                for lane in 0...(4 - width) {
                    for i in 0..<8 { card.vram[0x100 + i] = UInt8(0x80 + i) }
                    try set(card, 0, 0x8000_0100)
                    let address = framebuffer + 0x100 + UInt32(lane)
                    XCTAssertEqual(try card.memoryRead(mmio + 4 + UInt32(lane), width: width),
                                   try card.memoryRead(address, width: width))
                    let before = card.drawCount
                    let value: UInt32 = width == 1 ? 0x12 : width == 2 ? 0x1234 : 0x1234_5678
                    try card.memoryWrite(mmio + 4 + UInt32(lane), width: width, value: value)
                    XCTAssertEqual(try card.memoryRead(address, width: width), value)
                    let swap = endian == 1 ? 1 : endian == 2 ? 3 : 0
                    for i in 0..<8 {
                        let cpuLane = i ^ swap
                        let expected = (lane..<(lane + width)).contains(cpuLane)
                            ? UInt8(truncatingIfNeeded: value >> ((width - 1 - (cpuLane - lane)) * 8))
                            : UInt8(0x80 + i)
                        XCTAssertEqual(card.vram[0x100 + i], expected)
                    }
                    XCTAssertEqual(card.drawCount, before + 1)
                    XCTAssertEqual(try card.memoryRead(mmio, width: 4).byteSwapped, 0x8000_0100)
                }
            }
        }
    }

    func testMirrorsAndIOShareIndexAndFramebufferWithoutIncrement() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try card.ioWrite(io, width: 4, value: UInt32(0x8000_0200).byteSwapped)
        try card.memoryWrite(mmio + 0x2004, width: 4, value: 0x1122_3344)
        XCTAssertEqual(try card.ioRead(io + 4, width: 4), 0x1122_3344)
        try card.ioWrite(io + 5, width: 2, value: 0xAABB)
        XCTAssertEqual(try card.memoryRead(mmio + 4, width: 4), 0x11AA_BB44)
        XCTAssertEqual(try card.memoryRead(mmio + 0x2000, width: 4).byteSwapped, 0x8000_0200)
        try card.memoryWrite(framebuffer + 0x200, width: 4, value: 0x5566_7788)
        XCTAssertEqual(try card.ioRead(io + 4, width: 4), 0x5566_7788)
    }

    func testLastWordAndOutOfAllocationRejectWithoutWrapping() throws {
        let card = ATIRage128Pro()
        try configure(card)
        let end = UInt32(ATIRage128Pro.vramSize)
        for endian: UInt32 in 0...2 {
            try set(card, 0xE0, endian)
            try set(card, 0, 0x8000_0000 | (end - 4))
            try card.memoryWrite(mmio + 4, width: 4, value: 0x1234_5678)
            XCTAssertEqual(try card.memoryRead(mmio + 4, width: 4), 0x1234_5678)
            XCTAssertEqual(try card.memoryRead(mmio + 7, width: 1), 0x78)
            let count = card.drawCount
            for index in [end, end + 4, 0x0400_0000, 0x07FF_FFFC] {
                try set(card, 0, 0x8000_0000 | index)
                for width in [1, 2, 4] {
                    XCTAssertThrowsError(try card.memoryRead(mmio + 4, width: width))
                    XCTAssertThrowsError(try card.memoryWrite(mmio + 4, width: width, value: .max))
                }
            }
            XCTAssertEqual(card.drawCount, count)
            XCTAssertEqual(card.vram[0], 0)
            XCTAssertEqual(try card.memoryRead(framebuffer + end - 4, width: 4), 0x1234_5678)
        }
    }

    func testInvalidTransfersAndRegisterRecursionRemainRejected() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0, 0x8000_0000)
        for (lane, width) in [(0, 3), (1, 4), (3, 2)] {
            XCTAssertThrowsError(try card.memoryWrite(mmio + 4 + UInt32(lane), width: width, value: .max))
            XCTAssertThrowsError(try card.ioRead(io + 4 + UInt32(lane), width: width))
        }
        XCTAssertEqual(card.drawCount, 0)
        XCTAssertEqual(card.vram[0], 0)
        try set(card, 0, 4)
        XCTAssertThrowsError(try card.memoryRead(mmio + 4, width: 4))
        XCTAssertThrowsError(try card.ioWrite(io + 4, width: 4, value: .max))
        try set(card, 0, 0x147C)
        try card.ioWrite(io + 4, width: 4, value: UInt32(0xAABB_CCDD).byteSwapped)
        XCTAssertEqual(try card.memoryRead(mmio + 0x147C, width: 4).byteSwapped, 0xAABB_CCDD)
    }

    func testIndexPartialWritesAndReservedBitMask() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0, .max)
        XCTAssertEqual(try card.memoryRead(mmio, width: 4).byteSwapped, 0x87FF_FFFC)
        try set(card, 0, 0)
        try card.ioWrite(io + 3, width: 1, value: 0x80)
        try card.memoryWrite(mmio + 0x2000, width: 2, value: 0x0701)
        XCTAssertEqual(try card.ioRead(io, width: 4).byteSwapped, 0x8000_0104)
        try card.ioWrite(io + 4, width: 1, value: 0xAB)
        XCTAssertEqual(card.vram[0x104], 0xAB)
    }

    func testIndependentPCIDecodeAndUnmappedFramebufferBAR() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0, 0x8000_0000)
        try card.write(offset: 0x10, width: 4, value: 0)
        try card.write(offset: 4, width: 1, value: 1)
        XCTAssertThrowsError(try card.memoryRead(mmio + 4, width: 4))
        try card.ioWrite(io + 4, width: 4, value: 0x1234_5678)
        XCTAssertEqual(try card.ioRead(io + 4, width: 4), 0x1234_5678)
        try card.write(offset: 4, width: 1, value: 2)
        XCTAssertThrowsError(try card.ioRead(io + 4, width: 4))
        XCTAssertEqual(try card.memoryRead(mmio + 4, width: 4), 0x1234_5678)
        try card.write(offset: 4, width: 1, value: 0)
        XCTAssertThrowsError(try card.memoryWrite(mmio + 4, width: 4, value: 0))
        XCTAssertThrowsError(try card.ioWrite(io + 4, width: 4, value: 0))
        XCTAssertEqual(card.vram[0], 0x12)
    }

    func testGUIResetAllowsCPUTransfersAndFullResetClearsIndex() throws {
        let card = ATIRage128Pro()
        try configure(card)
        try set(card, 0x0704, 0x1000_0000)
        try set(card, 0x1000, 0x147C / 4)
        try set(card, 0, 0x8000_0040)
        try card.memoryWrite(mmio + 4, width: 4, value: 0x1122_3344)
        XCTAssertNotEqual(try card.memoryRead(mmio + 0x07B8, width: 4).byteSwapped & 0x10000, 0)
        try set(card, 0xF0, 1)
        try card.ioWrite(io + 4, width: 4, value: 0x5566_7788)
        XCTAssertEqual(try card.memoryRead(mmio + 4, width: 4), 0x5566_7788)
        XCTAssertEqual(card.drawCount, 2)
        card.reset()
        XCTAssertFalse(card.decodes(mmio))
        XCTAssertFalse(card.decodesIO(io))
        try configure(card)
        XCTAssertEqual(try card.memoryRead(mmio, width: 4), 0)
        XCTAssertEqual(card.drawCount, 0)
        try set(card, 0, 0x8000_0040)
        XCTAssertEqual(try card.memoryRead(mmio + 4, width: 4), 0x5566_7788)
    }
}
