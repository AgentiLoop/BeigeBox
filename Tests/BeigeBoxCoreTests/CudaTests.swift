import XCTest
import BeigeBoxCore

/// CUDA handshake regressions, driven by a model of the host side (VIA port B and
/// shift register only). The model host is test scaffolding, not Mac OS.
final class CudaTests: XCTestCase {
    private struct Timeout: Error { let waitingFor: String }
    private var via: VIA6522!
    private var cuda: Cuda!

    override func setUpWithError() throws {
        via = VIA6522()
        cuda = Cuda(via: via)
        cuda.instructionsPerSecond = 3_000_000
        try via.write(offset: 0, width: 1, value: 0x30)  // TACK and TIP negated
        try via.write(offset: 2, width: 1, value: 0x30)  // TACK and TIP are host outputs
        try via.write(offset: 11, width: 1, value: 0x0C) // shift in, external clock
    }

    private var shiftFlag: Bool { via.interruptFlags & 0x04 != 0 }
    private var treq: Bool { via.portBValue & 0x08 == 0 }
    private func run(_ instructions: Int) { for _ in 0..<(instructions / 64) { cuda.tick(64) } }
    private func readShiftRegister() throws -> UInt8 { UInt8(try via.read(offset: 10, width: 1)) }

    private func waitFor(_ what: String, _ condition: () -> Bool) throws {
        var budget = 50_000
        while !condition() {
            cuda.tick(64)
            budget -= 1
            if budget == 0 { throw Timeout(waitingFor: what) }
        }
    }

    /// Host → CUDA packet.
    private func send(_ packet: [UInt8]) throws {
        try via.write(offset: 11, width: 1, value: 0x1C) // shift out
        try via.write(offset: 10, width: 1, value: UInt32(packet[0]))
        var portB: UInt32 = 0x10 // TIP asserted
        try via.write(offset: 0, width: 1, value: portB)
        for byte in packet.dropFirst() {
            try waitFor("byte taken") { shiftFlag }
            try via.write(offset: 10, width: 1, value: UInt32(byte))
            portB ^= 0x10
            try via.write(offset: 0, width: 1, value: portB)
        }
        try waitFor("last byte taken") { shiftFlag }
        try via.write(offset: 11, width: 1, value: 0x0C)
        _ = try readShiftRegister()
        try via.write(offset: 0, width: 1, value: 0x30)
    }

    /// CUDA → host packet, up to the final ("read done") shift interrupt, which is left
    /// pending for the caller to collect.
    private func receive() throws -> [UInt8] {
        try waitFor("packet offered") { treq && shiftFlag }
        _ = try readShiftRegister() // attention byte
        var portB: UInt32 = 0x10
        try via.write(offset: 0, width: 1, value: portB) // TIP asserted
        var bytes: [UInt8] = []
        while true {
            try waitFor("byte") { shiftFlag }
            bytes.append(try readShiftRegister())
            if !treq { break }
            portB ^= 0x10
            try via.write(offset: 0, width: 1, value: portB)
        }
        try via.write(offset: 0, width: 1, value: 0x30) // TIP and TACK negated
        try waitFor("read done") { shiftFlag }
        return bytes
    }

    /// The attention byte of a new packet raises the same VIA flag as the end of the previous
    /// transfer. If CUDA offers the next packet before the host has collected that flag, the
    /// host's single acknowledgement swallows both and input stops for good (the live-window
    /// freeze of 2026-12-06).
    func testNextPacketWaitsForHostToCollectPreviousTransfer() throws {
        let gap = cuda.instructionsPerSecond / 300, pollPeriod = cuda.instructionsPerSecond / 90
        try send([1, 0x01, 1]) // enable ADB autopoll
        XCTAssertEqual(try receive(), [1, 0, 0x01])
        _ = try readShiftRegister()

        for code: UInt8 in [1, 2] { cuda.key(code, down: true); cuda.key(code, down: false) }
        try waitFor("first key packet offered") { treq }
        run(pollPeriod + 64) // slow host: the second packet is queued while the first is waiting
        XCTAssertEqual(try receive(), [0, 0x40, 0x2C, 0x01, 0x81])

        run(gap * 5)
        XCTAssertFalse(treq, "next packet offered while the previous read-done interrupt is still pending")
        _ = try readShiftRegister()
        XCTAssertFalse(shiftFlag)
        run(gap / 2)
        XCTAssertFalse(treq, "next packet offered before the inter-packet gap has passed")
        run(gap)
        XCTAssertTrue(treq)
        XCTAssertTrue(shiftFlag, "the new packet's attention byte must raise its own shift interrupt")
        XCTAssertEqual(try receive(), [0, 0x40, 0x2C, 0x02, 0x82])
    }
}
