import XCTest
@testable import BeigeBoxCore

final class ATIRage128ProTests: XCTestCase {
    private let framebuffer: UInt32 = 0x8000_0000
    private let mmio: UInt32 = 0x9000_0000
    private let io: UInt32 = 0x1000

    private func configured() throws -> ATIRage128Pro {
        let card = ATIRage128Pro()
        try card.write(offset: 0x10, width: 4, value: framebuffer.byteSwapped)
        try card.write(offset: 0x14, width: 4, value: io.byteSwapped)
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 4, width: 1, value: 3)
        return card
    }

    private func set(_ card: ATIRage128Pro, _ offset: UInt32, _ value: UInt32) throws {
        try card.memoryWrite(mmio + offset, width: 4, value: value.byteSwapped)
    }

    private func get(_ card: ATIRage128Pro, _ offset: UInt32) throws -> UInt32 {
        try card.memoryRead(mmio + offset, width: 4).byteSwapped
    }

    private func mode(_ card: ATIRage128Pro, depth: UInt32 = 6, pitch: UInt32 = 80) throws {
        try set(card, 0x200, 79 << 16 | 99)
        try set(card, 0x208, 479 << 16 | 524)
        try set(card, 0x22C, pitch)
        try set(card, 0x50, 0x0300_0000 | depth << 8)
    }

    func testIdentityAndReadOnlyConfigurationLanes() throws {
        let card = ATIRage128Pro()
        XCTAssertEqual(try card.read(offset: 0, width: 4), 0x0210_4650)
        for (lane, byte) in [0x02, 0x10, 0x46, 0x50].enumerated() {
            XCTAssertEqual(try card.read(offset: UInt32(lane), width: 1), UInt32(byte))
        }
        XCTAssertEqual(try card.read(offset: 2, width: 2), 0x4650)
        XCTAssertEqual(try card.read(offset: 8, width: 4).byteSwapped, 0x0380_0000)
        try card.write(offset: 0, width: 4, value: .max)
        try card.write(offset: 8, width: 4, value: .max)
        XCTAssertEqual(try card.read(offset: 0, width: 4), 0x0210_4650)
        XCTAssertEqual(try card.read(offset: 8, width: 4).byteSwapped, 0x0380_0000)
        try card.write(offset: 4, width: 4, value: .max)
        XCTAssertEqual(card.command, 0x2A7)
        XCTAssertEqual(try card.read(offset: 4, width: 4).byteSwapped, 0x0280_02A7)
        try card.write(offset: 5, width: 1, value: 0)
        XCTAssertEqual(card.command, 0xA7)
        for offset: UInt32 in [0x30, 0x34, 0x3D, 0x50] {
            XCTAssertEqual(try card.read(offset: offset, width: 1), 0)
        }
    }

    func testBARProbeAssignmentAndDecodeGates() throws {
        let card = ATIRage128Pro()
        for (offset, mask): (UInt32, UInt32) in [(0x10, 0xFC00_0008), (0x14, 0xFFFF_FF01), (0x18, 0xFFFF_C000)] {
            try card.write(offset: offset, width: 4, value: .max)
            XCTAssertEqual(try card.read(offset: offset, width: 4).byteSwapped, mask)
        }
        try card.write(offset: 0x10, width: 4, value: framebuffer.byteSwapped)
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 0x14, width: 4, value: io.byteSwapped)
        XCTAssertFalse(card.decodes(framebuffer))
        XCTAssertThrowsError(try card.memoryRead(framebuffer, width: 1))
        XCTAssertFalse(card.decodesIO(io))
        try card.write(offset: 4, width: 1, value: 2)
        XCTAssertTrue(card.decodes(framebuffer))
        XCTAssertTrue(card.decodes(framebuffer + 0x03FF_FFFF))
        XCTAssertFalse(card.decodes(framebuffer + 0x0400_0000))
        XCTAssertTrue(card.decodes(mmio + 0x3FFF))
        XCTAssertFalse(card.decodes(mmio + 0x4000))
        XCTAssertFalse(card.decodesIO(io))
        try card.write(offset: 4, width: 1, value: 1)
        XCTAssertFalse(card.decodes(mmio))
        XCTAssertTrue(card.decodesIO(io + 255))
        XCTAssertFalse(card.decodesIO(io + 256))
        try card.write(offset: 0x14, width: 4, value: 0)
        XCTAssertFalse(card.decodesIO(0))
        XCTAssertThrowsError(try card.ioWrite(0, width: 1, value: 0))
    }

    func testRegisterMirrorsIndirectAccessAndConfigurationView() throws {
        let card = try configured()
        try set(card, 0x10, 0x1234_5678)
        XCTAssertEqual(try get(card, 0x2010), 0x1234_5678)
        try card.memoryWrite(mmio + 0x2011, width: 2, value: 0xAABB)
        XCTAssertEqual(try get(card, 0x10), 0x12BB_AA78)
        try card.ioWrite(io, width: 4, value: UInt32(0x200).byteSwapped)
        try card.ioWrite(io + 4, width: 4, value: UInt32(0x004F_0063).byteSwapped)
        XCTAssertEqual(try get(card, 0x200), 0x004F_0063)
        XCTAssertEqual(try card.ioRead(io + 5, width: 2), 0x004F)
        XCTAssertEqual(try get(card, 0xF00), 0x5046_1002)
        try set(card, 0x2F10, 0)
        XCTAssertEqual(card.memoryBase, framebuffer)
        XCTAssertEqual(try get(card, 0x100), framebuffer)
        XCTAssertEqual(try get(card, 0x104), framebuffer + 0x0200_0000)
        XCTAssertEqual(try get(card, 0x108), 0x0200_0000)
        XCTAssertEqual(try get(card, 0x10C), mmio + 0x2000)
        XCTAssertEqual(try get(card, 0x110), 0x2000)
        XCTAssertEqual(try get(card, 0xF8), UInt32(ATIRage128Pro.vramSize))
        try set(card, 0xF8, .max)
        XCTAssertEqual(try get(card, 0xF8), 0x03E0_0000)
    }

    func testLinearFramebufferEndiannessAndFullCapacity() throws {
        let card = try configured()
        let second = framebuffer + 0x0200_0000
        for endian: UInt32 in 0...2 {
            try set(card, 0xE0, endian << 2)
            try card.memoryWrite(second + 12, width: 4, value: 0x1122_3344)
            let expected: [UInt8] = endian == 0 ? [0x11, 0x22, 0x33, 0x44]
                : endian == 1 ? [0x22, 0x11, 0x44, 0x33] : [0x44, 0x33, 0x22, 0x11]
            XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram + 12, count: 4)), expected)
            XCTAssertEqual(try card.memoryRead(second + 12, width: 4), 0x1122_3344)
            XCTAssertEqual(try card.memoryRead(framebuffer + 12, width: 4),
                           expected.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        }
        try set(card, 0xE0, 0)
        // There is no mach64 register overlay at the end of the first eight MiB.
        for offset: UInt32 in [0x7F_FC00, 0xFF_FC00, 0x1FF_FFFC] {
            try card.memoryWrite(framebuffer + offset, width: 4, value: 0xAABB_CCDD)
            XCTAssertEqual(try card.memoryRead(second + offset, width: 4), 0xAABB_CCDD)
        }
        // Both aperture controls work independently; unaligned pixels retain byte-lane order.
        try set(card, 0xE0, 2)
        try card.memoryWrite(framebuffer + 1, width: 2, value: 0x1234)
        XCTAssertEqual(card.vram[2], 0x12)
        XCTAssertEqual(card.vram[1], 0x34)
        XCTAssertEqual(try card.memoryRead(second + 1, width: 2), 0x3412)
        XCTAssertEqual(card.drawCount, 7)
    }

    func testCRTCFormatOffsetPitchAndDisplayGuards() throws {
        let card = try configured()
        XCTAssertNil(card.displayState())
        for depth: UInt32 in 2...6 {
            try mode(card, depth: depth, pitch: 84)
            try set(card, 0x224, 0x123F)
            let state = try XCTUnwrap(card.displayState())
            XCTAssertEqual(state.width, 640)
            XCTAssertEqual(state.height, 480)
            XCTAssertEqual(state.depth, Int(depth))
            XCTAssertEqual(state.start, 0x1238)
            XCTAssertEqual(state.pitch, 672 * [0, 0, 1, 2, 2, 3, 4][Int(depth)])
            XCTAssertFalse(state.cursorVisible)
        }
        for control: UInt32 in [0, 0x0200_0600, 0x0700_0600, 0x0300_0601, 0x0300_0602, 0x0301_0600, 0x0300_0100] {
            try set(card, 0x50, control)
            XCTAssertNil(card.displayState())
        }
        try mode(card)
        try set(card, 0x54, 0x400)
        XCTAssertNil(card.displayState())
        try set(card, 0x54, 0)
        try set(card, 0x228, 0x8000)
        XCTAssertNil(card.displayState())
        try set(card, 0x228, 0)
        try set(card, 0x22C, 79)
        XCTAssertNil(card.displayState())
        try set(card, 0x22C, 80)
        try set(card, 0x224, 0x01FF_FFF8)
        XCTAssertNil(card.displayState())
        try set(card, 0x224, 0x8000_0000)
        XCTAssertNil(card.displayState())
        try set(card, 0x224, 0)
        XCTAssertNotNil(card.displayState())
    }

    func testPaletteReadWriteIndicesAndSixBitAccess() throws {
        let card = try configured()
        try mode(card, depth: 2)
        try set(card, 0x58, 0x100)
        try set(card, 0xB0, 0x00FF_00FF)
        try set(card, 0xB4, 0x0012_3456)
        XCTAssertEqual(try get(card, 0xB0), 0x00FF_0000)
        XCTAssertEqual(try get(card, 0xB4), 0x0012_3456)
        XCTAssertEqual(try get(card, 0xB0), 0)
        XCTAssertEqual(Array(try XCTUnwrap(card.displayState()).palette.suffix(3)), [0x12, 0x34, 0x56])
        try set(card, 0x58, 0)
        try set(card, 0xB0, 0x0002_0002)
        try set(card, 0xB4, 0x003F_2010)
        XCTAssertEqual(try get(card, 0xB4), 0x003F_2010)
        let state = try XCTUnwrap(card.displayState())
        XCTAssertTrue(state.eightBitDAC)
        XCTAssertEqual(Array(state.palette[6..<9]), [252, 128, 64])
        XCTAssertThrowsError(try card.memoryRead(mmio + 0xB4, width: 1))
    }

    func testInvalidTransactionsDoNotMutateOrWrap() throws {
        let card = try configured()
        for width in [-1, 0, 3, 8] {
            XCTAssertThrowsError(try card.write(offset: 0x10, width: width, value: .max))
            XCTAssertThrowsError(try card.memoryWrite(framebuffer, width: width, value: .max))
        }
        for offset: UInt32 in [3, 255, 256, .max] {
            XCTAssertThrowsError(try card.read(offset: offset, width: 4))
            XCTAssertThrowsError(try card.write(offset: offset, width: 4, value: .max))
        }
        XCTAssertThrowsError(try card.memoryWrite(mmio + 0x11, width: 4, value: .max))
        XCTAssertEqual(try get(card, 0x10), 0)
        let end = framebuffer + ATIRage128Pro.apertureSize
        XCTAssertThrowsError(try card.memoryWrite(end - 1, width: 4, value: .max))
        XCTAssertThrowsError(try card.memoryRead(end - 1, width: 4))
        XCTAssertEqual(card.vram[ATIRage128Pro.vramSize - 1], 0)
        XCTAssertEqual(card.vram[0], 0)
        XCTAssertEqual(card.drawCount, 0)
        XCTAssertEqual(card.memoryBase, framebuffer)
    }

    func testUnsupportedEnginesAndIndirectRecursionStopExplicitly() throws {
        let card = try configured()
        XCTAssertEqual(try get(card, 0x1740), 64)
        XCTAssertThrowsError(try set(card, 0x1740, 1))
        for offset: UInt32 in [0x1838, 0x0700, 0x08, 0x34] {
            XCTAssertThrowsError(try set(card, offset, 1))
            XCTAssertThrowsError(try get(card, offset))
        }
        for config: UInt32 in [3, 12, 16, 0x100] {
            XCTAssertThrowsError(try set(card, 0xE0, config))
            XCTAssertEqual(try get(card, 0xE0), 0)
        }
        try set(card, 0, 4)
        XCTAssertThrowsError(try get(card, 4))
        XCTAssertThrowsError(try set(card, 4, 0))
        try set(card, 0, 0x8000_0000)
        XCTAssertThrowsError(try get(card, 4))
        XCTAssertThrowsError(try set(card, 4, .max))
        XCTAssertEqual(card.vram[0], 0)
        XCTAssertEqual(card.drawCount, 0)
    }
    private func drawing(_ card: ATIRage128Pro, depth: UInt32 = 6, rop: UInt32 = 0xF0) throws {
        try set(card, 0x16E4, 2) // Sixteen pixels per row.
        try set(card, 0x16E8, 0x000F_000F)
        try set(card, 0x146C, 0x7000_30D0 | depth << 8 | rop << 16 | 2 << 24)
        try set(card, 0x147C, 0x1234_5678)
    }

    private func pixel(_ card: ATIRage128Pro, _ x: Int, _ y: Int, bytes: Int = 4) -> UInt32 {
        (0..<bytes).reduce(UInt32(0)) { $0 | UInt32(card.vram[(y * 16 + x) * bytes + $1]) << ($1 * 8) }
    }

    func testSolidRectanglesAllSupportedDepthsAndAliases() throws {
        for (depth, bytes): (UInt32, Int) in [(2, 1), (3, 2), (4, 2), (6, 4)] {
            let card = try configured()
            try drawing(card, depth: depth)
            try set(card, 0x1594, 2 << 16 | 3)
            XCTAssertEqual(try get(card, 0x1438), 3 << 16 | 2)
            try set(card, 0x1598, 4 << 16 | 2)
            let color: UInt32 = bytes == 1 ? 0x78 : bytes == 2 ? 0x5678 : 0x1234_5678
            for y in 0..<8 { for x in 0..<16 {
                XCTAssertEqual(pixel(card, x, y, bytes: bytes), (2..<6).contains(x) && (3..<5).contains(y) ? color : 0)
            } }
            XCTAssertEqual(card.drawCount, 1)
            XCTAssertEqual(try get(card, 0x1740), 64)
        }
    }

    func testClipMaskAndXOR() throws {
        let card = try configured()
        try drawing(card)
        try set(card, 0x16EC, 2 << 16 | 2)
        try set(card, 0x16F0, 3 << 16 | 4)
        try set(card, 0x16CC, 0x00FF_00FF)
        try set(card, 0x143C, 8 << 16 | 8)
        XCTAssertEqual(pixel(card, 2, 2), 0x0034_0078)
        XCTAssertEqual(pixel(card, 4, 3), 0x0034_0078)
        XCTAssertEqual(pixel(card, 1, 2), 0)
        XCTAssertEqual(pixel(card, 4, 4), 0)
        try set(card, 0x16C8, 0x005A_0000)
        try set(card, 0x143C, 8 << 16 | 8)
        XCTAssertEqual(pixel(card, 2, 2), 0)
    }

    func testOverlappingCopiesInBothDirections() throws {
        let card = try configured()
        try drawing(card, depth: 2, rop: 0xCC)
        for x in 0..<16 { card.vram[x] = UInt8(x + 1) }
        try set(card, 0x1434, 7)
        try set(card, 0x1438, 9)
        try set(card, 0x16D0, 1 << 15) // Right to left.
        try set(card, 0x143C, 1 << 16 | 8)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 10)), [1, 2, 1, 2, 3, 4, 5, 6, 7, 8])
        try set(card, 0x1434, 2)
        try set(card, 0x1438, 0)
        try set(card, 0x16C0, 3)
        try set(card, 0x1410, 1)
        try set(card, 0x140C, 8)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 8)), [1, 2, 3, 4, 5, 6, 7, 8])
    }

    func testVerticalOverlapAndPitchOffsetAliases() throws {
        let card = try configured()
        try drawing(card, depth: 2, rop: 0xCC)
        try set(card, 0x1428, 2 << 21 | 4)
        try set(card, 0x142C, 2 << 21 | 4)
        XCTAssertEqual(try get(card, 0x1404), 128)
        XCTAssertEqual(try get(card, 0x15B0), 2)
        for y in 0..<4 { for x in 0..<16 { card.vram[128 + y * 16 + x] = UInt8(y + 1) } }
        try set(card, 0x1434, 2 << 16)
        try set(card, 0x1438, 3 << 16)
        try set(card, 0x16C0, 1)
        try set(card, 0x143C, 3 << 16 | 16)
        for y in 1..<4 { XCTAssertEqual(card.vram[128 + y * 16], UInt8(y)) }
    }

    func testRejectedDrawingLeavesVRAMAndCounterUnchanged() throws {
        let card = try configured()
        try drawing(card)
        try set(card, 0x1408, 0x10002)
        XCTAssertThrowsError(try set(card, 0x143C, 2 << 16 | 2))
        try set(card, 0x1408, 2)
        try set(card, 0x1404, UInt32(ATIRage128Pro.vramSize - 16))
        XCTAssertThrowsError(try set(card, 0x143C, 2 << 16 | 8))
        try set(card, 0x1404, 0)
        try set(card, 0x16C4, 6) // Unsupported patterned brush.
        XCTAssertThrowsError(try set(card, 0x143C, 2 << 16 | 2))
        XCTAssertThrowsError(try card.memoryWrite(mmio + 0x140C, width: 2, value: 1))
        XCTAssertEqual(card.drawCount, 0)
        XCTAssertEqual(pixel(card, 0, 0), 0)
        XCTAssertEqual(try get(card, 0x143C), 0)
    }

    private func rendering(_ card: ATIRage128Pro, depth: UInt32 = 6) throws {
        try set(card, 0x0704, 0x1000_0000)
        try set(card, 0x071C, 0x13E) // Both faces solid, flat shading, 3D.
        try set(card, 0x1A00, 0x80)
        try set(card, 0x1C80, 2 << 21)
        try set(card, 0x1C84, 0x78CC_30DA | depth << 8)
        try set(card, 0x1C88, 0)
        try set(card, 0x1C8C, 0x000F_000F)
        try set(card, 0x1CA0, 0x200)
        try set(card, 0x1D44, .max)
    }

    private func vertex(_ x: Float, _ y: Float, _ color: UInt32, z: Float = 0.5,
                        rhw: Bool = false) -> [UInt32] {
        [x.bitPattern, y.bitPattern, z.bitPattern] + (rhw ? [Float(1).bitPattern] : []) + [color]
    }

    private func submit(_ card: ATIRage128Pro, _ words: [UInt32]) throws {
        for (index, word) in words.enumerated() { try set(card, index & 1 == 0 ? 0x1000 : 0x1004, word) }
    }

    private func primitive(_ card: ATIRage128Pro, _ vertices: [[UInt32]], kind: UInt32 = 4,
                           rhw: Bool = false) throws {
        let payload = [UInt32(rhw ? 9 : 8), UInt32(vertices.count) << 16 | 0x30 | kind] + vertices.flatMap { $0 }
        try submit(card, [0xC000_2500 | UInt32(payload.count - 1) << 16] + payload)
    }

    private func triangle(_ card: ATIRage128Pro, color: UInt32, z: Float = 0.5) throws {
        try primitive(card, [vertex(0, 0, color, z: z), vertex(8, 0, color, z: z), vertex(0, 8, color, z: z)])
    }

    func testPM4FlatTriangleAndGouraudPixels() throws {
        let card = try configured()
        try rendering(card)
        let vertices = [vertex(0, 0, 0xFFFF_0000), vertex(8, 0, 0xFF00_FF00), vertex(0, 8, 0xFF00_00FF)]
        try primitive(card, vertices)
        XCTAssertEqual(pixel(card, 1, 1), 0xFFFF_0000)
        XCTAssertEqual(pixel(card, 7, 7), 0)
        try set(card, 0x071C, 0x413E) // OpenGL provoking vertex.
        try primitive(card, vertices)
        XCTAssertEqual(pixel(card, 1, 1), 0xFF00_00FF)
        try set(card, 0x071C, 0x15E)
        try primitive(card, vertices)
        XCTAssertEqual(pixel(card, 1, 1), 0xFF9F_3030)
        XCTAssertEqual(card.drawCount, 3)
        XCTAssertEqual(try get(card, 0x07B8), 192)
    }

    func testPM4TriangleColorFormatsAndPlaneMask() throws {
        for (depth, expected): (UInt32, UInt32) in [(3, 0x7C00), (4, 0xF800), (6, 0xFFFF_0000)] {
            let card = try configured()
            try rendering(card, depth: depth)
            try triangle(card, color: 0xFFFF_0000)
            let bytes = depth == 6 ? 4 : 2
            XCTAssertEqual(pixel(card, 1, 1, bytes: bytes), expected)
            try set(card, 0x1D44, 0xFF)
            try triangle(card, color: 0xFF00_00FF)
            XCTAssertEqual(pixel(card, 1, 1, bytes: bytes), (expected & ~0xFF) | (depth == 6 ? 255 : 31))
        }
    }

    func testPM4DepthOcclusionAndReadOnlyDepth() throws {
        for zFormat: UInt32 in [0, 2] {
            let card = try configured()
            try rendering(card)
            try set(card, 0x1C90, 4096)
            try set(card, 0x1C94, 2)
            try set(card, 0x1C98, zFormat | 0x10)
            try set(card, 0x1C9C, 3)
            for i in 4096..<5120 { card.vram[i] = 255 }
            try triangle(card, color: 0xFFFF_0000, z: 0.5)
            try triangle(card, color: 0xFF00_00FF, z: 0.75)
            XCTAssertEqual(pixel(card, 1, 1), 0xFFFF_0000)
            try triangle(card, color: 0xFF00_FF00, z: 0.25)
            XCTAssertEqual(pixel(card, 1, 1), 0xFF00_FF00)
            let bytes = zFormat == 0 ? 2 : 4
            let address = 4096 + 17 * bytes
            let z = (0..<bytes).reduce(UInt32(0)) { $0 | UInt32(card.vram[address + $1]) << ($1 * 8) }
            XCTAssertEqual(z, zFormat == 0 ? 0x4000 : 0xFF40_0000)
            try set(card, 0x1C9C, 1)
            try triangle(card, color: 0xFFFF_FFFF, z: 0.125)
            XCTAssertEqual(pixel(card, 1, 1), 0xFFFF_FFFF)
            XCTAssertEqual((0..<bytes).reduce(UInt32(0)) { $0 | UInt32(card.vram[address + $1]) << ($1 * 8) }, z)
        }
    }

    func testPM4AlphaTestPrecedesDepthAndBlending() throws {
        let card = try configured()
        try rendering(card)
        try triangle(card, color: 0xFF00_00FF)
        try set(card, 0x1C90, 4096)
        try set(card, 0x1C94, 2)
        try set(card, 0x1C98, 0x70)
        try set(card, 0x1C9C, 0x603)
        try set(card, 0x1CA0, 0x0554_0280) // Alpha > 128, SRC_ALPHA / ONE_MINUS_SRC_ALPHA.
        try triangle(card, color: 0x80FF_0000)
        XCTAssertEqual(pixel(card, 1, 1), 0xFF00_00FF)
        XCTAssertEqual(card.vram[4096 + 35], 0)
        try set(card, 0x1CA0, 0x0454_0280) // Alpha >= 128.
        try triangle(card, color: 0x80FF_0000)
        XCTAssertEqual(pixel(card, 1, 1), 0xBF80_007F)
        XCTAssertEqual(card.vram[4096 + 35], 0x80)
    }

    func testPM4CullingScissorAndReversedWinding() throws {
        let card = try configured()
        try rendering(card)
        try set(card, 0x071C, 0x126) // Cull clockwise front faces.
        try triangle(card, color: .max)
        XCTAssertEqual(pixel(card, 1, 1), 0)
        XCTAssertEqual(card.drawCount, 0)
        try set(card, 0x1C88, 2 << 16 | 2)
        try set(card, 0x1C8C, 3 << 16 | 3)
        try primitive(card, [vertex(0, 0, .max), vertex(0, 8, .max), vertex(8, 0, .max)])
        XCTAssertEqual(pixel(card, 2, 2), .max)
        XCTAssertEqual(pixel(card, 1, 2), 0)
        XCTAssertEqual(pixel(card, 2, 4), 0)
    }

    func testPM4FanStripAndSharedEdgesBlendOnce() throws {
        for kind: UInt32 in [4, 5, 6] {
            let card = try configured()
            try rendering(card)
            try set(card, 0x1C9C, 0x200)
            try set(card, 0x1CA0, 0x0011_0200) // Additive blending exposes double-covered edges.
            let a = vertex(0, 0, 0x1020_3040, rhw: true), b = vertex(4, 0, 0x1020_3040, rhw: true)
            let c = vertex(4, 4, 0x1020_3040, rhw: true), d = vertex(0, 4, 0x1020_3040, rhw: true)
            let vertices = kind == 4 ? [a, b, c, a, c, d] : kind == 5 ? [a, b, c, d] : [b, c, a, d]
            try primitive(card, vertices, kind: kind, rhw: true)
            for y in 0..<5 { for x in 0..<5 {
                XCTAssertEqual(pixel(card, x, y), x < 4 && y < 4 ? 0x1020_3040 : 0)
            } }
        }
    }

    func testPM4RegisterPacketsAndPartialSubmission() throws {
        let card = try configured()
        try rendering(card)
        try submit(card, [1 << 16 | 0x1C88 / 4, 0x0002_0002])
        XCTAssertNotEqual(try get(card, 0x07B8) & 0x10000, 0)
        XCTAssertEqual(try get(card, 0x1C88), 0)
        try submit(card, [0x0005_0005])
        XCTAssertEqual(try get(card, 0x1C88), 0x0002_0002)
        XCTAssertEqual(try get(card, 0x1C8C), 0x0005_0005)
        try submit(card, [0x4000_0000 | (0x1D44 / 4) << 11 | 0x1C88 / 4, 0, 0xFF])
        try submit(card, [0x0001_8000 | 0x1D44 / 4, 0, .max])
        try submit(card, [0x8000_0000, 0xC000_1000, 0xDEAD_BEEF])
        try triangle(card, color: 0xFF12_3456)
        XCTAssertEqual(pixel(card, 1, 1), 0xFF12_3456)
        XCTAssertEqual(pixel(card, 6, 0), 0)
    }

    func testPM4MalformedCommandsRecoverWithoutDrawing() throws {
        let card = try configured()
        try rendering(card)
        XCTAssertThrowsError(try submit(card, [0xCFFF_2500]))
        XCTAssertThrowsError(try submit(card, [0xC000_2300, 0]))
        XCTAssertThrowsError(try submit(card, [0x1000 / 4, 0]))
        XCTAssertThrowsError(try primitive(card, [vertex(0, 0, .max), vertex(8, 0, .max), vertex(.nan, 8, .max)]))
        try set(card, 0x1C80, 2 << 21 | UInt32((ATIRage128Pro.vramSize - 32) / 32))
        XCTAssertThrowsError(try triangle(card, color: .max))
        XCTAssertEqual(card.vram[ATIRage128Pro.vramSize - 32], 0)
        try set(card, 0x1C80, 2 << 21)
        try set(card, 0x1C9C, 0x10) // Unsupported texture lookup must not silently draw.
        XCTAssertThrowsError(try triangle(card, color: .max))
        try set(card, 0x1C9C, 0)
        XCTAssertEqual(pixel(card, 1, 1), 0)
        XCTAssertEqual(card.drawCount, 0)
        try triangle(card, color: .max)
        XCTAssertEqual(pixel(card, 1, 1), .max)
    }

    func testPM4LaterInvalidTriangleDoesNotPartiallyDraw() throws {
        let card = try configured()
        try rendering(card)
        try set(card, 0x1C8C, 0x001F_001F)
        let first = [vertex(0, 0, .max), vertex(8, 0, .max), vertex(0, 8, .max)]
        let invalid = [vertex(16, 0, .max), vertex(24, 0, .max), vertex(16, 8, .max)]
        XCTAssertThrowsError(try primitive(card, first + invalid))
        XCTAssertEqual(pixel(card, 1, 1), 0)
        XCTAssertEqual(card.drawCount, 0)
    }

    func testPM4ResetAndModeChangeDiscardPartialPacket() throws {
        let card = try configured()
        try rendering(card)
        try submit(card, [0xC00D_2500, 8])
        try set(card, 0x0704, 0)
        XCTAssertThrowsError(try submit(card, [0x8000_0000]))
        try set(card, 0x0704, 0x1000_0000)
        try triangle(card, color: .max)
        try submit(card, [0xC00D_2500, 8])
        card.reset()
        try card.write(offset: 0x18, width: 4, value: mmio.byteSwapped)
        try card.write(offset: 4, width: 1, value: 2)
        try rendering(card)
        XCTAssertEqual(try get(card, 0x07B8), 192)
        try triangle(card, color: 0xFF12_3456)
        XCTAssertEqual(pixel(card, 1, 1), 0xFF12_3456)
        XCTAssertEqual(card.drawCount, 1)
    }




    func testResetKeepsVRAMButClearsConfigurationAndScanout() throws {
        let card = try configured()
        try mode(card)
        try card.memoryWrite(framebuffer, width: 4, value: 0x1234_5678)
        card.reset()
        XCTAssertEqual(card.memoryBase, 0)
        XCTAssertEqual(card.registerBase, 0)
        XCTAssertEqual(card.ioBase, 0)
        XCTAssertEqual(card.command, 0x80)
        XCTAssertFalse(card.decodes(framebuffer))
        XCTAssertNil(card.displayState())
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 4)), [0x12, 0x34, 0x56, 0x78])
        XCTAssertEqual(card.drawCount, 0)
    }
}
