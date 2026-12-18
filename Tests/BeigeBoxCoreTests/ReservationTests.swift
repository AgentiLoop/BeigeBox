import XCTest
@testable import BeigeBoxCore

final class ReservationTests: XCTestCase {
    private func cpu() throws -> PowerPC750 {
        let bus = try MemoryBus(ramSize: 0x4000, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let cpu = PowerPC750(bus: bus)
        cpu.msr = 0
        cpu.pc = 0
        cpu.gpr[3] = 0x1000
        cpu.gpr[4] = 0x2000
        cpu.gpr[7] = 0x2000
        cpu.gpr[8] = 0
        try bus.write(0x1000, value: 0x12345678)
        return cpu
    }

    private let lwarx: UInt32 = 31 << 26 | 9 << 21 | 3 << 11 | 20 << 1
    private let stwcx: UInt32 = 31 << 26 | 4 << 21 | 3 << 11 | 150 << 1 | 1

    func testTigerQueuePushSurvivesUnrelatedStore() throws {
        let cpu = try cpu()
        let before = cpu.bus.writeGeneration
        try cpu.execute(lwarx)
        try cpu.execute(31 << 26 | 9 << 21 | 8 << 16 | 7 << 11 | 151 << 1)
        try cpu.execute(31 << 26 | 854 << 1)
        try cpu.execute(stwcx)
        XCTAssertEqual(cpu.cr >> 28, 2)
        XCTAssertEqual(try cpu.bus.read(0x1000), 0x2000)
        XCTAssertEqual(try cpu.bus.read(0x2000), 0x12345678)
        XCTAssertEqual(cpu.bus.writeGeneration, before + 2)
        XCTAssertNil(cpu.reservation)
    }

    func testStoresInvalidateOnlyOverlappingBlocks() throws {
        for (address, width, succeeds) in [(UInt32(0x0FFC), 4, true), (0x0FFF, 2, false),
                                          (0x1000, 4, false), (0x101F, 1, false),
                                          (0x1020, 4, true), (0x2000, 4, true)] {
            let cpu = try cpu()
            try cpu.execute(lwarx)
            try cpu.bus.write(address, width: width, value: 0)
            try cpu.execute(stwcx)
            XCTAssertEqual(cpu.cr >> 28, succeeds ? 2 : 0, "address \(address)")
        }
    }

    func testDMAInvalidatesOverlappingRangesIncludingSameValue() throws {
        for (address, count, succeeds) in [(UInt32(0x0FF0), 16, true), (0x0FF0, 17, false),
                                          (0x1000, 4, false), (0x101F, 2, false),
                                          (0x1020, 32, true), (0x1000, 0, true)] {
            let cpu = try cpu()
            try cpu.execute(lwarx)
            let bytes = cpu.bus.readDMA(address, count: count)
            cpu.bus.writeDMA(address, bytes: bytes[...])
            try cpu.execute(stwcx)
            XCTAssertEqual(cpu.cr >> 28, succeeds ? 2 : 0, "address \(address), count \(count)")
        }
    }

    func testConditionalStoreConsumesReservation() throws {
        let cpu = try cpu()
        try cpu.execute(lwarx)
        try cpu.execute(stwcx)
        XCTAssertEqual(cpu.cr >> 28, 2)
        try cpu.execute(stwcx)
        XCTAssertEqual(cpu.cr >> 28, 0)
    }

    func testResetExceptionAndReturnClearReservation() throws {
        for operation in 0..<3 {
            let cpu = try cpu()
            try cpu.execute(lwarx)
            switch operation {
            case 0: cpu.reset(); cpu.gpr[3] = 0x1000
            case 1: cpu.deliver(0x500, srr1Bits: 0, returnPC: 0)
            default: cpu.srr1 = 0; try cpu.execute(19 << 26 | 50 << 1)
            }
            try cpu.execute(stwcx)
            XCTAssertEqual(cpu.cr >> 28, 0)
            XCTAssertNil(cpu.reservation)
        }
    }

    /// Two processors on one bus: one's exception or stwcx. elsewhere must not drop the
    /// other's reservation in a way that lets a store to its block go unnoticed.
    func testOtherProcessorsExceptionDoesNotHideAStoreToTheBlock() throws {
        for drop in 0..<2 {
            let first = try cpu()
            let second = PowerPC750(bus: first.bus)
            second.processorIndex = 1
            second.msr = 0; second.pc = 0
            second.gpr[3] = 0x1000; second.gpr[4] = 0x2000
            try second.execute(lwarx)
            if drop == 0 { first.deliver(0x500, srr1Bits: 0, returnPC: 0) }
            else { first.gpr[3] = 0x1800; try first.execute(lwarx); try first.execute(stwcx) }
            try first.bus.write(0x1000, value: 0xCAFE_F00D) // the first processor takes the lock word
            try second.execute(stwcx)
            XCTAssertEqual(second.cr >> 28, 0, "drop \(drop): the second processor's stwcx. must fail")
            XCTAssertEqual(try first.bus.read(0x1000), 0xCAFE_F00D)
        }
    }

    func testEachProcessorKeepsItsOwnReservation() throws {
        let first = try cpu()
        let second = PowerPC750(bus: first.bus)
        second.processorIndex = 1
        second.msr = 0; second.pc = 0
        second.gpr[3] = 0x1800; second.gpr[4] = 0x2000
        try first.execute(lwarx)
        try second.execute(lwarx)
        try second.execute(stwcx)
        XCTAssertEqual(second.cr >> 28, 2)
        try first.execute(stwcx)
        XCTAssertEqual(first.cr >> 28, 2, "a store to another block keeps the first processor's reservation")
    }
}
