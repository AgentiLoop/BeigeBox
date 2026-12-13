import Foundation
import XCTest
@testable import BeigeBoxCore

final class PumaBootTests: XCTestCase {
    func testLocalBoot() throws {
        let env = ProcessInfo.processInfo.environment
        guard let iso = env["BEIGEBOX_PUMA_IMAGE"], let rom = env["BEIGEBOX_PUMA_ROM"] else {
            throw XCTSkip("Requires local Puma installation media and a Beige G3 ROM")
        }
        let machine = try Machine(rom: Array(Data(contentsOf: URL(fileURLWithPath: rom))), ramSize: 256 << 20, instructionsPerTimeBaseTick: 9)
        machine.compilesBlocks = true
        try machine.attach(.cdrom, image: URL(fileURLWithPath: iso), channel: 1)
        if let disk = env["BEIGEBOX_PUMA_DISK"] { try machine.attach(.disk, image: URL(fileURLWithPath: disk), channel: 0) }
        let trace = env["BEIGEBOX_PUMA_TRACE"] == "1"
        var armed = false, traced = false, lines = 0
        var armedAt = 0
        let budget = Int(env["BEIGEBOX_PUMA_STEPS"] ?? "7000000000") ?? 7_000_000_000
        for done in stride(from: 0, to: budget, by: 400_000) {
            try machine.run(min(400_000, budget - done))
            let bytes = UnsafeBufferPointer(start: machine.bus.ramPointer + 0x2B700C, count: 4096 - 12)
            let message = String(decoding: bytes, as: UTF8.self)
            if trace && !armed && message.contains("standard timeslicing") {
                armed = true; armedAt = done
                print("PUMA trace armed at \(done), resets \(machine.resetCount)"); fflush(stdout)
                machine.bus.accessHook = { address, width, write, value in
                    guard (address &- machine.heathrow.baseAddress) & 0xFFFF_E000 == 0x0002_0000,
                          (address & 0xFFF != 0 || write), lines < 2000 else { return }
                    lines += 1
                    print(String(format: "ATA[%llu] pc=%08X %@%d %08X=%08X", machine.cpu.retired, machine.cpu.pc, write ? "W" : "R", width, address, value))
                }
            }
            if armed && !traced && done - armedAt >= 4_000_000_000 {
                machine.bus.accessHook = nil; traced = true
                print("PUMA trace ended"); fflush(stdout)
            }
        }
        if let path = env["BEIGEBOX_PUMA_RAM"] {
            try Data(bytes: machine.bus.ramPointer, count: machine.bus.ramSize).write(to: URL(fileURLWithPath: path))
        }
        let message = String(decoding: UnsafeBufferPointer(start: machine.bus.ramPointer + 0x2B700C, count: 4096 - 12), as: UTF8.self)
        print("PUMA KERNEL \(message)")
        print(machine.diagnostics())
        XCTAssertTrue(message.contains("IOKit Component Version 1.1"))
        XCTAssertFalse(message.contains("video console at 0x0"))
        XCTAssertTrue(message.contains("BSD root: disk1s1s9"), "Puma must mount its CD root device, not only reach IOKit")
        XCTAssertTrue(message.contains("devfs on /dev"))
    }
}
