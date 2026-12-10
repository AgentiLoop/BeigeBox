import XCTest
@testable import BeigeBoxCore

final class HeathrowTests: XCTestCase {
    func testLevelInterruptReassertsAfterROMAcknowledgesAndDeviceDeasserts() throws {
        let chip = Heathrow()
        try chip.write(offset: 0x10, width: 4, value: UInt32(0xF3000000).byteSwapped)
        try chip.memoryWrite(0xF3000024, width: 4, value: UInt32(1 << 18).byteSwapped)
        for _ in 0..<3 {
            chip.setInterrupt(18, true)
            XCTAssertTrue(chip.interruptPending)
            XCTAssertEqual(try handler(chip).0, 1 << 18)
            XCTAssertFalse(chip.interruptPending)
            chip.setInterrupt(18, false)
            XCTAssertFalse(chip.interruptPending)
            XCTAssertEqual(try chip.memoryRead(0xF3000020, width: 4), 0)
            XCTAssertEqual(try chip.memoryRead(0xF300002C, width: 4), 0)
        }
    }

    func testEdgeInterruptRemainsLatchedAfterInputDeasserts() throws {
        let chip = Heathrow()
        try chip.write(offset: 0x10, width: 4, value: UInt32(0xF3000000).byteSwapped)
        try chip.memoryWrite(0xF3000024, width: 4, value: UInt32(1 << 2).byteSwapped)
        chip.setInterrupt(2, true, edge: true)
        chip.setInterrupt(2, false, edge: true)
        XCTAssertTrue(chip.interruptPending)
        XCTAssertEqual(try chip.memoryRead(0xF3000020, width: 4).byteSwapped, 1 << 2)
        try chip.memoryWrite(0xF3000028, width: 4, value: UInt32(1 << 2).byteSwapped)
        XCTAssertFalse(chip.interruptPending)
    }

    func testCommandStartupReadLanesAndClear() throws {
        let chip = Heathrow()
        XCTAssertEqual(chip.command, 0)
        XCTAssertEqual(try chip.read(offset: 4, width: 2), 0)
        try chip.write(offset: 4, width: 4, value: 0x16000000)
        XCTAssertEqual(chip.command, 0x16)
        XCTAssertEqual(try chip.read(offset: 4, width: 1), 0x16)
        XCTAssertEqual(try chip.read(offset: 5, width: 1), 0)
        XCTAssertEqual(try chip.read(offset: 4, width: 2), 0x1600)
        try chip.write(offset: 5, width: 1, value: 0)
        XCTAssertEqual(chip.command, 0x16)
        try chip.write(offset: 4, width: 2, value: 0)
        XCTAssertEqual(chip.command, 0)
    }

    func testInvalidCommandLanesPreserveState() throws {
        let chip = Heathrow()
        try chip.write(offset: 4, width: 1, value: 0x16)
        for (offset, width) in [(UInt32(5), 2), (6, 4), (4, 3), (4, 0), (4, -1)] {
            XCTAssertThrowsError(try chip.write(offset: offset, width: width, value: 0))
            XCTAssertThrowsError(try chip.read(offset: offset, width: width))
            XCTAssertEqual(chip.command, 0x16)
        }
    }

    func testCommandRetainsSupportedBitsAndStatusIsWriteOneToClear() throws {
        let chip = Heathrow()
        for candidate: UInt32 in [0, 0x2, 0x6, 0x16, 0x156, 0xFFFF] {
            try chip.write(offset: 4, width: 2, value: UInt32(UInt16(candidate).byteSwapped))
            XCTAssertEqual(UInt32(chip.command), candidate & 0x156)
        }
        try chip.write(offset: 4, width: 4, value: UInt32(0xFFFF0002).byteSwapped)
        XCTAssertEqual(chip.command, 0x2)
        XCTAssertEqual(try chip.read(offset: 6, width: 2), 0) // status: no capabilities or errors
    }

    func testUnimplementedConfigurationRegistersReadZeroAndIgnoreWrites() throws {
        let chip = Heathrow()
        try chip.write(offset: 0x10, width: 4, value: UInt32(0xF3000000).byteSwapped)
        for offset: UInt32 in [0x14, 0x18, 0x30, 0x40, 0xFC] {
            try chip.write(offset: offset, width: 4, value: .max)
            XCTAssertEqual(try chip.read(offset: offset, width: 4), 0)
        }
        try chip.write(offset: 0x3C, width: 1, value: 0x12)
        XCTAssertEqual(chip.interruptLine, 0x12)
        XCTAssertEqual(chip.baseAddress, 0xF3000000)
        XCTAssertThrowsError(try chip.read(offset: 0x11, width: 2)) // misaligned
        XCTAssertThrowsError(try chip.read(offset: 256, width: 1))  // outside config space
    }

    func testMMIODecodesOnlyWhenMemorySpaceEnabled() throws {
        let chip = Heathrow()
        try chip.write(offset: 0x10, width: 4, value: UInt32(0xF3000000).byteSwapped)
        XCTAssertFalse(chip.decodes(0xF3000024))
        try chip.write(offset: 4, width: 2, value: UInt32(UInt16(0x2).byteSwapped))
        XCTAssertTrue(chip.decodes(0xF3000024))
        XCTAssertFalse(chip.decodes(0xF3080000))
        // Interrupt enable register round-trips in PCI little-endian order.
        try chip.memoryWrite(0xF3000024, width: 4, value: UInt32(0x00040000).byteSwapped)
        XCTAssertEqual(chip.interruptEnables[0], 0x00040000)
        chip.setInterrupt(18, true)
        XCTAssertTrue(chip.interruptPending)
        XCTAssertEqual(try chip.memoryRead(0xF300002C, width: 4).byteSwapped, 0x00040000) // levels
        try chip.memoryWrite(0xF3000028, width: 4, value: UInt32(0x80000000).byteSwapped) // nanokernel ack
        XCTAssertFalse(chip.interruptPending)
        XCTAssertThrowsError(try chip.memoryRead(0xF3040000, width: 4)) // unmodeled block stops
    }

    /// The nanokernel's interrupt handler, as traced under Mac OS 9.2.1 (0x001BCDB4) and read in
    /// the ROM (0xFFF168D4): clear, enables and levels of sources 0–31, then of sources 32–63.
    private func handler(_ chip: Heathrow, between: () -> Void = {}) throws -> (UInt32, UInt32) {
        try chip.memoryWrite(0xF3000028, width: 4, value: UInt32(0x80000000).byteSwapped)
        let first = try chip.memoryRead(0xF3000024, width: 4).byteSwapped & chip.memoryRead(0xF300002C, width: 4).byteSwapped
        between()
        try chip.memoryWrite(0xF3000018, width: 4, value: UInt32(0x80000000).byteSwapped)
        let second = try chip.memoryRead(0xF3000014, width: 4).byteSwapped & chip.memoryRead(0xF300001C, width: 4).byteSwapped
        return (first, second)
    }

    /// A source that asserts after the handler has read its bank's levels and before the
    /// handler clears the other bank must still interrupt: the handler did not see it, and a
    /// level source makes no second edge. Mac OS 9.2.1 froze here on 2026-12-09 with the VIA
    /// (18) and the display (22) both asserted and the output clear for good.
    func testSourceAssertedBetweenTheHandlersTwoBanksIsNotLost() throws {
        let chip = Heathrow()
        try chip.write(offset: 0x10, width: 4, value: UInt32(0xF3000000).byteSwapped)
        try chip.write(offset: 4, width: 2, value: UInt32(UInt16(0x2).byteSwapped))
        try chip.memoryWrite(0xF3000024, width: 4, value: UInt32(0x8457B804).byteSwapped) // Mac OS 9.2.1's enables
        try chip.memoryWrite(0xF3000014, width: 4, value: UInt32(0x00000402).byteSwapped)
        XCTAssertFalse(chip.interruptPending)
        let seen = try handler(chip) {
            chip.setInterrupt(18, true); chip.setInterrupt(22, true)
            XCTAssertTrue(chip.interruptPending) // the machine evaluates the output between two instructions
        }
        XCTAssertEqual(seen.0, 0)
        XCTAssertEqual(seen.1, 0)
        XCTAssertTrue(chip.interruptPending, "the handler saw neither source, so the output must still be raised")
        // The interrupt that follows finds both; the output then stays clear while they wait for
        // their own handlers, and a source of the second bank raises it again.
        let next = try handler(chip)
        XCTAssertEqual(next.0, 0x0044_0000)
        XCTAssertFalse(chip.interruptPending)
        chip.setInterrupt(42, true)
        XCTAssertTrue(chip.interruptPending)
        XCTAssertEqual(try handler(chip).1, 0x0000_0400)
        XCTAssertFalse(chip.interruptPending)
    }

    /// Clearing one bank does not drop the other bank's interrupt, in either order.
    func testEachBankClearsOnlyItsOwnPartOfTheOutput() throws {
        let chip = Heathrow()
        try chip.write(offset: 0x10, width: 4, value: UInt32(0xF3000000).byteSwapped)
        try chip.write(offset: 4, width: 2, value: UInt32(UInt16(0x2).byteSwapped))
        try chip.memoryWrite(0xF3000024, width: 4, value: UInt32(0x00040000).byteSwapped)
        try chip.memoryWrite(0xF3000014, width: 4, value: UInt32(0x00000400).byteSwapped)
        chip.setInterrupt(42, true)
        XCTAssertTrue(chip.interruptPending)
        try chip.memoryWrite(0xF3000028, width: 4, value: UInt32(0x80000000).byteSwapped)
        XCTAssertTrue(chip.interruptPending)
        try chip.memoryWrite(0xF3000018, width: 4, value: UInt32(0x80000000).byteSwapped)
        XCTAssertFalse(chip.interruptPending)
        chip.setInterrupt(18, true)
        XCTAssertTrue(chip.interruptPending)
        try chip.memoryWrite(0xF3000018, width: 4, value: UInt32(0x80000000).byteSwapped)
        XCTAssertTrue(chip.interruptPending)
        try chip.memoryWrite(0xF3000028, width: 4, value: UInt32(0x80000000).byteSwapped)
        XCTAssertFalse(chip.interruptPending)
    }

    func testIdentityLanesAndReadOnlyFields() throws {
        let chip = Heathrow()
        for (offset, bytes) in [(UInt32(0), [UInt32(0x6B), 0x10, 0x10, 0]),
                                (8, [1, 0, 0, 0xFF])] {
            for lane in 0..<4 {
                XCTAssertEqual(try chip.read(offset: offset + UInt32(lane), width: 1), bytes[lane])
                try chip.write(offset: offset + UInt32(lane), width: 1, value: 0xFF)
            }
            for lane in [0, 2] {
                XCTAssertEqual(try chip.read(offset: offset + UInt32(lane), width: 2), bytes[lane] << 8 | bytes[lane + 1])
                try chip.write(offset: offset + UInt32(lane), width: 2, value: 0)
            }
            let expected = bytes.reduce(UInt32(0)) { ($0 << 8) | $1 }
            try chip.write(offset: offset, width: 4, value: 0)
            XCTAssertEqual(try chip.read(offset: offset, width: 4), expected)
        }
    }

    func testBARAssignmentSizingAndRestore() throws {
        let chip = Heathrow()
        XCTAssertEqual(chip.baseAddress, 0) // Explicit model startup choice.
        try chip.write(offset: 0x10, width: 4, value: UInt32(0xF3000000).byteSwapped)
        XCTAssertEqual(chip.baseAddress, 0xF3000000)
        try chip.write(offset: 0x10, width: 4, value: .max)
        let mask = try chip.read(offset: 0x10, width: 4).byteSwapped
        XCTAssertEqual(mask, 0xFFF80000)
        XCTAssertEqual((~mask) &+ 1, Heathrow.apertureSize)
        try chip.write(offset: 0x10, width: 4, value: UInt32(0xF3000000).byteSwapped)
        XCTAssertEqual(chip.baseAddress, 0xF3000000)
    }

    func testBARPartialWritesAndHardwiredBits() throws {
        let chip = Heathrow()
        try chip.write(offset: 0x13, width: 1, value: 0xF3)
        try chip.write(offset: 0x12, width: 1, value: 0xAB)
        try chip.write(offset: 0x11, width: 1, value: 0xFF)
        try chip.write(offset: 0x10, width: 1, value: 0xFF)
        XCTAssertEqual(chip.baseAddress, 0xF3A80000)
        XCTAssertEqual(try chip.read(offset: 0x12, width: 2), 0xA8F3)
        try chip.write(offset: 0x12, width: 2, value: 0x1781)
        try chip.write(offset: 0x10, width: 2, value: 0xFFFF)
        XCTAssertEqual(chip.baseAddress, 0x81100000)
        for bit in 0..<32 {
            let candidate = UInt32(1) << bit
            try chip.write(offset: 0x10, width: 4, value: candidate.byteSwapped)
            XCTAssertEqual(chip.baseAddress, bit < 19 ? 0 : candidate)
        }
    }

    func testROMBARWriteThroughCPUAndNoFabricatedMMIO() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let bridge = Grackle()
        let chip = Heathrow()
        try bridge.attachPCIConfiguration(device: 16, configuration: chip)
        try bus.map(base: Grackle.base, size: Grackle.size, device: bridge)
        let cpu = PowerPC750(bus: bus)
        cpu.pc = 0
        cpu.gpr[3] = 0xF3000000; cpu.gpr[4] = 0x80008010
        cpu.gpr[16] = 0xFEC00000; cpu.gpr[17] = 0xFEE00000
        for (index, word) in [UInt32(0x7C80852C), 0x7C608D2C, 0x7C608C2C].enumerated() {
            try bus.write(UInt32(index * 4), value: word)
        }
        for _ in 0..<3 { try cpu.step() }
        XCTAssertEqual(chip.baseAddress, 0xF3000000)
        XCTAssertEqual(cpu.gpr[3], 0xF3000000)
        XCTAssertEqual(cpu.retired, 3)
        XCTAssertThrowsError(try bus.read(0xF3000000))
        XCTAssertThrowsError(try bus.write(0xF3000000, value: 0))
        try bus.write(Grackle.base, value: UInt32(0x80008000).byteSwapped)
        XCTAssertEqual(try bus.read(0xFEE00000), 0x6B101000)
    }
}
