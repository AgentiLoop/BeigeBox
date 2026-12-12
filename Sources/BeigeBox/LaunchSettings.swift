import AppKit
import BeigeBoxCore

/// What the live window's Machine and Disk menus and toolbar choose: the command-line options
/// a run starts with. A machine cannot change its ROM, memory or drives while it runs, so a
/// change applies at the next Start, which relaunches BeigeBox with these options (the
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
    var jit = true
    var hostRoutines = false
    var graphics = "mach"
    /// `BEIGEBOX_DISPLAY`: "" (the 21-inch display), "hd" or "xhd".
    var display = ""
    var network = true
    /// `--nvram`: the file the machine's NVRAM is loaded from and written back to; none
    /// starts every run with empty NVRAM.
    var nvram: String?
    /// Options no menu sets (`--boot-args`, `--disk-unit`, …), passed on unchanged.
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
        ramMiB = take("--ram-mib").flatMap(Int.init) ?? 64
        cpuSpeed = take("--cpu-speed") ?? "1"
        jit = take("--jit") == "on"
        hostRoutines = take("--host-routines").map { $0 != "none" } ?? false
        graphics = take("--graphics") ?? (options["--mach64"] == "off" ? "direct" : "mach")
        network = take("--ethernet") != "off"
        display = environment["BEIGEBOX_DISPLAY"]?.lowercased() ?? ""
        nvram = take("--nvram") ?? environment["BEIGEBOX_NVRAM"]
        other = rest
    }

    /// The command line of a live run with these settings.
    var arguments: [String] {
        var args: [String] = []
        if let rom { args += ["--rom", rom] }
        args += ["--ram-mib", String(ramMiB), "--cpu-speed", cpuSpeed, "--jit", jit ? "on" : "off",
                 "--host-routines", hostRoutines ? "all" : "none", "--graphics", graphics]
        if let disk { args += ["--disk", disk] }
        if let physicalCD { args += ["--physical-cdrom", physicalCD] } else if let cdrom { args += ["--cdrom", cdrom] }
        if let nvram { args += ["--nvram", nvram] }
        var other = self.other
        if !network { other["--ethernet"] = "off" } else if other["--ethernet"] == nil { other["--ethernet"] = "shared" }
        // A blank disk is made only for the image it was asked for.
        if other["--new-disk-mib"] != nil, let disk, FileManager.default.fileExists(atPath: disk) { other["--new-disk-mib"] = nil }
        for key in other.keys.sorted() { args += [key, other[key]!] }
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
        words.removeAll { $0 == "--display" || $0 == "--survey" }
        var options: [String: String] = [:], index = 0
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

    var cdName: String? {
        if let physicalCD { return URL(fileURLWithPath: physicalCD).lastPathComponent }
        return cdrom.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    private static let key = "LaunchSettings"

    static var saved: LaunchSettings? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(LaunchSettings.self, from: $0) }
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    /// Start BeigeBox again with these settings, then call `started` (which quits this one).
    func launch(then started: @escaping @MainActor @Sendable () -> Void) throws {
        var environment = ProcessInfo.processInfo.environment
        environment["BEIGEBOX_DISPLAY"] = display.isEmpty ? nil : display
        environment["BEIGEBOX_NVRAM"] = nil // `--nvram` says which file, or none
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
