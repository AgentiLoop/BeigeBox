import XCTest
@testable import BeigeBoxCore

final class VIATimingTests: XCTestCase {
    private func machine() throws -> Machine {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 0x20000)
        try machine.bus.write(0, value: 0x4800_0000)
        machine.cpu.pc = 0
        machine.cpu.msr = 0
        try arm(machine.heathrow.via)
        return machine
    }

    private func arm(_ via: VIA6522) throws {
        try via.write(offset: 4, width: 1, value: 0xFF)
        try via.write(offset: 5, width: 1, value: 0xFF)
        try via.write(offset: 8, width: 1, value: 0xFF)
        try via.write(offset: 9, width: 1, value: 0xFF)
    }

    private func timer(_ via: VIA6522, _ low: UInt32) throws -> UInt32 {
        let high = try via.read(offset: low + 1, width: 1)
        return try high << 8 | via.read(offset: low, width: 1)
    }

    func testFractionalBoundary() throws {
        let machine = try machine()
        machine.idle(42)
        XCTAssertEqual(try timer(machine.heathrow.via, 4), 65535)
        machine.idle(1)
        XCTAssertEqual(try timer(machine.heathrow.via, 4), 65534)
        XCTAssertEqual(try timer(machine.heathrow.via, 8), 65534)
    }

    func testExactGuestSecondAndRetainedPhase() throws {
        let machine = try machine()
        machine.idle(33_410_000)
        let expected = UInt32(UInt16.max &- UInt16(truncatingIfNeeded: 783_360))
        XCTAssertEqual(machine.heathrow.via.interruptFlags & 0x60, 0x60)
        XCTAssertEqual(try timer(machine.heathrow.via, 4), expected)
        XCTAssertEqual(try timer(machine.heathrow.via, 8), expected)
        machine.idle(42)
        XCTAssertEqual(try timer(machine.heathrow.via, 4), expected)
        machine.idle(1)
        XCTAssertEqual(try timer(machine.heathrow.via, 4), expected - 1)
    }

    func testPartitionsAndExecutionMatchIdle() throws {
        let bulk = try machine(), partitioned = try machine(), executing = try machine()
        let parts = [1, 41, 1, 64, 997, 65_499]
        bulk.idle(parts.reduce(0, +))
        for part in parts {
            partitioned.idle(part)
            try executing.run(part)
        }
        for _ in 0..<100 {
            for offset: UInt32 in [4, 8] {
                let expected = try timer(bulk.heathrow.via, offset)
                XCTAssertEqual(try timer(partitioned.heathrow.via, offset), expected)
                XCTAssertEqual(try timer(executing.heathrow.via, offset), expected)
            }
            bulk.idle(1); partitioned.idle(1); try executing.run(1)
        }
    }

    func testExceptionsAdvanceVIADespiteNoRetirement() throws {
        let machine = try machine()
        try machine.bus.write(0, value: 0)
        try machine.run(43)
        XCTAssertEqual(machine.cpu.retired, 0)
        XCTAssertEqual(machine.cpu.elapsedCycles, 43)
        XCTAssertEqual(try timer(machine.heathrow.via, 4), 65534)
    }

    func testResetClearsFractionalPhase() throws {
        let machine = try machine()
        machine.idle(42)
        machine.reset()
        try arm(machine.heathrow.via)
        machine.idle(42)
        XCTAssertEqual(try timer(machine.heathrow.via, 4), 65535)
        machine.idle(1)
        XCTAssertEqual(try timer(machine.heathrow.via, 4), 65534)
    }
}