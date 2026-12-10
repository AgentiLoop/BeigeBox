import Foundation
import XCTest
import BeigeBoxCore

final class RhapsodyRestartTests: XCTestCase {
    func testWarmRestartFromRhapsodyCD() throws {
        guard let folder = ProcessInfo.processInfo.environment["BEIGEBOX_RHAPSODY_TEST"] else {
            throw XCTSkip("Requires local Rhapsody media and a disposable disk copy")
        }
        let rom = try Data(contentsOf: URL(fileURLWithPath: folder + "/roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM"))
        let machine = try Machine(rom: Array(rom), ramSize: 256 << 20)
        try machine.attach(.disk, image: URL(fileURLWithPath: "/tmp/bb-rhapsody-debug/restart.img"), channel: 0)
        try machine.attachSCSICDROM(image: URL(fileURLWithPath: folder + "/cds/rhapsody_dr2_ppc-desktop-fixed.iso"))
        machine.compilesBlocks = true
        try machine.run(3_000_000_000)
        machine.reset()
        do {
            for pass in 1...40 {
                try machine.run(1_000_000_000)
                print("RESTART PASS \(pass): pc \(String(machine.cpu.pc, radix: 16)) ticks \((try? machine.bus.read(0x16A)) ?? 0)")
                fflush(stdout)
            }
        } catch {
            print(machine.diagnostics())
            throw error
        }
    }
}
