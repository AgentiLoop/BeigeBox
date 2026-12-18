import XCTest
@testable import BeigeBoxCore

/// Not correctness tests: they print how fast the interpreter runs, so that an optimisation
/// can be judged against a number instead of an impression. Each prints steps per host
/// second for one instruction mix. Run them alone, in release, for a quiet measurement:
///
///     swift test -c release --filter ExecutionThroughputTests
final class ExecutionThroughputTests: XCTestCase {
    /// A debug build measures the compiler's unoptimised output, which says nothing about
    /// release throughput and costs the suite more than a minute, so skip it there.
    override func setUpWithError() throws {
        #if DEBUG
        throw XCTSkip("throughput is only meaningful in a release build")
        #endif
    }

    /// `program` is placed at address 0 and must end by branching back to 0.
    private func machine(_ program: [UInt32]) throws -> Machine {
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
        for (index, instruction) in program.enumerated() {
            try machine.bus.write(UInt32(index * 4), value: instruction)
        }
        machine.cpu.pc = 0
        machine.cpu.msr = 0
        return machine
    }

    /// Best of `rounds`: the fastest pass is the one least disturbed by the host.
    private func report(_ name: String, _ program: [UInt32], steps: Int = 20_000_000, rounds: Int = 5) throws {
        let machine = try machine(program)
        try machine.run(steps / 10) // warm up the caches and the software TLB
        var best = Double.infinity
        for _ in 0..<rounds {
            let started = Date()
            try machine.run(steps)
            best = min(best, Date().timeIntervalSince(started))
        }
        let rate = String(format: "%7.1f", Double(steps) / best / 1e6)
        print("THROUGHPUT \(name.padding(toLength: 24, withPad: " ", startingAt: 0))\(rate) M steps/s  (\(steps) steps, best of \(rounds))")
    }

    /// add, store, load, branch: the mix the existing performance tests use.
    func testPrintArithmeticAndMemoryThroughput() throws {
        try report("add/store/load/branch", [0x3863_0001, 0x9060_1000, 0x8080_1000, 0x4BFF_FFF4])
    }

    /// Register-only work, so the result is dispatch and decode with no memory traffic.
    func testPrintRegisterOnlyThroughput() throws {
        try report("register only", [0x7C64_1A14, 0x7C85_2214, 0x7CA6_2A14, 0x4BFF_FFF4])
    }

    /// A branch-only loop: the floor set by fetch, translation and the per-slice device work.
    func testPrintBranchOnlyThroughput() throws {
        try report("branch only", [0x4800_0000])
    }

func testPrintCompiledArithmeticAndMemoryThroughput() throws {
        let machine = try machine([0x3863_0001, 0x9060_1000, 0x8080_1000, 0x4BFF_FFF4])
        guard machine.cpu.enableJIT() else { throw XCTSkip("JIT unavailable") }
        let steps = 20_000_000
        try machine.run(steps / 10)
        var best = Double.infinity
        for _ in 0..<5 {
            let started = ProcessInfo.processInfo.systemUptime
            try machine.run(steps)
            best = min(best, ProcessInfo.processInfo.systemUptime - started)
        }
        print("THROUGHPUT compiled add/store/load/branch \(Double(steps) / best / 1e6) M steps/s (best of 5)")
        XCTAssertEqual(machine.cpu.retired, 102_000_000)
        XCTAssertEqual(machine.cpu.elapsedCycles, 102_000_000)
        XCTAssertEqual(machine.cpu.gpr[3], 25_500_000)
        XCTAssertEqual(machine.cpu.gpr[4], machine.cpu.gpr[3])
    }

    

    func testPrintCompiledDependentRegisterThroughput() throws {
        // Fifteen dependent adds and a branch fill one compiled block.
        let machine = try machine([UInt32](repeating: 0x3863_0001, count: 15) + [0x4BFF_FFC4])
        guard machine.cpu.enableJIT() else { throw XCTSkip("JIT unavailable") }
        let steps = 20_000_000
        try machine.run(steps / 10)
        var samples: [Double] = []
        for _ in 0..<7 {
            let started = ProcessInfo.processInfo.systemUptime
            try machine.run(steps)
            samples.append(Double(steps) / (ProcessInfo.processInfo.systemUptime - started) / 1e6)
        }
        print("THROUGHPUT compiled dependent registers median \(samples.sorted()[3]) M steps/s; samples \(samples)")
        XCTAssertEqual(machine.cpu.retired, 142_000_000)
        XCTAssertEqual(machine.cpu.gpr[3], 133_125_000)
    }

    func testPrintCompiledSubtractThroughput() throws {
        // Fifteen dependent subf operations and a branch; each subtraction is 1 - r3.
        let machine = try machine([UInt32](repeating: 0x7C63_2050, count: 15) + [0x4BFF_FFC4])
        machine.cpu.gpr[4] = 1
        guard machine.cpu.enableJIT() else { throw XCTSkip("JIT unavailable") }
        let steps = 20_000_000
        try machine.run(steps / 10)
        var samples: [Double] = []
        for _ in 0..<7 {
            let started = ProcessInfo.processInfo.systemUptime
            try machine.run(steps)
            samples.append(Double(steps) / (ProcessInfo.processInfo.systemUptime - started) / 1e6)
        }
        print("THROUGHPUT compiled subtract median \(samples.sorted()[3]) M steps/s; samples \(samples)")
        XCTAssertEqual(machine.cpu.retired, 142_000_000)
        XCTAssertEqual(machine.cpu.gpr[3], 0)
    }

    func testPrintCompiledComplementedLogicThroughput() throws {
        for (name, xo): (String, UInt32) in [("nor", 124), ("eqv", 284), ("orc", 412), ("nand", 476)] {
            let instruction = UInt32(31 << 26 | 3 << 21 | 3 << 16 | 4 << 11) | xo << 1
            let machine = try machine([UInt32](repeating: instruction, count: 15) + [0x4BFF_FFC4])
            let initial: UInt32 = 0x1234_5678, operand: UInt32 = 0xA5A5_5A5A
            machine.cpu.gpr[3] = initial
            machine.cpu.gpr[4] = operand
            guard machine.cpu.enableJIT() else { throw XCTSkip("JIT unavailable") }
            let steps = 20_000_000
            try machine.run(steps / 10)
            var samples: [Double] = []
            for _ in 0..<7 {
                let started = ProcessInfo.processInfo.systemUptime
                try machine.run(steps)
                samples.append(Double(steps) / (ProcessInfo.processInfo.systemUptime - started) / 1e6)
            }
            print("THROUGHPUT compiled \(name) median \(samples.sorted()[3]) M steps/s; samples \(samples)")
            // An even number of operations: two applications give the final value.
            let expected: UInt32
            switch xo {
            case 124: expected = initial & ~operand
            case 284: expected = initial
            default: expected = initial | ~operand
            }
            XCTAssertEqual(machine.cpu.gpr[3], expected)
            XCTAssertEqual(machine.cpu.gpr[4], operand)
            XCTAssertEqual(machine.cpu.retired, 142_000_000)
        }
    }

    func testPrintCompiledCompareThroughput() throws {
        // Repeated cmpwi updates CR0, including its summary-overflow bit.
        let machine = try machine([UInt32](repeating: 0x2C03_0001, count: 15) + [0x4BFF_FFC4])
        machine.cpu.gpr[3] = 2
        machine.cpu.cr = 0xA596_3C78
        machine.cpu.xer = 0x8000_0000
        guard machine.cpu.enableJIT() else { throw XCTSkip("JIT unavailable") }
        let steps = 20_000_000
        try machine.run(steps / 10)
        var samples: [Double] = []
        for _ in 0..<7 {
            let started = ProcessInfo.processInfo.systemUptime
            try machine.run(steps)
            samples.append(Double(steps) / (ProcessInfo.processInfo.systemUptime - started) / 1e6)
        }
        print("THROUGHPUT compiled compare median \(samples.sorted()[3]) M steps/s; samples \(samples)")
        XCTAssertEqual(machine.cpu.cr, 0x5596_3C78)
        XCTAssertEqual(machine.cpu.xer, 0x8000_0000)
        XCTAssertEqual(machine.cpu.retired, 142_000_000)
    }

func testPrintCompiledCRMoveAndLogicThroughput() throws {
        let mcrf: UInt32 = 19 << 26 | 28 << 16
        let crxor: UInt32 = 19 << 26 | 31 << 11 | 193 << 1
        let cases: [(String, UInt32, UInt32)] = [("mcrf", mcrf, 0x9596_3C79), ("crxor", crxor, 0xA596_3C79)]
        for (name, instruction, expected) in cases {
            let machine = try machine([UInt32](repeating: instruction, count: 15) + [0x4BFF_FFC4])
            machine.cpu.cr = 0xA596_3C79
            machine.cpu.xer = 0xE000_007F
            guard machine.cpu.enableJIT() else { throw XCTSkip("JIT unavailable") }
            let steps = 20_000_000
            try machine.run(steps / 10)
            var samples: [Double] = []
            for _ in 0..<7 {
                let started = ProcessInfo.processInfo.systemUptime
                try machine.run(steps)
                samples.append(Double(steps) / (ProcessInfo.processInfo.systemUptime - started) / 1e6)
            }
            print("THROUGHPUT compiled \(name) median \(samples.sorted()[3]) M steps/s; samples \(samples)")
            XCTAssertEqual(machine.cpu.cr, expected)
            XCTAssertEqual(machine.cpu.xer, 0xE000_007F)
            XCTAssertEqual(machine.cpu.retired, 142_000_000)
        }
    }

    

    func testPrintCompiledRotateMaskThroughput() throws {
        for (name, op): (String, UInt32) in [("rlwinm", 21), ("rlwimi", 20), ("rlwnm", 23)] {
            // Rotate by eight and retain the middle sixteen bits.
            let instruction = op << 26 | 3 << 21 | 4 << 16 | 8 << 11 | 8 << 6 | 23 << 1
            let machine = try machine([UInt32](repeating: instruction, count: 15) + [0x4BFF_FFC4])
            machine.cpu.gpr[3] = 0x1234_5678
            machine.cpu.gpr[4] = 0xA5A5_5A5A
            machine.cpu.gpr[8] = 8
            guard machine.cpu.enableJIT() else { throw XCTSkip("JIT unavailable") }
            let steps = 20_000_000
            try machine.run(steps / 10)
            var samples: [Double] = []
            for _ in 0..<7 {
                let started = ProcessInfo.processInfo.systemUptime
                try machine.run(steps)
                samples.append(Double(steps) / (ProcessInfo.processInfo.systemUptime - started) / 1e6)
            }
            print("THROUGHPUT compiled \(name) median \(samples.sorted()[3]) M steps/s; samples \(samples)")
            XCTAssertEqual(machine.cpu.gpr[4], op == 20 ? 0xA556_785A : 0x0056_7800)
            XCTAssertEqual(machine.cpu.gpr[3], 0x1234_5678)
            XCTAssertEqual(machine.cpu.retired, 142_000_000)
        }
    }

func testPrintCompiledShortBlockThroughput() throws {
        for length in 1...4 {
            let branch = UInt32(0x4800_0000) | (UInt32(truncatingIfNeeded: -(length - 1) * 4) & 0x03FF_FFFC)
            let machine = try machine([UInt32](repeating: 0x3863_0001, count: length - 1) + [branch])
            guard machine.cpu.enableJIT() else { throw XCTSkip("JIT unavailable") }
            let steps = 24_000_000
            try machine.run(steps / 10)
            var samples: [Double] = []
            for _ in 0..<7 {
                let started = ProcessInfo.processInfo.systemUptime
                try machine.run(steps)
                samples.append(Double(steps) / (ProcessInfo.processInfo.systemUptime - started) / 1e6)
            }
            print("THROUGHPUT compiled \(length)-instruction blocks median \(samples.sorted()[3]) M steps/s; samples \(samples)")
            XCTAssertEqual(machine.cpu.retired, 170_400_000)
            XCTAssertEqual(machine.cpu.gpr[3], UInt32(170_400_000 / length * (length - 1)))
            XCTAssertEqual(machine.cpu.jitCounts.instructions, machine.cpu.retired)
        }
    }

    

    func testPrintCompiledByteReversedMemoryThroughput() throws {
        for (name, xo): (String, UInt32) in [("lhbrx", 790), ("stwbrx", 662), ("sthbrx", 918)] {
            let instruction = UInt32(31 << 26 | 3 << 21 | 4 << 11) | xo << 1
            let machine = try machine([UInt32](repeating: instruction, count: 15) + [0x4BFF_FFC4])
            machine.cpu.gpr[3] = 0xA1B2_C3D4
            machine.cpu.gpr[4] = 0x1000
            try machine.bus.write(0x1000, value: 0x89AB_CDEF)
            guard machine.cpu.enableJIT() else { throw XCTSkip("JIT unavailable") }
            let steps = 8_000_000
            try machine.run(steps / 10)
            var samples: [Double] = []
            for _ in 0..<7 {
                let started = ProcessInfo.processInfo.systemUptime
                try machine.run(steps)
                samples.append(Double(steps) / (ProcessInfo.processInfo.systemUptime - started) / 1e6)
            }
            print("THROUGHPUT compiled \(name) median \(samples.sorted()[3]) M steps/s; samples \(samples)")
            XCTAssertEqual(machine.cpu.gpr[3], xo == 790 ? 0xAB89 : 0xA1B2_C3D4)
            XCTAssertEqual(try machine.bus.read(0x1000), xo == 790 ? 0x89AB_CDEF : xo == 662 ? 0xD4C3_B2A1 : 0xD4C3_CDEF)
            XCTAssertEqual(machine.cpu.retired, 56_800_000)
            XCTAssertEqual(machine.cpu.elapsedCycles, machine.cpu.retired)
        }
    }

func testPrintCompiledRAMMemoryThroughput() throws {
        for translated in [false, true] {
            for (name, op, width): (String, UInt32, Int) in [
                ("lbz", 34, 1), ("lhz", 40, 2), ("lwz", 32, 4),
                ("stb", 38, 1), ("sth", 44, 2), ("stw", 36, 4)
            ] {
                let instruction = op << 26 | 3 << 21 | 4 << 16
                let machine = try machine([UInt32](repeating: instruction, count: 15) + [0x4BFF_FFC4])
                machine.cpu.gpr[3] = 0xA1B2_C3D4
                machine.cpu.gpr[4] = translated ? 0x1004_0000 : 0x40000
                if translated {
                    machine.cpu.dbat = [0x1000_001E, 0x0000_0002] + [UInt32](repeating: 0, count: 6)
                    machine.cpu.msr = PowerPC750.msrDR
                }
                try machine.bus.write(0x40000, value: 0x89AB_CDEF)
                guard machine.cpu.enableJIT() else { throw XCTSkip("JIT unavailable") }
                let steps = 8_000_000
                try machine.run(steps / 10)
                var samples: [Double] = []
                for _ in 0..<7 {
                    let started = ProcessInfo.processInfo.systemUptime
                    try machine.run(steps)
                    samples.append(Double(steps) / (ProcessInfo.processInfo.systemUptime - started) / 1e6)
                }
                print("THROUGHPUT compiled RAM \(name) \(translated ? "translated" : "real") median \(samples.sorted()[3]) M steps/s; samples \(samples)")
                let loading = op == 34 || op == 40 || op == 32
                let expected: UInt32 = width == 1 ? 0x89 : width == 2 ? 0x89AB : 0x89AB_CDEF
                XCTAssertEqual(machine.cpu.gpr[3], loading ? expected : 0xA1B2_C3D4)
                let stored: UInt32 = width == 1 ? 0xD4AB_CDEF : width == 2 ? 0xC3D4_CDEF : 0xA1B2_C3D4
                XCTAssertEqual(try machine.bus.read(0x40000), loading ? 0x89AB_CDEF : stored)
                XCTAssertEqual(machine.cpu.retired, 56_800_000)
                XCTAssertEqual(machine.cpu.elapsedCycles, machine.cpu.retired)
                XCTAssertEqual(machine.cpu.jitCounts.instructions, machine.cpu.retired)
            }
        }
    }

    

    /// Skipped guest time, which is what a rested guest costs the host.
    func testPrintIdleThroughput() throws {
        let machine = try machine([0x4800_0000])
        let frame = Int(machine.video.instructionsPerFrame)
        machine.idle(frame)
        var best = Double.infinity
        for _ in 0..<5 {
            let started = Date()
            for _ in 0..<60 { machine.idle(frame) }
            best = min(best, Date().timeIntervalSince(started))
        }
        let rate = String(format: "%7.1f", 1.0 / best)
        print("THROUGHPUT \("idle".padding(toLength: 24, withPad: " ", startingAt: 0))\(rate) guest seconds of skipped time per host second")
    }
}
