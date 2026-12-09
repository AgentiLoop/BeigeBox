import XCTest
@testable import BeigeBoxCore

final class SoftwareDrawingPatchTests: XCTestCase {
    func testUnknownINITIsUnchanged() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        for (i, byte) in SoftwareDrawingPatch.prefix.enumerated() { bus.ramPointer[128 + i] = byte }
        let before = Array(UnsafeBufferPointer(start: bus.ramPointer, count: bus.ramSize))
        XCTAssertEqual(SoftwareDrawingPatch.patch(ram: bus.ramPointer, size: bus.ramSize), 0)
        XCTAssertEqual(Array(UnsafeBufferPointer(start: bus.ramPointer, count: bus.ramSize)), before)
    }

    func testTruncatedINITIsUnchanged() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        for (i, byte) in SoftwareDrawingPatch.prefix.enumerated() { bus.ramPointer[4000 + i] = byte }
        XCTAssertEqual(SoftwareDrawingPatch.patch(ram: bus.ramPointer, size: bus.ramSize), 0)
        XCTAssertEqual(bus.ramPointer[4000], 0x60)
    }

    func testOrdinaryLoadsRemainUnchanged() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let cpu = PowerPC750(bus: bus)
        cpu.softwareDrawing = true
        try bus.write(128, value: 0x600A0000)
        XCTAssertEqual(try cpu.load(128, 4), 0x600A0000)
        XCTAssertEqual(try cpu.load(128, 2), 0x600A)
        XCTAssertEqual(cpu.softwareDrawingPatches, 0)
        try bus.write(4092, value: 0x600A0000)
        XCTAssertEqual(try cpu.load(4092, 4), 0x600A0000)
    }
}
