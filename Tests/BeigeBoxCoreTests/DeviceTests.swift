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
        try bridge.write(offset: 0, width: 4, value: UInt32(0x80000074).byteSwapped)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0) // reserved register reads zero
        try bridge.write(offset: 0, width: 4, value: UInt32(0x80000800).byteSwapped)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), .max) // absent device: master abort
    }

    private func selectPICR(_ bridge: Grackle, _ address: UInt32) throws {
        try bridge.write(offset: 0, width: 4, value: (0x80000000 | address).byteSwapped)
    }

    func testPICRResetAndAllReadLanes() throws {
        let bridge = Grackle()
        for (address, expected) in [(UInt32(0xA8), UInt32(0xFF100010)), (0xAC, 0x000C060C)] {
            try selectPICR(bridge, address)
            XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), expected.byteSwapped)
            for lane in 0..<4 {
                XCTAssertEqual(try bridge.read(offset: 0x200000 + UInt32(lane), width: 1),
                               (expected >> (8 * lane)) & 255)
            }
            for lane in [0, 2] {
                let half = UInt16(truncatingIfNeeded: expected >> (8 * lane))
                XCTAssertEqual(try bridge.read(offset: 0x200000 + UInt32(lane), width: 2), UInt32(half.byteSwapped))
            }
        }
    }

    func testPICR1PartialWritesAndReadOnlyStraps() throws {
        let bridge = Grackle()
        try selectPICR(bridge, 0xA8)
        try bridge.write(offset: 0x200003, width: 1, value: 0x5A)
        XCTAssertEqual(bridge.processorInterfaceConfiguration1, 0x5A100010)
        try bridge.write(offset: 0x200002, width: 1, value: 0x04)
        XCTAssertEqual(bridge.processorInterfaceConfiguration1, 0x5A140010)
        try bridge.write(offset: 0x200000, width: 2, value: 0x1CCE)
        XCTAssertEqual(bridge.processorInterfaceConfiguration1, 0x5A140E1C)
        try bridge.write(offset: 0x200002, width: 2, value: 0x0455)
        XCTAssertEqual(bridge.processorInterfaceConfiguration1, 0x55140E1C)
        try bridge.write(offset: 0x200000, width: 4, value: 0)
        XCTAssertEqual(bridge.processorInterfaceConfiguration1, 0x00100000)
    }

    func testPICR1UnsupportedModesDoNotMutateState() throws {
        let bridge = Grackle()
        try selectPICR(bridge, 0xA8)
        let initial = bridge.processorInterfaceConfiguration1
        // Address map A and little-endian mode are rejected atomically.
        for bit: UInt32 in [0x10000, 0x20] {
            XCTAssertThrowsError(try bridge.write(offset: 0x200000, width: 4, value: (initial | bit).byteSwapped))
            XCTAssertEqual(bridge.processorInterfaceConfiguration1, initial)
        }
        // Other modes (L2, flash write, local bus, processor type) are retained.
        for bit: UInt32 in [0x2000, 0x1000, 0x100, 1, 2, 0x20000, 0x60000] {
            try bridge.write(offset: 0x200000, width: 4, value: (initial | bit).byteSwapped)
            XCTAssertEqual(bridge.processorInterfaceConfiguration1, initial | bit)
            try bridge.write(offset: 0x200000, width: 4, value: initial.byteSwapped)
        }
        XCTAssertThrowsError(try bridge.write(offset: 0x200003, width: 2, value: 0)) // misaligned
    }

    func testPICR2PartialWritesReservedBitAndStickyLockout() throws {
        let bridge = Grackle()
        try selectPICR(bridge, 0xAC)
        try bridge.write(offset: 0x200000, width: 1, value: 0x04)
        XCTAssertEqual(bridge.processorInterfaceConfiguration2, 0x000C0604)
        try bridge.write(offset: 0x200001, width: 1, value: 0x86)
        XCTAssertEqual(bridge.processorInterfaceConfiguration2, 0x000C0604)
        try bridge.write(offset: 0x200002, width: 2, value: 0x0412)
        XCTAssertEqual(bridge.processorInterfaceConfiguration2, 0x12040604)
        try bridge.write(offset: 0x200003, width: 1, value: 0)
        XCTAssertEqual(bridge.processorInterfaceConfiguration2, 0x02040604)
        try bridge.write(offset: 0x200000, width: 4, value: 0)
        XCTAssertEqual(bridge.processorInterfaceConfiguration2, 0x02000000)
        XCTAssertEqual(Grackle().processorInterfaceConfiguration2, 0x000C060C)
    }

    func testPICR2UnsupportedCacheRequestsAreAtomic() throws {
        let bridge = Grackle()
        try selectPICR(bridge, 0xAC)
        // Bridge L2 enable/update requests are retained (no L2 cache is modeled).
        for byte: UInt32 in [0x40, 0x80, 0xD0] {
            try bridge.write(offset: 0x200003, width: 1, value: byte)
            XCTAssertEqual(bridge.processorInterfaceConfiguration2, 0x000C060C | byte << 24)
        }
    }

    func testPICRROMInitializationThroughCPUAndBus() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let bridge = Grackle()
        try bus.map(base: Grackle.base, size: Grackle.size, device: bridge)
        let cpu = PowerPC750(bus: bus)
        cpu.pc = 0
        cpu.gpr[16] = 0xFEC00000; cpu.gpr[17] = 0xFEE00000
        // stwbrx r4,0,r16; lwbrx r3,0,r17; or r3,r3,r5; stwbrx r3,0,r17
        let words: [UInt32] = [0x7C80852C, 0x7C608C2C, 0x7C632B78, 0x7C608D2C]
        for (index, word) in words.enumerated() { try bus.write(UInt32(index * 4), value: word) }
        for (register, flags, expected) in [(UInt32(0xA8), UInt32(0x00040E0C), UInt32(0xFF140E1C)),
                                             (0xAC, 0x12000000, 0x120C060C)] {
            cpu.pc = 0; cpu.gpr[4] = 0x80000000 | register; cpu.gpr[5] = flags
            for _ in 0..<4 { try cpu.step() }
            XCTAssertEqual(try bus.read(0xFEE00000).byteSwapped, expected)
        }
        // Firmware then removes the disabled-L2 flush request.
        try bus.write(0xFEE00000, value: UInt32(0x020C060C).byteSwapped)
        XCTAssertEqual(bridge.processorInterfaceConfiguration2, 0x020C060C)
    }

    func testPowerDriverResetAndReadLanes() throws {
        let bridge = Grackle()
        try selectPICR(bridge, 0x70)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x000000CD)
        for lane in 0..<4 {
            XCTAssertEqual(try bridge.read(offset: 0x200000 + UInt32(lane), width: 1), lane == 3 ? 0xCD : 0)
        }
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 2), 0)
        XCTAssertEqual(try bridge.read(offset: 0x200002, width: 2), 0x00CD)
        XCTAssertEqual(try bridge.read(offset: 0x2FFFFC, width: 4), 0x000000CD)
    }

    func testPowerDriverPartialWritesAndReservedBits() throws {
        let bridge = Grackle()
        try selectPICR(bridge, 0x70)
        try bridge.write(offset: 0x200000, width: 1, value: 0x7F)
        try bridge.write(offset: 0x200001, width: 1, value: 0xFF)
        try bridge.write(offset: 0x200002, width: 1, value: 0xFF)
        try bridge.write(offset: 0x200003, width: 1, value: 0x11)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x3FFE0111)
        try bridge.write(offset: 0x200000, width: 2, value: 0x4001)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x00000111)
        try bridge.write(offset: 0x200002, width: 2, value: 0xFE10)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x00000010)
        try bridge.write(offset: 0x2FFFFC, width: 4, value: 0x7FFFFFCD)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x3FFE01CD)
    }

    func testPowerManagementEnableIsRetained() throws {
        let bridge = Grackle()
        try selectPICR(bridge, 0x70)
        XCTAssertFalse(bridge.powerManagementEnabled)
        // PM only arms the bridge's low-power logic; no power-state transition.
        try bridge.write(offset: 0x200000, width: 1, value: 0x80)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x800000CD)
        XCTAssertTrue(bridge.powerManagementEnabled)
        try bridge.write(offset: 0x200000, width: 2, value: 0x80FF)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x80FE00CD)
        try bridge.write(offset: 0x200000, width: 4, value: 0xFFFF0111)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0xBFFE0111)
        XCTAssertTrue(bridge.powerManagementEnabled)
        try bridge.write(offset: 0x200000, width: 1, value: 0)
        XCTAssertFalse(bridge.powerManagementEnabled)
    }

    func testInvalidPowerDriverWritesAreAtomic() throws {
        let bridge = Grackle()
        try selectPICR(bridge, 0x70)
        for (offset, width, value) in [(UInt32(0x200003), 1, UInt32(0xEC)),
                                      (0x200002, 2, 0x0100), (0x200000, 4, 0),
                                      (0x200001, 2, 0), (0x200000, 3, 0)] {
            XCTAssertThrowsError(try bridge.write(offset: offset, width: width, value: value))
            XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x000000CD)
        }
    }


    func testOutputDriverAllEncodings() throws {
        let bridge = Grackle()
        try selectPICR(bridge, 0x70)
        for value: UInt32 in 0...255 {
            let before = try bridge.read(offset: 0x200000, width: 4)
            if value & 0x11 == 0 {
                XCTAssertThrowsError(try bridge.write(offset: 0x200003, width: 1, value: value))
                XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), before)
            } else {
                try bridge.write(offset: 0x200003, width: 1, value: value)
                XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), value)
            }
        }
    }

    func testPowerDriverROMSequenceThroughCPU() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let bridge = Grackle()
        try bus.map(base: Grackle.base, size: Grackle.size, device: bridge)
        let cpu = PowerPC750(bus: bus)
        cpu.pc = 0
        cpu.gpr[4] = 0x80000070
        cpu.gpr[5] = 0x11FFFFFF
        cpu.gpr[16] = 0xFEC00000; cpu.gpr[17] = 0xFEE00000
        // stwbrx; lwbrx; and r3,r3,r5; oris r3,r3,0x1100; stwbrx
        let words: [UInt32] = [0x7C80852C, 0x7C608C2C, 0x7C632838, 0x64631100, 0x7C608D2C]
        for (index, word) in words.enumerated() { try bus.write(UInt32(index * 4), value: word) }
        for _ in words { try cpu.step() }
        XCTAssertEqual(cpu.gpr[3], 0x11000000)
        XCTAssertEqual(try bus.read(0xFEE00000), 0x00000011)
        XCTAssertEqual(cpu.retired, 5)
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
        try core.step() // invalidation while enabled completes immediately
        XCTAssertEqual(core.l2cr, 0x80200000)
    }
    /// Machine.idle lets whole frames of guest time pass at once, so the VIA's batched
    /// tick has to leave exactly the state that ticking one at a time would.
    func testBatchedVIATickMatchesTickingOneAtATime() throws {
        for (mode, latch, counts) in [(UInt8(0x40), UInt16(300), [1, 2, 299, 300, 301, 602, 5000]),
                                      (UInt8(0x00), UInt16(300), [1, 299, 300, 301, 5000]),
                                      (UInt8(0x40), UInt16(0), [1, 2, 3, 97])] {
            for count in counts {
                let one = VIA6522(), many = VIA6522()
                for via in [one, many] {
                    try via.write(offset: 11, width: 1, value: UInt32(mode))
                    try via.write(offset: 6, width: 1, value: UInt32(latch & 0xFF))
                    try via.write(offset: 5, width: 1, value: UInt32(latch >> 8))   // T1 high: load and run
                    try via.write(offset: 8, width: 1, value: 0x34)
                    try via.write(offset: 9, width: 1, value: 0x01)                  // T2 high: load and run
                }
                for _ in 0..<count { one.tick() }
                many.tick(count)
                let fields = { (via: VIA6522) throws in
                    [try via.read(offset: 4, width: 1), try via.read(offset: 5, width: 1),
                     try via.read(offset: 8, width: 1), try via.read(offset: 9, width: 1)]
                }
                XCTAssertEqual(one.interruptFlags, many.interruptFlags,
                               "flags differ after \(count) ticks, mode \(mode)")
                XCTAssertEqual(try fields(one), try fields(many), "counters differ after \(count) ticks, mode \(mode)")
            }
        }
    }

}
