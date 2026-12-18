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
    /// A mode switch (PR, IR or DR: every exception entry and rfi) drops the fetch page,
    /// which maps effective addresses of the current mode, but keeps the TLB: its entries are
    /// tagged with PR and only consulted while translation is on (793428e).
    func testMSRTranslationChangesDropTheFetchPageAndKeepTheTLB() throws {
        let cpu = try machine().cpu
        for bit in [PowerPC750.msrPR, PowerPC750.msrIR, PowerPC750.msrDR] {
            for index in 0..<PowerPC750.tlbSize {
                cpu.iTag[index] = UInt32(index + 1)
                cpu.rTag[index] = UInt32(index + 2)
                cpu.wTag[index] = UInt32(index + 3)
            }
            cpu.fetchPage = 0
            cpu.fetchBase = cpu.bus.ramPointer
            cpu.msr ^= bit
            XCTAssertEqual(cpu.fetchPage, 1)
            XCTAssertNil(cpu.fetchBase)
            for index in 0..<PowerPC750.tlbSize {
                XCTAssertEqual(cpu.iTag[index], UInt32(index + 1))
                XCTAssertEqual(cpu.rTag[index], UInt32(index + 2))
                XCTAssertEqual(cpu.wTag[index], UInt32(index + 3))
            }
        }
    }

    func testMSRUnrelatedChangesPreserveTranslationsAndCountDozeEdges() throws {
        let cpu = try machine().cpu
        cpu.iTag[0] = 1; cpu.rTag[0] = 2; cpu.wTag[0] = 3
        cpu.fetchPage = 0
        cpu.fetchBase = cpu.bus.ramPointer
        cpu.msr |= PowerPC750.msrEE | PowerPC750.msrPOW
        cpu.msr |= PowerPC750.msrFP
        XCTAssertEqual(cpu.dozeCount, 1)
        XCTAssertEqual(cpu.iTag[0], 1)
        XCTAssertEqual(cpu.rTag[0], 2)
        XCTAssertEqual(cpu.wTag[0], 3)
        XCTAssertEqual(cpu.fetchPage, 0)
        XCTAssertEqual(cpu.fetchBase, cpu.bus.ramPointer)
        cpu.msr &= ~PowerPC750.msrPOW
        cpu.msr |= PowerPC750.msrPOW
        XCTAssertEqual(cpu.dozeCount, 2)
    }

    func testPrintMSRTranslationSwitchThroughput() throws {
        #if DEBUG
        throw XCTSkip("throughput is only meaningful in a release build")
        #else
        let cpu = try machine().cpu
        let switches = 200_000
        var best = Double.infinity
        for _ in 0..<5 {
            let started = ProcessInfo.processInfo.systemUptime
            for _ in 0..<switches { cpu.msr ^= PowerPC750.msrIR | PowerPC750.msrDR }
            best = min(best, ProcessInfo.processInfo.systemUptime - started)
        }
        print("MSR translation switches: \(Double(switches) / best / 1e6) M/s (best of 5)")
        XCTAssertEqual(cpu.msr, PowerPC750.msrIP)
        #endif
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
