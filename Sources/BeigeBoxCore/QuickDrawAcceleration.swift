import Foundation

/// Host execution of a verified QuickDraw solid-span loop, after guest clipping.
/// All other drawing remains in the guest. This does not issue Mach64 commands.
public enum QuickDrawAcceleration {
    // Observed in the native Mac OS 8.5 QuickDraw fill routine: 16 stfd stores,
    // an integer count update, and bdnz. No guessed entry address or GrafPort layout.
    static let instructions: [UInt32] = [
        0xDC0C0080, 0x394AFFF8, 0xD80C0008, 0xD80C0010,
        0xD80C0018, 0xD80C0020, 0xD80C0028, 0xD80C0030,
        0xD80C0038, 0xD80C0040, 0xD80C0048, 0xD80C0050,
        0xD80C0058, 0xD80C0060, 0xD80C0068, 0xD80C0070,
        0xD80C0078, 0x4200FFBC
    ]

    static let routine = GuestRoutine(
        name: "quickdraw-solid-span",
        origin: "Mac OS 8.5, QuickDraw's software fill (used when the ATI accelerator extension is bypassed)",
        words: instructions,
        run: { machine, budget in run(cpu: machine.cpu, video: machine.video, budget: budget) },
        fixture: { machine, index in
            guard index < 3 else { return false }
            for (k, word) in instructions.enumerated() { try machine.bus.write(UInt32(k * 4), value: word) }
            machine.cpu.pc = 0
            machine.cpu.msr = PowerPC750.msrFP | PowerPC750.msrDR
            machine.cpu.dbat[0] = 0x8100_01FE
            machine.cpu.dbat[1] = 0x8100_0002
            machine.cpu.gpr[12] = 0x8180_0100 + UInt32(index) * 0x400
            machine.cpu.gpr[10] = 48
            machine.cpu.fpr[0] = 0x0123_4567_89AB_CDEF
            machine.cpu.ctr = [2, 1, 5][index]
            return true
        })

    /// Executes one 128-byte span only when every access is a mapped framebuffer
    /// write and no CPU interrupt can intervene. Rejection leaves execution to step().
    static func run(cpu: PowerPC750, video: ATIRage, budget: Int) -> Int {
        let count = instructions.count
        guard budget >= count, cpu.ctr > 0,
              cpu.msr & (PowerPC750.msrFP | PowerPC750.msrLE) == PowerPC750.msrFP,
              !cpu.externalInterrupt, !cpu.decrementerPending,
              cpu.decrementer > UInt32(count), cpu.pc & 3 == 0,
              cpu.gpr[12] <= UInt32.max - 255, cpu.bus.accessHook == nil else { return 0 }
        for (i, word) in instructions.enumerated() {
            let address = cpu.pc &+ UInt32(i * 4)
            guard let physical = cpu.msr & PowerPC750.msrIR == 0 ? address : try? cpu.walk(address, kind: .fetch, update: false),
                  let pointer = cpu.bus.memoryPointer(physical, 4),
                  UInt32(bigEndian: UnsafeRawPointer(pointer).load(as: UInt32.self)) == word else { return 0 }
        }
        let start = cpu.gpr[12] + 128
        guard start & 7 == 0, start & 0xFFF <= 0xF80,
              let physical = cpu.msr & PowerPC750.msrDR == 0 ? start : try? cpu.walk(start, kind: .write, update: false),
              video.command & 2 != 0, video.memoryBase != 0,
              !video.decodesRegisterAperture(physical),
              !(video.romDecodes && physical & ~(ATIRage.romSize - 1) == video.romBase & ~1),
              physical & 0xFF00_0000 == video.memoryBase,
              physical & 0x007F_FFFF <= 0x007F_F780 else { return 0 }
        // Complete architectural translations only after all guards have passed.
        guard (try? cpu.translate(start, kind: .write)) == physical else { return 0 }
        for i in 0..<count {
            guard (try? cpu.fetch(cpu.pc &+ UInt32(i * 4))) == instructions[i] else { return 0 }
        }
        let value = cpu.fpr[0]
        do {
            for i in 0..<16 {
                try cpu.bus.write(physical + UInt32(i * 8), width: 4, value: UInt32(value >> 32))
                try cpu.bus.write(physical + UInt32(i * 8 + 4), width: 4, value: UInt32(truncatingIfNeeded: value))
            }
        } catch { return 0 }
        cpu.gpr[12] = start
        cpu.gpr[10] &-= 8
        cpu.ctr &-= 1
        if cpu.ctr == 0 { cpu.pc &+= UInt32(count * 4) }
        cpu.completeQuickDrawInstructions(count, last: instructions[count - 1])
        return count
    }
}
