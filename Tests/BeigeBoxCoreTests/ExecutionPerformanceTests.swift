import XCTest
@testable import BeigeBoxCore

final class ExecutionPerformanceTests: XCTestCase {
    private func machine() throws -> Machine {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
        // addi r3,r3,1; stw r3,0x1000(0); lwz r4,0x1000(0); b -12
        for (index, instruction) in [UInt32(0x3863_0001), 0x9060_1000, 0x8080_1000, 0x4BFF_FFF4].enumerated() {
            try machine.bus.write(UInt32(index * 4), value: instruction)
        }
        machine.cpu.pc = 0
        return machine
    }

    func testUninstrumentedRunMatchesInstructionHooks() throws {
        let fast = try machine(), traced = try machine()
        var calls = 0
        for count in [1, 63, 64, 65, 400_001] {
            try fast.run(count)
            try traced.run(count) { _ in calls += 1 }
            XCTAssertEqual(fast.cpu.pc, traced.cpu.pc)
            XCTAssertEqual(fast.cpu.retired, traced.cpu.retired)
            XCTAssertEqual(fast.cpu.timeBase, traced.cpu.timeBase)
            XCTAssertEqual(fast.cpu.decrementer, traced.cpu.decrementer)
            XCTAssertEqual(fast.cpu.cr, traced.cpu.cr)
            XCTAssertEqual(fast.path, traced.path)
            XCTAssertEqual(fast.bus.writeGeneration, traced.bus.writeGeneration)
            XCTAssertEqual(fast.bus.writtenPages, traced.bus.writtenPages)
            XCTAssertEqual(try fast.bus.read(0x1000), try traced.bus.read(0x1000))
            for index in 0..<32 { XCTAssertEqual(fast.cpu.gpr[index], traced.cpu.gpr[index]) }
        }
        XCTAssertEqual(calls, 400_194)
        XCTAssertEqual(fast.cpu.retired, UInt64(calls))
    }

    func testRunKeepsPerInstructionInterruptDelivery() throws {
        let machine = try machine()
        machine.cpu.msr = PowerPC750.msrEE
        machine.cpu.decrementer = 0
        try machine.run(2)
        XCTAssertEqual(machine.cpu.retired, 1)
        XCTAssertEqual(machine.cpu.srr0, 4)
        XCTAssertEqual(machine.cpu.pc, 0x900)
        XCTAssertEqual(machine.cpu.exceptionCounts[0x900], 1)
        XCTAssertEqual(machine.cpu.timeBase, 1)
    }

    func testHookCanAssertInterruptBeforeInstruction() throws {
        let machine = try machine()
        machine.cpu.msr = PowerPC750.msrEE
        var calls = 0
        try machine.run(2) { cpu in
            calls += 1
            if calls == 2 { cpu.externalInterrupt = true }
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(machine.cpu.retired, 1)
        XCTAssertEqual(machine.cpu.srr0, 4)
        XCTAssertEqual(machine.cpu.pc, 0x500)
        XCTAssertEqual(machine.cpu.exceptionCounts[0x500], 1)
    }
}
