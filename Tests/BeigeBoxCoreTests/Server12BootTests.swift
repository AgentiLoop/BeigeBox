import Foundation
import XCTest
@testable import BeigeBoxCore

final class Server12BootTests: XCTestCase {
    func testLocalKernelHandoff() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_SERVER12_IMAGE"] else {
            throw XCTSkip("Requires a local Mac OS X Server 1.2 CD image")
        }
        let machine = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 256 << 20)
        let url = URL(fileURLWithPath: path)
        try machine.attach(.cdrom, image: url, channel: 0)
        let (client, _) = try OpenFirmwareClient.boot(machine: machine, image: url, mode: .flat,
                                                      arguments: ProcessInfo.processInfo.environment["BEIGEBOX_SERVER12_ARGS"] ?? "/boot-disk:11,\\mach_kernel rd=cdrom")
        let cpu = machine.cpu
        defer {
            print(String(format: "STOP pc=%08X lr=%08X retired=%llu", cpu.pc, cpu.lr, cpu.retired))
            print("GPR", (0..<32).map { String(format: "r%d=%08X", $0, cpu.gpr[$0]) }.joined(separator: " "))
        }
        var programException: UInt32?
        cpu.exceptionHook = { vector, pc, status in
            if vector == 0x700 && programException == nil {
                programException = pc
                print(String(format: "PROGRAM pc=%08X status=%08X retired=%llu", pc, status, cpu.retired))
                print("TRAP GPR", (0..<32).map { String(format: "r%d=%08X", $0, cpu.gpr[$0]) }.joined(separator: " "))
                print(String(format: "TRAP lr=%08X", cpu.lr))
                var frame = cpu.gpr[1]
                for _ in 0..<12 {
                    guard let next = try? cpu.load(frame, 4), next > frame,
                          let link = try? cpu.load(next + 8, 4) else { break }
                    print(String(format: "FRAME %08X lr=%08X", next, link))
                    frame = next
                }
                for register in [3, 4] {
                    let address = cpu.gpr[register]
                    let bytes = (0..<80).compactMap { try? cpu.load(address &+ UInt32($0), 1) }.map { UInt8($0) }
                    print("TRAP TEXT r\(register)", String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self))
                }
            }
        }
        var firmwareFailures: [String] = []
        client.log = { line in
            if line.contains("failed") || line.contains("not implemented") {
                firmwareFailures.append(line)
                print("OF", line)
            }
        }
        var rootModel: String?
        var console: [UInt8] = []
        var line: [UInt8] = []
        var driverHits: [UInt32: Int] = [:]
        let driverEntries: [UInt32: String] = [
            0x153F04: "AppleCuda probe", 0x153FD8: "AppleCuda init",
            0x158A28: "IOADBBus probe", 0x158B28: "IOADBBus init",
            0x15B8F0: "PPCKeyboard probe", 0x15B828: "PPCKeyboard kbdInit",
            0x15B71C: "PPCKeyboard interrupt", 0x203698: "IODeviceTreeBus probeBus",
            0x10B378: "autoconf", 0x10B444: "autoconf complete",
            0x1C4390: "configureThread", 0xC9B4: "vfs_mountroot", 0x77114: "ffs_mountroot"
        ]
        defer {
            for (address, name) in driverEntries.sorted(by: { $0.key < $1.key }) {
                print("DRIVER \(name) hits=\(driverHits[address, default: 0])")
            }
        }
        var keyInjected = false
        var keyTransitions: [UInt32] = []
        var rootMountResult: UInt32?
        var reachedUserMode = false
        var consoleRegistered = false
        var waitCallers = Set<UInt32>()
        let traceStartup = ProcessInfo.processInfo.environment["BEIGEBOX_SERVER12_TRACE_STARTUP"] == "1"
        var startupCalls = 0
        var tracePopconsole = 0
        var reportedSpurious = false
        // BEIGEBOX_SERVER12_SYMBOLS=PATH: "address name" lines (llvm-nm) of kernel functions
        // whose calls and results are printed, to follow a native display driver's shim calls.
        var tracedSymbols: [UInt32: String] = [:]
        if let symbols = ProcessInfo.processInfo.environment["BEIGEBOX_SERVER12_SYMBOLS"],
           let text = try? String(contentsOfFile: symbols, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: " ")
                if parts.count == 2, let address = UInt32(parts[0], radix: 16) { tracedSymbols[address] = String(parts[1]) }
            }
        }
        var pendingReturns: [(lr: UInt32, sp: UInt32, name: String)] = []
        var symbolCalls = 0
        func guestText(_ address: UInt32, limit: Int = 256) -> String {
            var bytes: [UInt8] = []
            for offset in 0..<limit {
                guard let value = try? cpu.load(address &+ UInt32(offset), 1), value != 0 else { break }
                bytes.append(UInt8(truncatingIfNeeded: value))
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        let budget = UInt64(ProcessInfo.processInfo.environment["BEIGEBOX_SERVER12_STEPS"] ?? "2000000000") ?? 2_000_000_000
        var drawsReported = UInt64(0)
        while cpu.retired < budget && programException == nil && !client.exited {
            if traceStartup && cpu.retired / 10_000_000 != drawsReported {
                drawsReported = cpu.retired / 10_000_000
                let km = (try? cpu.load(0x2D18E4, 4)) ?? 0
                print(String(format: "DRAWS retired=%lluM draws=%llu km=%08X state=%u text=%08X alert=%08X basic=%08X mode=%u ready=%u",
                             cpu.retired / 1_000_000, machine.video.drawCount, km,
                             km == 0 ? 0 : ((try? cpu.load(km &+ 276, 4)) ?? 99),
                             km == 0 ? 0 : ((try? cpu.load(km &+ 268, 4)) ?? 0),
                             km == 0 ? 0 : ((try? cpu.load(km &+ 272, 4)) ?? 0),
                             (try? cpu.load(0x2D18E8, 4)) ?? 0, (try? cpu.load(0x2D18EC, 4)) ?? 0,
                             (try? cpu.load(0x27E3F8, 4)) ?? 0))
            }
            if !keyInjected && cpu.retired >= 400_000_000 && driverHits[0x15B828, default: 0] > 0 {
                machine.cuda.key(0, down: true)
                machine.cuda.key(0, down: false)
                keyInjected = true
            }
            try machine.run(100_000) { cpu in
                if cpu.msr & 0x4000 != 0 {
                    if !reachedUserMode { print(String(format: "USER pc=%08X retired=%llu", cpu.pc, cpu.retired)) }
                    reachedUserMode = true
                    if tracePopconsole > 0 && tracePopconsole < 400 && Int32(bitPattern: cpu.gpr[0]) >= 0, (try? cpu.load(cpu.pc, 4)) == 0x44000002 {
                        print(String(format: "POP sc r0=%d r3=%08X r4=%08X r5=%08X pc=%08X", Int32(bitPattern: cpu.gpr[0]), cpu.gpr[3], cpu.gpr[4], cpu.gpr[5], cpu.pc))
                        tracePopconsole += 1
                    }
                    if traceStartup && startupCalls < 1000 && [4, 5, 59].contains(cpu.gpr[0]),
                       (try? cpu.load(cpu.pc, 4)) == 0x44000002 {
                        if cpu.gpr[0] == 4 {
                            print(String(format: "STARTUP write fd=%u text=%@ retired=%llu", cpu.gpr[3], guestText(cpu.gpr[4], limit: min(Int(cpu.gpr[5]), 512)), cpu.retired))
                        } else {
                            let path = guestText(cpu.gpr[3])
                            if cpu.gpr[0] == 59 && path.hasSuffix("popconsole") { tracePopconsole = 1 }
                            print(String(format: "STARTUP %@ path=%@ retired=%llu", cpu.gpr[0] == 59 ? "exec" : "open", path, cpu.retired))
                        }
                        startupCalls += 1
                    }
                    return
                }
                if !tracedSymbols.isEmpty && cpu.pc == 0x20FDA8 {
                    var lines = 0, last = "", repeats = 0
                    machine.bus.accessHook = { address, width, write, value in
                        guard lines < 6000 else { return }
                        let line = String(format: "%@%d %08X = %08X pc=%08X", write ? "W" : "R", width * 8, address, value, cpu.pc)
                        if line == last { repeats += 1; return }
                        if repeats > 0 { print("MMIO   (repeated \(repeats) more times)") }
                        repeats = 0; last = line; lines += 1
                        print("MMIO", line)
                    }
                }
                if !tracedSymbols.isEmpty && (cpu.pc == 0x20CBEC || cpu.pc == 0x20CC0C) { machine.bus.accessHook = nil }
                if !tracedSymbols.isEmpty && symbolCalls < 4000 {
                    if let last = pendingReturns.last, last.lr == cpu.pc, last.sp == cpu.gpr[1] {
                        print(String(format: "SHIM   %@ -> %08X", last.name, cpu.gpr[3]))
                        pendingReturns.removeLast()
                    }
                    if let name = tracedSymbols[cpu.pc] {
                        symbolCalls += 1
                        print(String(format: "SHIM %@(%08X, %08X \"%@\", %08X, %08X, %08X) lr=%08X retired=%llu", name, cpu.gpr[3], cpu.gpr[4],
                                     guestText(cpu.gpr[4], limit: 40), cpu.gpr[5], cpu.gpr[6], cpu.gpr[7], cpu.lr, cpu.retired))
                        pendingReturns.append((cpu.lr, cpu.gpr[1], name))
                    }
                }
                if traceStartup && startupCalls < 1000 {
                    switch cpu.pc {
                    case 0x20C4FC, 0x20C56C, 0x20C584, 0x20C590, 0x20CBEC, 0x20CC0C:
                        print(String(format: "NDRV pc=%08X r3=%08X r20=%08X retired=%llu", cpu.pc, cpu.gpr[3], cpu.gpr[20], cpu.retired))
                    case 0x1500A8, 0x1501D0, 0x150260:
                        var className = ""
                        if let isa = try? cpu.load(cpu.gpr[5], 4), let name = try? cpu.load(isa &+ 8, 4) { className = guestText(name, limit: 64) }
                        print(String(format: "DISPLAY pc=%08X self=%08X display=%08X class=%@ lr=%08X retired=%llu", cpu.pc, cpu.gpr[3], cpu.gpr[5], className, cpu.lr, cpu.retired))
                        var frame = cpu.gpr[1]
                        for _ in 0..<14 {
                            guard let next = try? cpu.load(frame, 4), next > frame,
                                  let link = try? cpu.load(next + 8, 4) else { break }
                            print(String(format: "DISPLAY FRAME %08X lr=%08X", next, link))
                            frame = next
                        }
                    case 0x14F404, 0x1506C4, 0x150770, 0x1507D8:
                        print(String(format: "STARTUP console pc=%08X r3=%08X r4=%08X r5=%08X r6=%08X ctr/lr=%08X state=%u retired=%llu",
                                     cpu.pc, cpu.gpr[3], cpu.gpr[4], cpu.gpr[5], cpu.gpr[6], cpu.lr,
                                     cpu.pc == 0x1506C4 ? ((try? cpu.load(cpu.gpr[3] &+ 276, 4)) ?? 99) : 0, cpu.retired))
                        startupCalls += 1
                    case 0x14F668:
                        print(String(format: "STARTUP kmioctl cmd=%08X data=%08X km=%08X basic=%08X mode=%u retired=%llu",
                                     cpu.gpr[4], cpu.gpr[5], (try? cpu.load(0x2D18E4, 4)) ?? 0,
                                     (try? cpu.load(0x2D18E8, 4)) ?? 0, (try? cpu.load(0x2D18EC, 4)) ?? 0, cpu.retired))
                        startupCalls += 1
                    case 0xAC390, 0xAC85C:
                        print(String(format: "STARTUP %@ proc=%08X retired=%llu", cpu.pc == 0xAC390 ? "exit" : "wait4", cpu.gpr[3], cpu.retired))
                        startupCalls += 1
                    default: break
                    }
                }
                if cpu.pc == 0x7729C {
                    rootMountResult = cpu.gpr[3]
                    print("ROOT MOUNT result", cpu.gpr[3])
                }
                if consoleRegistered && cpu.pc == 0xEA644 && waitCallers.count < 32 && waitCallers.insert(cpu.lr).inserted {
                    print(String(format: "WAIT event=%08X caller=%08X retired=%llu", cpu.gpr[3], cpu.lr, cpu.retired))
                    var frame = cpu.gpr[1]
                    for _ in 0..<10 {
                        guard let next = try? cpu.load(frame, 4), next > frame,
                              let link = try? cpu.load(next + 8, 4) else { break }
                        print(String(format: "WAIT FRAME %08X lr=%08X", next, link))
                        frame = next
                    }
                }
                if cpu.pc == 0x15B538 {
                    keyTransitions.append(cpu.gpr[3])
                    print("KEY transition", cpu.gpr[3], cpu.gpr[4])
                }
                if let name = driverEntries[cpu.pc] {
                    driverHits[cpu.pc, default: 0] += 1
                    if driverHits[cpu.pc] == 1 {
                        print(String(format: "DRIVER %@ pc=%08X retired=%llu", name, cpu.pc, cpu.retired))
                    }
                }
                // These symbols belong to the kernel shipped on the local Server 1.2 CD.
                if cpu.pc == 0x224BB4 && rootModel == nil {
                    guard let pointer = try? cpu.load(cpu.gpr[1] + 60, 4) else { return }
                    var bytes: [UInt8] = []
                    for offset: UInt32 in 0..<64 {
                        guard let value = try? cpu.load(pointer + offset, 1) else { break }
                        let byte = UInt8(value)
                        if byte == 0 { break }
                        bytes.append(byte)
                    }
                    rootModel = String(decoding: bytes, as: UTF8.self)
                    print("MODEL", rootModel ?? "<missing>")
                }
                if cpu.pc == 0x14CA08 {
                    let byte = UInt8(truncatingIfNeeded: cpu.gpr[3])
                    console.append(byte)
                    line.append(byte)
                    if byte == 10 || line.count == 256 {
                        if String(decoding: line, as: UTF8.self).contains("Registering: kmDevice0") { consoleRegistered = true }
                        if traceStartup && !reportedSpurious && String(decoding: line, as: UTF8.self).contains("HEATHROW INT") {
                            reportedSpurious = true
                            print(machine.diagnostics().split(separator: "\n").filter { $0.contains("Heathrow") || $0.contains("ATI: ") || $0.contains("IDE") }.joined(separator: "\n"))
                        }
                        print("KERNEL", String(decoding: line, as: UTF8.self))
                        line.removeAll(keepingCapacity: true)
                    }
                }
            }
        }
        let output = String(decoding: console, as: UTF8.self)
        print("SERVER12 retired=\(cpu.retired) pc=\(String(cpu.pc, radix: 16))")
        if traceStartup, let state = machine.video.displayState() {
            var histogram: [UInt8: Int] = [:]
            for y in 0..<state.height { for x in 0..<state.width { histogram[machine.video.vram[state.start + y * state.pitch + x], default: 0] += 1 } }
            print("VIDEO \(state.width)x\(state.height) depth \(state.depth) start \(state.start) pitch \(state.pitch) mask \(state.dacMask) eightBit \(state.eightBitDAC)")
            print("VIDEO pixels", histogram.sorted { $0.value > $1.value }.prefix(6).map { "\($0.key):\($0.value)" }.joined(separator: " "))
            print("VIDEO palette", [0, 1, 2, 127, 254, 255].map { i in "\(i)=\(state.palette[i * 3]),\(state.palette[i * 3 + 1]),\(state.palette[i * 3 + 2])" }.joined(separator: " "))
            print(String(format: "VIDEO console fb=%08X w=%u h=%u rowbytes=%u", (try? cpu.load(0x2D1908, 4)) ?? 0, (try? cpu.load(0x2D18F4, 4)) ?? 0, (try? cpu.load(0x2D18F8, 4)) ?? 0, (try? cpu.load(0x2D18FC, 4)) ?? 0))
        }
        if traceStartup {
            print(String(format: "STARTUP final km=%08X basic=%08X mode=%u draws=%llu",
                         (try? cpu.load(0x2D18E4, 4)) ?? 0, (try? cpu.load(0x2D18E8, 4)) ?? 0,
                         (try? cpu.load(0x2D18EC, 4)) ?? 0, machine.video.drawCount))
        }
        if !line.isEmpty { print("KERNEL", String(decoding: line, as: UTF8.self)) }
        XCTAssertEqual(rootModel, "AAPL,Gossamer", "The serialized device tree must retain the firmware model")
        XCTAssertTrue(output.contains("Kernel Release 5.6:"), "The kernel must advance beyond platform detection")
        XCTAssertTrue(output.contains("Registering: Cuda"), "The mac-io bus must enumerate CUDA")
        XCTAssertTrue(output.contains("Registering: ADBBus"), "CUDA must discover the ADB bus")
        XCTAssertTrue(output.contains("Registering: PPCKeyboard0"), "The ADB keyboard must register")
        XCTAssertFalse(output.contains("No Keyboard Found"), output)
        XCTAssertTrue(output.contains("Registering: Display0   [ATY,mach64_3DUPro]"),
                      "The disk's Rage Pro driver must initialize and register the display; when it fails the console is left on the serial port")
        XCTAssertFalse(output.contains("HEATHROW INT"), "The kernel must not be shown interrupts it has not enabled")
        XCTAssertEqual(machine.video.displayState()?.dacMask, 0xFF, "The display driver must leave the pixel mask open")
        XCTAssertTrue(keyInjected)
        XCTAssertEqual(keyTransitions, [0, 0x80], "The guest keyboard_updown handler must receive key down and up in order")
        XCTAssertGreaterThan(driverHits[0x15B71C, default: 0], 0, "The guest must service the keyboard event")
        XCTAssertTrue(output.contains("root on sd0"), "Boot arguments must select the CD without a root-device prompt")
        XCTAssertEqual(rootMountResult, 0, "The guest must mount the CD's UFS root successfully")
        XCTAssertTrue(reachedUserMode, "Startup must enter user mode after mounting root")
        XCTAssertFalse(output.lowercased().contains("panic"), output)
        XCTAssertNil(programException)
        XCTAssertFalse(client.exited)
        XCTAssertFalse(firmwareFailures.contains { $0.contains("Forth string too long") })
        // This is a kernel-handoff regression, not proof of installer readiness.
    }
}
