import XCTest
@testable import BeigeBoxCore

final class QuickDrawAccelerationTests: XCTestCase {
    private func machine() throws -> Machine {
        let m = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 0x20000)
        try m.video.write(offset: 0x10, width: 4, value: UInt32(0x81000000).byteSwapped)
        try m.video.write(offset: 4, width: 2, value: 0x0200)
        for (i, word) in QuickDrawAcceleration.instructions.enumerated() { try m.bus.write(UInt32(i * 4), value: word) }
        m.cpu.pc = 0
        m.cpu.msr = PowerPC750.msrFP | PowerPC750.msrDR
        m.cpu.dbat[0] = 0x810001FE
        m.cpu.dbat[1] = 0x81000002
        m.cpu.gpr[12] = 0x81800100
        m.cpu.gpr[10] = 48
        m.cpu.fpr[0] = 0x0123456789ABCDEF
        m.cpu.ctr = 2
        return m
    }

    func testSpanMatchesInterpreterIncludingRegistersAndTime() throws {
        let fast = try machine(), slow = try machine()
        for _ in 0..<2 {
            XCTAssertEqual(QuickDrawAcceleration.run(cpu: fast.cpu, video: fast.video, budget: 18), 18)
            for _ in 0..<18 { try slow.cpu.step() }
            XCTAssertEqual(fast.cpu.pc, slow.cpu.pc)
            XCTAssertEqual(fast.cpu.ctr, slow.cpu.ctr)
            XCTAssertEqual(fast.cpu.cr, slow.cpu.cr)
            XCTAssertEqual(fast.cpu.xer, slow.cpu.xer)
            XCTAssertEqual(fast.cpu.timeBase, slow.cpu.timeBase)
            XCTAssertEqual(fast.cpu.decrementer, slow.cpu.decrementer)
            XCTAssertEqual(fast.cpu.elapsedCycles, slow.cpu.elapsedCycles)
            XCTAssertEqual(fast.cpu.attemptedSteps, slow.cpu.attemptedSteps)
            XCTAssertEqual(fast.cpu.retired, slow.cpu.retired)
            XCTAssertEqual(fast.cpu.lastInstruction, slow.cpu.lastInstruction)
            for r in 0..<32 { XCTAssertEqual(fast.cpu.gpr[r], slow.cpu.gpr[r]) }
            XCTAssertEqual(Array(UnsafeBufferPointer(start: fast.video.vram, count: 1024)),
                           Array(UnsafeBufferPointer(start: slow.video.vram, count: 1024)))
            XCTAssertEqual(fast.video.drawCount, slow.video.drawCount)
            XCTAssertEqual(fast.bus.writeGeneration, slow.bus.writeGeneration)
            XCTAssertEqual(fast.bus.writtenPages, slow.bus.writtenPages)
        }
        XCTAssertEqual(fast.video.rectangleCount, 0)
    }

    func testRejectionDoesNotDrawOrAdvanceCPU() throws {
        let m = try machine()
        for address: UInt32 in [0x81800F40, 0x817FF780, 0x81800101, 0xFFFF_FF80, 0x1000] {
            m.cpu.gpr[12] = address
            XCTAssertEqual(QuickDrawAcceleration.run(cpu: m.cpu, video: m.video, budget: 18), 0)
            XCTAssertEqual(m.cpu.pc, 0)
            XCTAssertEqual(m.cpu.retired, 0)
            XCTAssertEqual(m.video.drawCount, 0)
        }
        m.cpu.gpr[12] = 0x81800100
        XCTAssertEqual(QuickDrawAcceleration.run(cpu: m.cpu, video: m.video, budget: 17), 0)
        m.cpu.externalInterrupt = true
        XCTAssertEqual(QuickDrawAcceleration.run(cpu: m.cpu, video: m.video, budget: 18), 0)
        m.cpu.externalInterrupt = false
        m.cpu.decrementer = 2
        XCTAssertEqual(QuickDrawAcceleration.run(cpu: m.cpu, video: m.video, budget: 18), 0)
        m.cpu.decrementer = .max
        try m.bus.write(4, value: 0x60000000)
        XCTAssertEqual(QuickDrawAcceleration.run(cpu: m.cpu, video: m.video, budget: 18), 0)
    }

    func testMachineDispatchAcrossDepthsAndApertures() throws {
        for depth: UInt32 in [2, 3, 4, 6] {
            for aperture: UInt32 in [0x81000000, 0x81800000] {
                let fast = try machine(), slow = try machine()
                for m in [fast, slow] {
                    m.video.registers[0x1C / 4] = depth << 8
                    m.video.mach64Enabled = false
                    m.video.requireSoftwareDrawing = true
                    m.cpu.msr = PowerPC750.msrFP // untranslated data must work too
                    m.cpu.gpr[12] = aperture + 0x100
                    m.cpu.ctr = 3
                }
                fast.standardDrawing = true
                try fast.run(54)
                try slow.run(54)
                XCTAssertEqual(fast.acceleratedSpans, 3)
                XCTAssertEqual(fast.cpu.pc, slow.cpu.pc)
                XCTAssertEqual(fast.cpu.timeBase, slow.cpu.timeBase)
                XCTAssertEqual(fast.cpu.elapsedCycles, slow.cpu.elapsedCycles)
                XCTAssertEqual(fast.bus.writeGeneration, slow.bus.writeGeneration)
                XCTAssertEqual(fast.bus.writtenPages, slow.bus.writtenPages)
                XCTAssertEqual(Array(UnsafeBufferPointer(start: fast.video.vram, count: 1024)),
                               Array(UnsafeBufferPointer(start: slow.video.vram, count: 1024)))
                XCTAssertEqual(fast.video.rectangleCount, 0)
            }
        }
    }

    func testTracingAndRegisterOverlaysUseInterpreter() throws {
        let m = try machine()
        m.standardDrawing = true
        var writes = 0
        m.bus.accessHook = { _, _, write, _ in if write { writes += 1 } }
        try m.run(18)
        XCTAssertEqual(m.acceleratedSpans, 0)
        XCTAssertEqual(writes, 32)
        m.bus.accessHook = nil
        try m.video.write(offset: 0x18, width: 4, value: UInt32(0x81800000).byteSwapped)
        XCTAssertEqual(QuickDrawAcceleration.run(cpu: m.cpu, video: m.video, budget: 18), 0)
        try m.video.write(offset: 0x18, width: 4, value: 0)
        try m.video.write(offset: 0x30, width: 4, value: UInt32(0x81800001).byteSwapped)
        XCTAssertEqual(QuickDrawAcceleration.run(cpu: m.cpu, video: m.video, budget: 18), 0)
    }

    func testCachedPrefilterObservesInstructionWrites() throws {
        let fast = try machine(), slow = try machine()
        fast.standardDrawing = true
        for m in [fast, slow] {
            try m.bus.write(0, value: 0x60000000)
            XCTAssertEqual(try m.cpu.fetchInstruction(), 0x60000000)
            try m.run(1)
            XCTAssertEqual(m.cpu.pc, 4)
            m.cpu.pc = 0
            try m.bus.write(0, value: QuickDrawAcceleration.instructions[0])
        }
        try fast.run(18)
        try slow.run(18)
        XCTAssertEqual(fast.acceleratedSpans, 1)
        XCTAssertEqual(fast.cpu.pc, slow.cpu.pc)
        XCTAssertEqual(fast.cpu.elapsedCycles, slow.cpu.elapsedCycles)
        XCTAssertEqual(fast.cpu.timeBase, slow.cpu.timeBase)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: fast.video.vram, count: 1024)),
                       Array(UnsafeBufferPointer(start: slow.video.vram, count: 1024)))
    }

    func testPrefilterUsesRemappedInstructionPage() throws {
        let m = try machine()
        m.standardDrawing = true
        try m.bus.write(0x10000, value: 0x60000000)
        m.cpu.msr |= PowerPC750.msrIR
        m.cpu.ibat[0] = 0x40000002
        m.cpu.ibat[1] = 0x00000002
        m.cpu.pc = 0x40010000
        XCTAssertEqual(try m.cpu.fetchInstruction(), 0x60000000)
        m.cpu.ibat[1] = 0x00000002 // invalidates the cached fetch page
        m.cpu.pc = 0x40000000
        try m.run(18)
        XCTAssertEqual(m.acceleratedSpans, 1)
        XCTAssertEqual(m.cpu.pc, 0x40000000)
        XCTAssertEqual(m.cpu.retired, 18)
    }

    func testUnknownAcceleratorCannotSilentlyDropCommands() throws {
        let m = try machine()
        m.video.mach64Enabled = false
        m.video.requireSoftwareDrawing = true
        try m.video.write(offset: 0x18, width: 4, value: UInt32(0x80800000).byteSwapped)
        for base: UInt32 in [0x817FFC00, 0x81FFFC00, 0x80800400] {
            XCTAssertThrowsError(try m.video.memoryWrite(base + 0x118, width: 4, value: 0x00010001))
            XCTAssertThrowsError(try m.video.memoryWrite(base + 0x2EC, width: 4, value: 0x00010001))
        }
        XCTAssertEqual(m.video.rectangleCount, 0)
    }
}
