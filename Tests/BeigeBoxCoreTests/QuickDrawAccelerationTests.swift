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
}
