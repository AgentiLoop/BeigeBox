import Foundation

/// A stretch of guest code the host can run in one go: a loop of some system's drawing
/// code, say, done as a few host operations instead of instruction by instruction.
///
/// A routine is a plug-in. It is one value in `GuestRoutines.catalogue` and nothing else in
/// the emulator knows about it, so supporting another version of a system, or another
/// system, is adding a value (Docs/GuestRoutines.md walks through it).
///
/// Routines cannot conflict with systems they were not written for, present or future:
/// a routine is recognised by its exact instruction words, all of them, read from guest
/// memory each time it is about to run — never by an address, a system version or a name.
/// Code that differs in a single bit is not that routine and is interpreted (or compiled)
/// like any other code.
///
/// What `run` must guarantee is that nothing the guest could observe differs from the
/// interpreter having executed the same instructions: registers, memory, device state,
/// guest time and the instruction counts. `GuestRoutineTests` holds every routine in the
/// catalogue to that, against the interpreter, with the machines its `fixtures` supply.
public struct GuestRoutine: Sendable {
    /// A short name for switches and logs, unique in the catalogue.
    public let name: String
    /// Where the code was found (system, version, component). Documentation only.
    public let origin: String
    /// The instructions, at consecutive addresses within one page; entered at the first.
    public let words: [UInt32]
    /// Called with the pc at `words[0]` and the words verified. Runs whole passes of the
    /// routine worth at most `budget` instructions and returns how many it completed, with
    /// the processor, memory, devices and guest time left exactly as the interpreter would
    /// have left them after that many. Returns 0, having changed nothing, when it cannot.
    public let run: @Sendable (Machine, Int) -> Int
    /// For the tests: prepare `machine` (a zeroed ROM, 1 MiB of RAM, the video card mapped
    /// at 0x81000000 with a 32-bit picture) in the state numbered `index`, with the
    /// routine's words in memory and the pc at them. Return false past the last state.
    public let fixture: @Sendable (Machine, Int) throws -> Bool

    public init(name: String, origin: String, words: [UInt32],
                run: @escaping @Sendable (Machine, Int) -> Int, fixture: @escaping @Sendable (Machine, Int) throws -> Bool) {
        self.name = name
        self.origin = origin
        self.words = words
        self.run = run
        self.fixture = fixture
    }
}

/// The routines a machine uses, and the catalogue of all there are.
public final class GuestRoutines {
    /// Every routine the emulator knows. Add new ones here.
    public static let catalogue: [GuestRoutine] = [
        QuickDrawAcceleration.routine,
        QuickDrawPatternRow.routine,
    ]

    public private(set) var enabled: [GuestRoutine] = []
    /// How often each enabled routine has run, by name.
    public private(set) var runs: [String: UInt64] = [:]
    /// One bit for the first word of each enabled routine: an instruction whose bit is
    /// clear starts none of them, which is all the instruction loop asks of almost every
    /// instruction it meets.
    private(set) var filter: UInt64 = 0

    @inline(__always) static func bit(_ word: UInt32) -> UInt64 {
        1 << UInt64((word &* 0x9E37_79B1) >> 26)
    }

    /// Use the routines named, of those in the catalogue. Unknown names are an error.
    public func enable(_ names: [String]) throws {
        for name in names where !enabled.contains(where: { $0.name == name }) {
            guard let routine = Self.catalogue.first(where: { $0.name == name }) else {
                throw EmulationError.configuration("No host routine named \(name); there are: "
                    + Self.catalogue.map(\.name).joined(separator: ", "))
            }
            precondition(!routine.words.isEmpty && routine.words.count <= 64)
            enabled.append(routine)
            filter |= Self.bit(routine.words[0])
        }
    }

    public func disable(_ name: String) {
        enabled.removeAll { $0.name == name }
        filter = enabled.reduce(0) { $0 | Self.bit($1.words[0]) }
    }

    public func isEnabled(_ name: String) -> Bool { enabled.contains { $0.name == name } }

    @inline(__always) func mayStart(with word: UInt32) -> Bool { filter & Self.bit(word) != 0 }

    /// Run the enabled routine whose words are at `host` (the host memory of the page the
    /// pc is in, at the pc), if there is one. The result is the instructions completed.
    func run(_ machine: Machine, host: UnsafeMutablePointer<UInt8>, budget: Int) -> Int {
        let room = (0x1000 - Int(machine.cpu.pc & 0xFFF)) / 4
        for routine in enabled where routine.words.count <= room {
            var index = 0
            while index < routine.words.count,
                  UInt32(bigEndian: UnsafeRawPointer(host + index * 4).loadUnaligned(as: UInt32.self)) == routine.words[index] {
                index += 1
            }
            guard index == routine.words.count else { continue }
            let count = routine.run(machine, budget)
            if count > 0 { runs[routine.name, default: 0] &+= 1 }
            return count
        }
        return 0
    }
}

extension PowerPC750 {
    /// Whether the next `instructions` instructions would run without an interrupt being
    /// taken among them, as far as the processor can tell: none is waiting, and the
    /// decrementer is not about to run out. A routine asks before it does anything.
    func runsUninterrupted(for instructions: Int) -> Bool {
        !externalInterrupt && !decrementerPending && decrementer > UInt32(instructions) && msr & Self.msrLE == 0
    }
}

/// Mac OS 8.5 QuickDraw: one row of a pattern into a 32-bit pixel map. Each pass copies a
/// word from the pattern's row (r8, wrapping from r10 back to r31) to the destination (r9,
/// advanced before the store) and counts r7 down as a 16-bit value. It is the loop that
/// paints the desktop pattern: 4.1 of the 9 million picture writes of a boot at 1920 x 1080
/// in millions of colours came from its store.
///
///     lwz   r5,0(r8)        addi  r8,r8,4       stwu  r5,4(r9)      cmplw r8,r10
///     blt   +8              mr    r8,r31        cmpwi r7,0          addi  r5,r7,-1
///     extsh r7,r5           bge   -36
enum QuickDrawPatternRow {
    static let words: [UInt32] = [
        0x80A8_0000, 0x3908_0004, 0x94A9_0004, 0x7C08_5040, 0x4180_0008,
        0x7FE8_FB78, 0x2C07_0000, 0x38A7_FFFF, 0x7CA7_0734, 0x4080_FFDC
    ]

    static let routine = GuestRoutine(
        name: "quickdraw-pattern-row-32",
        origin: "Mac OS 8.5, QuickDraw (system heap; seen at 0x0C040444 on a Beige G3 with the v3 ROM)",
        words: words, run: run, fixture: fixture)

    static func run(_ machine: Machine, _ budget: Int) -> Int {
        let cpu = machine.cpu, bus = machine.bus
        // `softwareDrawing` makes loads patch memory (PowerPC750.load): left to the interpreter.
        guard budget >= words.count, cpu.runsUninterrupted(for: budget), !cpu.softwareDrawing else { return 0 }
        let top = cpu.pc
        let summary = cpu.xer >> 31
        var used = 0 // instructions completed
        var left = false
        while !left && budget - used >= words.count {
            let from = cpu.gpr[8], to = cpu.gpr[9] &+ 4
            guard from & 3 == 0, to & 3 == 0 else { break }
            // The load must be from plain memory and the store to RAM or to the card's
            // picture: neither can fault once translated, read a clock or stop the
            // emulator, so a pass is either done whole or not begun. The translations are
            // the ones the two instructions would have made, in their order; one that
            // faults leaves the pass to the interpreter, which takes the exception.
            guard let source = try? cpu.translate(from, kind: .read), let pointer = bus.memoryPointer(source, 4),
                  let target = try? cpu.translate(to, kind: .write) else { break }
            if Int(target) + 4 > bus.ramSize {
                guard machine.video.writesPictureOnly(target, 4),
                      machine.pciMemory.pictureClaimedLast || machine.pciMemory.claims(target, for: machine.video) else { break }
            }
            let value = MemoryBus.load(pointer, 4)
            guard (try? bus.write(target, width: 4, value: value)) != nil else { break }
            var count = 5
            var pattern = from &+ 4
            if pattern >= cpu.gpr[10] { pattern = cpu.gpr[31]; count += 1 } // blt not taken: mr r8,r31
            let counter = cpu.gpr[7]
            let field: UInt32 = (counter == 0 ? 2 : Int32(bitPattern: counter) < 0 ? 8 : 4) | summary
            cpu.cr = cpu.cr & 0x0FFF_FFFF | field << 28
            cpu.gpr[5] = counter &- 1
            cpu.gpr[7] = UInt32(bitPattern: Int32(Int16(truncatingIfNeeded: counter &- 1)))
            cpu.gpr[8] = pattern
            cpu.gpr[9] = to
            used += count + 4
            left = field & 8 != 0 // bge not taken: the row is done
        }
        guard used > 0 else { return 0 }
        cpu.pc = left ? top &+ UInt32(words.count * 4) : top
        cpu.skipTime(used)
        cpu.countCompiled(used, attempted: used)
        cpu.lastInstruction = words[words.count - 1]
        return used
    }

    /// Rows into RAM and into the card's picture, with and without the pattern wrapping,
    /// through translation and without, ending inside the budget and not.
    static func fixture(_ machine: Machine, _ index: Int) throws -> Bool {
        guard index < 12 else { return false }
        let cpu = machine.cpu
        let code: UInt32 = index % 3 == 2 ? 0x2FD8 : 0x2000 // 0x2FD8: the routine ends with its page
        for (k, word) in words.enumerated() { try machine.bus.write(code + UInt32(k * 4), value: word) }
        try machine.bus.write(code + UInt32(words.count * 4), value: 0x4800_0000) // b . after the row
        for k in 0..<64 { try machine.bus.write(0x8000 + UInt32(k * 4), value: 0x0101_0101 &* UInt32(k + 1)) }
        let translated = index % 2 == 1
        if translated {
            cpu.ibat = [0x0000_1FFE, 0x0000_0002] + [UInt32](repeating: 0, count: 6)
            cpu.dbat = [0x0000_1FFE, 0x0000_0002, 0x8100_1FFE, 0x8100_0002] + [UInt32](repeating: 0, count: 4)
        }
        cpu.msr = PowerPC750.msrEE | (translated ? PowerPC750.msrIR | PowerPC750.msrDR : 0)
        cpu.pc = code
        let pattern: UInt32 = 0x8000 + UInt32(index % 4) * 4
        cpu.gpr[31] = 0x8000
        cpu.gpr[8] = pattern
        cpu.gpr[10] = 0x8000 + UInt32([8, 16, 4, 64][index % 4]) * 4            // the pattern's end
        cpu.gpr[9] = (index >= 6 ? 0x8100_0480 : 0x0004_0000) + UInt32(index) * 0x40 - 4 // picture or RAM
        cpu.gpr[7] = [0, 1, 5, 37, 100, 0xFFFF, 0x1_0003, 2, 63, 9, 0x8000, 7][index]   // passes less one, as 16 bits
        cpu.gpr[5] = 0xDEAD_BEEF
        cpu.cr = 0x1234_5678
        cpu.xer = index % 5 == 0 ? 0x8000_0000 : 0
        cpu.decrementer = index == 9 ? 30 : 0x0010_0000 // 9: an interrupt arrives in the middle
        return true
    }
}
