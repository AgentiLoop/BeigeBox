import XCTest
@testable import BeigeBoxCore

final class HostClockPacingTests: XCTestCase {
    func testFastExecutionCannotAccumulateClockLead() {
        let rate = 150_345_000.0
        let cycles: UInt64 = 2_505_750
        var clock = HostClockPacing(hostTime: 0)
        var host = 0.0
        for _ in 0..<36_000 {
            let started = host
            host += 0.001 // much faster than one guest frame
            host += clock.wait(cycles: cycles, rate: rate, started: started, now: host)
        }
        XCTAssertEqual(host, 600, accuracy: 0.000001)
    }

    func testInputWakeDoesNotDiscardRemainingWait() {
        var clock = HostClockPacing(hostTime: 0)
        XCTAssertEqual(clock.wait(cycles: 20, rate: 1000, started: 0, now: 0.001), 0.019, accuracy: 0.000001)
        // An input wakes the first wait early; its remaining time must not be forgotten.
        XCTAssertEqual(clock.wait(cycles: 20, rate: 1000, started: 0.005, now: 0.006), 0.034, accuracy: 0.000001)
    }

    func testHostStallAllowsOnlyBoundedCatchUp() {
        var clock = HostClockPacing(hostTime: 0)
        XCTAssertEqual(clock.wait(cycles: 20, rate: 1000, started: 10, now: 10.001), 0)
        XCTAssertEqual(clock.wait(cycles: 20, rate: 1000, started: 10.001, now: 10.002), 0.008, accuracy: 0.000001)
    }

    func testPauseAndResetDiscardOldDeadline() {
        var clock = HostClockPacing(hostTime: 0)
        _ = clock.wait(cycles: 1000, rate: 1000, started: 0, now: 0)
        clock.restart(at: 20)
        XCTAssertEqual(clock.wait(cycles: 20, rate: 1000, started: 20, now: 20.001), 0.019, accuracy: 0.000001)
        clock.restart(at: 20.002)
        XCTAssertEqual(clock.wait(cycles: 20, rate: 1000, started: 20.002, now: 20.003), 0.019, accuracy: 0.000001)
    }

    func testSlowExecutionDoesNotAddSleep() {
        var clock = HostClockPacing(hostTime: 0)
        XCTAssertEqual(clock.wait(cycles: 20, rate: 1000, started: 0, now: 0.1), 0)
    }
}
