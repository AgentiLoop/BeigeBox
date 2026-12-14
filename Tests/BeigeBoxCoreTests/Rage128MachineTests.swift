import XCTest
@testable import BeigeBoxCore

final class Rage128MachineTests: XCTestCase {
    private let framebuffer: UInt32 = 0x9000_0000
    private let registers: UInt32 = 0x9400_0000
    private let port: UInt32 = 0x2000

    private func machine() throws -> Machine {
        try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
    }

    private func select(_ machine: Machine, device: Int = Machine.rage128ProSlot, offset: UInt32 = 0) throws {
        let address = UInt32(0x8000_0000) | UInt32(device << 11) | offset
        try machine.bus.write(Grackle.base, value: address.byteSwapped)
    }

    private func config(_ machine: Machine, device: Int = Machine.rage128ProSlot, offset: UInt32 = 0) throws -> UInt32 {
        try select(machine, device: device, offset: offset)
        return try machine.bus.read(Grackle.base + 0x20_0000).byteSwapped
    }

    private func configure(_ machine: Machine, offset: UInt32, value: UInt32) throws {
        try select(machine, offset: offset)
        try machine.bus.write(Grackle.base + 0x20_0000, value: value.byteSwapped)
    }

    private func mapped() throws -> Machine {
        let machine = try machine()
        try machine.attachRage128Pro()
        try configure(machine, offset: 0x10, value: framebuffer)
        try configure(machine, offset: 0x14, value: port | 1)
        try configure(machine, offset: 0x18, value: registers)
        try configure(machine, offset: 4, value: 3)
        return machine
    }

    func testAbsentByDefaultAndAttachmentPreservesOnboardConfiguration() throws {
        let machine = try machine()
        XCTAssertNil(machine.rage128Pro)
        XCTAssertEqual(try config(machine), .max)
        let onboard = try (0..<64).map { try config(machine, device: 18, offset: UInt32($0 * 4)) }
        let heathrow = try config(machine, device: 16)
        machine.video.vram[0] = 0xA5
        try machine.attachRage128Pro()
        XCTAssertEqual(try config(machine), 0x5046_1002)
        XCTAssertEqual(try config(machine, offset: 8), 0x0380_0000)
        XCTAssertEqual(try config(machine, device: 16), heathrow)
        XCTAssertEqual(try config(machine, device: Machine.usbSlot), .max)
        XCTAssertEqual(try (0..<64).map { try config(machine, device: 18, offset: UInt32($0 * 4)) }, onboard)
        XCTAssertEqual(machine.video.vram[0], 0xA5)
        XCTAssertEqual(machine.rage128Pro?.vram[0], 0)
        XCTAssertNil(machine.rage128Pro?.displayState())
    }
    func testDisplaySelectionOwnsStateMemoryAndActivity() throws {
        let machine = try machine()
        XCTAssertEqual(machine.displayCard, .mach64)
        XCTAssertEqual(machine.displayMemory.pointer, machine.video.vram)
        XCTAssertEqual(machine.displayMemory.size, ATIRage.vramSize)
        machine.video.setFirmwareMode(width: 640, height: 480, depth: 32)
        let onboard = machine.displayState()
        try machine.attachRage128Pro()
        XCTAssertEqual(machine.displayState(), onboard)
        try machine.selectDisplay(.rage128Pro)
        let card = try XCTUnwrap(machine.rage128Pro)
        XCTAssertNil(machine.displayState())
        XCTAssertEqual(machine.displayMemory.pointer, card.vram)
        XCTAssertEqual(machine.displayMemory.size, ATIRage128Pro.vramSize)
        try card.setFirmwareMode(width: 800, height: 600, depth: 16)
        XCTAssertEqual(machine.displayState()?.width, 800)
        XCTAssertEqual(machine.displayDrawCount, card.drawCount)
        try machine.selectDisplay(.rage128Pro)
        XCTAssertTrue(machine.rage128Pro === card)
        machine.reset()
        XCTAssertEqual(machine.displayCard, .rage128Pro)
        XCTAssertEqual(machine.displayMemory.pointer, card.vram)
        XCTAssertNil(machine.displayState())
        try machine.selectDisplay(.mach64)
        XCTAssertEqual(machine.displayMemory.pointer, machine.video.vram)
    }

    func testDisplaySelectionAttachesOnceAndFailureLeavesDefaultSelected() throws {
        let machine = try machine()
        try machine.selectDisplay(.rage128Pro)
        XCTAssertNotNil(machine.rage128Pro)
        XCTAssertEqual(try config(machine), 0x5046_1002)
        let occupied = try self.machine()
        try occupied.grackle.attachPCIConfiguration(device: Machine.rage128ProSlot, configuration: occupied.heathrow)
        XCTAssertThrowsError(try occupied.selectDisplay(.rage128Pro))
        XCTAssertEqual(occupied.displayCard, .mach64)
        XCTAssertNil(occupied.rage128Pro)
    }

    func testFirmwareModesPitchByteOrderAndValidation() throws {
        let machine = try mapped()
        try machine.selectDisplay(.rage128Pro)
        let card = try XCTUnwrap(machine.rage128Pro)
        let base = framebuffer + UInt32(ATIRage128Pro.vramSize)
        for depth in [8, 15, 16, 24, 32] {
            try card.setFirmwareMode(width: 640, height: 480, depth: depth)
            let state = try XCTUnwrap(machine.displayState())
            XCTAssertEqual([state.width, state.height, state.depth, state.pitch],
                           [640, 480, [8, 15, 16, 24, 32].firstIndex(of: depth)! + 2, 640 * (depth == 15 ? 2 : depth / 8)])
            XCTAssertEqual(state.start, 0)
            XCTAssertEqual(state.palette[255 * 3], 255)
            try machine.bus.write(base, value: 0x1122_3344)
            let expected: [UInt8] = depth == 32 ? [0x44, 0x33, 0x22, 0x11]
                : [15, 16].contains(depth) ? [0x22, 0x11, 0x44, 0x33] : [0x11, 0x22, 0x33, 0x44]
            XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 4)), expected)
            XCTAssertEqual(try machine.bus.read(base), 0x1122_3344)
        }
        let before = machine.displayState(), count = machine.displayDrawCount
        for (width, height, depth) in [(0, 480, 32), (641, 480, 32), (640, 0, 32), (2056, 480, 32), (640, 2049, 32), (640, 480, 4)] {
            XCTAssertThrowsError(try card.setFirmwareMode(width: width, height: height, depth: depth))
            XCTAssertEqual(machine.displayState(), before)
            XCTAssertEqual(machine.displayDrawCount, count)
        }
    }

    func testFirmwarePaletteBoundsAndSelectedActivity() throws {
        let machine = try machine()
        try machine.selectDisplay(.rage128Pro)
        let card = try XCTUnwrap(machine.rage128Pro)
        try card.setFirmwareMode(width: 640, height: 480, depth: 8)
        let before = machine.displayDrawCount
        try card.setFirmwarePalette(start: 255, colors: [12, 34, 56])
        XCTAssertEqual(Array(try XCTUnwrap(machine.displayState()).palette.suffix(3)), [12, 34, 56])
        XCTAssertGreaterThan(machine.displayDrawCount, before)
        let state = machine.displayState(), count = machine.displayDrawCount
        for (start, colors): (Int, [UInt8]) in [(-1, []), (257, []), (256, [1, 2, 3]), (0, [1, 2])] {
            XCTAssertThrowsError(try card.setFirmwarePalette(start: start, colors: colors))
            XCTAssertEqual(machine.displayState(), state)
            XCTAssertEqual(machine.displayDrawCount, count)
        }
    }



    func testDuplicateAttachmentPreservesOriginalCardAndRoutes() throws {
        let machine = try mapped()
        let card = try XCTUnwrap(machine.rage128Pro)
        try machine.bus.write(framebuffer, value: 0x1234_5678)
        XCTAssertThrowsError(try machine.attachRage128Pro())
        XCTAssertTrue(machine.rage128Pro === card)
        XCTAssertEqual(try config(machine), 0x5046_1002)
        XCTAssertEqual(try machine.bus.read(framebuffer), 0x1234_5678)
    }

    func testOccupiedSlotFailsWithoutAttachingMemoryOrIO() throws {
        let machine = try machine()
        try machine.grackle.attachPCIConfiguration(device: Machine.rage128ProSlot, configuration: machine.heathrow)
        let original = try config(machine)
        XCTAssertThrowsError(try machine.attachRage128Pro())
        XCTAssertNil(machine.rage128Pro)
        XCTAssertEqual(try config(machine), original)
        XCTAssertThrowsError(try machine.bus.read(framebuffer))
        XCTAssertEqual(try machine.bus.read(PCIIOSpace.base + port), .max)
    }

    func testBARProbesMemoryAndIndirectIORouting() throws {
        let machine = try mapped()
        let card = try XCTUnwrap(machine.rage128Pro)
        for (offset, mask, base): (UInt32, UInt32, UInt32) in [
            (0x10, 0xFC00_0008, framebuffer), (0x14, 0xFFFF_FF01, port | 1),
            (0x18, 0xFFFF_C000, registers)
        ] {
            try configure(machine, offset: offset, value: .max)
            XCTAssertEqual(try config(machine, offset: offset), mask)
            try configure(machine, offset: offset, value: base)
        }
        try machine.bus.write(framebuffer, value: 0x1234_5678)
        XCTAssertEqual(try machine.bus.read(framebuffer), 0x1234_5678)
        XCTAssertEqual(try machine.bus.read(framebuffer + UInt32(ATIRage128Pro.vramSize)), 0x1234_5678)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: card.vram, count: 4)), [0x12, 0x34, 0x56, 0x78])
        XCTAssertEqual(machine.video.vram[0], 0)
        XCTAssertEqual(try machine.bus.read(registers + 0xF8).byteSwapped, UInt32(ATIRage128Pro.vramSize))
        try machine.bus.write(PCIIOSpace.base + port, value: UInt32(0xE0).byteSwapped)
        try machine.bus.write(PCIIOSpace.base + port + 4, value: UInt32(2).byteSwapped)
        XCTAssertEqual(try machine.bus.read(registers + 0xE0).byteSwapped, 2)
        XCTAssertEqual(try machine.bus.read(framebuffer), 0x7856_3412)
        XCTAssertEqual(try machine.bus.read(framebuffer + UInt32(ATIRage128Pro.vramSize)), 0x1234_5678)
        XCTAssertTrue(machine.pciMemory.claims(framebuffer, for: card))
        XCTAssertFalse(machine.pciMemory.claims(framebuffer, for: machine.video))
    }

    func testDecodeGatesAndBARRelocationInvalidateCachedRoute() throws {
        let machine = try mapped()
        try machine.bus.write(framebuffer, value: 0x1234_5678)
        try configure(machine, offset: 4, value: 1)
        XCTAssertThrowsError(try machine.bus.read(framebuffer))
        XCTAssertThrowsError(try machine.bus.write(registers + 0xE0, value: 0))
        XCTAssertEqual(try machine.bus.read(PCIIOSpace.base + port + 0xF8).byteSwapped, UInt32(ATIRage128Pro.vramSize))
        try configure(machine, offset: 4, value: 2)
        XCTAssertEqual(try machine.bus.read(framebuffer), 0x1234_5678)
        XCTAssertEqual(try machine.bus.read(PCIIOSpace.base + port), .max)
        try machine.bus.write(PCIIOSpace.base + port + 0xE0, value: UInt32(2).byteSwapped)
        XCTAssertEqual(try machine.bus.read(registers + 0xE0), 0)
        try configure(machine, offset: 0x10, value: 0x9800_0000)
        XCTAssertThrowsError(try machine.bus.read(framebuffer))
        XCTAssertEqual(try machine.bus.read(0x9800_0000), 0x1234_5678)
        try configure(machine, offset: 0x18, value: 0x9C00_0000)
        XCTAssertThrowsError(try machine.bus.read(registers + 0xF8))
        XCTAssertEqual(try machine.bus.read(0x9C00_00F8).byteSwapped, UInt32(ATIRage128Pro.vramSize))
        try configure(machine, offset: 0x14, value: 0x3001)
        try configure(machine, offset: 4, value: 3)
        XCTAssertEqual(try machine.bus.read(PCIIOSpace.base + port + 0xF8), .max)
        XCTAssertEqual(try machine.bus.read(PCIIOSpace.base + 0x30F8).byteSwapped, UInt32(ATIRage128Pro.vramSize))
    }

    func testMachineResetPreservesAttachmentAndVRAMButClearsDecode() throws {
        let machine = try mapped()
        let card = try XCTUnwrap(machine.rage128Pro)
        try machine.bus.write(framebuffer, value: 0xAABB_CCDD)
        try machine.bus.write(registers + 0xE0, value: UInt32(2).byteSwapped)
        XCTAssertGreaterThan(card.drawCount, 0)
        machine.reset()
        XCTAssertTrue(machine.rage128Pro === card)
        XCTAssertEqual(try config(machine), 0x5046_1002)
        XCTAssertEqual(card.command, 0x80)
        XCTAssertEqual(card.memoryBase, 0)
        XCTAssertEqual(card.registerBase, 0)
        XCTAssertEqual(card.ioBase, 0)
        XCTAssertEqual(card.drawCount, 0)
        XCTAssertNil(card.displayState())
        XCTAssertThrowsError(try machine.bus.read(framebuffer))
        XCTAssertThrowsError(try machine.bus.read(registers + 0xF8))
        XCTAssertEqual(try machine.bus.read(PCIIOSpace.base + port), .max)
        try configure(machine, offset: 0x10, value: framebuffer)
        try configure(machine, offset: 0x18, value: registers)
        try configure(machine, offset: 4, value: 2)
        XCTAssertEqual(try machine.bus.read(framebuffer), 0xAABB_CCDD)
        XCTAssertEqual(try machine.bus.read(registers + 0xE0), 0)
        XCTAssertThrowsError(try machine.attachRage128Pro())
    }
}
