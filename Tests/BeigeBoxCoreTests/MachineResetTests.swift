import XCTest
import BeigeBoxCore

/// Restart: Mac OS asks CUDA to reset the system (packet 01 11). Ignoring that request left
/// the guest running on into unmapped hardware, which stopped the emulator (2026-12-06).
/// The ROM here is test scaffolding (every word is "branch to self"), not a Mac ROM.
final class MachineResetTests: XCTestCase {
    private struct Timeout: Error { let waitingFor: String }
    private var machine: Machine?

    override func setUpWithError() throws {
        let rom = (0..<(MemoryBus.romSize / 4)).flatMap { _ in [UInt8]([0x48, 0, 0, 0]) }
        machine = try Machine(rom: rom, ramSize: 1 << 20)
    }

    private func waitForShift(_ what: String) throws {
        let machine = try XCTUnwrap(machine)
        let via = machine.heathrow.via
        var budget = 50_000
        while via.interruptFlags & 0x04 == 0 {
            try machine.run(64)
            budget -= 1
            if budget == 0 { throw Timeout(waitingFor: what) }
        }
    }

    /// Host → CUDA packet, as the host side of the VIA handshake.
    private func send(_ packet: [UInt8]) throws {
        let via = try XCTUnwrap(machine).heathrow.via
        try via.write(offset: 0, width: 1, value: 0x30)  // TACK and TIP negated
        try via.write(offset: 2, width: 1, value: 0x30)  // TACK and TIP are host outputs
        try via.write(offset: 11, width: 1, value: 0x1C) // shift out, external clock
        try via.write(offset: 10, width: 1, value: UInt32(packet[0]))
        var portB: UInt32 = 0x10 // TIP asserted
        try via.write(offset: 0, width: 1, value: portB)
        for byte in packet.dropFirst() {
            try waitForShift("byte taken")
            try via.write(offset: 10, width: 1, value: UInt32(byte))
            portB ^= 0x10
            try via.write(offset: 0, width: 1, value: portB)
        }
        try waitForShift("last byte taken")
        try via.write(offset: 11, width: 1, value: 0x0C)
        _ = try via.read(offset: 10, width: 1)
        try via.write(offset: 0, width: 1, value: 0x30)
    }

    func testCudaResetCommandResetsTheMachine() throws {
        let machine = try XCTUnwrap(machine)
        let via = machine.heathrow.via
        // State a running system leaves behind.
        try machine.heathrow.write(offset: 0x10, width: 4, value: 0x0000_00F3) // BAR0 = 0xF3000000
        try machine.heathrow.write(offset: 0x04, width: 2, value: 0x0600)      // memory space, bus master
        try machine.video.write(offset: 0x10, width: 4, value: 0x0000_0081)    // BAR0 = 0x81000000
        try machine.video.write(offset: 0x04, width: 2, value: 0x0300)         // I/O and memory space
        XCTAssertEqual(machine.heathrow.baseAddress, 0xF300_0000)
        XCTAssertEqual(machine.heathrow.command, 0x0006)
        XCTAssertEqual(machine.video.memoryBase, 0x8100_0000)
        XCTAssertEqual(machine.video.command, 0x0003)
        machine.cpu.gpr[5] = 0x1234_5678
        machine.cpu.lr = 0xDEAD_BEEF
        machine.cpu.sprg[0] = 0x0BAD_F00D
        machine.cuda.pram[0x10] = 0xA8
        try machine.bus.write(0x1000, value: 0xCAFE_BABE)

        try send([1, 0x11])
        for _ in 0..<200 where machine.resetCount == 0 { try machine.run(64) }

        XCTAssertEqual(machine.resetCount, 1, "CUDA reset command did not reset the machine")
        XCTAssertFalse(machine.resetRequested)
        XCTAssertEqual(machine.cpu.pc, 0xFFF0_0100)
        XCTAssertEqual(machine.cpu.msr, 0x40)
        XCTAssertEqual(machine.cpu.gpr[5], 0)
        XCTAssertEqual(machine.cpu.lr, 0)
        XCTAssertEqual(machine.cpu.sprg[0], 0)
        XCTAssertEqual(machine.heathrow.baseAddress, 0)
        XCTAssertEqual(machine.heathrow.command, 0)
        XCTAssertEqual(machine.video.memoryBase, 0)
        XCTAssertEqual(machine.video.command, 0)
        XCTAssertEqual(via.directionB, 0)
        XCTAssertEqual(via.interruptFlags, 0)
        XCTAssertTrue(machine.cuda.debugState.hasPrefix("state idle queue 0 "), machine.cuda.debugState)
        // What a restart keeps.
        XCTAssertEqual(machine.cuda.pram[0x10], 0xA8)
        XCTAssertEqual(try machine.bus.read(0x1000), 0xCAFE_BABE)

        // The machine keeps running after the reset, and a second request resets again.
        try machine.run(10_000)
        try send([1, 0x11])
        for _ in 0..<200 where machine.resetCount == 1 { try machine.run(64) }
        XCTAssertEqual(machine.resetCount, 2)
    }

    /// Shut Down: Mac OS asks CUDA to switch the power off (packet 01 0A). Ignoring that request
    /// left the guest running on into unmapped memory, which stopped the emulator (2026-12-06).
    func testCudaPowerDownCommandSwitchesTheMachineOff() throws {
        let machine = try XCTUnwrap(machine)
        XCTAssertFalse(machine.poweredOff)
        try send([1, 0x0A])
        for _ in 0..<200 where !machine.poweredOff { try machine.run(64) }
        XCTAssertTrue(machine.poweredOff, "CUDA power-down command did not switch the machine off")
        let retired = machine.cpu.retired
        try machine.run(10_000)
        XCTAssertEqual(machine.cpu.retired, retired, "a machine that is off executed instructions")
    }
}
