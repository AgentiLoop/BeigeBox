import XCTest
@testable import BeigeBoxCore

final class Radeon7000Tests: XCTestCase {
    private let framebuffer: UInt32 = 0x9000_0000
    private let registers: UInt32 = 0x9800_0000

    private func select(_ machine: Machine, offset: UInt32) throws {
        let address = UInt32(0x8000_0000) | UInt32(Machine.radeon7000Slot << 11) | offset
        try machine.bus.write(Grackle.base, value: address.byteSwapped)
    }

    private func config(_ machine: Machine, _ offset: UInt32) throws -> UInt32 {
        try select(machine, offset: offset)
        return try machine.bus.read(Grackle.base + 0x20_0000).byteSwapped
    }

    private func configure(_ machine: Machine, _ offset: UInt32, _ value: UInt32) throws {
        try select(machine, offset: offset)
        try machine.bus.write(Grackle.base + 0x20_0000, value: value.byteSwapped)
    }

    private func mapped() throws -> (Machine, ATIRadeon7000) {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
        try machine.attachRadeon7000()
        try configure(machine, 0x10, framebuffer)
        try configure(machine, 0x18, registers)
        try configure(machine, 4, 2)
        return (machine, try XCTUnwrap(machine.radeon7000))
    }

    /// Little-endian register access, as a PowerPC driver does with lwbrx/stwbrx.
    private func read(_ machine: Machine, _ offset: UInt32) throws -> UInt32 {
        try machine.bus.read(registers + offset).byteSwapped
    }

    private func write(_ machine: Machine, _ offset: UInt32, _ value: UInt32) throws {
        try machine.bus.write(registers + offset, value: value.byteSwapped)
    }

    func testPCIIdentityAndBARSizing() throws {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
        try machine.attachRadeon7000()
        XCTAssertEqual(try config(machine, 0), 0x5159_1002)
        XCTAssertEqual(try config(machine, 8), 0x0300_0000)
        XCTAssertEqual(try config(machine, 0x2C), 0x5159_1002)
        try configure(machine, 0x10, 0xFFFF_FFFF)
        XCTAssertEqual(try config(machine, 0x10), 0xF800_0008) // 128 MiB prefetchable
        try configure(machine, 0x18, 0xFFFF_FFFF)
        XCTAssertEqual(try config(machine, 0x18), 0xFFFF_0000) // 64 KiB registers
        XCTAssertThrowsError(try machine.attachRadeon7000())
        XCTAssertNil(machine.rage128Pro)
    }

    func testConfigurationRegistersAndMemorySize() throws {
        let (machine, _) = try mapped()
        XCTAssertEqual(try read(machine, 0xF8), 32 << 20)
        XCTAssertEqual(try read(machine, 0x100), framebuffer)
        XCTAssertEqual(try read(machine, 0x104), framebuffer + 0x0400_0000)
        XCTAssertEqual(try read(machine, 0x108), 0x0400_0000)
        XCTAssertEqual(try read(machine, 0xF00), 0x5159_1002)
    }

    func testUnknownRegistersStopWithOffsetAndValue() throws {
        let (machine, _) = try mapped()
        XCTAssertThrowsError(try write(machine, 0x1800, 0x1234)) { error in
            XCTAssertTrue("\(error)".contains("offset=0x1800"), "\(error)")
        }
        XCTAssertThrowsError(try read(machine, 0x1800)) // fog table: not modelled
    }

    func testPLLIndexDataAndAtomicUpdateReadsComplete() throws {
        let (machine, _) = try mapped()
        try write(machine, 0x08, 0x83)
        try write(machine, 0x0C, 0x0000_803C)
        try write(machine, 0x08, 0x03)
        XCTAssertEqual(try read(machine, 0x0C), 0x3C)
        XCTAssertThrowsError(try write(machine, 0x0C, 1)) // PLL_WR_EN clear
    }

    func testPaletteWriteAdvancesAndReadsBack() throws {
        let (machine, card) = try mapped()
        try write(machine, 0xB0, 5)
        try write(machine, 0xB4, 0x00AA_BBCC)
        try write(machine, 0xB4, 0x0011_2233)
        try write(machine, 0xB0, 6)
        XCTAssertEqual(try read(machine, 0xB4), 0x0011_2233)
        try card.setFirmwareMode(width: 640, height: 480, depth: 8)
        try write(machine, 0xB0, 5)
        try write(machine, 0xB4, 0x00AA_BBCC)
        let state = try XCTUnwrap(card.displayState())
        XCTAssertEqual(Array(state.palette[15..<18]), [0xAA, 0xBB, 0xCC])
    }

    func testSurfaceSwapSelectsApertureByteOrder() throws {
        let (machine, card) = try mapped()
        try machine.bus.write(framebuffer, value: 0x0102_0304)
        XCTAssertEqual((0..<4).map { card.vram[$0] }, [1, 2, 3, 4])
        try write(machine, 0xB00, 2 << 22) // AP1 32-bpp swap
        try machine.bus.write(framebuffer + 0x0400_0000 + 4, value: 0x0102_0304)
        XCTAssertEqual((4..<8).map { card.vram[$0] }, [4, 3, 2, 1])
        XCTAssertThrowsError(try write(machine, 0xB00, 1)) // surface controls unmodelled
    }

    func testDriverProgrammedCRTCProducesScanout() throws {
        let (machine, card) = try mapped()
        XCTAssertNil(card.displayState())
        try write(machine, 0x200, (1152 / 8 - 1) << 16)
        try write(machine, 0x208, (870 - 1) << 16)
        try write(machine, 0x22C, 1152 / 8)
        try write(machine, 0x224, 0x1000)
        try write(machine, 0x50, 0x0300_0400) // CRTC_EN | EXT_DISP_EN, 16 bpp
        let state = try XCTUnwrap(card.displayState())
        XCTAssertEqual([state.width, state.height, state.depth, state.pitch, state.start], [1152, 870, 4, 2304, 0x1000])
        try write(machine, 0x54, 0x400) // CRTC_DISPLAY_DIS
        XCTAssertNil(card.displayState())
    }

    func testCommandProcessorConfigurationLatchesButSubmissionStops() throws {
        let (machine, _) = try mapped()
        try write(machine, 0x7D4, 0)
        for i in 0..<3 { try write(machine, 0x7DC, UInt32(0x100 + i)); try write(machine, 0x7E0, UInt32(i)) }
        try write(machine, 0x7D8, 1)
        XCTAssertEqual(try read(machine, 0x7DC), 0x101)
        XCTAssertEqual(try read(machine, 0x7E0), 1)
        XCTAssertEqual(try read(machine, 0xE40), 0x40) // idle, 64 FIFO entries free
        try write(machine, 0x700, 0x0010_0000)
        try write(machine, 0x714, 0)                   // queue disabled: accepted
        try write(machine, 0x740, 0x1000_0000)         // primary ring enabled
        try write(machine, 0x714, 0)                   // WPTR == RPTR: nothing submitted
        XCTAssertThrowsError(try write(machine, 0x714, 4)) { error in
            XCTAssertTrue("\(error)".contains("command processor"), "\(error)")
        }
    }

    func testVerticalBlankInterruptRaisesAndAcknowledges() throws {
        let (machine, card) = try mapped()
        card.verticalBlank()
        XCTAssertFalse(card.interruptAsserted)          // not enabled
        try write(machine, 0x40, 0x0200_0011)
        XCTAssertTrue(card.interruptAsserted)
        machine.updateInterrupts()
        XCTAssertNotEqual(machine.heathrow.interruptLevels[0] & 1 << Machine.radeon7000Interrupt, 0)
        try write(machine, 0x44, 1)                     // acknowledge
        XCTAssertFalse(card.interruptAsserted)
        try write(machine, 0x44, 0x0400_0000)           // SW_INT_FIRE
        XCTAssertEqual(try read(machine, 0x44) & 0x0200_0000, 0x0200_0000)
        XCTAssertTrue(card.interruptAsserted)
    }

    func testScratchRegistersWriteBackThroughPCIGART() throws {
        let (machine, card) = try mapped()
        // GART: card 0x04000000.. -> table at physical 0x8000, entry 2 -> page 0x00030000.
        try machine.bus.write(0x8000 + 8, value: UInt32(0x0003_0000).byteSwapped)
        try write(machine, 0x1D8, 0x8000); try write(machine, 0x1DC, 0x0400_0000)
        try write(machine, 0x1E0, 0x0BFF_FFFF); try write(machine, 0x1D0, 1)
        try write(machine, 0x774, 0x0400_2000)
        try write(machine, 0x15E0, 0x11)              // UMSK clear: no copy
        XCTAssertEqual(try machine.bus.read(0x3_0000), 0)
        try write(machine, 0x770, 1)
        try write(machine, 0x15E0, 0x12)
        XCTAssertEqual(try machine.bus.read(0x3_0000), UInt32(0x12).byteSwapped) // little-endian in memory
        XCTAssertEqual(try read(machine, 0x15E0), 0x12)
        XCTAssertEqual(card.scratchWritebacks, 1)
    }

    func testPrimaryDACReportsAttachedMonitorLoad() throws {
        let (machine, _) = try mapped()
        try write(machine, 0x58, 0xFF00_410A)
        XCTAssertEqual(try read(machine, 0x58) & 0x80, 0x80)
        try write(machine, 0x58, 0xFF00_4102)
        XCTAssertEqual(try read(machine, 0x58) & 0x80, 0)
    }

    func testEngineSetupAcceptsOnlyZero() throws {
        let (machine, _) = try mapped()
        try write(machine, 0x1700, 0)
        XCTAssertEqual(try read(machine, 0x1700), 0)
        XCTAssertThrowsError(try write(machine, 0x1700, 1))
    }
}


final class Radeon2DTests: XCTestCase {
    private let registers: UInt32 = 0x9800_0000
    private func card() throws -> (Machine, ATIRadeon7000) {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
        try machine.attachRadeon7000()
        for (o, v) in [(UInt32(0x10), UInt32(0x9000_0000)), (0x18, registers), (4, 2)] {
            let a = UInt32(0x8000_0000) | UInt32(Machine.radeon7000Slot << 11) | o
            try machine.bus.write(Grackle.base, value: a.byteSwapped)
            try machine.bus.write(Grackle.base + 0x20_0000, value: v.byteSwapped)
        }
        let c = try XCTUnwrap(machine.radeon7000)
        try w(machine, 0x16E8, 0x1FFF_1FFF)
        try w(machine, 0x142C, 16 << 22 | 0)         // dst pitch 1024 bytes, offset 0
        try w(machine, 0x1428, 16 << 22 | 0)
        return (machine, c)
    }
    private func w(_ m: Machine, _ o: UInt32, _ v: UInt32) throws { try m.bus.write(registers + o, value: v.byteSwapped) }
    private func px(_ c: ATIRadeon7000, _ x: Int, _ y: Int) -> UInt32 {
        let a = y * 1024 + x * 4
        return (0..<4).reduce(0) { $0 | UInt32(c.vram[a + $1]) << (8 * $1) }
    }

    func testSolidFillWithClipAndWriteMask() throws {
        let (m, c) = try card()
        try w(m, 0x146C, 0x52F0_36DB | 0x0000_0008 & ~0x4000_0000) // solid brush, PATCOPY, 32bpp, dst clip
        try w(m, 0x147C, 0x00AB_CDEF)
        try w(m, 0x16CC, 0x00FF_FFFF)
        try w(m, 0x16EC, 0 << 16 | 2)                // clip x >= 2
        try w(m, 0x16F0, 100 << 16 | 100)
        try w(m, 0x1594, 0 << 16 | 0)
        try w(m, 0x1598, 4 << 16 | 2)                // 4x2
        XCTAssertEqual(px(c, 1, 0), 0)
        XCTAssertEqual(px(c, 2, 0), 0x00AB_CDEF)
        XCTAssertEqual(px(c, 3, 1), 0x00AB_CDEF)
        XCTAssertEqual(px(c, 4, 1), 0)
        XCTAssertEqual(c.rectangles, 1)
    }

    func testOverlappingScreenCopyActsAsIfSourceReadFirst() throws {
        let (m, c) = try card()
        for x in 0..<4 { for i in 0..<4 { c.vram[x * 4 + i] = UInt8(x + 1) } }
        try w(m, 0x146C, 0x52CC_36F3)                // memory source, SRCCOPY, no clip
        try w(m, 0x1590, 0 << 16 | 0)                // src x,y
        try w(m, 0x1594, 1 << 16 | 0)                // dst x=1
        try w(m, 0x1598, 3 << 16 | 1)
        XCTAssertEqual((0..<4).map { px(c, $0, 0) & 0xFF }, [1, 1, 2, 3])
    }

    func testSystemMemoryBlitSourceMatchesByteReference() throws {
        func memory(_ address: UInt32) -> UInt32 { address &* 0x9E37_79B9 ^ 0x5A5A_0F0F }
        for endian: UInt32 in 0...3 {
            for source: UInt32 in [0x2000_0FE0, 0x2000_0FE2] {    // aligned, then unaligned
                let c = ATIRadeon7000(agp: true)
                var reads = 0
                c.put(0x148, 0x01FF_0000)
                c.put(0x14C, 0x2FFF_2000)
                c.agpTranslate = { $0 &+ 0x10_0000 }
                c.systemMemory = { reads += 1; return memory($0) }
                c.put(0x16E8, 0x1FFF_1FFF)
                c.put(0x16CC, 0xFFFF_FFFF)
                c.put(0x142C, 4 << 22)                    // dst pitch 256 bytes, offset 0
                c.put(0x1428, 4 << 22)
                c.put(0x15AC, source)
                c.put(0x15B0, 64)
                c.put(0x146C, 0x52CC_36F3)                // memory source, SRCCOPY, 32bpp
                c.put(0x15D4, endian)
                try c.writeCommandRegister(0x1590, 1 << 16 | 2, request: nil)
                try c.writeCommandRegister(0x1594, 2 << 16 | 1, request: nil)
                try c.writeCommandRegister(0x1598, 3 << 16 | 2, request: nil)
                let lane = [0, 1, 3, 2][Int(endian)]
                for row in 0..<2 { for col in 0..<3 {
                    let a = source &+ UInt32((2 + row) * 64 + (1 + col) * 4)
                    var expected: UInt32 = 0
                    for k in 0..<4 {
                        let address = (a &+ UInt32(k)) ^ UInt32(lane)
                        let physical = (address & ~0xFFF) - 0x2000_0000 + 0x10_0000
                        let word = memory(physical | address & 0xFFC)
                        expected |= (word >> ((3 - (address & 3)) * 8) & 255) << (8 * UInt32(k))
                    }
                    let at = (1 + row) * 256 + (2 + col) * 4
                    let actual = (0..<4).reduce(UInt32(0)) { $0 | UInt32(c.vram[at + $1]) << (8 * $1) }
                    XCTAssertEqual(actual, expected, "endian=\(endian) source=\(source) row=\(row) col=\(col)")
                } }
                if endian == 0 && source & 3 == 0 { XCTAssertEqual(reads, 6, "one read per aligned pixel") }
            }
        }
    }

    func testSystemMemoryBlitSourceReadsEachContainedPixelOnce() throws {
        func memory(_ address: UInt32) -> UInt32 { address &* 0x9E37_79B9 ^ 0x5A5A_0F0F }
        for (datatype, bpp) in [(UInt32(4), 2), (6, 4)] {
            for endian: UInt32 in 0...3 {
                for source: UInt32 in [0x2000_0FE0, 0x2000_0FE1, 0x2000_0FE2, 0x2000_0FE3] {
                    let c = ATIRadeon7000(agp: true)
                    var reads = 0
                    c.put(0x148, 0x01FF_0000)
                    c.put(0x14C, 0x2FFF_2000)
                    c.agpTranslate = { $0 &+ 0x10_0000 }
                    c.systemMemory = { reads += 1; return memory($0) }
                    c.put(0x16E8, 0x1FFF_1FFF)
                    c.put(0x16CC, 0xFFFF_FFFF)
                    c.put(0x142C, 4 << 22)
                    c.put(0x1428, 4 << 22)
                    c.put(0x15AC, source)
                    c.put(0x15B0, 64)
                    c.put(0x146C, 0x52CC_30F3 | datatype << 8)
                    c.put(0x15D4, endian)
                    for x in 0..<256 { c.vram[x] = 0xA5; c.vram[256 + x] = 0xA5; c.vram[512 + x] = 0xA5 }
                    try c.writeCommandRegister(0x1590, 1 << 16 | 2, request: nil)
                    try c.writeCommandRegister(0x1594, 2 << 16 | 1, request: nil)
                    try c.writeCommandRegister(0x1598, 3 << 16 | 2, request: nil)
                    let lane = [0, 1, 3, 2][Int(endian)]
                    var expectedReads = 0
                    var expected = [UInt8](repeating: 0xA5, count: 768)
                    for row in 0..<2 { for col in 0..<3 {
                        let a = source &+ UInt32((2 + row) * 64 + (1 + col) * bpp)
                        expectedReads += Int(a & 3) + bpp <= 4 ? 1 : bpp
                        for k in 0..<bpp {
                            let address = (a &+ UInt32(k)) ^ UInt32(lane)
                            let physical = (address & ~0xFFF) - 0x2000_0000 + 0x10_0000
                            let word = memory(physical | address & 0xFFC)
                            expected[(1 + row) * 256 + (2 + col) * bpp + k] = UInt8(word >> ((3 - (address & 3)) * 8) & 255)
                        }
                    } }
                    let label = "bpp=\(bpp) endian=\(endian) source=\(String(source, radix: 16))"
                    XCTAssertEqual((0..<768).map { c.vram[$0] }, expected, label)
                    XCTAssertEqual(reads, expectedReads, label)
                }
            }
        }
    }

    func testVRAMSourceStraddlingEndMatchesByteReferenceInEveryLaneOrder() throws {
        let size = ATIRadeon7000.vramSize
        for (datatype, bpp) in [(UInt32(2), 1), (4, 2), (6, 4)] {
            for endian: UInt32 in 0...3 {
                for slack in 1...(2 * bpp) {
                    let c = ATIRadeon7000(agp: true)
                    let base = size - slack                // later pixels run past VRAM
                    for i in (size - 64)..<size { c.vram[i] = UInt8(truncatingIfNeeded: i &* 29 &+ 3) }
                    for i in 0..<64 { c.vram[i] = UInt8(truncatingIfNeeded: i &* 41 &+ 5) }
                    let before = (0..<64).map { c.vram[$0] }
                    c.put(0x16E8, 0x1FFF_1FFF)
                    c.put(0x1404, 4); c.put(0x1408, 256)
                    c.put(0x15AC, UInt32(base)); c.put(0x15B0, 256)
                    c.put(0x146C, 0x5266_30F3 | datatype << 8)   // S xor D
                    c.put(0x15D4, endian)
                    try c.writeCommandRegister(0x1590, 0, request: nil)
                    try c.writeCommandRegister(0x1594, 0, request: nil)
                    try c.writeCommandRegister(0x1598, 3 << 16 | 1, request: nil)
                    let lane = 0 // VRAM-to-VRAM copies ignore DP_SRC_ENDIAN
                    var expected = before
                    for col in 0..<3 { for k in 0..<bpp {
                        let at = (base + col * bpp + k) ^ lane
                        let s = at < size ? UInt8(truncatingIfNeeded: at &* 29 &+ 3) : 0
                        expected[4 + col * bpp + k] = before[4 + col * bpp + k] ^ s
                    } }
                    XCTAssertEqual((0..<64).map { c.vram[$0] }, expected, "bpp=\(bpp) endian=\(endian) slack=\(slack)")
                }
            }
        }
    }

    func testDestinationReadingRopsMatchByteReferenceAtVRAMEnd() throws {
        let size = ATIRadeon7000.vramSize
        for (datatype, bpp) in [(UInt32(2), 1), (4, 2), (6, 4)] {
            for slack in [0, 1] {
                for masked in [false, true] {
                    let c = ATIRadeon7000(agp: true)
                    let base = size - 256 - 3 * bpp - slack
                    for i in 0..<64 { c.vram[i] = UInt8(truncatingIfNeeded: i &* 37 &+ 11) }
                    for i in 0..<64 { c.vram[256 + i] = UInt8(truncatingIfNeeded: i &* 53 &+ 7) }
                    for i in (size - 1024)..<size { c.vram[i] = UInt8(truncatingIfNeeded: i &* 29 &+ 3) }
                    let before = (0..<1024).map { c.vram[size - 1024 + $0] }
                    let mask: UInt32 = 0x00FF_0F3C
                    c.put(0x16E8, 0x1FFF_1FFF)
                    c.put(0x16CC, mask)
                    c.put(0x1404, UInt32(base)); c.put(0x1408, 256)
                    c.put(0x15AC, 0); c.put(0x15B0, 256)
                    c.put(0x146C, (masked ? 0x1266_30F3 : 0x5266_30F3) | datatype << 8)   // S xor D
                    try c.writeCommandRegister(0x1590, 1 << 16 | 0, request: nil)
                    try c.writeCommandRegister(0x1594, 0, request: nil)
                    try c.writeCommandRegister(0x1598, 3 << 16 | 2, request: nil)
                    var expected = before
                    for row in 0..<2 { for col in 0..<3 { for k in 0..<bpp {
                        let i = (1 + col) * bpp + k
                        let src = UInt8(truncatingIfNeeded: row == 0 ? i &* 37 &+ 11 : i &* 53 &+ 7)
                        let at = base + row * 256 + col * bpp + k - (size - 1024)
                        let m = masked ? UInt8(truncatingIfNeeded: mask >> (8 * k)) : 0xFF
                        expected[at] = ((src ^ before[at]) & m) | (before[at] & ~m)
                    } } }
                    XCTAssertEqual((0..<1024).map { c.vram[size - 1024 + $0] }, expected,
                                   "bpp=\(bpp) slack=\(slack) masked=\(masked)")
                }
            }
        }
    }

    func testMonoHostDataExpansion() throws {
        let (m, c) = try card()
        // Host source (3), mono FG/BG (0), SRCCOPY, no brush, LSB-first bytes.
        try w(m, 0x146C, 0x43CC_06F3 | 0x4000)
        try w(m, 0x15D8, 0x1111_1111); try w(m, 0x15DC, 0x2222_2222)
        try w(m, 0x1594, 0); try w(m, 0x1598, 3 << 16 | 1)
        try w(m, 0x17E0, 0x0000_0005)                // bits 0 and 2 on
        XCTAssertEqual((0..<3).map { px(c, $0, 0) }, [0x1111_1111, 0x2222_2222, 0x1111_1111])
    }

    func testMicroTiledSurfaceStops() throws {
        let (m, _) = try card()
        try w(m, 0x142C, 0x8000_0000 | 16 << 22)
        try w(m, 0x146C, 0x52F0_36D3)
        XCTAssertThrowsError(try w(m, 0x1598, 1 << 16 | 1))
    }

    /// CPU writes through a tiled SURFACE and a blit from the same memory as a
    /// macro-tiled source agree, whatever the tile geometry. Also for a surface that does
    /// not start on an 8-row band boundary (Tiger's SURFACE0 starts at 0x599000 with pitch
    /// 6400): tiling absolute addresses there rotated every window's rows.
    func testSurfaceWritesAndTiledBlitSourceAgree() throws {
        for src in [0x10_0000, 0x10_0400] { try surfaceWritesAndTiledBlitSourceAgree(src: src) }
    }

    private func surfaceWritesAndTiledBlitSourceAgree(src: Int) throws {
        let (m, c) = try card()
        let base: UInt32 = 0x9000_0000, pitch = 1024
        try w(m, 0xB04, UInt32(src)); try w(m, 0xB08, UInt32(src + pitch * 16 - 1))
        try w(m, 0xB0C, UInt32(pitch / 16))
        for y in 0..<16 { for x in 0..<8 {
            try m.bus.write(base + UInt32(src + y * pitch + x * 4), value: UInt32(y << 8 | x).byteSwapped)
        } }
        XCTAssertNotEqual(c.vram[src + 1 * pitch], 1) // row 1 is not stored linearly
        try w(m, 0x1428, 0x4000_0000 | UInt32(pitch / 64) << 22 | UInt32(src >> 10))
        try w(m, 0x146C, 0x52CC_36F3)
        try w(m, 0x1590, 2 << 16 | 9); try w(m, 0x1594, 0); try w(m, 0x1598, 3 << 16 | 1)
        XCTAssertEqual((0..<3).map { px(c, $0, 0) }, [0x0902, 0x0903, 0x0904])
    }

    /// PIO: PACKET3 CNTL_BITBLT_MULTI and CNTL_PAINT_MULTI, layout as Linux radeon_state.c.
    func testControlPacketsExact() throws {
        let (m, c) = try card()
        for x in 0..<4 { for i in 0..<4 { c.vram[x * 4 + i] = UInt8(x + 1) } }
        try w(m, 0x740, 0x1000_0000)
        func pio(_ d: UInt32) throws { try w(m, 0x1000, d) }
        try pio(0xC000_9B00 | 5 << 16)                 // BITBLT_MULTI, 6 dwords
        try pio(0x52CC_36F3); try pio(16 << 22); try pio(16 << 22)
        try pio(0 << 16 | 0); try pio(10 << 16 | 2); try pio(3 << 16 | 1)
        XCTAssertEqual((0..<3).map { px(c, 10 + $0, 2) & 0xFF }, [1, 2, 3])
        try pio(0xC000_9A00 | 4 << 16)                 // PAINT_MULTI, 5 dwords
        try pio(0x52F0_36D2); try pio(16 << 22); try pio(0x00AB_CDEF)
        try pio(20 << 16 | 4); try pio(2 << 16 | 1)
        XCTAssertEqual(px(c, 21, 4), 0x00AB_CDEF)
        XCTAssertEqual(c.rectangles, 2)
        // Tiger's own: GUI_MASTER_CNTL 0x52CC36F1 (source pitch/offset only; destination
        // from DEFAULT_OFFSET), 5 dwords.
        try w(m, 0x16E0, 16 << 22)
        try pio(0xC000_9B00 | 4 << 16)
        try pio(0x52CC_36F1); try pio(16 << 22); try pio(0); try pio(0 << 16 | 6); try pio(1 << 16 | 1)
        XCTAssertEqual(px(c, 0, 6) & 0xFF, 1)
    }
    func testCopyAndFillPixelEquivalence() throws {
        let (m, c) = try card()
        let base = 1024, pitch = 256, size = 32768
        let initial = (0..<size).map { UInt8(truncatingIfNeeded: ($0 * 37) ^ ($0 >> 5)) }
        let pattern: UInt32 = 0xA15C_37E9
        for (datatype, bpp) in [(2, 1), (4, 2), (6, 4)] {
            for tiled in [false, true] {
                func address(_ x: Int, _ y: Int) -> Int {
                    let relative = y * pitch + x * bpp
                    return base + (tiled ? ATIRadeon7000.macroTiled(relative, pitch: pitch) : relative)
                }
                let surface = UInt32(pitch / 64) << 22 | UInt32(base >> 10) | (tiled ? 0x4000_0000 : 0)
                try w(m, 0x1428, surface); try w(m, 0x142C, surface)
                for endian in 0..<4 {
                    let lane = 0 // VRAM-to-VRAM copies ignore DP_SRC_ENDIAN
                    try w(m, 0x15D4, UInt32(endian))
                    for mask: UInt32 in [0xFFFF_FFFF, 0x005A_C3F0, 0] {
                        for rop: UInt32 in [0xCC, 0xF0, 0x66] {
                            for i in 0..<size { c.vram[i] = initial[i] }
                            var expected = initial
                            // Overlap in both axes; scissors leave untouched edges.
                            for row in 0..<3 { for col in 0..<13 {
                                let x = 5 + col, y = 2 + row
                                guard x >= 7, x < 16, y >= 3, y < 5 else { continue }
                                let src = address(3 + col, 1 + row), dst = address(x, y)
                                for k in 0..<bpp {
                                    let source = initial[(src + k) ^ lane], old = initial[dst + k]
                                    let result = rop == 0xCC ? source : rop == 0xF0
                                        ? UInt8(truncatingIfNeeded: pattern >> (8 * k)) : source ^ old
                                    let bits = UInt8(truncatingIfNeeded: mask >> (8 * k))
                                    expected[dst + k] = result & bits | old & ~bits
                                }
                            } }
                            let master = UInt32(0x1200_30DB) | UInt32(datatype) << 8 | rop << 16
                            try w(m, 0x146C, master)
                            try w(m, 0x16CC, mask); try w(m, 0x147C, pattern)
                            try w(m, 0x16EC, 3 << 16 | 7); try w(m, 0x16F0, 5 << 16 | 16)
                            try w(m, 0x1590, 3 << 16 | 1); try w(m, 0x1594, 5 << 16 | 2)
                            try w(m, 0x1598, 13 << 16 | 3)
                            XCTAssertEqual((0..<size).map { c.vram[$0] }, expected,
                                           "bpp=\(bpp) tiled=\(tiled) endian=\(endian) mask=\(mask) rop=\(rop)")
                        }
                    }
                }
            }
        }
    }
    func testRegisterDrawCaptureBeforeAfterAndOneShot() throws {
        let (m, c) = try card()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = directory.appendingPathComponent("draw").path
        try Data().write(to: URL(fileURLWithPath: request))
        try c.writeCommandRegister(0x146C, 0x52F0_36D3, request: request)
        try c.executePacket3(0x10, [], request: request)
        XCTAssertTrue(FileManager.default.fileExists(atPath: request))
        XCTAssertFalse(FileManager.default.fileExists(atPath: request + ".json"))
        try w(m, 0x147C, 0xFF12_3456)
        try c.writeCommandRegister(0x1598, 1 << 16 | 1, request: request)
        XCTAssertFalse(FileManager.default.fileExists(atPath: request))
        let before = try Data(contentsOf: URL(fileURLWithPath: request + ".vram"))
        let after = try Data(contentsOf: URL(fileURLWithPath: request + ".after.vram"))
        XCTAssertEqual(before.count, ATIRadeon7000.vramSize)
        XCTAssertEqual(after.count, before.count)
        XCTAssertEqual(Array(before.prefix(4)), [0, 0, 0, 0])
        XCTAssertEqual(Array(after.prefix(4)), [0x56, 0x34, 0x12, 0xFF])
        XCTAssertEqual(after, Data(bytes: c.vram, count: ATIRadeon7000.vramSize))
        func state(_ suffix: String) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf:
                URL(fileURLWithPath: request + suffix + ".json"))) as? [String: Any])
        }
        let pre = try state(""), post = try state(".after")
        XCTAssertEqual(pre["kind"] as? String, "register")
        XCTAssertEqual(pre["offset"] as? Int, 0x1598)
        XCTAssertEqual(pre["value"] as? UInt32, 1 << 16 | 1)
        XCTAssertEqual(pre["rectangles"] as? Int, 0)
        XCTAssertEqual(post["rectangles"] as? Int, 1)
        XCTAssertEqual((pre["registers"] as? [UInt32])?[0x147C / 4], 0xFF12_3456)
        try w(m, 0x147C, 0xFFAB_CDEF)
        try c.writeCommandRegister(0x1598, 1 << 16 | 1, request: request)
        XCTAssertEqual(px(c, 0, 0), 0xFFAB_CDEF)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: request + ".after.vram")), after)
    }

    func testPacketDrawCaptureAndFailureState() throws {
        let (_, c) = try card()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = directory.appendingPathComponent("draw").path
        let body: [UInt32] = [0x52F0_36D2, 16 << 22, 0xFF93_9393, 0, 1 << 16 | 1]
        try Data().write(to: URL(fileURLWithPath: request))
        try c.executePacket3(0x9A, body, request: request)
        let pre = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf:
            URL(fileURLWithPath: request + ".json"))) as? [String: Any])
        XCTAssertEqual(pre["kind"] as? String, "packet3")
        XCTAssertEqual(pre["opcode"] as? Int, 0x9A)
        XCTAssertEqual(pre["body"] as? [UInt32], body)
        let after = try Data(contentsOf: URL(fileURLWithPath: request + ".after.vram"))
        XCTAssertEqual(Array(after.prefix(4)), [0x93, 0x93, 0x93, 0xFF])
        XCTAssertEqual(after, Data(bytes: c.vram, count: ATIRadeon7000.vramSize))
        try Data().write(to: URL(fileURLWithPath: request))
        XCTAssertThrowsError(try c.executePacket3(0x9A, [], request: request)) { error in
            XCTAssertTrue(String(describing: error).contains("too short"))
        }
        let failed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf:
            URL(fileURLWithPath: request + ".after.json"))) as? [String: Any])
        XCTAssertTrue((failed["error"] as? String)?.contains("too short") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: request))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: request + ".vram")), after)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: request + ".after.vram")), after)
    }

    func testCommandRegisterPacketsKeepDrawSemantics() throws {
        let (m, c) = try card()
        try w(m, 0x146C, 0x52F0_36D3)
        try w(m, 0x147C, 0xFF12_3456)
        try c.pushCommand(0x1598 / 4) // PACKET0: draw trigger
        try c.pushCommand(1 << 16 | 1)
        XCTAssertEqual(px(c, 0, 0), 0xFF12_3456)
        XCTAssertTrue(c.parser.idle)
        // PACKET1: destination position followed by draw trigger.
        try c.pushCommand(0x4000_0000 | (0x1598 / 4) << 11 | (0x1594 / 4))
        try c.pushCommand(1 << 16)
        try c.pushCommand(1 << 16 | 1)
        XCTAssertEqual(px(c, 1, 0), 0xFF12_3456)
        XCTAssertEqual(c.rectangles, 2)
        XCTAssertTrue(c.parser.idle)
    }

    func testHostDataCaptureRecordsPixelWrite() throws {
        let (m, c) = try card()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = directory.appendingPathComponent("draw").path
        try w(m, 0x146C, 0x43CC_06F3 | 0x4000)
        try w(m, 0x15D8, 0x1111_1111); try w(m, 0x15DC, 0x2222_2222)
        try w(m, 0x1598, 3 << 16 | 1)
        try Data().write(to: URL(fileURLWithPath: request))
        try c.writeCommandRegister(0x17E0, 5, request: request)
        let before = try Data(contentsOf: URL(fileURLWithPath: request + ".vram"))
        let after = try Data(contentsOf: URL(fileURLWithPath: request + ".after.vram"))
        XCTAssertEqual(Array(before.prefix(12)), [UInt8](repeating: 0, count: 12))
        XCTAssertEqual(Array(after.prefix(12)), [0x11, 0x11, 0x11, 0x11, 0x22, 0x22, 0x22, 0x22, 0x11, 0x11, 0x11, 0x11])
        XCTAssertEqual(after, Data(bytes: c.vram, count: ATIRadeon7000.vramSize))
    }



    func testDestinationIndependentFillsMatchByteReference() throws {
        let (m, c) = try card()
        let pitch = 256, pattern: UInt32 = 0xA15C_37E9
        for base in [1024, ATIRadeon7000.vramSize - 1024] {
            let start = base - 32, end = min(base + 4096, ATIRadeon7000.vramSize)
            let initial = (start..<end).map { UInt8(truncatingIfNeeded: ($0 * 37) ^ ($0 >> 5)) }
            for (datatype, bpp) in [(2, 1), (4, 2), (6, 4)] {
                for tiled in [false, true] {
                    let surface = UInt32(pitch / 64) << 22 | UInt32(base >> 10) | (tiled ? 0x4000_0000 : 0)
                    try w(m, 0x142C, surface)
                    for clip in [(0, 0, 64, 16), (7, 3, 16, 5), (30, 8, 40, 10)] {
                        for mask: UInt32 in [.max, 0x005A_C3F0] {
                            for rop: UInt32 in [0x00, 0x0F, 0xF0, 0xFF] {
                                for i in start..<end { c.vram[i] = initial[i - start] }
                                var expected = initial
                                let result: UInt32 = rop == 0 ? 0 : rop == 0x0F ? ~pattern : rop == 0xF0 ? pattern : .max
                                for y in 2..<6 { for x in 5..<18 {
                                    guard x >= clip.0, x < clip.2, y >= clip.1, y < clip.3 else { continue }
                                    let relative = y * pitch + x * bpp
                                    let address = base + (tiled ? ATIRadeon7000.macroTiled(relative, pitch: pitch) : relative)
                                    guard address + bpp <= ATIRadeon7000.vramSize else { continue }
                                    for k in 0..<bpp {
                                        let index = address + k - start
                                        let bits = UInt8(truncatingIfNeeded: mask >> (8 * k))
                                        expected[index] = UInt8(truncatingIfNeeded: result >> (8 * k)) & bits | expected[index] & ~bits
                                    }
                                } }
                                try w(m, 0x146C, 0x1200_30DA | UInt32(datatype) << 8 | rop << 16)
                                try w(m, 0x16CC, mask); try w(m, 0x147C, pattern)
                                try w(m, 0x16EC, UInt32(clip.1 << 16 | clip.0))
                                try w(m, 0x16F0, UInt32(clip.3 << 16 | clip.2))
                                try w(m, 0x1594, 5 << 16 | 2); try w(m, 0x1598, 13 << 16 | 4)
                                XCTAssertEqual((start..<end).map { c.vram[$0] }, expected,
                                               "base=\(base) bpp=\(bpp) tiled=\(tiled) clip=\(clip) mask=\(mask) rop=\(rop)")
                            }
                        }
                    }
                }
            }
        }
    }

    func testLinearSolidFillsWithUnalignedAndOverlappingRows() throws {
        let (m, c) = try card()
        let pattern: UInt32 = 0xA15C_37E9
        for (datatype, bpp) in [(2, 1), (4, 2), (6, 4)] {
            for pitch in [0, 3, 13 * bpp, 13 * bpp + 1, 128] {
                for base in [1025, ATIRadeon7000.vramSize - 257] {
                    let start = base - 32, end = min(base + 1024, ATIRadeon7000.vramSize)
                    let initial = (start..<end).map { UInt8(truncatingIfNeeded: $0 * 37) }
                    for clip in [(0, 0, 64, 16), (7, 3, 16, 5), (30, 8, 40, 10)] {
                        for i in start..<end { c.vram[i] = initial[i - start] }
                        var expected = initial
                        for y in 2..<6 { for x in 5..<18 {
                            guard x >= clip.0, x < clip.2, y >= clip.1, y < clip.3 else { continue }
                            let address = base + y * pitch + x * bpp
                            guard address + bpp <= ATIRadeon7000.vramSize else { continue }
                            for k in 0..<bpp {
                                expected[address + k - start] = UInt8(truncatingIfNeeded: pattern >> (8 * k))
                            }
                        } }
                        try w(m, 0x142C, 0)
                        try w(m, 0x1404, UInt32(base)); try w(m, 0x1408, UInt32(pitch))
                        try w(m, 0x146C, 0x52F0_30DA | UInt32(datatype) << 8)
                        try w(m, 0x147C, pattern)
                        try w(m, 0x16EC, UInt32(clip.1 << 16 | clip.0))
                        try w(m, 0x16F0, UInt32(clip.3 << 16 | clip.2))
                        try w(m, 0x1594, 5 << 16 | 2); try w(m, 0x1598, 13 << 16 | 4)
                        XCTAssertEqual((start..<end).map { c.vram[$0] }, expected,
                                       "bpp=\(bpp) pitch=\(pitch) base=\(base) clip=\(clip)")
                    }
                }
            }
        }
    }

    func testClippedVRAMCopiesMatchSnapshotReference() throws {
        let (m, c) = try card()
        let pitch = 256
        for base in [1024, ATIRadeon7000.vramSize - 2048] {
            let start = base - 32, end = min(base + 8192, ATIRadeon7000.vramSize)
            let initial = (start..<end).map { UInt8(truncatingIfNeeded: $0 * 37 + ($0 >> 5)) }
            for (datatype, bpp) in [(2, 1), (4, 2), (6, 4)] { for tiled in [false, true] {
                let surface = UInt32(pitch / 64) << 22 | UInt32(base >> 10) | (tiled ? 0x4000_0000 : 0)
                try w(m, 0x1428, surface); try w(m, 0x142C, surface)
                func address(_ x: Int, _ y: Int) -> Int {
                    let relative = y * pitch + x * bpp
                    return base + (tiled ? ATIRadeon7000.macroTiled(relative, pitch: pitch) : relative)
                }
                for reverse in [false, true] { for endian in 0..<4 {
                    let sx = reverse ? 5 : 3, sy = reverse ? 4 : 2
                    let dx = reverse ? 3 : 5, dy = reverse ? 2 : 4
                    let lane = 0 // VRAM-to-VRAM copies ignore DP_SRC_ENDIAN
                    try w(m, 0x15D4, UInt32(endian))
                    for clip in [(0, 0, 64, 16), (7, 5, 16, 8), (30, 12, 40, 14)] {
                        for mask: UInt32 in [.max, 0x005A_C3F0] { for rop: UInt32 in [0xCC, 0x66] {
                            for i in start..<end { c.vram[i] = initial[i - start] }
                            var expected = initial
                            for row in 0..<6 { for col in 0..<13 {
                                let x = dx + col, y = dy + row
                                guard x >= clip.0, x < clip.2, y >= clip.1, y < clip.3 else { continue }
                                let src = address(sx + col, sy + row), dst = address(x, y)
                                guard dst + bpp <= ATIRadeon7000.vramSize else { continue }
                                for k in 0..<bpp {
                                    let at = (src + k) ^ lane
                                    let value: UInt8 = at < ATIRadeon7000.vramSize ? initial[at - start] : 0
                                    let old = initial[dst + k - start]
                                    let result = rop == 0xCC ? value : value ^ old
                                    let bits = UInt8(truncatingIfNeeded: mask >> (8 * k))
                                    expected[dst + k - start] = result & bits | old & ~bits
                                }
                            } }
                            try w(m, 0x146C, 0x1200_30FB | UInt32(datatype) << 8 | rop << 16)
                            try w(m, 0x16CC, mask)
                            try w(m, 0x16EC, UInt32(clip.1 << 16 | clip.0)); try w(m, 0x16F0, UInt32(clip.3 << 16 | clip.2))
                            try w(m, 0x1590, UInt32(sx << 16 | sy)); try w(m, 0x1594, UInt32(dx << 16 | dy))
                            try w(m, 0x1598, 13 << 16 | 6)
                            XCTAssertEqual((start..<end).map { c.vram[$0] }, expected,
                                           "base=\(base) bpp=\(bpp) tiled=\(tiled) reverse=\(reverse) endian=\(endian) clip=\(clip) mask=\(mask) rop=\(rop)")
                        } }
                    }
                } }
            } }
        }
    }

    func testLargeVRAMCopyWithTinyOrEmptyClip() throws {
        let (m, c) = try card()
        let initial = (0..<16384).map { UInt8(truncatingIfNeeded: $0 * 37 + ($0 >> 5)) }
        for i in initial.indices { c.vram[i] = initial[i] }
        try w(m, 0x146C, 0x52CC_36FB)
        try w(m, 0x1590, 3 << 16 | 2); try w(m, 0x1594, 5 << 16 | 4)
        try w(m, 0x16EC, 5 << 16 | 7); try w(m, 0x16F0, 7 << 16 | 9)
        try w(m, 0x1598, 4096 << 16 | 4096)
        var expected = initial
        for y in 5..<7 { for x in 7..<9 { for k in 0..<4 {
            expected[y * 1024 + x * 4 + k] = initial[(y - 2) * 1024 + (x - 2) * 4 + k]
        } } }
        XCTAssertEqual((0..<initial.count).map { c.vram[$0] }, expected)
        try w(m, 0x16EC, 0); try w(m, 0x16F0, 1 << 16 | 1)
        try w(m, 0x1598, 4096 << 16 | 4096)
        XCTAssertEqual((0..<initial.count).map { c.vram[$0] }, expected)
        XCTAssertEqual(c.rectangles, 2)
    }

    func testLinearCopiesWithUnalignedOffsetsAndOverlappingRows() throws {
        let (m, c) = try card()
        for nearEnd in [false, true] {
            let base = nearEnd ? ATIRadeon7000.vramSize - 128 : 1024
            let start = base - 32, end = min(base + 2048, ATIRadeon7000.vramSize)
            let initial = (start..<end).map { UInt8(truncatingIfNeeded: $0 * 29 + ($0 >> 4)) }
            for (datatype, bpp) in [(2, 1), (4, 2), (6, 4)] {
                for (srcPitch, dstPitch) in [(0, 0), (7, 11), (67, 79)] {
                    for reverse in [false, true] {
                        let src = base + (reverse ? 9 : 1), dst = base + (reverse ? 1 : 9)
                        for i in start..<end { c.vram[i] = initial[i - start] }
                        var expected = initial
                        for row in 1..<4 { for col in 2..<9 {
                            let source = src + (row + 1) * srcPitch + (col + 1) * bpp
                            let target = dst + (row + 2) * dstPitch + (col + 3) * bpp
                            guard target + bpp <= ATIRadeon7000.vramSize else { continue }
                            for k in 0..<bpp {
                                expected[target + k - start] = source + k < ATIRadeon7000.vramSize
                                    ? initial[source + k - start] : 0
                            }
                        } }
                        try w(m, 0x146C, 0x52CC_30FB | UInt32(datatype) << 8)
                        try w(m, 0x15D4, 0)
                        try w(m, 0x15AC, UInt32(src)); try w(m, 0x15B0, UInt32(srcPitch))
                        try w(m, 0x1404, UInt32(dst)); try w(m, 0x1408, UInt32(dstPitch))
                        try w(m, 0x16EC, 3 << 16 | 5); try w(m, 0x16F0, 6 << 16 | 12)
                        try w(m, 0x1590, 1 << 16 | 1); try w(m, 0x1594, 3 << 16 | 2)
                        try w(m, 0x1598, 11 << 16 | 5)
                        XCTAssertEqual((start..<end).map { c.vram[$0] }, expected,
                                       "nearEnd=\(nearEnd) bpp=\(bpp) pitches=\(srcPitch),\(dstPitch) reverse=\(reverse)")
                    }
                }
            }
        }
    }

    func testDisjointLinearCopiesMatchSnapshotReference() throws {
        let (m, c) = try card()
        let initial = (0..<8192).map { UInt8(truncatingIfNeeded: $0 * 29 + ($0 >> 4)) }
        for (datatype, bpp) in [(2, 1), (4, 2), (6, 4)] {
            for (srcPitch, dstPitch) in [(0, 0), (7, 11), (67, 79)] {
                for reverse in [false, true] {
                    for gap in [0, 1, 257] {
                        let low = 1025
                        let lowPitch = reverse ? dstPitch : srcPitch
                        let high = low + 3 * lowPitch + 9 * bpp + gap
                        let src = reverse ? high : low, dst = reverse ? low : high
                        for i in initial.indices { c.vram[i] = initial[i] }
                        var expected = initial
                        for row in 0..<4 { for col in 0..<9 { for k in 0..<bpp {
                            expected[dst + row * dstPitch + col * bpp + k] = initial[src + row * srcPitch + col * bpp + k]
                        } } }
                        try w(m, 0x146C, 0x52CC_30F3 | UInt32(datatype) << 8)
                        try w(m, 0x15D4, 0)
                        try w(m, 0x15AC, UInt32(src)); try w(m, 0x15B0, UInt32(srcPitch))
                        try w(m, 0x1404, UInt32(dst)); try w(m, 0x1408, UInt32(dstPitch))
                        try w(m, 0x1590, 0); try w(m, 0x1594, 0)
                        try w(m, 0x1598, 9 << 16 | 4)
                        XCTAssertEqual((0..<initial.count).map { c.vram[$0] }, expected,
                                       "bpp=\(bpp) pitches=\(srcPitch),\(dstPitch) reverse=\(reverse) gap=\(gap)")
                    }
                }
            }
        }
    }

    func testEveryRopTruthTable() {
        let p: UInt32 = 0xF0F0_F0F0, s: UInt32 = 0xCCCC_CCCC, d: UInt32 = 0xAAAA_AAAA
        for rop in UInt32(0)...255 {
            XCTAssertEqual(ATIRadeon7000.rop3(rop, p, s, d), rop * 0x0101_0101)
        }
    }



    func testRop3Formula() {
        XCTAssertEqual(ATIRadeon7000.rop3(0xCC, 0, 0x1234, 0xFFFF), 0x1234)
        XCTAssertEqual(ATIRadeon7000.rop3(0x66, 0, 0x0F0F, 0x00FF), 0x0FF0)
        XCTAssertEqual(ATIRadeon7000.rop3(0xF0, 0xABCD, 0, 0), 0xABCD)
    }
}

final class DDCMonitorTests: XCTestCase {
    /// A bit-banging I²C master, as a driver's DDC code is.
    private struct Master {
        var monitor: DDCMonitor
        var scl = true, sda = true
        mutating func set(_ c: Bool, _ d: Bool) -> Bool { scl = c; sda = d; return monitor.update(clockLow: !c, dataLow: !d).data }
        mutating func start() { _ = set(true, true); _ = set(true, false); _ = set(false, false) }
        mutating func stop() { _ = set(false, false); _ = set(true, false); _ = set(true, true) }
        mutating func write(_ byte: UInt8) -> Bool {
            for i in (0..<8).reversed() { let b = byte >> i & 1 != 0; _ = set(false, b); _ = set(true, b); _ = set(false, b) }
            _ = set(false, true); let ack = !set(true, true); _ = set(false, true)
            return ack
        }
        mutating func read(ack: Bool) -> UInt8 {
            var v: UInt8 = 0
            for _ in 0..<8 { _ = set(false, true); v = v << 1 | (set(true, true) ? 1 : 0) }
            _ = set(false, !ack); _ = set(true, !ack); _ = set(false, !ack)
            return v
        }
    }

    func testSequentialEDIDReadFromOffset() {
        var m = Master(monitor: DDCMonitor(edid: Array(0..<128).map { UInt8($0 ^ 0x5A) }))
        m.start()
        XCTAssertTrue(m.write(0xA0))
        XCTAssertTrue(m.write(0x10))
        m.start()
        XCTAssertTrue(m.write(0xA1))
        let bytes = (0..<4).map { m.read(ack: $0 < 3) }
        m.stop()
        XCTAssertEqual(bytes, [0x10 ^ 0x5A, 0x11 ^ 0x5A, 0x12 ^ 0x5A, 0x13 ^ 0x5A])
    }

    func testOtherAddressIsNotAcknowledged() {
        var m = Master(monitor: DDCMonitor(edid: [1, 2, 3]))
        m.start()
        XCTAssertFalse(m.write(0xA4))
        m.stop()
    }
}
