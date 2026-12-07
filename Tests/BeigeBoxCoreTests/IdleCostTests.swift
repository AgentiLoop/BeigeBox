import XCTest
@testable import BeigeBoxCore

/// Not a correctness test: prints what one rested frame costs the host.
final class IdleCostTests: XCTestCase {
    func testPrintIdleFrameCost() throws {
        let rom = [UInt8](repeating: 0, count: 4 << 20)
        let machine = try Machine(rom: rom, ramSize: 64 << 20)
        let frame = 1_400_000
        // warm up
        machine.idle(frame)
        var start = Date()
        for _ in 0..<600 { machine.idle(frame) }
        let idleCost = Date().timeIntervalSince(start) / 600
        start = Date()
        for _ in 0..<600 { _ = machine.video.displayState() }
        let stateCost = Date().timeIntervalSince(start) / 600
        print(String(format: "IDLE COST: machine.idle(%d) = %.3f ms per call, displayState = %.3f ms",
                     frame, idleCost * 1000, stateCost * 1000))
    }
}
