import Foundation
import XCTest
@testable import BeigeBoxCore

/// Read-only comparison of DR2's empty-name and filesystem-name paths on local media.
final class DR2KernelTraceTests: XCTestCase {
    func testLocalDeviceTreeSerializationReachesHandoff() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_DR2_TRACE_IMAGE"] else {
            throw XCTSkip("Requires a local DR2 CD image")
        }
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 256 << 20)
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: URL(fileURLWithPath: path), mode: .flat)
        var firstException: (UInt32, UInt32, UInt32)?
        machine.cpu.exceptionHook = { vector, pc, status in
            if firstException == nil { firstException = (vector, pc, status) }
        }
        var handoff = false
        client.log = { line in
            if line.contains("Call kernel!") { handoff = true }
        }
        for _ in 0..<20_000 {
            if firstException != nil || client.exited || handoff { break }
            try machine.run(10_000)
        }
        let console = String(decoding: client.consoleOutput, as: UTF8.self)
        XCTAssertTrue(handoff, "Loader handoff message not reached within 200 million steps")
        XCTAssertTrue(console.contains("DeviceTree base=0x0029B1FC, length=624 bytes"))
        XCTAssertFalse(console.contains("Device Tree too big!"))
        XCTAssertFalse(console.contains("LoaderLongJmp"))
        XCTAssertEqual(client.calls["nextprop"], 18)
        XCTAssertEqual(client.calls["getprop"], 13)
        XCTAssertNil(client.unimplemented["nextprop"])
        // The message alone does not establish execution at the kernel entry.
        print("DR2 tree retired=\(machine.cpu.retired) pc=\(String(machine.cpu.pc, radix: 16)) firstException=\(String(describing: firstException))")
    }

    func testLocalKernelFilename() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_DR2_TRACE_IMAGE"] else {
            throw XCTSkip("Requires a local DR2 CD image")
        }
        let medium = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? medium.close() }
        for filename in ["", "mach_kernel"] {
            let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 256 << 20)
            let (client, loaded) = try OpenFirmwareClient.boot(machine: machine, image: URL(fileURLWithPath: path), mode: .flat)
            XCTAssertEqual(loaded.entry, 0x0050_2738)
            for (address, text): (UInt32, String) in [(0x1000, "interpret"), (0x1100, "setenv boot-file /boot-disk:a,\(filename)")] {
                for (offset, byte) in (Array(text.utf8) + [0]).enumerated() {
                    try machine.bus.write(address + UInt32(offset), width: 1, value: UInt32(byte))
                }
            }
            for (index, cell) in [UInt32(0x1000), 1, 1, 0x1100, .max].enumerated() {
                try machine.bus.write(0x1200 + UInt32(index * 4), value: cell)
            }
            machine.cpu.gpr[3] = 0x1200
            client.handle(machine.cpu)
            machine.cpu.gpr[3] = 0
            XCTAssertEqual(try machine.bus.read(0x1210), 0)
            var reads: [String] = []
            var foundHeader = false
            var firstException: (UInt32, UInt32, UInt32)?
            client.log = { line in
                if line.hasPrefix("boot-disk read") {
                    reads.append(line)
                    if line.contains("prefix=FEEDFACE00000012") { foundHeader = true }
                }
            }
            machine.cpu.exceptionHook = { vector, pc, status in
                if firstException == nil { firstException = (vector, pc, status) }
            }
            var observedName: String?
            for _ in 0..<5_000_000 {
                if client.exited || firstException != nil || foundHeader { break }
                if machine.cpu.pc == 0x508224 {
                    let address = Int(machine.cpu.gpr[28])
                    let name = machine.bus.ram[address..<min(address + 128, machine.bus.ramSize)].prefix { $0 != 0 }
                    observedName = String(decoding: name, as: UTF8.self)
                }
                try machine.run(1)
            }
            XCTAssertEqual(observedName, filename)
            if filename.isEmpty {
                XCTAssertFalse(foundHeader)
                XCTAssertEqual(firstException?.0, 0x700)
                XCTAssertEqual(firstException?.1, 0)
                XCTAssertEqual(firstException?.2, 0x80000)
                XCTAssertTrue(reads.last?.contains("absolute=152078336") == true)
                XCTAssertTrue(String(decoding: client.consoleOutput, as: UTF8.self).contains("Unrecognized binary format: 00000000"))
            } else {
                XCTAssertTrue(foundHeader, "Kernel header not reached within the budget")
                XCTAssertNil(firstException)
                XCTAssertTrue(reads.contains { $0.contains("absolute=152086528") && $0.contains("actual=8192") })
                XCTAssertTrue(reads.last?.contains("absolute=278087680") == true)
                XCTAssertEqual(try machine.bus.read(0xF03800), 0xFEED_FACE)
                XCTAssertEqual(try machine.bus.read(0xF03804), 18)
                try medium.seek(toOffset: 278_087_680)
                let bytes = try XCTUnwrap(medium.read(upToCount: 8192))
                XCTAssertEqual(bytes.count, 8192)
                XCTAssertEqual(Array(machine.bus.ram[0xF03800..<0xF05800]), Array(bytes))
            }
            print("DR2 filename=\(filename) retired=\(machine.cpu.retired) reads=\(reads.count) header=\(foundHeader)")
        }
    }
}
