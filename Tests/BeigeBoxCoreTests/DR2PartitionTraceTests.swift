import Foundation
import XCTest
@testable import BeigeBoxCore

/// Opt-in, read-only inspection of a locally supplied DR2 loader. No media is bundled.
final class DR2PartitionTraceTests: XCTestCase {
    func testLocalLoaderPartitionSelection() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_DR2_TRACE_IMAGE"] else {
            throw XCTSkip("Set BEIGEBOX_DR2_TRACE_IMAGE to a local DR2 CD image")
        }
        // DR2 parses the suffix itself as hexadecimal, removes it before open-dev,
        // and adds the selected APM entry's start to its own sector-read requests.
        for (bootFile, partition, sector, magic): (String, UInt32, UInt32, UInt32) in [
            ("/boot-disk,", 0, 15, 0),
            ("/boot-disk:10,", 16, 31, 0),
            ("/boot-disk:a,", 10, 296_403, 0x646C_5633)
        ] {
            let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 256 << 20)
            let (client, loaded) = try OpenFirmwareClient.boot(
                machine: machine, image: URL(fileURLWithPath: path), mode: .flat, arguments: "-v")
            XCTAssertEqual(loaded.entry, 0x0050_2738)
            // Fail before tracing a different loader revision at these fixed addresses.
            XCTAssertEqual(try machine.bus.read(0x508188), 0x813F_0000)
            for (address, text): (UInt32, String) in [(0x1000, "interpret"), (0x1100, "setenv boot-file \(bootFile)")] {
                for (offset, byte) in (Array(text.utf8) + [0]).enumerated() {
                    try machine.bus.write(address + UInt32(offset), width: 1, value: UInt32(byte))
                }
            }
            for (index, cell): (Int, UInt32) in [UInt32(0x1000), 1, 1, 0x1100, .max].enumerated() {
                try machine.bus.write(0x1200 + UInt32(index * 4), value: cell)
            }
            let saved = machine.cpu.gpr[3]
            machine.cpu.gpr[3] = 0x1200
            client.handle(machine.cpu)
            machine.cpu.gpr[3] = saved
            XCTAssertEqual(try machine.bus.read(0x1210), 0)
            var diskEvents: [String] = []
            client.log = { if $0.hasPrefix("boot-disk ") { diskEvents.append($0) } }
            var reachedLabel = false
            var visitedTypeComparison = false
            var sectors: [UInt32] = []
            for _ in 0..<200_000 {
                if client.exited { break }
                let cpu = machine.cpu
                if cpu.pc == 0x500F10 { visitedTypeComparison = true }
                if cpu.pc == 0x500B1C { sectors.append(cpu.gpr[30]) }
                if cpu.pc == 0x50817C {
                    XCTAssertEqual(cpu.gpr[3], partition)
                    XCTAssertEqual(cpu.gpr[5], 15)
                    XCTAssertEqual(try machine.bus.read(0x544870), partition)
                }
                if cpu.pc == 0x508188 {
                    XCTAssertEqual(try machine.bus.read(cpu.gpr[31]), magic)
                    XCTAssertEqual(sectors.last, sector)
                    reachedLabel = true
                    break
                }
                try machine.run(1)
            }
            XCTAssertTrue(reachedLabel, "Label check not reached for \(bootFile)")
            XCTAssertFalse(visitedTypeComparison, "The FFS comparison is not used on this path")
            XCTAssertEqual(Array(sectors.prefix(12)), [1] + Array(UInt32(1)...11))
            XCTAssertTrue(diskEvents.contains { $0.contains("open /boot-disk ") && $0.contains("start=0 ") })
            print("DR2 \(bootFile) partition=\(partition) sectors=\(sectors) label=\(String(magic, radix: 16))")
        }
    }
}
