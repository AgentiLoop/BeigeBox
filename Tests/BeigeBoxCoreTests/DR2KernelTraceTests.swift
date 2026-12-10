import Foundation
import XCTest
@testable import BeigeBoxCore

/// Read-only comparison of DR2's empty-name and filesystem-name paths on local media.
final class DR2KernelTraceTests: XCTestCase {
    func testLocalDispatchInitializationTrace() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_DR2_TRACE_IMAGE"] else {
            throw XCTSkip("Requires a local DR2 CD image")
        }
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 256 << 20)
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: URL(fileURLWithPath: path), mode: .flat)
        let cpu = machine.cpu
        // Test-only counterfactual; production firmware mapping is unchanged.
        cpu.ibat = [0x1FFE, 2, 0, 0, 0, 0, 0, 0]
        cpu.dbat = cpu.ibat
        var fault = false
        cpu.exceptionHook = { _, _, _ in fault = true }
        try machine.run(42_000_000)
        var entered = false
        var calls = 0
        var tail: [String] = []
        var accesses = 0
        var panicText: String?
        var formattedPanic: String?
        var propertyQueries: [String] = []
        var machineNames: [String] = []
        var dispatchChanges = 0
        for _ in 0..<1_000_000 {
            if fault || client.exited || calls == 2 { break }
            if cpu.pc == 0x123730 {
                entered = true
                XCTAssertEqual(try machine.bus.read(0x23EC28), 0)
                XCTAssertEqual(try machine.bus.read(0x1E02EC), 0x123B78)
                print("DR2 dispatch at entry selector=\(try machine.bus.read(0x23EC28)) target=\(String(try machine.bus.read(0x1E02EC), radix: 16))")
            }
            if entered {
                let instruction = try cpu.fetchInstruction()
                tail.append("pc=\(String(cpu.pc, radix: 16)) op=\(String(instruction, radix: 16)) r3=\(String(cpu.gpr[3], radix: 16)) r4=\(String(cpu.gpr[4], radix: 16)) r5=\(String(cpu.gpr[5], radix: 16))")
                if tail.count > 24 { tail.removeFirst() }
                let op = instruction >> 26
                if cpu.pc == 0x6974 && (0x1A9200..<0x1A9480).contains(cpu.lr) {
                    XCTAssertEqual(cpu.gpr[3], 0)
                    let address = Int(cpu.gpr[4])
                    if address < machine.bus.ramSize {
                        let bytes = machine.bus.ram[address..<min(address + 128, machine.bus.ramSize)].prefix { $0 != 0 }
                        machineNames.append(String(decoding: bytes, as: UTF8.self))
                        print("DR2 machine compare lr=\(String(cpu.lr, radix: 16)) input=\(String(cpu.gpr[3], radix: 16)) expected=\(machineNames.last!)")
                    }
                }
                if cpu.pc == 0x1172A8 {
                    let address = Int(cpu.gpr[4])
                    if address < machine.bus.ramSize {
                        let bytes = machine.bus.ram[address..<min(address + 128, machine.bus.ramSize)].prefix { $0 != 0 }
                        let query = String(decoding: bytes, as: UTF8.self)
                        if propertyQueries.last != query { propertyQueries.append(query) }
                    }
                }
                if cpu.pc == 0x1A9488 { print("DR2 panic path:\n" + tail.joined(separator: "\n")) }
                if instruction & 1 != 0 && (op == 18 || instruction == 0x4E80_0021) && calls == 0 {
                    let address = Int(cpu.gpr[3])
                    if address < machine.bus.ramSize {
                        let bytes = machine.bus.ram[address..<min(address + 160, machine.bus.ramSize)].prefix { $0 != 0 }
                        if bytes.count > 3 && bytes.allSatisfy({ $0 == 10 || (32...126).contains($0) }) {
                            if cpu.pc == 0x1A9488 { panicText = String(decoding: bytes, as: UTF8.self) }
                            if cpu.pc == 0x91B5C { formattedPanic = String(decoding: bytes, as: UTF8.self) }
                            print("DR2 early call pc=\(String(cpu.pc, radix: 16)) r3=\(String(address, radix: 16)) text=\(String(decoding: bytes, as: UTF8.self))")
                        }
                    }
                }
                if (32...47).contains(op) {
                    let ra = Int((instruction >> 16) & 31)
                    let displacement = UInt32(bitPattern: Int32(Int16(bitPattern: UInt16(truncatingIfNeeded: instruction))))
                    let address = (ra == 0 ? 0 : cpu.gpr[ra]) &+ displacement
                    if address == 0x23EC28 || address == 0x1E02EC {
                        accesses += 1
                        let register = Int((instruction >> 21) & 31)
                        print("DR2 dispatch access address=\(String(address, radix: 16)) register=\(register) value=\(String(cpu.gpr[register], radix: 16)) tail:\n" + tail.joined(separator: "\n"))
                    }
                }
                if cpu.pc == 0x123B78 { calls += 1 }
            }
            let selector = try machine.bus.read(0x23EC28)
            let target = try machine.bus.read(0x1E02EC)
            try machine.run(1)
            let nextSelector = try machine.bus.read(0x23EC28)
            let nextTarget = try machine.bus.read(0x1E02EC)
            if entered && (selector != nextSelector || target != nextTarget) {
                dispatchChanges += 1
            }
        }
        XCTAssertTrue(entered)
        XCTAssertFalse(fault)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(accesses, 2)
        XCTAssertEqual(panicText, "Unsupported machine\n")
        XCTAssertEqual(formattedPanic, "panic: Unsupported machine\n")
        XCTAssertEqual(propertyQueries, ["compatible", "model"])
        XCTAssertEqual(dispatchChanges, 0)
        XCTAssertEqual(machineNames, ["AAPL,6100", "AAPL,7100", "AAPL,8100", "AAPL,7300",
                                     "AAPL,7500", "AAPL,8500", "AAPL,9500", "AAPL,9700",
                                     "AAPL,Gossamer", "AAPL,PowerBook1998", "AAPL,e407",
                                     "AAPL,3400-2400", "AAPL,3500"])
        print("DR2 property queries=\(propertyQueries)")
        print("DR2 dispatch stopped retired=\(cpu.retired)")
    }

    func testLocalKernelEntryTranslationTrace() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_DR2_TRACE_IMAGE"] else {
            throw XCTSkip("Requires a local DR2 CD image")
        }
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 256 << 20)
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: URL(fileURLWithPath: path), mode: .flat)
        let cpu = machine.cpu
        var fault: (UInt32, UInt32, UInt32)?
        cpu.exceptionHook = { vector, pc, status in
            if fault == nil {
                fault = (vector, pc, status)
                XCTAssertEqual(cpu.msr, 0x1030)
                XCTAssertEqual(cpu.sdr1, 0)
                XCTAssertEqual(cpu.ibat, Array(repeating: 0, count: 8))
                XCTAssertEqual(cpu.dbat, Array(repeating: 0, count: 8))
                XCTAssertEqual(cpu.segments, Array(repeating: 0, count: 16))
                print("DR2 fault msr=\(String(cpu.msr, radix: 16)) sdr1=\(String(cpu.sdr1, radix: 16)) ibat=\(cpu.ibat) dbat=\(cpu.dbat) sr=\(cpu.segments)")
            }
        }
        var handoff = false
        client.log = { if $0.contains("Call kernel!") { handoff = true } }
        // Stop batch execution before the previously measured handoff, then single-step.
        try machine.run(42_000_000)
        XCTAssertNil(fault)
        var entryPCs: [UInt32] = []
        for _ in 0..<2_000_000 {
            if fault != nil || client.exited { break }
            if (0x123730..<0x123780).contains(cpu.pc) {
                entryPCs.append(cpu.pc)
                let instruction = try machine.bus.read(cpu.pc)
                print("DR2 entry pc=\(String(cpu.pc, radix: 16)) op=\(String(instruction, radix: 16)) msr=\(String(cpu.msr, radix: 16)) r0=\(String(cpu.gpr[0], radix: 16)) r3=\(String(cpu.gpr[3], radix: 16)) r4=\(String(cpu.gpr[4], radix: 16)) r5=\(String(cpu.gpr[5], radix: 16)) ibat=\(cpu.ibat)")
            }
            try machine.run(1)
        }
        XCTAssertTrue(handoff)
        XCTAssertEqual(entryPCs, [0x123730, 0x123734, 0x123738, 0x12373C])
        XCTAssertEqual(fault?.0, 0x400)
        XCTAssertEqual(fault?.1, 0x12373C)
        XCTAssertEqual(fault?.2, 0x4000_0000)
        print("DR2 first fault retired=\(cpu.retired)")
    }

    func testLocalKernelEntryWithDiagnosticIdentityBATs() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_DR2_TRACE_IMAGE"] else {
            throw XCTSkip("Requires a local DR2 CD image")
        }
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 256 << 20)
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: URL(fileURLWithPath: path), mode: .flat)
        let cpu = machine.cpu
        // Diagnostic counterfactual only: one supervisor read/write identity BAT
        // for the fixture's 256 MiB RAM. This is not the firmware boot policy.
        cpu.ibat = [0x1FFE, 2, 0, 0, 0, 0, 0, 0]
        cpu.dbat = cpu.ibat
        var fault: (UInt32, UInt32, UInt32)?
        cpu.exceptionHook = { vector, pc, status in
            if fault == nil {
                fault = (vector, pc, status)
                print("DR2 identity fault pc=\(String(pc, radix: 16)) vector=\(String(vector, radix: 16)) status=\(String(status, radix: 16)) msr=\(String(cpu.msr, radix: 16)) dar=\(String(cpu.dar, radix: 16)) ibat=\(cpu.ibat) dbat=\(cpu.dbat)")
            }
        }
        try machine.run(42_000_000)
        XCTAssertNil(fault)
        var passedOriginalFault = false
        var tail: [String] = []
        var entryWord: UInt32?
        var recursiveEntries = 0
        var writes = 0
        var firstCallTrace: [String] = []
        var recursiveCalls = 0
        var previousEntryStack: UInt32?
        for _ in 0..<2_000_000 {
            if fault != nil || client.exited { break }
            if cpu.pc == 0x123730 { entryWord = try machine.bus.read(0x123BC0) }
            if passedOriginalFault {
                let instruction = try cpu.fetchInstruction()
                tail.append("pc=\(String(cpu.pc, radix: 16)) op=\(String(instruction, radix: 16)) lr=\(String(cpu.lr, radix: 16)) ctr=\(String(cpu.ctr, radix: 16)) r0=\(String(cpu.gpr[0], radix: 16)) r3=\(String(cpu.gpr[3], radix: 16)) r4=\(String(cpu.gpr[4], radix: 16))")
                if tail.count > 32 { tail.removeFirst() }
                if cpu.pc == 0x123B78 {
                    recursiveEntries += 1
                    if let previousEntryStack {
                        XCTAssertEqual(cpu.gpr[1], previousEntryStack - 64)
                        XCTAssertEqual(cpu.lr, 0x123BD4)
                    }
                    previousEntryStack = cpu.gpr[1]
                    if recursiveEntries <= 2 {
                        print("DR2 recursive entry \(recursiveEntries) stack=\(String(cpu.gpr[1], radix: 16)) tail:\n" + tail.joined(separator: "\n"))
                    }
                }
                if cpu.pc == 0x123BD0 {
                    recursiveCalls += 1
                    XCTAssertEqual(instruction, 0x4E80_0021)
                    XCTAssertEqual(cpu.lr, 0x123B78)
                    XCTAssertEqual(cpu.gpr[3], 0)
                    XCTAssertEqual(try machine.bus.read(0x23EC28), 0)
                    XCTAssertEqual(try machine.bus.read(0x1E02EC), 0x123B78)
                }
                if recursiveEntries == 1 && firstCallTrace.count < 64 {
                    firstCallTrace.append(tail.last!)
                }
            }
            if cpu.pc == 0x123740 { passedOriginalFault = true }
            let before = try machine.bus.read(0x123BC0)
            let writerPC = cpu.pc
            let registers = (0..<32).map { cpu.gpr[$0] }
            try machine.run(1)
            let after = try machine.bus.read(0x123BC0)
            if entryWord != nil && before != after {
                writes += 1
                XCTAssertEqual(writerPC, 0x123B80)
                XCTAssertEqual(before, 0x7D29_5A14)
                XCTAssertEqual(after, 0x123C00)
                XCTAssertEqual(registers[1], 0x123C00)
                XCTAssertEqual(cpu.gpr[1], 0x123BC0)
                print("DR2 code write pc=\(String(writerPC, radix: 16)) before=\(String(before, radix: 16)) after=\(String(after, radix: 16)) regs=\(registers.map { String($0, radix: 16) })")
            }
        }
        XCTAssertEqual(entryWord, 0x7D29_5A14)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(recursiveEntries, 11778)
        XCTAssertEqual(recursiveCalls, recursiveEntries - 1)
        print("DR2 recursive entries=\(recursiveEntries) first call:\n" + firstCallTrace.joined(separator: "\n"))
        print("DR2 successor entryWord=\(String(describing: entryWord)) tail:\n" + tail.joined(separator: "\n"))
        XCTAssertTrue(passedOriginalFault)
        XCTAssertEqual(fault?.0, 0x700)
        XCTAssertEqual(fault?.1, 0x123BC0)
        XCTAssertEqual(fault?.2, 0x80000)
        print("DR2 identity fault instruction=\(String(try machine.bus.read(0x123BC0), radix: 16))")
        print("DR2 identity retired=\(cpu.retired) pc=\(String(cpu.pc, radix: 16)) firstException=\(String(describing: fault)) console=\(String(decoding: client.consoleOutput.suffix(1024), as: UTF8.self))")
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
