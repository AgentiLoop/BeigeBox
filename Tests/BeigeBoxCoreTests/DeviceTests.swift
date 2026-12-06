import XCTest
@testable import BeigeBoxCore

final class DeviceTests: XCTestCase {
    func testGrackleIdentityAndByteLanes() throws {
        let bridge = Grackle()
        try bridge.write(offset: 0, width: 4, value: UInt32(0x80000000).byteSwapped)
        XCTAssertEqual(bridge.configurationAddress, 0x80000000)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x57100200)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 2), 0x5710)
        XCTAssertEqual(try bridge.read(offset: 0x200002, width: 2), 0x0200)
        XCTAssertEqual(try bridge.read(offset: 0x200001, width: 1), 0x10)
        try bridge.write(offset: 0x200000, width: 4, value: 0)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x57100200)
        XCTAssertThrowsError(try bridge.read(offset: 0x200001, width: 4))
    }

    func testGrackleAliasesAndUnsupportedConfiguration() throws {
        let bridge = Grackle()
        try bridge.write(offset: 0x1FFFFC, width: 4, value: UInt32(0x80000008).byteSwapped)
        XCTAssertEqual(try bridge.read(offset: 0, width: 4), UInt32(0x80000008).byteSwapped)
        XCTAssertEqual(try bridge.read(offset: 0x2FFFFC, width: 4), 0x40000006)
        try bridge.write(offset: 0, width: 4, value: UInt32(0x800000A8).byteSwapped)
        XCTAssertThrowsError(try bridge.read(offset: 0x200000, width: 4))
        try bridge.write(offset: 0, width: 4, value: UInt32(0x80000800).byteSwapped)
        XCTAssertThrowsError(try bridge.read(offset: 0x200000, width: 4))
    }

    func testMMIOBoundariesAndOverlaps() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let bridge = Grackle()
        try bus.map(base: Grackle.base, size: Grackle.size, device: bridge)
        try bus.write(Grackle.base, value: UInt32(0x80000000).byteSwapped)
        XCTAssertEqual(try bus.read(0xFEE00000), 0x57100200)
        XCTAssertThrowsError(try bus.map(base: Grackle.base, size: 4, device: bridge))
        XCTAssertThrowsError(try bus.map(base: 4095, size: 4, device: bridge))
        XCTAssertThrowsError(try bus.map(base: 0xFFFF0000, size: 0x20000, device: bridge))
        XCTAssertThrowsError(try bus.read(0xFEEFFFFF, width: 2))
        XCTAssertThrowsError(try bus.read(0xFEF00000))
    }

    func testVIAPortDirections() throws {
        let via = VIA6522()
        via.inputA = 0x5A
        try via.write(offset: 3, width: 1, value: 0xF0)
        try via.write(offset: 1, width: 1, value: 0xA5)
        XCTAssertEqual(try via.read(offset: 1, width: 1), 0xAA)
        XCTAssertEqual(try via.read(offset: 15, width: 1), 0xAA)
        XCTAssertThrowsError(try via.read(offset: 0, width: 4))
        XCTAssertThrowsError(try via.write(offset: 11, width: 1, value: 0x20))
    }

    func testVIATimer1InterruptAndAcknowledgement() throws {
        let via = VIA6522()
        try via.write(offset: 14, width: 1, value: 0xC0)
        try via.write(offset: 4, width: 1, value: 1)
        try via.write(offset: 5, width: 1, value: 0)
        via.tick()
        XCTAssertFalse(via.irq)
        via.tick()
        XCTAssertTrue(via.irq)
        XCTAssertEqual(try via.read(offset: 13, width: 1), 0xC0)
        _ = try via.read(offset: 4, width: 1)
        XCTAssertFalse(via.irq)
        for _ in 0..<65536 { via.tick() }
        XCTAssertFalse(via.irq) // One-shot does not re-arm at counter wrap.
    }

    func testVIAContinuousTimerAndIERSetClear() throws {
        let via = VIA6522()
        try via.write(offset: 11, width: 1, value: 0x40)
        try via.write(offset: 14, width: 1, value: 0xC0)
        try via.write(offset: 5, width: 1, value: 0)
        via.tick()
        XCTAssertTrue(via.irq)
        try via.write(offset: 13, width: 1, value: 0x40)
        XCTAssertFalse(via.irq)
        via.tick()
        XCTAssertTrue(via.irq)
        try via.write(offset: 14, width: 1, value: 0x40)
        XCTAssertFalse(via.irq)
        XCTAssertEqual(try via.read(offset: 13, width: 1), 0x40)
        XCTAssertEqual(try via.read(offset: 14, width: 1), 0x80)
        try via.write(offset: 14, width: 1, value: 0xC0)
        XCTAssertTrue(via.irq)
    }

    func testVIATimer2AndIndependentFlags() throws {
        let via = VIA6522()
        try via.write(offset: 14, width: 1, value: 0xE0)
        try via.write(offset: 5, width: 1, value: 0)
        try via.write(offset: 8, width: 1, value: 0)
        try via.write(offset: 9, width: 1, value: 0)
        via.tick()
        XCTAssertEqual(try via.read(offset: 13, width: 1), 0xE0)
        _ = try via.read(offset: 8, width: 1)
        XCTAssertEqual(try via.read(offset: 13, width: 1), 0xC0)
        try via.write(offset: 13, width: 1, value: 0x80)
        XCTAssertTrue(via.irq) // IFR7 itself is not a writable flag.
        try via.write(offset: 13, width: 1, value: 0x40)
        XCTAssertFalse(via.irq)
    }

    func testL2InvalidationAndCacheZero() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let core = PowerPC750(bus: bus)
        core.pc = 0
        // mtspr L2CR,r3; mfspr r4,L2CR; mtspr HID0,r5; dcbz 0,r6
        let words: [UInt32] = [0x7C79FBA6, 0x7C99FAA6, 0x7CB0FBA6, 0x7C0037EC]
        for (index, word) in words.enumerated() { try bus.write(UInt32(index * 4), value: word) }
        core.gpr[3] = 0x00200000
        try core.step(); try core.step()
        XCTAssertEqual(core.gpr[4], 0x00200000)
        core.gpr[5] = 0x4000; core.gpr[6] = 143
        try core.step()
        for address in stride(from: UInt32(124), through: 160, by: 4) { try bus.write(address, value: .max) }
        try core.step()
        XCTAssertEqual(try bus.read(124), .max)
        XCTAssertEqual(try bus.read(128), 0)
        XCTAssertEqual(try bus.read(156), 0)
        XCTAssertEqual(try bus.read(160), .max)
        core.pc = 0; core.gpr[3] = 0x80200000
        XCTAssertThrowsError(try core.step())
    }
}
