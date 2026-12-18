import XCTest
import BeigeBoxCore

/// CUDA handshake regressions, driven by a model of the host side (VIA port B and
/// shift register only). The model host is test scaffolding, not Mac OS.
final class CudaTests: XCTestCase {
    private struct Timeout: Error { let waitingFor: String }
    private var via = VIA6522()
    private lazy var cuda = Cuda(via: via)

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

func testHeldKeyAndItsReleaseNeedPacingUntilDelivered() throws {
        try send([1, 0x01, 1])
        _ = try receive(); _ = try readShiftRegister()
        XCTAssertFalse(cuda.inputNeedsPacing)
        cuda.key(0, down: true)
        XCTAssertTrue(cuda.inputNeedsPacing)
        XCTAssertEqual(try receive(), [0, 0x40, 0x2C, 0, 0xFF])
        _ = try readShiftRegister()
        XCTAssertTrue(cuda.inputNeedsPacing, "A held key still needs pacing after its queue drains")
        cuda.key(0, down: false)
        try waitFor("release offered") { treq }
        XCTAssertTrue(cuda.inputNeedsPacing, "An in-flight release must still be paced")
        XCTAssertEqual(try receive(), [0, 0x40, 0x2C, 0x80, 0xFF])
        _ = try readShiftRegister()
        XCTAssertFalse(cuda.inputNeedsPacing)
    }

    func testExtendedLeftClickDoesNotBecomeRightClickAndStaysPaced() throws {
        try send([0, 0x3B, 3, 4])
        XCTAssertEqual(try receive(), [0, 0, 0x3B])
        _ = try readShiftRegister()
        try send([1, 0x01, 1])
        _ = try receive(); _ = try readShiftRegister()
        for (button, down): (UInt8, [UInt8]) in [(1, [0, 0x80, 0x88]), (2, [0x80, 0, 0])] {
            cuda.mouse(dx: 0, dy: 0, buttons: button)
            XCTAssertTrue(cuda.inputNeedsPacing)
            XCTAssertEqual(try receive(), [0, 0x40, 0x3C] + down)
            _ = try readShiftRegister()
            XCTAssertTrue(cuda.inputNeedsPacing)
            cuda.mouse(dx: 0, dy: 0, buttons: 0)
            try waitFor("mouse release offered") { treq }
            XCTAssertTrue(cuda.inputNeedsPacing)
            XCTAssertEqual(try receive(), [0, 0x40, 0x3C, 0x80, 0x80, 0x88])
            _ = try readShiftRegister()
            XCTAssertFalse(cuda.inputNeedsPacing)
        }
    }

    /// Host motion in points: one count a point through the classic 200-cpi protocol, two
    /// through the 400-cpi extended one, fractions carried; fast moves split at 63 and 127.
    func testHostMotionScalesToTheMouseResolution() throws {
        try send([1, 0x01, 1])
        _ = try receive(); _ = try readShiftRegister()
        cuda.hostMouse(dx: 1.5, dy: -0.75, buttons: 0)
        XCTAssertEqual(try receive(), [0, 0x40, 0x3C, 0x80, 0x81], "1 count across; the fractions wait")
        _ = try readShiftRegister()
        cuda.hostMouse(dx: 0.5, dy: -0.25, buttons: 0)
        try waitFor("classic carry") { treq }
        XCTAssertEqual(try receive(), [0, 0x40, 0x3C, 0x80 | 0x7F, 0x81], "1 + 1 across, -1 down")
        _ = try readShiftRegister()
        try send([0, 0x3B, 3, 4])
        XCTAssertEqual(try receive(), [0, 0, 0x3B])
        _ = try readShiftRegister()
        cuda.hostMouse(dx: 1.5, dy: 0.5, buttons: 0)
        try waitFor("extended move") { treq }
        XCTAssertEqual(try receive(), [0, 0x40, 0x3C, 0x81, 0x83, 0x88], "3 and 1 counts")
        _ = try readShiftRegister()
        cuda.hostMouse(dx: 100, dy: 0, buttons: 0)
        try waitFor("extended fast move") { treq }
        XCTAssertEqual(try receive(), [0, 0x40, 0x3C, 0x80, 0xFF, 0x88], "127 counts first")
        _ = try readShiftRegister()
        try waitFor("rest of the fast move") { treq }
        XCTAssertEqual(try receive(), [0, 0x40, 0x3C, 0x80, 0x80 | 73, 0x88], "then 73")
        _ = try readShiftRegister()
    }

    func testResetClearsInputPacing() {
        cuda.key(0x36, down: true)
        cuda.mouse(dx: 0, dy: 0, buttons: 1)
        XCTAssertTrue(cuda.inputNeedsPacing)
        cuda.reset()
        XCTAssertFalse(cuda.inputNeedsPacing)
    }

    /// Mac OS X 10.4 wakes a sleeping display only for 20 counts of motion within 50 ms:
    /// a nudge is 40 counts out and 40 back, each in a packet of its own.
    func testNudgeSendsOutAndBackInSeparatePackets() throws {
        try send([1, 0x01, 1])
        _ = try receive(); _ = try readShiftRegister()
        cuda.nudge()
        cuda.nudge()
        XCTAssertEqual(try receive(), [0, 0x40, 0x3C, 0x80, 0x80 | 40])
        _ = try readShiftRegister()
        try waitFor("return offered") { treq }
        XCTAssertEqual(try receive(), [0, 0x40, 0x3C, 0x80, 0x80 | UInt8(truncatingIfNeeded: -40) & 0x7F])
        _ = try readShiftRegister()
        run(cuda.instructionsPerSecond / 30)
        XCTAssertFalse(treq, "a second nudge while one is pending adds nothing")
    }


    private func seconds(_ packet: [UInt8]) -> UInt32 { packet.dropFirst(3).reduce(0) { $0 << 8 | UInt32($1) } }

    /// Mac OS on this machine never asks CUDA for the time: it takes it from the packets CUDA
    /// sends in one-second mode, so each must carry the clock (an unrequested GET_REAL_TIME
    /// reply; the ROM only adds one second for a bare tick and the guest would start in 1904).
    func testOneSecondModeDeliversTheClockEverySecond() throws {
        cuda.instructionsPerSecond = 1_000_000
        cuda.fixedClock = 1_000_000_000
        let start: UInt32 = 1_000_000_000 + 2_082_844_800 // 1904 epoch
        try send([1, 0x1B, 3])
        XCTAssertEqual(try receive(), [1, 0, 0x1B])
        _ = try readShiftRegister()
        for second in start...(start + 2) {
            let packet = try receive()
            _ = try readShiftRegister()
            XCTAssertEqual(packet.count, 7)
            XCTAssertEqual(Array(packet.prefix(3)), [1, 0, 0x03])
            XCTAssertEqual(seconds(packet), second)
        }
    }

    /// Without a fixed clock the real-time clock is the host's: local time, seconds since 1904.
    func testClockIsTheHostClock() throws {
        func host() -> Int64 { Int64(Date().timeIntervalSince1970) + Int64(TimeZone.current.secondsFromGMT()) + 2_082_844_800 }
        try send([1, 0x03])
        let reply = try receive()
        _ = try readShiftRegister()
        XCTAssertEqual(Array(reply.prefix(3)), [1, 0, 0x03])
        XCTAssertLessThanOrEqual(abs(Int64(seconds(reply)) - host()), 2)
        try send([1, 0x1B, 3])
        XCTAssertEqual(try receive(), [1, 0, 0x1B])
        _ = try readShiftRegister()
        XCTAssertLessThanOrEqual(abs(Int64(seconds(try receive())) - host()), 2)
    }
}
