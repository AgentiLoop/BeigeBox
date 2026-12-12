import Foundation
import XCTest
@testable import BeigeBoxCore

/// Read-only comparison of DR2's empty-name and filesystem-name paths on local media.
final class DR2KernelTraceTests: XCTestCase {
    /// The whole boot on the production path: the firmware's tree and mapping, the
    /// kernel's own drivers, the ATAPI CD on IDE channel 0, the UFS root mounted from
    /// it and user processes drawing into the firmware's Mach64 frame buffer.
    func testLocalKernelMountsCDRootAndRunsUserland() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_DR2_TRACE_IMAGE"] else {
            throw XCTSkip("Requires a local DR2 CD image")
        }
        let url = URL(fileURLWithPath: path)
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 256 << 20)
        try machine.attach(.cdrom, image: url, channel: 0)
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat,
                                                      arguments: "rd=cdrom")
        let cpu = machine.cpu
        var vectors: [UInt32: Int] = [:]
        cpu.exceptionHook = { vector, _, _ in vectors[vector, default: 0] += 1 }
        let banner = Array("MACH microkernel is booting on a Power Macintosh Gossamer class machine".utf8)
        func kernelLog() -> String? {
            guard let start = machine.bus.ram.firstRange(of: banner)?.lowerBound else { return nil }
            let text = machine.bus.ram[start..<min(start + 8192, machine.bus.ramSize)].prefix { $0 != 0 }
            return String(decoding: text, as: UTF8.self)
        }
        var log: String?
        for _ in 0..<300 {
            if client.exited { break }
            try machine.run(10_000_000)
            if let text = kernelLog(), text.contains("root on sd0") { log = text; break }
        }
        let text = try XCTUnwrap(log, "The kernel did not reach its root device")
        XCTAssertFalse(client.exited)
        XCTAssertTrue(text.contains("hc0: ATAPI device 0 detected.\n"))
        XCTAssertTrue(text.contains("sd0: Device Block Size: 2048 bytes\n"))
        XCTAssertTrue(text.contains("sd0: Device Capacity:   646 MB\n"))
        XCTAssertTrue(text.contains("sd0: Disk Label:        RhapsodyDR2\n"))
        XCTAssertTrue(text.contains("root on sd0\n"))
        XCTAssertFalse(text.contains("cannot mount root"))
        XCTAssertFalse(text.contains("No CD-ROM drive found"))
        let pixelCount = OpenFirmwareClient.displayWidth * OpenFirmwareClient.displayHeight
        let bootPixels = Array(UnsafeBufferPointer(start: machine.video.vram, count: pixelCount))
        // Keep running: the mounted root has to carry user processes, which show up as
        // system calls and as page faults from their own address spaces.
        for _ in 0..<200 where vectors[0xC00, default: 0] < 60_000 { try machine.run(10_000_000) }
        XCTAssertGreaterThan(vectors[0xC00, default: 0], 10_000)
        XCTAssertGreaterThan(vectors[0x300, default: 0], 1_000)
        XCTAssertGreaterThan(machine.heathrow.ide[0].commandCounts[0xA0, default: 0], 100)
        let pixels = Array(UnsafeBufferPointer(start: machine.video.vram, count: pixelCount))
        XCTAssertGreaterThan(zip(bootPixels, pixels).filter { $0 != $1 }.count, 1000,
                             "Userland must draw beyond the loader's initial screen")
        XCTAssertGreaterThan(Set(pixels).count, 3)
        XCTAssertTrue(machine.video.palette.contains { $0 != 0 })
        XCTAssertTrue(machine.heathrow.unmodeledAccesses.keys.sorted().allSatisfy { $0 == 0x13000 })
        print("DR2 boot: syscalls \(vectors[0xC00, default: 0]) dsi \(vectors[0x300, default: 0]) " +
              "packets \(machine.heathrow.ide[0].commandCounts[0xA0, default: 0]) retired \(cpu.retired)\n\(text)")
    }

    /// The production path, with no test counterfactual: the firmware's own device tree,
    /// BAT mapping and cache state carry DR2's kernel from the loader's handoff into its
    /// own initialization. Reaching the kernel log is not a booted OS: it has no root
    /// device yet (see Docs/RhapsodyDR2Boot.md).
    func testLocalKernelInitializesOnProductionFirmware() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_DR2_TRACE_IMAGE"] else {
            throw XCTSkip("Requires a local DR2 CD image")
        }
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 256 << 20)
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: URL(fileURLWithPath: path), mode: .flat)
        let cpu = machine.cpu
        var vectors: [UInt32: Int] = [:]
        cpu.exceptionHook = { vector, _, _ in vectors[vector, default: 0] += 1 }
        let banner = Array("MACH microkernel is booting on a Power Macintosh Gossamer class machine".utf8)
        func kernelLog() -> String? {
            guard let start = machine.bus.ram.firstRange(of: banner)?.lowerBound else { return nil }
            let text = machine.bus.ram[start..<min(start + 4096, machine.bus.ramSize)].prefix { $0 != 0 }
            return String(decoding: text, as: UTF8.self)
        }
        var log: String?
        for _ in 0..<80 {
            if client.exited { break }
            try machine.run(10_000_000)
            if let text = kernelLog(), text.contains("Registering: sc0") { log = text; break }
        }
        let text = try XCTUnwrap(log, "Kernel log did not reach device registration")
        XCTAssertFalse(client.exited)
        // The serial driver reaches into the ESCC block outside the modeled channel
        // registers; nothing else in Heathrow is unmodeled on this path.
        XCTAssertEqual(machine.heathrow.unmodeledAccesses.keys.sorted(), [0x13000])
        // Only the decrementer and Heathrow's external interrupt: no alignment, ISI,
        // DSI, program or system exception.
        XCTAssertEqual(vectors.keys.sorted(), [0x500, 0x900])
        XCTAssertTrue(text.contains("mem_size = 256 M\n"))
        XCTAssertTrue(text.contains("physical memory = 256.00 megabytes.\n"))
        XCTAssertTrue(text.contains("PPC bus support enabled\n"))
        XCTAssertTrue(text.contains("Registering: event0\n"))
        // The mac-io bus, the Cuda, its ADB bus and both input devices, then the MESH
        // SCSI controller: every driver the kernel matched against this device tree.
        XCTAssertTrue(text.contains("Registering: pci106b,7\n"))
        XCTAssertTrue(text.contains("Registering: Cuda\n"))
        XCTAssertTrue(text.contains("Registering: ADBBus\n"))
        XCTAssertTrue(text.contains("Registering: PPCKeyboard0 at handlerID 17\n"))
        XCTAssertTrue(text.contains("Registering: PPCPointer0\n"))
        XCTAssertTrue(text.contains("Registering: sc0\n"))
        print("DR2 production kernel log retired=\(cpu.retired) exceptions=\(vectors):\n\(text)")
    }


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
        XCTAssertTrue(console.contains("DeviceTree base=0x0029B1FC, length=2776 bytes"))
        XCTAssertFalse(console.contains("Device Tree too big!"))
        XCTAssertFalse(console.contains("LoaderLongJmp"))
        XCTAssertEqual(client.calls["nextprop"], 74)
        XCTAssertEqual(client.calls["getprop"], 61)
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
