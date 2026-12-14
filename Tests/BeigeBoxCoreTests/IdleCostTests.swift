import XCTest
@testable import BeigeBoxCore

/// Not a correctness test: prints what one rested frame costs the host.
final class IdleCostTests: XCTestCase {
    func testIdlePreservesVerticalBlankInterruptAcrossWholeFrames() throws {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: 4 << 20), ramSize: 64 << 20)
        machine.video.registers[0x18 / 4] = 0x02
        let frame = Int(machine.video.instructionsPerFrame)
        XCTAssertFalse(machine.video.inVerticalBlank)
        machine.idle(frame)
        XCTAssertFalse(machine.video.inVerticalBlank)
        XCTAssertTrue(machine.video.interruptAsserted)
        machine.video.registers[0x18 / 4] = 0x02
        machine.idle(frame * 3)
        XCTAssertTrue(machine.video.interruptAsserted)
    }

    func testIdleDoesNotReassertVerticalBlankWhenLeavingBlank() throws {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: 4 << 20), ramSize: 64 << 20)
        machine.video.registers[0x18 / 4] = 0x02
        let frame = Int(machine.video.instructionsPerFrame)
        machine.idle(frame - 1)
        XCTAssertTrue(machine.video.inVerticalBlank)
        XCTAssertTrue(machine.video.interruptAsserted)
        machine.video.registers[0x18 / 4] = 0x02
        machine.idle(1)
        XCTAssertFalse(machine.video.inVerticalBlank)
        XCTAssertFalse(machine.video.interruptAsserted)
    }

    func testDozeAndNapStopExecutionAndWakeForInterrupts() throws {
        for compiled in [false, true] {
            for mode: UInt32 in [0x0080_0000, 0x0040_0000] {
                for divider: UInt32 in [2, 9, 20] {
                    let machine = try Machine(rom: [UInt8](repeating: 0, count: 4 << 20), ramSize: 1 << 20)
                    let cpu = machine.cpu
                    machine.compilesBlocks = compiled
                    try machine.bus.write(0x1000, value: 0x3863_0001) // addi r3,r3,1
                    cpu.pc = 0x1000
                    cpu.timeBaseDivider = divider
                    cpu.hid0 = mode
                    cpu.msr = PowerPC750.msrPOW | PowerPC750.msrEE
                    cpu.decrementer = 1000
                    try machine.run(128)
                    XCTAssertEqual(cpu.pc, 0x1000)
                    XCTAssertEqual(cpu.gpr[3], 0)
                    XCTAssertEqual(cpu.retired, 0)
                    XCTAssertEqual(cpu.elapsedCycles, 128)
                    XCTAssertEqual(cpu.timeBase, UInt64(128 / divider))
                    cpu.externalInterrupt = true
                    try machine.run(1)
                    XCTAssertEqual(cpu.pc, 0x500)
                    XCTAssertEqual(cpu.srr0, 0x1000)
                    XCTAssertEqual(cpu.msr & PowerPC750.msrPOW, 0)
                    cpu.externalInterrupt = false
                    cpu.pc = 0x1000
                    cpu.msr = PowerPC750.msrPOW | PowerPC750.msrEE
                    cpu.decrementer = 1
                    let ticks = cpu.timeBase
                    for _ in 0..<(2 * divider) {
                        if cpu.timeBase >= ticks + 2 { break }
                        try machine.run(1)
                    }
                    XCTAssertEqual(cpu.pc, 0x1000)
                    try machine.run(1)
                    XCTAssertEqual(cpu.pc, 0x900)
                    XCTAssertEqual(cpu.srr0, 0x1000)
                    XCTAssertEqual(cpu.retired, 0)
                }
            }
        }
    }

    func testPowerBitWithoutDozeOrNapStillExecutes() throws {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: 4 << 20), ramSize: 1 << 20)
        try machine.bus.write(0x1000, value: 0x3863_0001)
        machine.cpu.pc = 0x1000
        machine.cpu.msr = PowerPC750.msrPOW
        try machine.run(1)
        XCTAssertEqual(machine.cpu.gpr[3], 1)
        XCTAssertEqual(machine.cpu.retired, 1)
    }

    func testPrintDozeCost() throws {
        for sleeping in [false, true] {
            let machine = try Machine(rom: [UInt8](repeating: 0, count: 4 << 20), ramSize: 1 << 20)
            machine.compilesBlocks = true
            try machine.bus.write(0x1000, value: 0x4800_0000) // b .
            machine.cpu.pc = 0x1000
            machine.cpu.hid0 = 0x0080_0000
            machine.cpu.msr = sleeping ? PowerPC750.msrPOW : 0
            let start = Date()
            try machine.run(33_410_000)
            print("DOZE COST sleeping=\(sleeping): \(Date().timeIntervalSince(start)) s for 33.41M cycles; retired=\(machine.cpu.retired)")
        }
    }

    func testPrintIdleFrameCost() throws {
        let rom = [UInt8](repeating: 0, count: 4 << 20)
        let machine = try Machine(rom: rom, ramSize: 64 << 20)
        let frame = 1_400_000
        // warm up
        machine.idle(frame)
        var start = Date()
        for _ in 0..<600 { machine.idle(frame) }
        let idleCost = Date().timeIntervalSince(start) / 600
        start = Date()
        for _ in 0..<600 { _ = machine.video.displayState() }
        let stateCost = Date().timeIntervalSince(start) / 600
        print(String(format: "IDLE COST: machine.idle(%d) = %.3f ms per call, displayState = %.3f ms",
                     frame, idleCost * 1000, stateCost * 1000))
    }
}
