import XCTest
@testable import BeigeBoxCore

/// Every host routine in the catalogue against the interpreter. A routine (GuestRoutines.swift)
/// may only be faster: for each machine state its `fixture` supplies, one machine interprets
/// the guest's instructions, one runs the routine, and one runs the routine with the block
/// compiler on as well; after every stretch of instructions everything the guest could
/// observe must be the same in all three. A routine added to the catalogue is tested here
/// without another line being written.
final class GuestRoutineTests: XCTestCase {
    private func machine(_ routine: GuestRoutine, state: Int, uses: Bool, compiles: Bool) throws -> Machine? {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
        try machine.video.write(offset: 0x10, width: 4, value: UInt32(0x8100_0000).byteSwapped)
        try machine.video.write(offset: 0x04, width: 2, value: 0x0200) // memory space
        try machine.bus.write(0x900, value: 19 << 26 | 50 << 1)       // the decrementer's handler: rfi
        guard try routine.fixture(machine, state) else { return nil }
        if uses { try machine.guestRoutines.enable([routine.name]) }
        machine.compilesBlocks = compiles
        return machine
    }

    private func differences(_ a: Machine, _ b: Machine) -> [String] {
        var found: [String] = []
        let p = a.cpu, q = b.cpu
        func check<T: Equatable>(_ name: String, _ left: T, _ right: T) {
            if left != right { found.append("\(name) \(left) != \(right)") }
        }
        for index in 0..<32 { check("r\(index)", p.gpr[index], q.gpr[index]) }
        for index in 0..<32 { check("f\(index)", p.fpr[index], q.fpr[index]) }
        check("pc", p.pc, q.pc); check("cr", p.cr, q.cr); check("xer", p.xer, q.xer)
        check("lr", p.lr, q.lr); check("ctr", p.ctr, q.ctr); check("msr", p.msr, q.msr)
        check("srr0", p.srr0, q.srr0); check("srr1", p.srr1, q.srr1)
        check("retired", p.retired, q.retired); check("attempted", p.attemptedSteps, q.attemptedSteps)
        check("cycles", p.elapsedCycles, q.elapsedCycles); check("time base", p.timeBase, q.timeBase)
        check("decrementer", p.decrementer, q.decrementer); check("decrementer pending", p.decrementerPending, q.decrementerPending)
        check("picture writes", a.video.drawCount, b.video.drawCount)
        check("rectangles", a.video.rectangleCount, b.video.rectangleCount)
        check("write generation", a.bus.writeGeneration, b.bus.writeGeneration)
        if memcmp(a.bus.ramPointer, b.bus.ramPointer, a.bus.ramSize) != 0 { found.append("memory") }
        if memcmp(a.video.vram, b.video.vram, ATIRage.vramSize) != 0 { found.append("video memory") }
        return found
    }

    func testEveryRoutineMatchesTheInterpreter() throws {
        XCTAssertEqual(Set(GuestRoutines.catalogue.map(\.name)).count, GuestRoutines.catalogue.count, "two routines share a name")
        for routine in GuestRoutines.catalogue {
            XCTAssertLessThanOrEqual(routine.words.count, 64, routine.name)
            var states = 0, ran: UInt64 = 0
            var seed: UInt64 = 0x1234_5678
            while let interpreted = try machine(routine, state: states, uses: false, compiles: false) {
                let hosted = try XCTUnwrap(machine(routine, state: states, uses: true, compiles: false))
                let both = try XCTUnwrap(machine(routine, state: states, uses: true, compiles: true))
                var remaining = 1500, stretch = 0
                while remaining > 0 {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let count = min(remaining, 1 + Int(seed >> 33) % 90)
                    for machine in [interpreted, hosted, both] { try machine.run(count) }
                    for (name, machine) in [("routine", hosted), ("routine and compiled blocks", both)] {
                        let found = differences(interpreted, machine)
                        if !found.isEmpty {
                            return XCTFail("\(routine.name), state \(states), \(name), stretch \(stretch) of \(count) instructions: "
                                           + found.prefix(8).joined(separator: "; "))
                        }
                    }
                    remaining -= count
                    stretch += 1
                }
                ran += hosted.guestRoutines.runs[routine.name] ?? 0
                XCTAssertEqual(hosted.guestRoutines.runs[routine.name] ?? 0 > 0, both.guestRoutines.runs[routine.name] ?? 0 > 0)
                states += 1
            }
            XCTAssertGreaterThan(states, 0, "\(routine.name) has no fixture")
            XCTAssertGreaterThan(ran, 0, "\(routine.name) never ran: nothing was tested")
        }
    }

    /// A routine is its words and nothing else: with one bit of one instruction changed the
    /// code is not that routine, and it is left to the interpreter.
    func testCodeThatDiffersInOneBitIsNotTheRoutine() throws {
        for routine in GuestRoutines.catalogue {
            for changed in [0, routine.words.count / 2, routine.words.count - 1] {
                let machine = try XCTUnwrap(machine(routine, state: 0, uses: true, compiles: false))
                let at = machine.cpu.pc + UInt32(changed * 4)
                // Through the processor's own data path where it has one; the fixtures keep
                // their code in the first megabyte, mapped one to one.
                try machine.bus.write(at, value: routine.words[changed] ^ 0x0000_0800)
                try? machine.run(200)
                XCTAssertNil(machine.guestRoutines.runs[routine.name], "\(routine.name) ran with word \(changed) changed")
            }
        }
    }

    func testUnknownRoutineNamesAreRefused() throws {
        let routines = GuestRoutines()
        XCTAssertThrowsError(try routines.enable(["no-such-routine"]))
        try routines.enable(GuestRoutines.catalogue.map(\.name))
        XCTAssertEqual(routines.enabled.count, GuestRoutines.catalogue.count)
        routines.disable(GuestRoutines.catalogue[0].name)
        XCTAssertFalse(routines.isEnabled(GuestRoutines.catalogue[0].name))
    }
}
