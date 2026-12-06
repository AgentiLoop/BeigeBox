import XCTest
@testable import BeigeBoxCore

final class HeathrowTests: XCTestCase {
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

    func testEveryCommandEncodingAndRejectedWritesAreAtomic() throws {
        let chip = Heathrow()
        try chip.write(offset: 0x10, width: 4, value: 0x000000F3)
        for candidate: UInt32 in 0...0xFFFF {
            let before = chip.command
            let value = UInt32(UInt16(candidate).byteSwapped)
            if candidate & ~UInt32(0x16) == 0 {
                try chip.write(offset: 4, width: 2, value: value)
                XCTAssertEqual(chip.command, UInt16(candidate))
            } else {
                XCTAssertThrowsError(try chip.write(offset: 4, width: 2, value: value))
                XCTAssertEqual(chip.command, before)
            }
            XCTAssertEqual(chip.baseAddress, 0xF3000000)
        }
        try chip.write(offset: 4, width: 1, value: 0x12)
        for high: UInt32 in 1...255 {
            XCTAssertThrowsError(try chip.write(offset: 5, width: 1, value: high))
            XCTAssertEqual(chip.command, 0x12)
        }
        XCTAssertThrowsError(try chip.write(offset: 4, width: 1, value: 1))
        XCTAssertEqual(chip.command, 0x12)
    }

    func testStatusZeroWritesAreInertAndReadsRemainUnsupported() throws {
        let chip = Heathrow()
        try chip.write(offset: 4, width: 1, value: 0x16)
        for (offset, width) in [(UInt32(6), 1), (7, 1), (6, 2)] {
            try chip.write(offset: offset, width: width, value: 0)
            XCTAssertEqual(chip.command, 0x16)
            XCTAssertThrowsError(try chip.read(offset: offset, width: width))
            XCTAssertThrowsError(try chip.write(offset: offset, width: width, value: 1))
            XCTAssertEqual(chip.command, 0x16)
        }
        XCTAssertThrowsError(try chip.read(offset: 4, width: 4))
        for bit in 16..<32 {
            // Lower command half would clear enables if validation were not atomic.
            XCTAssertThrowsError(try chip.write(offset: 4, width: 4,
                                               value: (UInt32(1) << bit).byteSwapped))
            XCTAssertEqual(chip.command, 0x16)
        }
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

    func testROMCommandWriteThroughCPUWithoutInventedMMIO() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let bridge = Grackle()
        let chip = Heathrow()
        try bridge.attachPCIConfiguration(device: 16, configuration: chip)
        try bus.map(base: Grackle.base, size: Grackle.size, device: bridge)
        try chip.write(offset: 0x10, width: 4, value: 0x000000F3)
        let cpu = PowerPC750(bus: bus)
        cpu.pc = 0
        cpu.gpr[3] = 0x16; cpu.gpr[4] = 0x80008004
        cpu.gpr[16] = 0xFEC00000; cpu.gpr[17] = 0xFEE00000
        for (index, word) in [UInt32(0x7C80852C), 0x7C608D2C].enumerated() {
            try bus.write(UInt32(index * 4), value: word)
        }
        try cpu.step(); try cpu.step()
        XCTAssertEqual(cpu.retired, 2)
        XCTAssertEqual(chip.command, 0x16)
        XCTAssertEqual(try bus.read(0xFEE00000, width: 2), 0x1600)
        XCTAssertThrowsError(try bus.read(0xF3000000))
        XCTAssertThrowsError(try bus.write(0xF3000000, value: 0))
        let generation = bus.writeGeneration
        cpu.pc = 4; cpu.gpr[3] = 0x00010000
        XCTAssertThrowsError(try cpu.step())
        XCTAssertEqual(cpu.pc, 4)
        XCTAssertEqual(cpu.retired, 2)
        XCTAssertEqual(bus.writeGeneration, generation)
        XCTAssertEqual(chip.command, 0x16)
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

    func testInvalidAndUnsupportedAccessesPreserveBAR() throws {
        let chip = Heathrow()
        try chip.write(offset: 0x10, width: 4, value: UInt32(0xF3000000).byteSwapped)
        for (offset, width) in [(UInt32(4), 4), (0x0C, 4), (0x14, 4), (0xFC, 4),
                                (0x11, 2), (0x12, 4), (0x10, 0), (0x10, -1),
                                (0x10, 3), (256, 1), (.max, 4)] {
            XCTAssertThrowsError(try chip.read(offset: offset, width: width))
            XCTAssertThrowsError(try chip.write(offset: offset, width: width, value: .max))
            XCTAssertEqual(chip.baseAddress, 0xF3000000)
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
