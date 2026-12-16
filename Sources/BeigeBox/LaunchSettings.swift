import AppKit
import BeigeBoxCore

/// What the live window's menus and toolbar choose: the command-line options
/// a run starts with. CD/DVD discs can change live; ROM, memory and drive connections
/// apply at the next Start, which relaunches BeigeBox with these options (the
/// arrangement of ../MacXT's "Applies on Next Start" settings). They are kept in the user
/// defaults, which is what BeigeBox.app opens with.
struct LaunchSettings: Codable, Equatable {
    var rom: String?
    var disk: String?
    /// A CD image on IDE, or a data CD/DVD in a drive of this Mac (`--physical-cdrom`).
    var cdrom: String?
    var physicalCD: String?
    var ramMiB = 256
    var cpuSpeed = "1"
    /// `BEIGEBOX_TURBO`; optional so settings saved before the Turbo menu still decode.
    var turbo: Int?
    var turboLevel: Int { Self.turboModes.first { $0.0 == turbo }?.0 ?? 0 }
    static let turboModes = [(0, "Normal"), (1, "I/O Boost"), (2, "Full CPU (Real-Time)")]
    var jit = true
    var hostRoutines = false
    var graphics = "mach"
    /// `BEIGEBOX_DISPLAY`: "" (the 21-inch display), "hd" or "xhd".
    var display = ""
    var network = true
    /// `--nvram`: the file the machine's NVRAM is loaded from and written back to; none
    /// starts every run with empty NVRAM.
    var nvram: String?
    /// The CD image goes on the MESH SCSI bus as ID 3 (`--scsi-cdrom`) instead of IDE.
    var scsiCD: Bool?
    /// `--survey`: log unmapped accesses instead of stopping.
    var survey: Bool?
    /// `BEIGEBOX_SERIAL`: the file the guest's serial output is saved to.
    var serial: String?
    /// Options set through `other` by the Drives, Boot and Network menus (`--disk-unit`,
    /// `--cdrom-channel`, `--boot-device`, `--direct-boot`, `--boot-args`, `--ethernet IF`, …)
    /// and any others typed in Command-Line Options, passed on unchanged.
    var other: [String: String] = [:]

    static let memorySizes = [64, 128, 256, 512, 768]
    static let cpuSpeeds = ["1", "1.5", "2", "4.5", "8"]
    static let graphicsModes = [("mach", "Mach64 Engine"), ("standard", "Standard"), ("direct", "Direct")]
    static let displays = [("", "BeigeBox 21\""), ("hd", "BeigeBox HD"), ("xhd", "BeigeBox XHD")]
    /// Options that belong to one run, not to the machine.
    private static let notKept: Set<String> = ["--steps", "--screenshot", "--trace", "--mach64"]

    init() {}

    /// The settings of a run started with these options.
    init(options: [String: String], environment: [String: String]) {
        var rest = options.filter { !Self.notKept.contains($0.key) }
        func take(_ key: String) -> String? { rest.removeValue(forKey: key) }
        rom = take("--rom")
        disk = take("--disk")
        cdrom = take("--cdrom")
        physicalCD = take("--physical-cdrom")
        if let scsi = take("--scsi-cdrom") { cdrom = scsi; scsiCD = true }
        if cdrom == "none" && scsiCD == true { cdrom = nil }
        if rest["--cdrom-channel"] == "scsi" { scsiCD = true; rest["--cdrom-channel"] = nil }
        survey = take("--survey") != nil ? true : nil
        serial = environment["BEIGEBOX_SERIAL"]
        ramMiB = take("--ram-mib").flatMap(Int.init) ?? 64
        turbo = environment["BEIGEBOX_TURBO"].flatMap(Int.init)
        cpuSpeed = take("--cpu-speed") ?? "1"
        jit = take("--jit") == "on"
        hostRoutines = take("--host-routines").map { $0 != "none" } ?? false
        graphics = take("--graphics") ?? (options["--mach64"] == "off" ? "direct" : "mach")
        network = take("--ethernet") != "off"
        display = environment["BEIGEBOX_DISPLAY"]?.lowercased() ?? ""
        nvram = take("--nvram") ?? environment["BEIGEBOX_NVRAM"]
        other = rest
    }

    /// Options a media patch boots with (`MediaPatch.launch`), set for the next Start.
    mutating func apply(launch options: [String: String]) {
        for (key, value) in options {
            switch key {
            case "--ram-mib": ramMiB = Int(value) ?? ramMiB
            case "--cpu-speed": cpuSpeed = value
            case "--jit": jit = value == "on"
            case "--graphics": graphics = value
            default: other[key] = value
            }
        }
    }

    /// A documented way to run one system (README "Running each system", Docs/Radeon7000.md).
    /// Paths are relative to the repository; a disk, CD or NVRAM file that is not there
    /// leaves the current choice alone, and nil keeps whatever disk or CD is chosen.
    struct Preset {
        let title: String
        let rom: String
        var ramMiB = 256
        var cpuSpeed = "1"
        var videoCard = "mach64"
        var display = ""
        var network = true
        var disk: String?
        var cdrom: String?
        var nvram: String?
        /// `--direct-boot flat` with these `--boot-args`.
        var directBootArgs: String?
    }

    private static let romV3 = "roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM"
    private static let tigerArgs = "/boot-disk:3,\\mach_kernel -v -f rd=disk0s3"
    static let presets = [
        Preset(title: "Mac OS 8.1 – 9.2.2", rom: romV3, display: "xhd"),
        Preset(title: "Rhapsody DR2", rom: "roms/1997-11 - 79D68D63 - Power Mac G3 desktop.ROM", cpuSpeed: "4.5",
               network: false, disk: "disks/RhapsodyDR2-macside-1GiB.img",
               cdrom: "cds/rhapsody_dr2_ppc-desktop-fixed.iso", nvram: "disks/RhapsodyDR2-macside-1GiB.nvram"),
        Preset(title: "Mac OS X Server 1.2v3", rom: romV3, cpuSpeed: "4.5",
               disk: "disks/MacOSXServer12-installed.img", nvram: "disks/MacOSXServer12-installed.nvram"),
        Preset(title: "Mac OS X 10.4 Tiger", rom: romV3, ramMiB: 512, cpuSpeed: "4.5", directBootArgs: tigerArgs),
        Preset(title: "Mac OS X 10.4.11 Tiger (Radeon 7000)", rom: romV3, ramMiB: 512, cpuSpeed: "4.5",
               videoCard: "radeon7000", directBootArgs: tigerArgs)]

    /// Set everything a preset decides for the next Start; boot options it does not use are cleared.
    mutating func apply(_ preset: Preset) {
        func existing(_ path: String?) -> String? {
            path.map(Self.absolutePath).flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        }
        rom = existing(preset.rom) ?? rom
        ramMiB = preset.ramMiB
        cpuSpeed = preset.cpuSpeed
        jit = true
        hostRoutines = false
        graphics = "mach"
        display = preset.display
        network = preset.network
        if let disk = existing(preset.disk) { self.disk = disk }
        if let cd = existing(preset.cdrom) { cdrom = cd; physicalCD = nil; scsiCD = nil }
        if preset.nvram != nil { nvram = existing(preset.nvram) ?? nvram }
        survey = nil
        for key in ["--direct-boot", "--boot-args", "--boot-device", "--boot-file", "--boot-command",
                    "--verbose-boot", "--disk-unit", "--cdrom-channel", "--new-disk-mib", "--ethernet"] {
            other[key] = nil
        }
        other["--video-card"] = preset.videoCard == "mach64" ? nil : preset.videoCard
        if let args = preset.directBootArgs {
            other["--direct-boot"] = "flat"
            other["--boot-args"] = args
        }
    }

    /// The command line of a live run with these settings.
    var arguments: [String] {
        var args: [String] = []
        if let rom { args += ["--rom", rom] }
        args += ["--ram-mib", String(ramMiB), "--cpu-speed", cpuSpeed, "--jit", jit ? "on" : "off",
                 "--host-routines", hostRoutines ? "all" : "none", "--graphics", graphics]
        if let disk { args += ["--disk", disk] }
        var other = self.other
        if let physicalCD { args += ["--physical-cdrom", physicalCD] } else if let cdrom { args += [scsiCD == true ? "--scsi-cdrom" : "--cdrom", cdrom] }
        if scsiCD == true {
            other["--cdrom-channel"] = physicalCD == nil ? nil : "scsi"
            if physicalCD == nil && cdrom == nil { args += ["--scsi-cdrom", "none"] }
        }
        if disk == nil { other["--disk-unit"] = nil }
        if let nvram { args += ["--nvram", nvram] }
        if !network { other["--ethernet"] = "off" } else if other["--ethernet"] == nil { other["--ethernet"] = "shared" }
        // A blank disk is made only for the image it was asked for.
        if other["--new-disk-mib"] != nil, let disk, FileManager.default.fileExists(atPath: disk) { other["--new-disk-mib"] = nil }
        for (key, value) in other.sorted(by: { $0.key < $1.key }) { args += [key, value] }
        if survey == true { args.append("--survey") }
        let paths: Set<String> = ["--rom", "--disk", "--nvram", "--cdrom", "--scsi-cdrom", "--physical-cdrom", "--usb-storage"]
        for index in args.indices where paths.contains(args[index]) && index + 1 < args.count {
            if args[index] == "--scsi-cdrom" && args[index + 1] == "none" { continue }
            args[index + 1] = URL(fileURLWithPath: (args[index + 1] as NSString).expandingTildeInPath).path
        }
        return args + ["--steps", "100000000000000", "--display"]
    }

    /// The options a person would type for these settings, quoted for a shell: what the
    /// Command-Line Options window shows and edits.
    var commandLine: String {
        arguments.dropLast(3).map { word in
            word.allSatisfy { $0.isLetter || $0.isNumber || "-_./=:,+@".contains($0) } ? word
                : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    /// Options typed as on a command line (quotes and backslashes as in a shell), checked
    /// against the ones BeigeBox takes. `--survey` and `--display` take no value and are left out.
    static func parse(_ text: String) throws -> [String: String] {
        var words: [String] = [], word = "", quote: Character?, escaped = false, inWord = false
        for c in text {
            if escaped { word.append(c); escaped = false; continue }
            if c == "\\" && quote != "'" { escaped = true; inWord = true; continue }
            if let q = quote {
                if c == q { quote = nil } else { word.append(c) }
            } else if c == "'" || c == "\"" {
                quote = c; inWord = true
            } else if c.isWhitespace {
                if inWord { words.append(word); word = ""; inWord = false }
            } else {
                word.append(c); inWord = true
            }
        }
        guard quote == nil else { throw EmulationError.configuration("A quote is not closed") }
        if inWord { words.append(word) }
        words.removeAll { $0 == "--display" }
        var options: [String: String] = [:], index = 0
        if words.contains("--survey") { options["--survey"] = "on"; words.removeAll { $0 == "--survey" } }
        while index < words.count {
            let key = words[index]
            guard BeigeBoxCommand.optionNames.contains(key) else { throw EmulationError.configuration("Unknown option: \(key)") }
            guard index + 1 < words.count else { throw EmulationError.configuration("\(key) needs a value") }
            guard options[key] == nil else { throw EmulationError.configuration("\(key) is given twice") }
            options[key] = words[index + 1]
            index += 2
        }
        guard options["--rom"] != nil else { throw EmulationError.configuration("--rom PATH is required") }
        return options
    }

    /// This Mac's Ethernet and Wi-Fi interfaces, for bridging (`--ethernet IF`).
    static var networkInterfaces: [String] {
        var names: Set<String> = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var next = list
        while let entry = next {
            let name = String(cString: entry.pointee.ifa_name)
            if name.hasPrefix("en") { names.insert(name) }
            next = entry.pointee.ifa_next
        }
        return names.sorted { $0.count != $1.count ? $0.count < $1.count : $0 < $1 }
    }

    var cdName: String? {
        if let physicalCD { return URL(fileURLWithPath: physicalCD).lastPathComponent }
        return cdrom.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    private static let key = "LaunchSettings"

    private static func absolutePath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        var base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        if !expanded.hasPrefix("/"), base.path == "/", Bundle.main.bundleURL.pathExtension == "app" {
            let build = Bundle.main.bundleURL.deletingLastPathComponent()
            let project = build.deletingLastPathComponent()
            if build.lastPathComponent == ".build",
               FileManager.default.fileExists(atPath: project.appendingPathComponent("Package.swift").path) {
                base = project
            }
        }
        return URL(fileURLWithPath: expanded, relativeTo: base).standardizedFileURL.path
    }

    private var absolutePaths: LaunchSettings {
        var settings = self
        settings.rom = rom.map(Self.absolutePath)
        settings.disk = disk.map(Self.absolutePath)
        settings.cdrom = cdrom.map(Self.absolutePath)
        settings.physicalCD = physicalCD.map(Self.absolutePath)
        settings.nvram = nvram.map(Self.absolutePath)
        settings.serial = serial.map(Self.absolutePath)
        if let usb = other["--usb-storage"] { settings.other["--usb-storage"] = Self.absolutePath(usb) }
        return settings
    }

    static var saved: LaunchSettings? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(LaunchSettings.self, from: $0) }?.absolutePaths
    }

    func save() {
        if let data = try? JSONEncoder().encode(absolutePaths) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    /// Start BeigeBox again with these settings, then call `started` (which quits this one).
    func launch(then started: @escaping @MainActor @Sendable () -> Void) throws {
        var environment = ProcessInfo.processInfo.environment
        environment["BEIGEBOX_DISPLAY"] = display.isEmpty ? nil : display
        environment["BEIGEBOX_NVRAM"] = nil // `--nvram` says which file, or none
        environment["BEIGEBOX_TURBO"] = String(turboLevel)
        environment["BEIGEBOX_SERIAL"] = serial
        if Bundle.main.bundleURL.pathExtension == "app" {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.arguments = arguments
            configuration.environment = environment
            configuration.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
                Task { @MainActor in started() }
            }
        } else {
            let process = Process()
            process.executableURL = Bundle.main.executableURL
            process.arguments = arguments
            process.environment = environment
            try process.run()
            Task { @MainActor in started() }
        }
    }
}
