import XCTest
@testable import BeigeBoxCore

final class CPUTimingTests: XCTestCase {
    private func cpu(_ words: [UInt32] = [0x4800_0000]) throws -> PowerPC750 {
        let bus = try MemoryBus(ramSize: 0x20000, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        for (i, word) in words.enumerated() { try bus.write(UInt32(i * 4), value: word) }
        let core = PowerPC750(bus: bus, uses333MHzClock: true)
        core.pc = 0
        core.msr = 0
        return core
    }

    private func mtspr(_ number: UInt32) -> UInt32 {
        31 << 26 | 3 << 21 | (number & 31) << 16 | (number >> 5) << 11 | 467 << 1
    }

    func testOrdinaryStepsAndFractionalBoundaries() throws {
        let core = try cpu()
        for _ in 0..<19 { try core.step() }
        XCTAssertEqual(core.timeBase, 0)
        try core.step()
        XCTAssertEqual(core.timeBase, 1)
        XCTAssertEqual(core.elapsedCycles, 20)
        XCTAssertEqual(core.attemptedSteps, 20)
        XCTAssertEqual(core.retired, 20)
        core.skipTime(66_600 - 20)
        XCTAssertEqual(core.timeBase, 3341)
        core.skipTime(333_000_000 - 66_600)
        XCTAssertEqual(core.timeBase, 16_705_000)
        XCTAssertEqual(core.decrementer, UInt32.max - 16_705_000)
        XCTAssertEqual(core.elapsedCycles, 333_000_000)
        XCTAssertEqual(core.attemptedSteps, 20)
        XCTAssertEqual(core.retired, 20)
        core.skipTime(0); core.skipTime(-1)
        XCTAssertEqual(core.elapsedCycles, 333_000_000)
    }

    func testPartitionInvarianceAndIdleEquivalentToExecution() throws {
        let bulk = try cpu(), partitioned = try cpu(), executed = try cpu()
        let parts = [1, 18, 1, 333, 65_247, 7, 993]
        let total = parts.reduce(0, +)
        bulk.skipTime(total)
        for part in parts { partitioned.skipTime(part) }
        for _ in 0..<total { try executed.step() }
        for core in [partitioned, executed] {
            XCTAssertEqual(core.timeBase, bulk.timeBase)
            XCTAssertEqual(core.decrementer, bulk.decrementer)
            XCTAssertEqual(core.elapsedCycles, bulk.elapsedCycles)
        }
        // Observe the retained fractional phase through subsequent single-cycle advances.
        for _ in 0..<100 {
            bulk.skipTime(1); partitioned.skipTime(1); try executed.step()
            XCTAssertEqual(partitioned.timeBase, bulk.timeBase)
            XCTAssertEqual(executed.timeBase, bulk.timeBase)
        }
        XCTAssertEqual(bulk.retired, 0)
        XCTAssertEqual(partitioned.attemptedSteps, 0)
    }

    func testInterruptAndExceptionStepsAreChargedOnce() throws {
        let external = try cpu()
        external.msr = PowerPC750.msrEE; external.externalInterrupt = true
        try external.step()
        XCTAssertEqual(external.pc, 0x500)
        XCTAssertEqual(external.retired, 0)
        XCTAssertEqual(external.attemptedSteps, 1)
        XCTAssertEqual(external.elapsedCycles, 1)

        let illegal = try cpu([0])
        try illegal.step()
        XCTAssertEqual(illegal.pc, 0x700)
        XCTAssertEqual(illegal.retired, 0)
        XCTAssertEqual(illegal.elapsedCycles, 1)
        XCTAssertEqual(illegal.attemptedSteps, 1)

        let systemCall = try cpu([0x4400_0002])
        try systemCall.step()
        XCTAssertEqual(systemCall.pc, 0xC00)
        XCTAssertEqual(systemCall.retired, 1) // sc completes before its exception.
        XCTAssertEqual(systemCall.elapsedCycles, 1)

        let stopped = try cpu([0])
        stopped.stopOnIllegal = true
        XCTAssertThrowsError(try stopped.step())
        XCTAssertEqual(stopped.retired, 0)
        XCTAssertEqual(stopped.attemptedSteps, 1)
        XCTAssertEqual(stopped.elapsedCycles, 1)
    }

    func testCountdownCrossingsIncludingNegativeStartsAndFullWraps() throws {
        for initial: UInt32 in [0, 1, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF] {
            let core = try cpu()
            core.decrementer = initial
            let ticks = UInt64(initial) + 1
            let cycles = (ticks * 66600 + 3340) / 3341
            core.skipTime(Int(cycles - 1))
            XCTAssertFalse(core.decrementerPending, "initial \(initial)")
            core.skipTime(1)
            XCTAssertTrue(core.decrementerPending, "initial \(initial)")
            XCTAssertEqual(core.decrementer, .max)
        }
        let core = try cpu()
        let cycles = ((UInt64(1) << 33) * 66600 + 3340) / 3341
        core.skipTime(Int(cycles))
        XCTAssertEqual(core.decrementer, .max)
        XCTAssertTrue(core.decrementerPending)
    }

    func testMaskedCrossingAndDeliveryBeforeNextInstruction() throws {
        let core = try cpu()
        core.decrementer = 0
        core.skipTime(19)
        try core.step()
        XCTAssertTrue(core.decrementerPending)
        XCTAssertEqual(core.retired, 1)
        core.msr = PowerPC750.msrEE
        try core.step()
        XCTAssertEqual(core.pc, 0x900)
        XCTAssertFalse(core.decrementerPending)
        XCTAssertEqual(core.retired, 1)
        XCTAssertEqual(core.attemptedSteps, 2)
        XCTAssertEqual(core.elapsedCycles, 21)
    }

    func testRegisterWritesPreserveFractionalPhaseAndPendingInterrupt() throws {
        let core = try cpu([mtspr(284), mtspr(285), mtspr(22), mtspr(22)])
        core.skipTime(16)
        core.gpr[3] = 123; try core.step()
        core.gpr[3] = 2; try core.step()
        core.decrementer = 0
        core.gpr[3] = .max; try core.step()
        XCTAssertTrue(core.decrementerPending)
        core.gpr[3] = 100; try core.step()
        XCTAssertEqual(core.timeBase, (UInt64(2) << 32) + 124)
        XCTAssertEqual(core.decrementer, 100)
        XCTAssertTrue(core.decrementerPending)
        XCTAssertEqual(core.elapsedCycles, 20)
        XCTAssertEqual(core.retired, 4)
    }

    func testResetStartsNewTimingEpochButKeepsWorkDiagnostics() throws {
        let core = try cpu()
        try core.step(); core.skipTime(18)
        core.decrementerPending = true
        core.reset()
        XCTAssertTrue(core.uses333MHzClock)
        XCTAssertEqual(core.elapsedCycles, 0)
        XCTAssertEqual(core.timeBase, 0)
        XCTAssertEqual(core.decrementer, .max)
        XCTAssertFalse(core.decrementerPending)
        XCTAssertEqual(core.retired, 1)
        XCTAssertEqual(core.attemptedSteps, 1)
        core.skipTime(19)
        XCTAssertEqual(core.timeBase, 0)
        core.skipTime(1)
        XCTAssertEqual(core.timeBase, 1)
    }

    func testHugeIdleConversionAndTimeBaseWrap() throws {
        let core = try cpu()
        core.skipTime(Int.max)
        let cycles = UInt64(Int.max)
        let expected = (cycles / 333_000_000) * 16_705_000
            + (cycles % 333_000_000) * 16_705_000 / 333_000_000
        XCTAssertEqual(core.timeBase, expected)
        XCTAssertEqual(core.elapsedCycles, cycles)
        XCTAssertTrue(core.decrementerPending)
        let wrapping = try cpu()
        wrapping.timeBase = .max
        wrapping.skipTime(20)
        XCTAssertEqual(wrapping.timeBase, 0)
    }

    /// Machine still runs the legacy CPU rate, and skipped time is time, not work: it moves
    /// the guest clock without retiring instructions or counting attempted steps.
    func testMachineKeepsLegacyClockAndIdleRetiresNothing() throws {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 0x20000)
        XCTAssertFalse(machine.cpu.uses333MHzClock)
        machine.idle(20)
        XCTAssertEqual(machine.cpu.timeBase, 10)
        XCTAssertEqual(machine.cpu.elapsedCycles, 20)
        XCTAssertEqual(machine.cpu.retired, 0)
        XCTAssertEqual(machine.cpu.attemptedSteps, 0)
    }

    /// HID1[0:3] is the PLL configuration the Beige G3 ROM reads to publish the CPU node's
    /// clock-frequency. On the real part it is strapping, not state: the guest may write the
    /// rest of HID1 but cannot change the clock configuration, and a reset does not clear it.
    func testPLLConfigurationIsReadOnlyToTheGuest() throws {
        let core = try cpu([mtspr(1009)])
        XCTAssertEqual(core.pllConfiguration, 0xB) // 5:1, the 333 MHz Beige G3 strapping
        XCTAssertEqual(core.hid1, 0xB000_0000)
        core.gpr[3] = 0xFFFF_FFFF
        try core.step()
        XCTAssertEqual(core.hid1, 0xBFFF_FFFF, "the guest must not change PLL_CFG")
        core.reset()
        XCTAssertEqual(core.hid1, 0xB000_0000)
        core.pllConfiguration = 0
        XCTAssertEqual(core.hid1, 0, "the host selects the modelled clock configuration")
    }
}
