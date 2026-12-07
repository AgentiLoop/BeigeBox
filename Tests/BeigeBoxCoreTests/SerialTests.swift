import XCTest
@testable import BeigeBoxCore

/// The serial cell beyond the 85C30 registers: LocalTalk (LTPC) registers and receive DMA.
/// Both were first needed by a freshly installed Mac OS 8.5 starting its serial and
/// AppleTalk drivers (2026-12-06).
final class SerialTests: XCTestCase {
    /// CHRP I/O Device Reference 9.8.2–9.8.4: Start A/B hold bit 0; Detect AB (bit 1 = A,
    /// bit 0 = B) stays set while the armed LTPC has seen the line go idle.
    func testLocalTalkStartAndDetectRegisters() throws {
        let chip = Heathrow()
        XCTAssertEqual(try chip.memoryRead(0x130B0, width: 1), 0)
        try chip.memoryWrite(0x130A0, width: 1, value: 0xFF) // Start B: reserved bits read zero
        XCTAssertEqual(try chip.memoryRead(0x130A0, width: 1), 1)
        XCTAssertEqual(try chip.memoryRead(0x130B0, width: 1), 1)
        try chip.memoryWrite(0x13090, width: 1, value: 1)    // Start A
        XCTAssertEqual(try chip.memoryRead(0x130B0, width: 1), 3)
        try chip.memoryWrite(0x130B0, width: 1, value: 0)    // Detect AB is read-only
        try chip.memoryWrite(0x130A0, width: 1, value: 0)
        XCTAssertEqual(try chip.memoryRead(0x130B0, width: 1), 2)
        chip.reset()
        XCTAssertEqual(try chip.memoryRead(0x13090, width: 1), 0)
    }

    /// A receive channel with nothing arriving must wait. Completing the INPUT with invented
    /// zero bytes interrupted the serial driver without end, and guest time stopped at the
    /// startup screen. The ROM here is test scaffolding (every word is "branch to self").
    func testSerialReceiveDMAWaitsAndFlushReportsNothingReceived() throws {
        let rom = (0..<(MemoryBus.romSize / 4)).flatMap { _ in [UInt8]([0x48, 0, 0, 0]) }
        let machine = try Machine(rom: rom, ramSize: 1 << 20)
        let channel = machine.heathrow.dbdma[5], bus = machine.bus
        try bus.write(0x1000, value: (UInt32(3) << 28 | 3 << 20 | 16).byteSwapped) // INPUT_LAST, 16 bytes, always interrupt
        try bus.write(0x1004, value: UInt32(0x2000).byteSwapped)
        for k in 0..<4 { try bus.write(0x2000 + UInt32(k * 4), value: 0xA5A5_A5A5) }
        channel.commandPointer = 0x1000
        channel.writeControl(0x8000_8000) // RUN
        try machine.run(10_000)
        XCTAssertEqual(channel.status & 0x8400, 0x8400, "the INPUT must still be executing")
        XCTAssertEqual(channel.commandPointer, 0x1000)
        XCTAssertEqual(machine.heathrow.interruptEvents[0] & (1 << 5), 0)
        XCTAssertEqual(try bus.read(0x2000), 0xA5A5_A5A5)
        XCTAssertEqual(try bus.read(0x100C), 0)

        channel.writeControl(0x2000_2000) // FLUSH
        try machine.run(64)
        XCTAssertEqual(channel.status & 0x2000, 0)
        XCTAssertEqual(try bus.read(0x100C).byteSwapped, 0xA400_0010) // xferStatus RUN|FLUSH|ACTIVE, resCount 16
        XCTAssertEqual(try bus.read(0x2000), 0xA5A5_A5A5)

        let idle = DBDMAChannel()
        idle.writeControl(0x2000_2000) // FLUSH with no command executing completes at once
        XCTAssertEqual(idle.status & 0x2000, 0)
    }
}
