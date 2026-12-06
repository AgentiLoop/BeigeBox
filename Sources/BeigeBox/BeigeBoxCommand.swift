import Foundation
import CryptoKit
import Metal
import BeigeBoxCore

@main
@MainActor
struct BeigeBoxCommand {
    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("BeigeBox: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args == ["--help"] {
            print("""
            BeigeBox — original Swift Beige Power Macintosh G3 emulator (bring-up stage)
            Usage: BeigeBox --rom PATH [--steps N] [--ram-mib N] [--trace N] [--survey]
              --steps N    bounded execution budget, default 1000000 (1...100000000)
              --ram-mib N  zero-filled RAM, default 64 (1...768)
              --trace N    print first N attempted instructions, default 0 (0...10000)
              --survey     log unmapped accesses instead of stopping (reads = all ones,
                           writes dropped); a bring-up map of missing devices, NOT emulation
            Host video diagnostics (standalone; cannot be combined with ROM options):
              --video-test        open labeled Metal test pattern; close window or Command-Q to exit
              --video-self-test   verify GPU-rendered pixels without opening a window
              --video-smoke-test  verify pixels, then show three frames and close automatically
            No Mac OS boot, disk, guest display, or audio support yet. ROMs are read-only.
            Exit: 0 = budget exhausted (not boot success), 1 = input error, 2 = emulation stopped.
            Video diagnostics: 0 = completed, 1 = unavailable GPU or diagnostic failure.
            """)
            return
        }
        let videoModes = ["--video-test", "--video-self-test", "--video-smoke-test"]
        if args.contains(where: { videoModes.contains($0) }) {
            guard args.count == 1, videoModes.contains(args[0]) else {
                throw EmulationError.configuration("Video diagnostics require exactly one standalone mode")
            }
            guard let device = MTLCreateSystemDefaultDevice() else {
                throw EmulationError.configuration("No Metal device available")
            }
            print("BeigeBox | HOST Metal diagnostic | \(device.name) | NOT guest video or OS boot")
            let display = try MetalDisplay(device: device)
            if args[0] != "--video-test" { try display.selfTest() }
            if args[0] != "--video-self-test" { try display.runWindow(smokeTest: args[0] == "--video-smoke-test") }
            return
        }
        var options: [String: String] = [:]
        let survey = args.contains("--survey")
        let pairs = args.filter { $0 != "--survey" }
        var index = 0
        while index < pairs.count {
            let key = pairs[index]
            guard ["--rom", "--steps", "--ram-mib", "--trace"].contains(key),
                  index + 1 < pairs.count, options[key] == nil else {
                throw EmulationError.configuration("Invalid, missing, or repeated option: \(key); use --help")
            }
            options[key] = pairs[index + 1]
            index += 2
        }
        guard let path = options["--rom"] else { throw EmulationError.configuration("--rom PATH is required") }
        func number(_ key: String, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
            guard let text = options[key] else { return fallback }
            guard let value = Int(text), range.contains(value) else {
                throw EmulationError.configuration("\(key) must be in \(range)")
            }
            return value
        }
        let steps = try number("--steps", default: 1_000_000, range: 1...100_000_000)
        let ramMiB = try number("--ram-mib", default: 64, range: 1...768)
        let trace = try number("--trace", default: 0, range: 0...100_000_000)
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (attributes[.size] as? NSNumber)?.intValue == MemoryBus.romSize else {
            throw EmulationError.configuration("ROM must be exactly 4194304 bytes")
        }
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let machine = try Machine(rom: Array(data), ramSize: ramMiB * 1024 * 1024)
        let bus = machine.bus, cpu = machine.cpu
        if survey { bus.surveyLog = [:] }
        if ProcessInfo.processInfo.environment["BEIGEBOX_CUDA_TRACE"] != nil {
            machine.cuda.trace = { print("CUDA[\(machine.cpu.retired)]: \($0)") }
        }
        print("BeigeBox | PowerPC 750 bring-up | \(ramMiB) MiB RAM")
        if survey { print("SURVEY MODE: unmapped accesses are tolerated; results are NOT faithful emulation") }
        print("ROM: \(url.lastPathComponent) | header \(hex(try bus.read(MemoryBus.romBase)))")
        print("SHA-256: \(digest)")
        print("Reset PC: \(hex(cpu.pc)) | budget: \(steps)")
        let breakpoints = Set((ProcessInfo.processInfo.environment["BEIGEBOX_BREAK"] ?? "")
            .split(separator: ",").compactMap { UInt32($0.replacingOccurrences(of: "0x", with: ""), radix: 16) })
        var recent = [(UInt32, UInt32)](repeating: (0, 0), count: 32)
        var cursor = 0, executed = 0
        let started = Date()
        do {
            try machine.run(steps) { cpu in
                let instruction = (try? cpu.fetchInstruction()) ?? 0
                if breakpoints.contains(cpu.pc) { print("BREAK at \(hex(cpu.pc))"); dump(cpu) }
                recent[cursor] = (cpu.pc, instruction)
                cursor = (cursor + 1) & 31
                if executed < trace { print("\(hex(cpu.pc)): \(hex(instruction))") }
                executed += 1
            }
            print("Instruction budget exhausted; this is not a successful OS boot.")
        } catch {
            print("STOP: \(error)")
            print("Recent attempted instructions:")
            for k in 0..<32 { let (pc, instruction) = recent[(cursor + k) & 31]; print("  \(hex(pc)): \(hex(instruction))") }
            dump(cpu)
            summary(machine, started)
            report(bus)
            exit(2)
        }
        dump(cpu)
        summary(machine, started)
        report(bus)
    }

    static func summary(_ machine: Machine, _ started: Date) {
        let seconds = Date().timeIntervalSince(started)
        let cpu = machine.cpu
        print(String(format: "Elapsed %.2fs, %.1f MIPS", seconds, Double(cpu.retired) / max(seconds, 0.001) / 1e6))
        print("SRR0=\(hex(cpu.srr0)) SRR1=\(hex(cpu.srr1)) DAR=\(hex(cpu.dar)) DSISR=\(hex(cpu.dsisr)) SDR1=\(hex(cpu.sdr1)) HID0=\(hex(cpu.hid0)) DEC=\(hex(cpu.decrementer))")
        print("Exceptions: " + cpu.exceptionCounts.sorted { $0.key < $1.key }.map { "\(String(format: "0x%X", $0.key))×\($0.value)" }.joined(separator: " "))
        if !machine.cuda.log.isEmpty { print("CUDA packets: " + machine.cuda.log.suffix(12).joined(separator: " | ")) }
        if !machine.serialOutput.isEmpty {
            let text = machine.serialOutput.suffix(600).map { $0 >= 32 && $0 < 127 || $0 == 10 ? String(UnicodeScalar($0)) : String(format: "<%02X>", $0) }.joined()
            print("Serial output: \(text)")
        }
    }

    static func report(_ bus: MemoryBus) {
        guard let log = bus.surveyLog else { return }
        print("Survey: \(log.count) distinct unmapped accesses tolerated")
        for (access, count) in log.sorted(by: { $0.key < $1.key }) { print("  \(access) ×\(count)") }
    }

    static func dump(_ cpu: PowerPC750) {
        print("Retired: \(cpu.retired) | PC=\(hex(cpu.pc)) MSR=\(hex(cpu.msr)) CR=\(hex(cpu.cr))")
        print("LR=\(hex(cpu.lr)) CTR=\(hex(cpu.ctr)) XER=\(hex(cpu.xer))")
        for row in stride(from: 0, to: 32, by: 4) {
            print((row..<(row + 4)).map { "r\($0)=\(hex(cpu.gpr[$0]))" }.joined(separator: " "))
        }
    }
}
