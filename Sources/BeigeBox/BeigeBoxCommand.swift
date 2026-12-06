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
        let trace = try number("--trace", default: 0, range: 0...10_000)
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (attributes[.size] as? NSNumber)?.intValue == MemoryBus.romSize else {
            throw EmulationError.configuration("ROM must be exactly 4194304 bytes")
        }
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let bus = try MemoryBus(ramSize: ramMiB * 1024 * 1024, rom: Array(data))
        let bridge = Grackle()
        let heathrow = Heathrow()
        try bridge.attachPCIConfiguration(device: 16, configuration: heathrow)
        let pciMemory = PCIMemorySpace()
        pciMemory.attach(heathrow)
        try bus.map(base: PCIMemorySpace.base, size: PCIMemorySpace.size, device: pciMemory)
        try bus.map(base: Grackle.base, size: Grackle.size, device: bridge)
        try bus.map(base: BoardRegisters.base, size: BoardRegisters.size, device: BoardRegisters())
        let cpu = PowerPC750(bus: bus)
        if survey { bus.surveyLog = [:] }
        print("BeigeBox | PowerPC 750 bring-up | \(ramMiB) MiB RAM")
        if survey { print("SURVEY MODE: unmapped accesses are tolerated; results are NOT faithful emulation") }
        print("ROM: \(url.lastPathComponent) | header \(hex(try bus.read(MemoryBus.romBase)))")
        print("SHA-256: \(digest)")
        print("Reset PC: \(hex(cpu.pc)) | budget: \(steps)")
        var recent: [(UInt32, UInt32)] = []
        do {
            for index in 0..<steps {
                let pc = cpu.pc
                let instruction = try cpu.fetchInstruction()
                if recent.count == 16 { recent.removeFirst() }
                recent.append((pc, instruction))
                if index < trace { print("\(hex(pc)): \(hex(instruction))") }
                try cpu.step()
            }
            print("Instruction budget exhausted; this is not a successful OS boot.")
        } catch {
            print("STOP: \(error)")
            print("Recent attempted instructions:")
            for (pc, instruction) in recent { print("  \(hex(pc)): \(hex(instruction))") }
            dump(cpu)
            report(bus)
            exit(2)
        }
        dump(cpu)
        report(bus)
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
