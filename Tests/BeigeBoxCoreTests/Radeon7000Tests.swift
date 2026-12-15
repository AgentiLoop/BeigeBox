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
        XCTAssertThrowsError(try write(machine, 0x1404, 0x1234)) { error in
            XCTAssertTrue("\(error)".contains("offset=0x1404"), "\(error)")
        }
        XCTAssertThrowsError(try read(machine, 0x1D80)) // RB3D_ROPCNTL: not modelled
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

    func testEngineSetupAcceptsOnlyZero() throws {
        let (machine, _) = try mapped()
        try write(machine, 0x1C3C, 0)
        XCTAssertEqual(try read(machine, 0x1C3C), 0)
        XCTAssertThrowsError(try write(machine, 0x1C3C, 1))
    }
}
