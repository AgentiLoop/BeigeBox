import XCTest
@testable import BeigeBoxCore

final class Rage128ROMTests: XCTestCase {
    private let base: UInt32 = 0x9600_0000
    private let registers: UInt32 = 0x9400_0000

    private func configure(_ card: ATIRage128Pro, _ offset: UInt32, _ value: UInt32) throws {
        try card.write(offset: offset, width: 4, value: value.byteSwapped)
    }

    private func mapped(_ image: [UInt8] = [0x55, 0xAA, 0x12, 0x34, 0x56]) throws -> ATIRage128Pro {
        let card = ATIRage128Pro()
        try card.installExpansionROM(image)
        try configure(card, 0x30, base | 1)
        try configure(card, 4, 2)
        return card
    }

    func testAbsentImageProbingAlignmentAndConfigurationLanes() throws {
        let card = ATIRage128Pro()
        try configure(card, 0x30, .max)
        XCTAssertEqual(try card.read(offset: 0x30, width: 4), 0)
        try card.installExpansionROM([0x55])
        try configure(card, 0x30, .max)
        XCTAssertEqual(try card.read(offset: 0x30, width: 4).byteSwapped, 0xFFFE_0001)
        try configure(card, 0x30, 0x9613_FFFF)
        XCTAssertEqual(try card.read(offset: 0x30, width: 4).byteSwapped, 0x9612_0001)
        try card.write(offset: 0x30, width: 1, value: 0)
        XCTAssertEqual(try card.read(offset: 0x30, width: 4).byteSwapped, 0x9612_0000)
        try card.write(offset: 0x32, width: 2, value: 0x3498)
        XCTAssertEqual(try card.read(offset: 0x30, width: 4).byteSwapped, 0x9834_0000)
        try card.write(offset: 0x31, width: 1, value: 0xFF)
        XCTAssertEqual(try card.read(offset: 0x31, width: 1), 0)
        XCTAssertThrowsError(try card.write(offset: 0x33, width: 2, value: 0))
        XCTAssertEqual(try card.read(offset: 0x32, width: 2), 0x3498)
    }

    func testDecodeRequiresImageMemoryEnableROMEnableAndNonzeroBase() throws {
        let card = ATIRage128Pro()
        try configure(card, 4, 2)
        try configure(card, 0x30, base | 1)
        XCTAssertFalse(card.decodes(base))
        try card.installExpansionROM([1])
        try configure(card, 0x30, base)
        XCTAssertFalse(card.decodes(base))
        try configure(card, 0x30, base | 1)
        XCTAssertTrue(card.decodes(base))
        try configure(card, 4, 1)
        XCTAssertFalse(card.decodes(base))
        XCTAssertThrowsError(try card.memoryRead(base, width: 1))
        XCTAssertThrowsError(try card.memoryWrite(base, width: 1, value: 0))
        try configure(card, 4, 2)
        try configure(card, 0x30, 1)
        XCTAssertFalse(card.decodes(0))
        try configure(card, 0x30, base | 1)
        XCTAssertFalse(card.decodes(base - 1))
        XCTAssertTrue(card.decodes(base + ATIRage128Pro.expansionROMSize - 1))
        XCTAssertFalse(card.decodes(base + ATIRage128Pro.expansionROMSize))
    }

    func testByteOrderPaddingReadOnlyAndBounds() throws {
        let card = try mapped()
        XCTAssertEqual(try card.memoryRead(base, width: 1), 0x55)
        XCTAssertEqual(try card.memoryRead(base, width: 2), 0x55AA)
        XCTAssertEqual(try card.memoryRead(base, width: 4), 0x55AA_1234)
        XCTAssertEqual(try card.memoryRead(base + 1, width: 4), 0xAA12_3456)
        XCTAssertEqual(try card.memoryRead(base + 4, width: 4), 0x56FF_FFFF)
        let end = base + ATIRage128Pro.expansionROMSize
        XCTAssertEqual(try card.memoryRead(end - 4, width: 4), .max)
        for width in [1, 2, 4] {
            try card.memoryWrite(base, width: width, value: 0)
            XCTAssertEqual(try card.memoryRead(base, width: 4), 0x55AA_1234)
        }
        for width in [-1, 0, 3, 8] {
            XCTAssertThrowsError(try card.memoryRead(base, width: width))
            XCTAssertThrowsError(try card.memoryWrite(base, width: width, value: 0))
        }
        XCTAssertThrowsError(try card.memoryRead(end - 1, width: 2))
        XCTAssertThrowsError(try card.memoryWrite(end - 1, width: 4, value: 0))
        XCTAssertEqual(card.drawCount, 0)
        XCTAssertEqual(card.vram[0], 0)
        try configure(card, 0x30, 0xFFFE_0001)
        XCTAssertEqual(try card.memoryRead(.max, width: 1), 0xFF)
        XCTAssertThrowsError(try card.memoryRead(.max, width: 2))
        XCTAssertThrowsError(try card.memoryWrite(.max, width: 4, value: 0))
    }

    func testImageOwnershipReplacementValidationAndResetRetention() throws {
        var image: [UInt8] = [0x11, 0x22, 0x33, 0x44]
        let card = try mapped(image)
        image[0] = 0x99
        XCTAssertEqual(try card.memoryRead(base, width: 4), 0x1122_3344)
        XCTAssertThrowsError(try card.installExpansionROM([UInt8](repeating: 0,
            count: Int(ATIRage128Pro.expansionROMSize) + 1)))
        XCTAssertEqual(try card.memoryRead(base, width: 4), 0x1122_3344)
        card.vram[0] = 0x77
        card.reset()
        XCTAssertFalse(card.decodes(base))
        XCTAssertEqual(try card.read(offset: 0x30, width: 4), 0)
        XCTAssertEqual(card.vram[0], 0x77)
        try configure(card, 0x30, base | 1)
        try configure(card, 4, 2)
        XCTAssertEqual(try card.memoryRead(base, width: 4), 0x1122_3344)
        var full = [UInt8](repeating: 0xA5, count: Int(ATIRage128Pro.expansionROMSize))
        full[full.count - 1] = 0x5A
        try card.installExpansionROM(full)
        XCTAssertFalse(card.decodes(base))
        try configure(card, 0x30, base | 1)
        XCTAssertEqual(try card.memoryRead(base, width: 1), 0xA5)
        XCTAssertEqual(try card.memoryRead(base + ATIRage128Pro.expansionROMSize - 1, width: 1), 0x5A)
        try card.installExpansionROM([])
        try configure(card, 0x30, .max)
        XCTAssertEqual(try card.read(offset: 0x30, width: 4), 0)
        XCTAssertFalse(card.decodes(base))
    }

    func testReadbackAliasesAndROMIndependentOfFramebufferEndian() throws {
        let card = try mapped()
        try configure(card, 0x18, registers)
        try configure(card, 0x14, 0x2001)
        try configure(card, 4, 3)
        for offset: UInt32 in [0xF30, 0x2F30] {
            XCTAssertEqual(try card.memoryRead(registers + offset, width: 4).byteSwapped, base | 1)
            try card.memoryWrite(registers + offset, width: 4, value: 0)
            XCTAssertEqual(try card.read(offset: 0x30, width: 4).byteSwapped, base | 1)
        }
        try card.ioWrite(0x2000, width: 4, value: UInt32(0xF30).byteSwapped)
        XCTAssertEqual(try card.ioRead(0x2004, width: 4).byteSwapped, base | 1)
        try card.ioWrite(0x2004, width: 4, value: 0)
        for endian: UInt32 in [0, 1, 2, 4, 8, 10] {
            try card.memoryWrite(registers + 0xE0, width: 4, value: endian.byteSwapped)
            XCTAssertEqual(try card.memoryRead(base, width: 4), 0x55AA_1234)
        }
        try card.memoryWrite(registers + 0xF0, width: 4, value: UInt32(1).byteSwapped)
        XCTAssertEqual(try card.memoryRead(base, width: 4), 0x55AA_1234)
    }

    func testOverlapPriorityDoesNotWriteThroughToFramebuffer() throws {
        let card = try mapped()
        let framebuffer: UInt32 = 0x9000_0000
        try configure(card, 0x10, framebuffer)
        try configure(card, 0x30, framebuffer | 1)
        card.vram[0] = 0x77
        XCTAssertEqual(try card.memoryRead(framebuffer, width: 1), 0x55)
        try card.memoryWrite(framebuffer, width: 4, value: 0)
        XCTAssertEqual(card.vram[0], 0x77)
        XCTAssertEqual(card.drawCount, 0)
        try configure(card, 0x18, framebuffer)
        XCTAssertEqual(try card.memoryRead(framebuffer, width: 4), 0)
        try card.memoryWrite(framebuffer, width: 4, value: UInt32(0xF30).byteSwapped)
        XCTAssertEqual(try card.memoryRead(framebuffer + 4, width: 4).byteSwapped, framebuffer | 1)
        try configure(card, 0x18, 0)
        try configure(card, 0x30, framebuffer)
        XCTAssertEqual(try card.memoryRead(framebuffer, width: 1), 0x77)
    }

    func testMachineConfigurationMemoryRoutingAndReset() throws {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
        try machine.attachRage128Pro()
        let card = try XCTUnwrap(machine.rage128Pro)
        try card.installExpansionROM([0x55, 0xAA, 0x12, 0x34])
        func config(_ offset: UInt32, _ value: UInt32) throws {
            let address = UInt32(0x8000_0000) | UInt32(Machine.rage128ProSlot << 11) | offset
            try machine.bus.write(Grackle.base, value: address.byteSwapped)
            try machine.bus.write(Grackle.base + 0x20_0000, value: value.byteSwapped)
        }
        try config(0x30, .max)
        XCTAssertEqual(try machine.bus.read(Grackle.base + 0x20_0000).byteSwapped, 0xFFFE_0001)
        try config(0x30, base | 1)
        XCTAssertThrowsError(try machine.bus.read(base))
        try config(4, 2)
        XCTAssertEqual(try machine.bus.read(base), 0x55AA_1234)
        try machine.bus.write(base, value: 0)
        XCTAssertEqual(try machine.bus.read(base), 0x55AA_1234)
        machine.reset()
        XCTAssertThrowsError(try machine.bus.read(base))
        XCTAssertTrue(machine.rage128Pro === card)
        try config(0x30, base | 1)
        try config(4, 2)
        XCTAssertEqual(try machine.bus.read(base), 0x55AA_1234)
    }
}
