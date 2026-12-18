import Foundation
import AppKit
import CryptoKit
import Metal
import CoreGraphics
import ImageIO
import BeigeBoxCore

@main
@MainActor
struct BeigeBoxCommand {
    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data("BeigeBox: \(error)\n".utf8))
            if Bundle.main.bundleURL.pathExtension == "app", CommandLine.arguments.contains("--display") {
                let app = NSApplication.shared
                app.setActivationPolicy(.regular)
                app.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Could not start BeigeBox"
                alert.informativeText = "\(error)\n\nCheck the ROM and drive settings, then try Start again."
                alert.runModal()
                do {
                    try runAppWindow()
                    return
                } catch {
                    FileHandle.standardError.write(Data("BeigeBox: \(error)\n".utf8))
                }
            }
            exit(1)
        }
    }


    /// Opened as BeigeBox.app with no arguments, BeigeBox opens its window as ../MacXT does:
    /// no machine running yet, the toolbar and the menus showing the ROM,
    /// disks and settings last chosen (`LaunchSettings`), and Start running them.
    static func runAppWindow() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw EmulationError.configuration("No Metal device available") }
        let shared = GuestFrame()
        shared.finished = true // nothing to stop before Start
        let settings = LaunchSettings.saved ?? LaunchSettings()
        let display = try GuestDisplay(device: device, shared: shared, video: ATIRage(), settings: settings, idle: true)
        display.run()
    }

    /// Every option that takes a value (`--survey` and `--display` take none).
    nonisolated static let optionNames: Set<String> = ["--rom", "--steps", "--ram-mib", "--trace", "--screenshot", "--cdrom", "--disk", "--disk-unit", "--disk-mode", "--new-disk-mib", "--cdrom-channel", "--scsi-cdrom", "--physical-cdrom", "--ethernet", "--mach64", "--graphics", "--video-card", "--cpu-speed", "--cpus", "--jit", "--host-routines", "--boot-device", "--boot-file", "--boot-command", "--direct-boot", "--boot-args", "--verbose-boot", "--nvram", "--usb-storage"]

    /// `arguments` nil: the command line. `window`: run the machine in this window (Start),
    /// instead of opening one.
    static func run(_ arguments: [String]? = nil, in window: GuestDisplay? = nil) throws {
        if arguments == nil, CommandLine.arguments.count == 1, Bundle.main.bundleURL.pathExtension == "app" {
            try runAppWindow()
            return
        }
        let args = arguments ?? Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args == ["--help"] {
            print("""
            BeigeBox — original Swift Beige Power Macintosh G3 emulator (bring-up stage)
            Usage: BeigeBox --rom PATH [--steps N] [--ram-mib N] [--trace N] [--survey]
              --steps N    bounded execution budget, default 1000000 (1...100000000000000)
              --ram-mib N  zero-filled RAM, default 64 (1...768)
              --trace N    print first N attempted instructions, default 0 (0...10000)
              --cdrom PATH CD image (2048-byte sectors) on IDE channel 1 master (--cdrom-channel N)
              --scsi-cdrom PATH CD image as a SCSI CD-ROM (ID 3) on the MESH bus; none = empty drive
              --physical-cdrom DEVICE physical data CD/DVD, read-only, on IDE (--cdrom-channel N)
                           --cdrom-channel scsi selects SCSI ID 3 for a physical CD/DVD
                           use a path from --list-optical; cannot combine with CD image options
              --list-optical list inserted data CD/DVD media (standalone; no ROM needed)
              --disk PATH  hard-disk image on IDE channel 0 master (writable)
              --disk-unit 0|1  IDE disk unit: 0 master (default), 1 slave; requires --disk
              --disk-mode ssd|hdd  default: ssd. ssd reports a solid-state (non-rotating) disk
                           with multiword DMA, so the guest moves data by DBDMA instead of
                           PIO; hdd is the PIO-only disk
              --usb-storage PATH|/dev/diskN  a disk image, or a USB stick of this Mac (see
                           --list-usb), as a USB mass-storage device, read/write, on an OHCI
                           USB card in PCI slot device 13; ADB keyboard/mouse unchanged. A stick
                           is unmounted and held from macOS until BeigeBox quits; opening it
                           asks for an administrator. Its contents can be lost: back it up.
              --list-usb   list USB sticks that can be given to the guest (standalone)
              --boot-device PATH  explicit Open Firmware device/partition/file; no disk changes
              --boot-file TEXT    Open Firmware boot-file (requires --boot-device)
              --boot-command TEXT Open Firmware boot-command, default boot (requires --boot-device)
              --direct-boot flat|macho  skip the ROM's firmware: load the medium's
                           Apple_Rhapsody_Loader partition (Rhapsody / Mac OS X Server's
                           secondary loader) into RAM and enter it with the Open Firmware
                           client interface answered by the host (OpenFirmwareClient).
                           flat: pmBootSize bytes at pmBootAddr, entered at pmBootEntry, as
                           the firmware's partition boot does. macho: each Mach-O segment at
                           its vmaddr, entered at the LC_UNIXTHREAD pc. Uses the image given
                           by --scsi-cdrom, --cdrom or --disk. Runs interpreted (no JIT).
                           Rhapsody's loader stores to ROM space (0xFF80801C) after every
                           client call, which only --survey tolerates; see
                           Docs/RhapsodyDR2Boot.md for what it asks the firmware for.
                           BEIGEBOX_OF_PRETEND_INTERPRET=1 answers its Forth without
                           running any of it, to show what it does next.
              --boot-args TEXT    the client's argument string (r6/r7), e.g. '-v'
              --verbose-boot on|off  add/remove -v in the installed firmware loader's arguments
                           or direct-boot arguments. Omit to keep the existing setting.
                           Firmware boot requires initialized NVRAM; saved with --nvram.
              --nvram PATH  keep the 8 KiB NVRAM (Open Firmware settings, nvramrc) in this file:
                           loaded at the start, written back at a restart, a shutdown and the
                           end of the run (same as BEIGEBOX_NVRAM=PATH, which it overrides)
              --video-card mach64|rage128p|radeon7000|radeon7000-agp  display card, default mach64.
                           rage128p: experimental Rage 128 Pro in PCI slot 14, 32 MiB VRAM.
                           radeon7000: experimental Radeon 7000 Mac Edition (RV100, PCI)
                           in slot 15, 32 MiB VRAM; 2D engine and PIO command processor, no 3D.
                           radeon7000-agp: the same card in an emulated UniNorth AGP slot
                           (a Beige G3 has no AGP; added so Tiger's AGP driver can run).
                           Host direct-boot framebuffer supported; no expansion ROM supplied.
                           Native OS drivers and Tiger OpenGL/Quartz Extreme are unverified.
                           --graphics modes apply only to the onboard mach64.
              --graphics direct|standard|mach  drawing mode, default mach.
                           direct: guest software QuickDraw drawing.
                           standard: host-accelerated QuickDraw spans; software fallback.
                           mach: emulated Mach64 drawing engine.
                           Software modes bypass the verified ATI Graphics Accelerator 3.4
                           INIT in RAM; unsupported drivers requesting Mach64 stop explicitly.
                           No extensions or disk settings are changed.
              --mach64 on|off  legacy alias for --graphics mach|direct.
              --host-routines all|none|NAME[,NAME]  run known loops of guest code as host code,
                           default none. A loop is recognised by its exact instructions and
                           leaves the guest as the interpreter would. Names: \(GuestRoutines.catalogue.map(\.name).joined(separator: ", "))
              --jit on|off  compile guest code to host code instead of interpreting it,
                           default off. Same guest behaviour, instruction for instruction.
              --cpus 1|2|3|4  processors on the board, default 1. Like the AGP slot, this is a
                           convenience the real Beige G3 lacks: the others are started by Mac
                           OS X 10.4.11 (direct boot) only, and take turns with the first on
                           one host thread (Docs/Multiprocessor.md).
              --cpu-speed 1|1.5|2|4.5|8  guest processor speed, default 1: 33.41 million instructions
                           a guest second; 2 is 66.82 million. The guest's clock, sound and
                           devices keep real time; the host does the extra work. 4.5 (150.35
                           million) and 8 (267.28 million) are for Mac OS X Server: its kernel
                           times a loop of 11.25 million instructions against a VIA timer that
                           wraps after 83.7 ms, and below 134.5 million a second it reads wrong
                           clock speeds (502 MHz and a 1004 MHz bus at speed 1) and keeps time
                           15 times slow. 4.5 is the slowest step above that.
              --new-disk-mib N  with --disk: if PATH does not exist, create a blank N MiB image
                           there first (16...8192); an existing image is never overwritten
              --display    open a live Metal window showing the emulated ATI display; click it to
                           capture mouse and keyboard, Escape releases the pointer to the host
              --ethernet shared|off|IF  default: shared (NAT through the host, including Wi-Fi).
                           Shared mode supplies DHCP, router 10.0.2.2 and DNS 10.0.2.3.
                           off disconnects; IF (e.g. en0) selects the BPF LAN bridge instead,
                           which needs read/write access to /dev/bpf*.
                           BEIGEBOX_MAC=xx:xx:xx:xx:xx:xx sets the guest's address.

              --survey     log unmapped accesses instead of stopping (reads = all ones,
                           writes dropped); a bring-up map of missing devices, NOT emulation
            Host video diagnostics (standalone; cannot be combined with ROM options):
              --video-test        open labeled Metal test pattern; close window or Command-Q to exit
              --video-self-test   verify GPU-rendered pixels without opening a window
              --video-smoke-test  verify pixels, then show three frames and close automatically
            Sound: the live window plays the guest's sound output on the default output device. The
            sound chip keeps the host's clock, so a sound plays at its true speed even where the
            guest is emulated slower than real time, and a guest that is faster is held to real
            time while it plays. No sound input. ROMs are read-only.
            Shut Down in the guest switches the machine off: emulation ends and the live window quits.
            Exit: 0 = budget exhausted (not boot success) or guest shut down, 1 = input error, 2 = emulation stopped.
            Video diagnostics: 0 = completed, 1 = unavailable GPU or diagnostic failure.
            """)
            return
        }
        if args.contains("--list-optical") {
            guard args == ["--list-optical"] else {
                throw EmulationError.configuration("--list-optical is a standalone option")
            }
            let discs = try PhysicalOpticalMedia.availableDiscs()
            if discs.isEmpty { print("No readable data CD/DVD media found. Insert a disc and try again.") }
            for disc in discs { print("\(disc.path)\t\(disc.size / 2048) sectors\tread-only data CD/DVD") }
            return
        }
        if args.contains("--list-usb") {
            guard args == ["--list-usb"] else {
                throw EmulationError.configuration("--list-usb is a standalone option")
            }
            let sticks = USBPhysicalMedium.availableSticks()
            if sticks.isEmpty { print("No USB sticks found. Insert one and try again.") }
            for stick in sticks { print("\(stick.path)\t\(stick.size / 1_000_000) MB\t\(stick.name)") }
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
        let live = args.contains("--display")
        let pairs = args.filter { $0 != "--survey" && $0 != "--display" }
        var index = 0
        while index < pairs.count {
            let key = pairs[index]
            guard optionNames.contains(key),
                  index + 1 < pairs.count, options[key] == nil else {
                throw EmulationError.configuration("Invalid, missing, or repeated option: \(key); use --help")
            }
            options[key] = pairs[index + 1]
            index += 2
        }
        guard ["--physical-cdrom", "--scsi-cdrom", "--cdrom"].filter({ options[$0] != nil }).count <= 1 else {
            throw EmulationError.configuration("Choose one CD/DVD source: --physical-cdrom, --scsi-cdrom or --cdrom")
        }
        if let mode = options["--mach64"] {
            guard ["on", "off"].contains(mode) else {
                throw EmulationError.configuration("--mach64 requires on|off")
            }
        }
        guard options["--graphics"] == nil || options["--mach64"] == nil else {
            throw EmulationError.configuration("Use --graphics or --mach64, not both")
        }
        let graphics = options["--graphics"] ?? (options["--mach64"] == "off" ? "direct" : "mach")
        guard ["direct", "standard", "mach"].contains(graphics) else {
            throw EmulationError.configuration("--graphics requires direct|standard|mach")
        }
        guard let videoCard = Machine.DisplayCard(rawValue: options["--video-card"] ?? "mach64") else {
            throw EmulationError.configuration("--video-card requires mach64|rage128p|radeon7000|radeon7000-agp")
        }
        guard videoCard == .mach64 || graphics == "mach" else {
            throw EmulationError.configuration("--graphics direct|standard requires --video-card mach64")
        }
        guard let path = options["--rom"] else { throw EmulationError.configuration("--rom PATH is required") }
        let physicalCD = try options["--physical-cdrom"].map { try PhysicalOpticalMedia(path: $0) }
        func number(_ key: String, default fallback: Int, range: ClosedRange<Int>) throws -> Int {
            guard let text = options[key] else { return fallback }
            guard let value = Int(text), range.contains(value) else {
                throw EmulationError.configuration("\(key) must be in \(range)")
            }
            return value
        }
        let diskUnit = try number("--disk-unit", default: 0, range: 0...1)
        let physicalSCSI = options["--cdrom-channel"] == "scsi" && physicalCD != nil
        let cdChannel = physicalSCSI ? 1 : try number("--cdrom-channel", default: 1, range: 0...1)
        guard options["--disk-unit"] == nil || options["--disk"] != nil else {
            throw EmulationError.configuration("--disk-unit requires --disk PATH")
        }
        guard options["--disk"] == nil || options["--scsi-cdrom"] != nil || diskUnit != 0 || cdChannel != 0 else {
            throw EmulationError.configuration("Disk and CD-ROM both use IDE0 master; use --disk-unit 1 or --cdrom-channel 1")
        }
        let steps = try number("--steps", default: 1_000_000, range: 1...100_000_000_000_000)
        let ramMiB = try number("--ram-mib", default: 64, range: 1...768)
        let trace = try number("--trace", default: 0, range: 0...100_000_000)
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (attributes[.size] as? NSNumber)?.intValue == MemoryBus.romSize else {
            throw EmulationError.configuration("ROM must be exactly 4194304 bytes")
        }
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        // The time base ticks 16,705,000 times a guest second; the instructions the guest
        // runs between two ticks are its speed.
        let ticksBySpeed: [String: UInt32] = ["1": 2, "1.5": 3, "2": 4, "4.5": 9, "8": 16]
        guard let perTick = ticksBySpeed[options["--cpu-speed"] ?? "1"] else {
            throw EmulationError.configuration("--cpu-speed requires 1|1.5|2|4.5|8")
        }
        let machine = try Machine(rom: Array(data), ramSize: ramMiB * 1024 * 1024, instructionsPerTimeBaseTick: perTick)
        try machine.selectDisplay(videoCard)
        print("Video card: \(videoCard.rawValue)")
        if let cpus = options["--cpus"] {
            guard let total = Int(cpus) else { throw EmulationError.configuration("--cpus requires 1, 2, 3 or 4") }
            try machine.addProcessors(total)
            print("Processors: \(total)")
        }
        // Keep firmware settings beside the hard disk by default, so an installer's
        // boot-device and nvramrc survive GUI relaunches and removal of the install CD.
        // An explicit file still overrides the disk-associated NVRAM.
        let nvramPath = options["--nvram"] ?? ProcessInfo.processInfo.environment["BEIGEBOX_NVRAM"]
            ?? options["--disk"].map { ( ($0 as NSString).expandingTildeInPath as NSString).deletingPathExtension + ".nvram" }
        if let nvramPath, let kept = try? Data(contentsOf: URL(fileURLWithPath: nvramPath)) {
            machine.heathrow.restoreNVRAM(Array(kept))
            print("NVRAM: \(kept.count == 8192 ? "restored from" : "wrong size, ignored") \(nvramPath)")
        }
        let keepNVRAM: @Sendable (Machine) -> Void = { machine in
            guard let nvramPath else { return }
            try? Data(machine.heathrow.nvram).write(to: URL(fileURLWithPath: nvramPath))
        }
        if let bootDevice = options["--boot-device"] {
            try machine.heathrow.configureFirmwareBoot(device: bootDevice, file: options["--boot-file"] ?? "",
                                                       command: options["--boot-command"] ?? "boot")
            print("Firmware boot-device: \(bootDevice)")
        } else if options["--boot-file"] != nil || options["--boot-command"] != nil {
            throw EmulationError.configuration("--boot-file and --boot-command require --boot-device")
        }
        if let verbose = options["--verbose-boot"] {
            guard ["on", "off"].contains(verbose) else {
                throw EmulationError.configuration("--verbose-boot requires on|off")
            }
            if options["--direct-boot"] != nil {
                var arguments = (options["--boot-args"] ?? "").split(whereSeparator: { $0.isWhitespace }).map(String.init)
                arguments.removeAll { $0 == "-v" }
                if verbose == "on" { arguments.append("-v") }
                options["--boot-args"] = arguments.joined(separator: " ")
            } else {
                try machine.heathrow.configureVerboseBoot(verbose == "on")
            }
            print("Verbose boot: \(verbose)")
        }
        if let speed = options["--cpu-speed"] {
            print("Guest CPU speed: \(speed)x, \(machine.cuda.instructionsPerSecond) instructions per guest second")
        }
        if let names = options["--host-routines"], names != "none" {
            try machine.guestRoutines.enable(names == "all" ? GuestRoutines.catalogue.map(\.name) : names.split(separator: ",").map(String.init))
            print("Host routines: " + machine.guestRoutines.enabled.map(\.name).joined(separator: ", "))
        }
        if let jit = options["--jit"] {
            guard ["on", "off"].contains(jit) else { throw EmulationError.configuration("--jit requires on|off") }
            machine.compilesBlocks = jit == "on"
            print(jit == "off" ? "JIT: off" : machine.compilesBlocks ? "JIT: on" : "JIT: not available on this host; interpreting")
        }
        machine.video.mach64Enabled = graphics == "mach"
        machine.video.requireSoftwareDrawing = graphics != "mach"
        machine.softwareDrawing = graphics != "mach"
        machine.standardDrawing = graphics == "standard"
        print("Graphics mode: \(graphics)")
        if let disk = options["--disk"] {
            let image = URL(fileURLWithPath: (disk as NSString).expandingTildeInPath)
            if options["--new-disk-mib"] != nil && !FileManager.default.fileExists(atPath: image.path) {
                let size = try number("--new-disk-mib", default: 0, range: 16...8192)
                try BlockImage.createBlank(url: image, mebibytes: size)
                print("Created blank \(size) MiB disk image \(image.path)")
            }
            let mode = options["--disk-mode"] ?? "ssd"
            guard mode == "ssd" || mode == "hdd" else { throw EmulationError.configuration("--disk-mode must be ssd or hdd") }
            try machine.attach(.disk, image: image, channel: 0, unit: diskUnit)
            machine.heathrow.ide[0].devices[diskUnit]?.solidState = mode == "ssd"
            print("IDE0 \(diskUnit == 0 ? "master" : "slave"): disk \(disk) (\(mode == "ssd" ? "SSD, DMA" : "HDD, PIO"))")
        } else if options["--new-disk-mib"] != nil {
            throw EmulationError.configuration("--new-disk-mib requires --disk PATH")
        }
        if let usbImage = options["--usb-storage"] {
            if usbImage.hasPrefix("/dev/") {
                try machine.attachUSBStorage(USBPhysicalMedium(path: usbImage))
            } else {
                let url = URL(fileURLWithPath: (usbImage as NSString).expandingTildeInPath)
                try machine.attachUSBStorage(USBStorageImage(url: url))
            }
            print("USB: OHCI card in PCI slot \(Machine.usbSlot), port 1: storage \(usbImage)")
        }
        if physicalSCSI, let physicalCD {
            machine.heathrow.mesh.targets[3] = SCSICDROM(media: physicalCD)
            print("SCSI ID 3: CD/DVD \(physicalCD.path), read-only")
        } else if let cd = options["--scsi-cdrom"] {
            if cd == "none" { machine.heathrow.mesh.targets[3] = SCSICDROM(media: nil) }
            else { try machine.attachSCSICDROM(image: URL(fileURLWithPath: (cd as NSString).expandingTildeInPath)) }
            print("SCSI ID 3: CD-ROM \(cd)")
        } else if let cd = options["--cdrom"] {
            try machine.attach(.cdrom, image: URL(fileURLWithPath: (cd as NSString).expandingTildeInPath), channel: cdChannel)
            print("IDE\(cdChannel) master: CD-ROM \(cd)")
        } else if options["--direct-boot"] == nil || options["--disk"] == nil || physicalCD != nil {
            let channel = machine.heathrow.ide[cdChannel]
            channel.devices[0] = ATADevice(cdrom: physicalCD)
            channel.write(register: 22, width: 1, value: 4)
            channel.write(register: 22, width: 1, value: 0)
            print("IDE\(cdChannel) master: CD/DVD \(physicalCD?.path ?? "empty drive"), read-only")
        }
        // --direct-boot: the firmware's partition boot done by the host, because the ROM's own
        // SCSI path cannot read the medium here (Docs/MacOSXServer12Boot.md).
        if let mode = options["--direct-boot"] {
            guard let kind = OpenFirmwareClient.Mode(rawValue: mode) else {
                throw EmulationError.configuration("--direct-boot requires flat|macho")
            }
            guard let medium = options["--scsi-cdrom"] ?? options["--cdrom"] ?? options["--disk"] else {
                throw EmulationError.configuration("--direct-boot needs a medium: --scsi-cdrom, --cdrom or --disk")
            }
            var lines = 0
            let ofLogLines = Int(ProcessInfo.processInfo.environment["BEIGEBOX_OF_LOG_LINES"] ?? "") ?? 2000
            let (client, loaded) = try OpenFirmwareClient.boot(
                machine: machine, image: URL(fileURLWithPath: (medium as NSString).expandingTildeInPath),
                mode: kind, arguments: options["--boot-args"] ?? "") { line in
                    // BEIGEBOX_OF_LOG_LINES raises the limit when a boot has to be followed
                    // all the way to the kernel's entry.
                    guard lines < ofLogLines else { return }
                    lines += 1
                    print("OF: \(line)")
                    if lines == ofLogLines { print("OF: further client interface calls not printed") }
                }
            firmware = client
            // A guest restart runs the real ROM, which cannot boot this medium (it plays the
            // death chime): load it again the same way instead.
            let bootURL = URL(fileURLWithPath: (medium as NSString).expandingTildeInPath), bootArguments = options["--boot-args"] ?? ""
            machine.afterReset = { m in
                print(directBootAgain?(m) == true ? "RESET: direct boot loaded again" : "RESET: direct boot failed; the ROM runs instead")
            }
            directBootAgain = { m in
                guard let (again, _) = try? OpenFirmwareClient.boot(machine: m, image: bootURL, mode: kind, arguments: bootArguments) else { return false }
                firmware = again
                return true
            }
            print("Direct boot: \(loaded.partition.description)")
            print("Direct boot: \(loaded.mode.rawValue), \(loaded.bytes) bytes read, entry \(hex(loaded.entry)), "
                  + "client interface at \(hex(client.handlerAddress)), stack \(hex(client.stackPointer))")
            for segment in loaded.segments { print("Direct boot: \(segment)") }
        } else if options["--boot-args"] != nil {
            throw EmulationError.configuration("--boot-args requires --direct-boot")
        }

        // BEIGEBOX_MAC: the guest's Ethernet address. The default is locally administered.
        if let text = ProcessInfo.processInfo.environment["BEIGEBOX_MAC"] {
            let bytes = text.split(separator: ":").compactMap { UInt8($0, radix: 16) }
            guard bytes.count == 6 else { throw EmulationError.configuration("BEIGEBOX_MAC must be six hex bytes") }
            machine.heathrow.ethernet.macAddress = bytes
        }
        let ethernet = machine.heathrow.ethernet
        let network = options["--ethernet"] ?? "shared"
        switch network {
        case "shared":
            ethernet.link = try SharedEthernetLink()
            print("Ethernet: shared NAT, DHCP 10.0.2.15, router 10.0.2.2, DNS 10.0.2.3")
        case "off":
            print("Ethernet: disconnected (--ethernet off)")
        default:
            ethernet.link = try BPFEthernetLink(interface: network, macAddress: ethernet.macAddress)
            print("Ethernet: bridged onto \(network)")
        }
        print("Ethernet guest address: " + ethernet.macAddress.map { String(format: "%02X", $0) }.joined(separator: ":"))
        let bus = machine.bus, cpu = machine.cpu
        // BEIGEBOX_ENET_LOG=PATH: Ethernet registers, frames and both DMA channels, including live mode.
        if let path = ProcessInfo.processInfo.environment["BEIGEBOX_ENET_LOG"], FileManager.default.createFile(atPath: path, contents: nil),
           let enetLog = FileHandle(forWritingAtPath: path) {
            ethernet.trace = { enetLog.write(Data("[\(cpu.retired)] \($0)\n".utf8)) }
            for channel in [2, 3] {
                machine.heathrow.dbdma[channel].trace = { enetLog.write(Data("[\(cpu.retired)] DMA\(channel) \($0)\n".utf8)) }
            }
        }
        // BEIGEBOX_CLOCK=<unix seconds>: deterministic guest clock (see Cuda.fixedClock).
        machine.cuda.fixedClock = Int64(ProcessInfo.processInfo.environment["BEIGEBOX_CLOCK"] ?? "")
        // BEIGEBOX_PLL=<hex nibble>: HID1[0:3], the bus-to-core PLL configuration the ROM
        // reads to publish clock-frequency (see PowerPC750.pllConfiguration). B = 5:1.
        if let pll = UInt32(ProcessInfo.processInfo.environment["BEIGEBOX_PLL"] ?? "", radix: 16) {
            machine.cpu.pllConfiguration = pll & 0xF
        }
        if ProcessInfo.processInfo.environment["BEIGEBOX_RADEON_SURVEY"] == "1", let card = machine.radeon7000 {
            card.survey = true
            print("Radeon 7000 SURVEY: unmodelled registers latched, CP work NOT executed")
        }
        if let path = ProcessInfo.processInfo.environment["BEIGEBOX_RADEON_TRACE"], let card = machine.radeon7000,
           let file = FileHandle(forWritingAtPath: path) ?? (FileManager.default.createFile(atPath: path, contents: nil) ? FileHandle(forWritingAtPath: path) : nil) {
            let cpu = machine.cpu
            card.writeTrace = { offset, value in
                file.write(Data(String(format: "%llu %04X %08X pc %08X lr %08X\n", cpu.retired, offset, value, cpu.pc, cpu.lr).utf8))
            }
            // BEIGEBOX_RADEON_READS=1: reads too, marked R, except the vblank/status polls.
            if ProcessInfo.processInfo.environment["BEIGEBOX_RADEON_READS"] == "1" {
                card.readTrace = { offset, value in
                    guard ![0x44, 0x5C, 0x210].contains(offset) else { return }
                    file.write(Data(String(format: "%llu R%04X %08X pc %08X lr %08X\n", cpu.retired, offset, value, cpu.pc, cpu.lr).utf8))
                }
            }
        }
        if let path = ProcessInfo.processInfo.environment["BEIGEBOX_RADEON_P3LOG"], let card = machine.radeon7000,
           FileManager.default.createFile(atPath: path, contents: nil), let file = FileHandle(forWritingAtPath: path) {
            card.packetLog = { file.write(Data(($0 + "\n").utf8)) }
        }
        // BEIGEBOX_SENSE=<hex>: Apple monitor sense code of the attached display (see
        // ATIRage.monitorSense), which decides the resolutions the guest offers; e.g. 717.
        if let sense = UInt16(ProcessInfo.processInfo.environment["BEIGEBOX_SENSE"] ?? "", radix: 16) {
            machine.video.monitorSense = sense
        }
        // BEIGEBOX_EDID=PATH|none: the attached display's EDID block (see ATIRage.edid), which
        // the card's FCode publishes and the guest's driver turns into its resolution list;
        // "none" attaches a display the card cannot read one from.
        if let edid = ProcessInfo.processInfo.environment["BEIGEBOX_EDID"] {
            machine.video.edid = edid == "none" ? [] : [UInt8](try Data(contentsOf: URL(fileURLWithPath: edid)))
            print("Display EDID: \(machine.video.edid.count) bytes from \(edid)")
        }
        // BEIGEBOX_DISPLAY=hd or xhd: attach one of the separate wide displays — its own EDID
        // (ATIRage.hdDisplayEDID: 1920x1080, 1280x720, 960x540; ATIRage.xhdDisplayEDID: those
        // and 1920x1200 beside 1024x768 to 1600x1200) together with the mode records that
        // belong to it (DisplayModePatch), which are only written while it is the attached
        // display. The 21-inch display is the default and is left alone.
        let wideDisplay = ProcessInfo.processInfo.environment["BEIGEBOX_DISPLAY"]?.lowercased()
        if wideDisplay == "hd" || wideDisplay == "xhd" {
            let xhd = wideDisplay == "xhd"
            machine.displayModes = xhd ? DisplayModePatch.xhd : DisplayModePatch.hd
            if ProcessInfo.processInfo.environment["BEIGEBOX_EDID"] == nil {
                machine.video.edid = xhd ? ATIRage.xhdDisplayEDID : ATIRage.hdDisplayEDID
                print(xhd ? "Display: BeigeBox XHD — 1024x768 to 1600x1200 with 1920x1200, 1920x1080, 1280x720 and 960x540, \(machine.video.edid.count)-byte EDID"
                          : "Display: BeigeBox HD — 1920x1080, 1280x720 and 960x540, \(machine.video.edid.count)-byte EDID")
            }
        }
        // Radeon 2D/3D drawing on Metal, live or headless (BEIGEBOX_RADEON_METAL=0: CPU only).
        if let card = machine.radeon7000, ProcessInfo.processInfo.environment["BEIGEBOX_RADEON_METAL"] != "0" {
            print(card.enableMetalDrawing() ? "GPU drawing: Radeon 2D and 3D on Metal" : "GPU drawing: unavailable; Radeon drawing on CPU")
        }
        if live {
            guard let device = MTLCreateSystemDefaultDevice() else { throw EmulationError.configuration("No Metal device available") }
            if graphics == "mach", videoCard == .mach64 {
                print(machine.video.enableMetalDrawing() ? "GPU drawing: Metal fills and copies enabled" : "GPU drawing: unavailable; CPU fallback")
            }
            let shared = GuestFrame()
            let box = MachineBox(machine)
            let budget = steps
            let audio = AudioOutput()
            machine.heathrow.sound.output = { samples, rate in audio.play(samples, rate: rate) }
            audio.keepClock(of: machine)
            // The emulation runs on a thread of its own, asked for as interactive work. A
            // thread that sleeps most of a second — which a rested guest does — is otherwise
            // taken for background work and put on an efficiency core, where the same
            // emulation costs three times the share of a processor.
            let emulation = Thread {
                let m = box.machine
                var done = 0
                // Health log: one line per three guest seconds (100M instructions at the default
                // CPU speed; the firmware's memory test alone lasts half of that, so a shorter
                // stretch would flag it). A guest whose 60 Hz Ticks stopped, or
                // whose sampled PC never left one 256-byte page, is flagged "LOOP?" with diagnostics.
                var lastTicks: UInt32 = 0, pages: [UInt32: Int] = [:], flagged = false, resets = 0
                var reportedFailures = 0, reportedFrames = 0, hdScanned = 0
                func log(_ text: String) { print("[\(Date())] \(text)"); fflush(stdout) }
                audio.log = { log($0) }
                // Pace guest time, not host CPU usage. Quiet polling executes less work
                // while devices keep their real-time rate; active work gets the full slice.
                // BEIGEBOX_TURBO: 0 normal, 1 I/O boost, 2 no idle skipping.
                // Active work may burst; idle periods, audio and held input remain paced.
                let rate = Double(m.cuda.instructionsPerSecond)
                let frame = m.cuda.instructionsPerSecond / 60
                let healthEvery = 50_000_000 * Int(m.cpu.timeBaseDivider)
                let turboLevel = Int(ProcessInfo.processInfo.environment["BEIGEBOX_TURBO"] ?? "") ?? 0
                let turbo = turboLevel == 2
                let deepest = max(1, min(60, Int(ProcessInfo.processInfo.environment["BEIGEBOX_IDLE"] ?? "") ?? 48))
                let localityLimit = max(1, min(64, Int(ProcessInfo.processInfo.environment["BEIGEBOX_IDLE_PAGES"] ?? "") ?? 24))
                // Prefer settled redraws, with a host-time deadline for continuous animation.
                // BEIGEBOX_HOLD=0 explicitly enables progressive scanout.
                let holdMilliseconds = max(0, min(5000, Int(ProcessInfo.processInfo.environment["BEIGEBOX_HOLD"] ?? "") ?? 17))
                var redraw = FrameHold(settled: UInt64(frame) / 4, longest: UInt64(holdMilliseconds) * UInt64(m.cuda.instructionsPerSecond) / 1000,
                                       interval: holdMilliseconds == 0 ? 0 : UInt64(frame))
                // What the guest had drawn when it was last looked at, when the last picture
                // was taken (host time), and whether one is owed that was not taken then.
                // Pictures are taken at up to 120 a second so the window, drawing at 60 on the
                // host display's refresh, always finds one no older than half its frame.
                var drawn = m.displayDrawCount
                var presentation = FramePresentation(interval: 1.0 / 120.0), pictureDue = false
                var idleFrames = 0, activity = UInt64(0), inputs = UInt64(0)
                var audioFrames = 0, audioActiveUntil = 0.0
                var diskCommands = UInt64(0), diskActiveUntil = 0.0
                var networkFrames = m.heathrow.ethernet.framesSent &+ m.heathrow.ethernet.framesReceived
                var ioActiveUntil = 0.0
                // The drives' command count when the machine last started, at power-on or at a
                // restart: until it moves, the guest is still in its firmware.
                var commandsAtStart = UInt64(0)
                var spinning = false, spread = 0, repeats = 8
                // The guest had external interrupts off at the start of the last pass and at
                // the end of each of its eight parts.
                var interruptsOff = false
                var wokeWorking = 0, wokeInput = 0, wokeSpread = 0
                var clockPacing = HostClockPacing(hostTime: ProcessInfo.processInfo.systemUptime), logged = 0
                // Guest time actually elapsed, against host time, so a host that cannot keep
                // up is reported as a measured ratio instead of silently running slow.
                var guestCycles = UInt64(0)
                // A run of passes in which the guest drew, ended by three passes in which it
                // did not. One that lasts several frames is a redraw the window shows in
                // progress, so it is reported with what it was made of and with how many
                // pictures of it the window was given.
                var burst = (passes: 0, fromCycles: UInt64(0), toCycles: UInt64(0), fromHost: 0.0, toHost: 0.0,
                             writes: UInt64(0), rectangles: 0, slowest: 0.0, shownFrom: UInt64(0)), quiet = 0
                // BEIGEBOX_BOOT_KEY=<hex ADB key code>: a key held down from power-on, as a hand
                // on the keyboard at the startup chime is; 08 is C, which has the ROM start up
                // from the CD. The window only passes keys on once it has been clicked, which
                // is later than the ROM looks. Pressed again every 20 million instructions
                // (a CUDA reset empties the key queue) and released when the drives have
                // taken 250 commands, by when the startup disk is chosen and loading.
                let bootKey = UInt8(ProcessInfo.processInfo.environment["BEIGEBOX_BOOT_KEY"] ?? "", radix: 16)
                var bootKeyHeld = bootKey != nil, bootKeyAt = 0
                let pacingFrom = ProcessInfo.processInfo.systemUptime
                log("START live display, budget \(budget) instructions, "
                    + "host-clock pacing at \(Int(rate)) cycles/sec"
                    + (turbo ? ", Turbo 2: full execution, no idle skipping" : "")
                    + (turbo || deepest == 1 ? ", no idle skipping" : ", idle polling down to 1/\(deepest)")
                    + (turboLevel == 1 ? ", full idle wait, 5-second disk/network boost (BEIGEBOX_TURBO=1)" : "")
                    + ", display: 120 Hz host-time capture deadlines, 60 fps on the host display's refresh, settled redraws preferred")
                while done < budget && !shared.stop {
                    shared.processCD(on: m)
                    // Pause and Reset from the window's Machine menu and toolbar.
                    if shared.paused {
                        shared.rest(upTo: 0.1)
                        clockPacing.restart(at: ProcessInfo.processInfo.systemUptime)
                        continue
                    }
                    if shared.resetWanted {
                        shared.resetWanted = false
                        m.resetRequested = true
                    }
                    if bootKeyHeld, let bootKey {
                        let taken = m.heathrow.ide[0].commandTotal &+ m.heathrow.ide[1].commandTotal &+ UInt64(m.heathrow.mesh.cdbCount)
                        if taken >= 250 {
                            m.cuda.key(bootKey, down: false)
                            bootKeyHeld = false
                            log("BOOT KEY \(hex(UInt32(bootKey))) released after \(done / 1_000_000)M instructions")
                        } else if done >= bootKeyAt {
                            m.cuda.key(bootKey, down: true)
                            bootKeyAt = done + 20_000_000
                        }
                    }
                    let started = ProcessInfo.processInfo.systemUptime
                    var cyclesBefore = m.cpu.elapsedCycles
                    let commands = m.heathrow.ide[0].commandTotal &+ m.heathrow.ide[1].commandTotal
                        &+ UInt64(m.heathrow.mesh.cdbCount)
                    let pendingDisk = m.heathrow.ide.contains { $0.read(register: 22, width: 1) & 0x88 != 0 }
                    if commands != diskCommands || pendingDisk { diskActiveUntil = started + 0.25 }
                    let packets = m.heathrow.ethernet.framesSent &+ m.heathrow.ethernet.framesReceived
                    if turboLevel == 1 && (commands != diskCommands || pendingDisk || packets != networkFrames) {
                        ioActiveUntil = started + 5
                    }
                    networkFrames = packets
                    diskCommands = commands
                    let diskActive = started < diskActiveUntil
                    let work = m.displayDrawCount
                    let writesBefore = m.displayCard == .mach64 ? m.video.drawCount : m.displayDrawCount
                    let rectanglesBefore = m.video.rectangleCount
                    let drew = work != activity
                    let typed = shared.inputCount != inputs
                    if idleFrames > 0 {
                        if typed { wokeInput += 1 }
                        else if diskActive || drew { wokeWorking += 1 }
                        else if spread > localityLimit { wokeSpread += 1 }
                    }
                    activity = work
                    inputs = shared.inputCount
                    // Firmware initialization also has narrow loops; do not treat it as
                    // an idle desktop before the boot device has even been accessed. That
                    // holds after a restart as it does after power-on.
                    // Nor is a guest idle that keeps interrupts off pass after pass: nothing
                    // the skipped time could bring will end its loop, only a count of its own
                    // instructions. Mac OS X Server's kernel starts by timing 11.25 million
                    // instructions against VIA timer 1 (run_clock_test, 0x227480); with three
                    // quarters of each frame skipped it measured 0 Hz for every clock and
                    // never ran a timer again (the black screen after its installer's restart).
                    if turbo || started < ioActiveUntil || deepest == 1 || commands == commandsAtStart || diskActive || started < audioActiveUntil || typed || spread > localityLimit || interruptsOff {
                        idleFrames = 0
                    } else if drew || !spinning {
                        idleFrames = 0
                    } else {
                        idleFrames = max(idleFrames + 1, spinning ? 61 : 0)
                    }
                    let share = idleFrames < 15 ? 1 : min(deepest, idleFrames < 60 ? 4 : deepest)
                    let instructions = max(1, frame / share)
                    var pageChanges = 0
                    let writes = m.bus.writeGeneration
                    var page = m.cpu.pc & ~0xFFF
                    var writtenPages: UInt64 = 0
                    var paths = Set<UInt64>()
                    var masked = m.cpu.msr & 0x8000 == 0
                    do {
                        for part in 0..<8 {
                            m.bus.forgetWrittenPages()
                            m.forgetPath()
                            var left = instructions / 8 + (part == 0 ? instructions % 8 : 0)
                            while left > 0 {
                                // A guest that is drawing is run a little at a time, to see
                                // the moment it stops.
                                let piece = redraw.isDrawing ? min(left, 1024) : left
                                let from = m.cpu.elapsedCycles
                                try m.run(piece)
                                left -= piece
                                if m.resetCount != resets {
                                    resets = m.resetCount
                                    cyclesBefore = 0 // the reset restarted the guest's cycle counter
                                    lastTicks = 0
                                    idleFrames = 0
                                    diskActiveUntil = 0
                                    ioActiveUntil = 0
                                    networkFrames = m.heathrow.ethernet.framesSent &+ m.heathrow.ethernet.framesReceived
                                    commandsAtStart = m.heathrow.ide[0].commandTotal &+ m.heathrow.ide[1].commandTotal
                                        &+ UInt64(m.heathrow.mesh.cdbCount)
                                    clockPacing.restart(at: ProcessInfo.processInfo.systemUptime)
                                    redraw.reset()
                                    presentation.reset()
                                    pictureDue = false
                                    drawn = m.displayDrawCount
                                    shared.publish(m.displayState(), drew: true)
                                    log("RESET: guest restarted the machine (CUDA reset command), \(resets) so far")

                                    keepNVRAM(m)
                                    continue
                                }
                                let to = m.cpu.elapsedCycles
                                let seen = m.displayDrawCount
                                let wroteVideo = seen != drawn
                                let finished = redraw.ran(from: from, to: to, wrote: wroteVideo)
                                drawn = seen
                                pictureDue = pictureDue || wroteVideo || finished
                                let host = ProcessInfo.processInfo.systemUptime
                                if presentation.due(at: host, wrote: pictureDue, settled: !redraw.isDrawing) {
                                    shared.publish(m.displayState(), drew: pictureDue)
                                    pictureDue = false
                                }
                            }
                            writtenPages |= m.bus.writtenPages
                            paths.insert(m.path)
                            if m.cpu.msr & 0x8000 != 0 { masked = false }
                            if m.cpu.pc & ~0xFFF != page { page = m.cpu.pc & ~0xFFF; pageChanges += 1 }
                        }
                    } catch {
                        shared.status = "STOP: \(error)\n"
                            + "PC \(hex(m.cpu.pc))  MSR \(hex(m.cpu.msr))\n"
                            + "68k PC \(hex(m.cpu.gpr[24]))  Restarts \(m.resetCount)\n"
                            + "Guest video: \(m.displayState() == nil ? "unavailable" : "enabled")\n"
                            + "IDE commands \(m.heathrow.ide[0].commandTotal &+ m.heathrow.ide[1].commandTotal)  SCSI commands \(m.heathrow.mesh.cdbCount)"
                        log("STOP: \(error)\n\(m.diagnostics())\nDIAG \(m.cpu.m68kState)")
                        break
                    }
                    spinning = pageChanges == 0 && m.bus.writeGeneration == writes
                    interruptsOff = masked
                    spread = writtenPages.nonzeroBitCount
                    repeats = paths.count
                    let diskWorking = diskActive
                        || m.heathrow.ide[0].commandTotal &+ m.heathrow.ide[1].commandTotal
                            &+ UInt64(m.heathrow.mesh.cdbCount) != commands
                        || m.heathrow.ide.contains { $0.read(register: 22, width: 1) & 0x88 != 0 }
                    let packetsAfter = m.heathrow.ethernet.framesSent &+ m.heathrow.ethernet.framesReceived
                    if turboLevel == 1 && (packetsAfter != networkFrames
                        || m.heathrow.ide[0].commandTotal &+ m.heathrow.ide[1].commandTotal
                            &+ UInt64(m.heathrow.mesh.cdbCount) != commands
                        || m.heathrow.ide.contains { $0.read(register: 22, width: 1) & 0x88 != 0 }) {
                        ioActiveUntil = ProcessInfo.processInfo.systemUptime + 5
                    }
                    networkFrames = packetsAfter
                    if m.heathrow.sound.framesPlayed != audioFrames {
                        audioFrames = m.heathrow.sound.framesPlayed
                        audioActiveUntil = ProcessInfo.processInfo.systemUptime + 0.25
                    }
                    // Recheck activity after execution: a transfer or drawing that started
                    // in a quiet slice must not have its CPU work skipped.
                    let resting = share > 1 && spinning && !diskWorking
                        && ProcessInfo.processInfo.systemUptime >= ioActiveUntil
                        && m.displayDrawCount == work
                        && shared.inputCount == inputs && spread <= localityLimit
                        && ProcessInfo.processInfo.systemUptime >= audioActiveUntil && !masked
                    if resting { m.idle(frame - instructions) }
                    let elapsedGuest = m.cpu.elapsedCycles - cyclesBefore
                    guestCycles += elapsedGuest
                    let hostPass = ProcessInfo.processInfo.systemUptime - started
                    let writesAfter = m.displayCard == .mach64 ? m.video.drawCount : m.displayDrawCount
                    let wrote = writesAfter >= writesBefore ? writesAfter - writesBefore : 0
                    let rectangles = m.displayCard == .mach64 ? max(0, m.video.rectangleCount - rectanglesBefore) : 0
                    if wrote > 0 || rectangles > 0 {
                        if burst.passes == 0 {
                            burst.fromCycles = guestCycles - elapsedGuest; burst.fromHost = started
                            burst.shownFrom = shared.captured
                        }
                        burst.passes += 1; burst.toCycles = guestCycles; burst.toHost = started + hostPass
                        burst.writes += wrote; burst.rectangles += rectangles
                        burst.slowest = max(burst.slowest, hostPass)
                        quiet = 0
                    } else if burst.passes > 0 {
                        quiet += 1
                        if quiet == 3 {
                            let frames = Double(burst.toCycles - burst.fromCycles) / Double(frame)
                            if frames >= 6 {
                                log(String(format: "DRAW: %.0f frames of guest time (%.2f s host), drawing in %d passes, shown in %llu pictures: %llu framebuffer writes, %d engine rectangles, slowest pass %.1f ms host",
                                           frames, burst.toHost - burst.fromHost, burst.passes, shared.captured &- burst.shownFrom,
                                           burst.writes, burst.rectangles, burst.slowest * 1000))
                            }
                            burst = (0, 0, 0, 0, 0, 0, 0, 0, 0)
                        }
                    }
                    // Publish pointer/palette changes too, using the same host-time gate.
                    let pictureHost = ProcessInfo.processInfo.systemUptime
                    if presentation.due(at: pictureHost, wrote: pictureDue, settled: !redraw.isDrawing) {
                        shared.publish(m.displayState(), drew: pictureDue)
                        pictureDue = false
                    }
                    if m.heathrow.sound.framesPlayed != audioFrames {
                        audioFrames = m.heathrow.sound.framesPlayed
                        audioActiveUntil = ProcessInfo.processInfo.systemUptime + 0.25
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    let interacting = m.cuda.inputNeedsPacing || typed || shared.inputCount != inputs
                    let sounding = now < audioActiveUntil
                    let wait: Double
                    // Burst for I/O only. Drawing is paced to real time like everything else:
                    // Tiger times its animations (the genie, sheets, Exposé) by the time base,
                    // so a redraw that ran ahead of the host clock played them fast, and the
                    // next paced pass slowed them again.
                    let activeBurst = turbo || diskWorking || now < ioActiveUntil
                    if !interacting && !sounding && activeBurst {
                        clockPacing.restart(at: now)
                        wait = 0
                    } else {
                        wait = clockPacing.wait(cycles: elapsedGuest, rate: rate, started: started, now: now)
                        // A pass the host could not run in real time (a heavy redraw) leaves
                        // the guest's clock behind. Let that time pass unexecuted, at most a
                        // frame per pass, as a slower real Mac's time base keeps counting: the
                        // animation then drops frames instead of slowing down. Not while the
                        // guest keeps interrupts off (a kernel timing its own instructions)
                        // or before it has reached its startup disk.
                        if wait == 0 && !interruptsOff && commands != commandsAtStart {
                            let behind = clockPacing.catchUp(now: now, limit: 1.0 / 60.0)
                            let owed = Int(behind * rate)
                            if owed > 0 {
                                let from = m.cpu.elapsedCycles
                                m.idle(owed)
                                guestCycles += m.cpu.elapsedCycles - from
                            }
                        }
                    }
                    if wait > 0 {
                        let deadline = now + wait
                        var host = ProcessInfo.processInfo.systemUptime
                        while host < deadline && shared.inputCount == inputs && !shared.stop && !shared.paused {
                            // Deliver a pending picture at its slot even while guest time is paced.
                            // Keep the remaining wait: presenting must not accelerate guest clocks.
                            if let delay = presentation.pendingDelay(at: host) {
                                if delay > 0 {
                                    shared.rest(upTo: min(delay, deadline - host), unlessInputChangedSince: inputs)
                                }
                                host = ProcessInfo.processInfo.systemUptime
                                if presentation.due(at: host, wrote: pictureDue, settled: !redraw.isDrawing) {
                                    shared.publish(m.displayState(), drew: pictureDue)
                                    pictureDue = false
                                }
                            } else {
                                shared.rest(upTo: deadline - host, unlessInputChangedSince: inputs)
                            }
                            host = ProcessInfo.processInfo.systemUptime
                        }
                    }
                    if m.poweredOff {
                        log("SHUTDOWN: guest switched the machine off (CUDA power-down command) after \(m.cpu.retired / 1_000_000)M instructions; quitting")
                        keepNVRAM(m)
                        shared.poweredOff = true
                        break
                    }
                    done += instructions
                    if m.displayModePatches.count > hdScanned {
                        for line in m.displayModePatches[hdScanned...] { log("HD MODE \(line)") }
                        hdScanned = m.displayModePatches.count
                    }

                    shared.status = "\(m.cpu.retired / 1_000_000)M instructions"
                    if m.displayState() == nil {
                        shared.status += "\nRestarts \(m.resetCount)  PC \(hex(m.cpu.pc))  MSR \(hex(m.cpu.msr))\n"
                            + "68k PC \(hex(m.cpu.gpr[24]))\n"
                            + "IDE commands \(m.heathrow.ide[0].commandTotal &+ m.heathrow.ide[1].commandTotal)  SCSI commands \(m.heathrow.mesh.cdbCount)"
                    }
                    let c = m.cpu
                    pages[(c.pc >> 24 == 0x68 ? c.gpr[24] : c.pc) & ~0xFF, default: 0] += 1
                    if done - logged >= healthEvery {
                        logged = done
                        let failures = m.heathrow.mesh.failedCommands
                        for failure in failures[reportedFailures...] { log("SCSI command failed (the guest sees a drive error): \(failure)") }
                        reportedFailures = failures.count
                        if m.heathrow.sound.framesPlayed != reportedFrames {
                            reportedFrames = m.heathrow.sound.framesPlayed
                            log("SOUND: guest played \(reportedFrames) frames so far at \(m.heathrow.sound.sampleRate) Hz; \(audio.report)")
                        }
                        let ticks = (try? m.bus.read(0x16A)) ?? 0
                        let top = pages.sorted { $0.value > $1.value }.prefix(3).map { "\(hex($0.key)):\($0.value)" }.joined(separator: " ")
                        let ide = m.heathrow.ide[0].commandCounts.sorted { $0.key < $1.key }.map { String(format: "%02Xx%d", $0.key, $0.value) }.joined(separator: " ")
                        let reason = ticks != 0 && ticks == lastTicks ? "guest Ticks stopped" : pages.count == 1 ? "PC never left one page" : ""
                        let hostSeconds = max(0.001, ProcessInfo.processInfo.systemUptime - pacingFrom)
                        let ratio = Double(guestCycles) / rate / hostSeconds
                        log("DRAW ENGINE: \(m.video.rectangleCount) commands, \(m.video.gpuRectangleCount) completed on GPU" + (m.radeon7000.map { ", Radeon 2D \($0.rectangles) (\($0.gpuRectangleCount) on GPU), 3D primitives \($0.primitives3D), GPU triangles \($0.gpuTriangleCount)" } ?? ""))
                        log("HEALTH \(done / 1_000_000)M guest/wall \(String(format: "%.3f", ratio)) pc \(hex(c.pc)) 68k \(hex(c.gpr[24])) ticks \(ticks) (+\(ticks &- lastTicks)) ide0 [\(ide)] cdbs \(m.heathrow.mesh.cdbCount) cuda \(m.cuda.packetCount) rest 1/\(share) idle \(idleFrames) spread \(spread) paths \(repeats) woke \(wokeWorking)/\(wokeInput)/\(wokeSpread) pages \(pages.count) top \(top)" + (reason.isEmpty ? "" : " LOOP? \(reason)"))
                        if !reason.isEmpty && !flagged { log("LOOP? diagnostics:\n\(m.diagnostics())\nDIAG \(c.m68kState)") }
                        flagged = !reason.isEmpty
                        lastTicks = ticks
                        pages = [:]
                        wokeWorking = 0; wokeInput = 0; wokeSpread = 0
                    }
                }
                log("Graphics: software INIT patches \(m.softwareDrawingPatches), host QuickDraw spans \(m.acceleratedSpans), Mach64 rectangles \(m.video.rectangleCount), GPU rectangles \(m.video.gpuRectangleCount)")
                if !m.guestRoutines.enabled.isEmpty {
                    log("Host routines run: " + m.guestRoutines.enabled.map { "\($0.name) \(m.guestRoutines.runs[$0.name] ?? 0)" }.joined(separator: ", "))
                }
                // BEIGEBOX_RAM=PATH: guest RAM when the live run ends, as the run without a
                // window writes it: the kernel's message buffer is in there.
                if let path = ProcessInfo.processInfo.environment["BEIGEBOX_RAM"] {
                    try? Data(bytes: m.bus.ramPointer, count: m.bus.ramSize).write(to: URL(fileURLWithPath: path))
                    log("Wrote \(m.bus.ramSize) bytes of guest RAM to \(path)\n\(m.diagnostics())")
                }
                keepNVRAM(m)
                // The next Start runs in this process: let go of the host's sound output and
                // network stack, which a stopped machine no longer uses.
                audio.stop()
                m.heathrow.ethernet.link = nil
                shared.finished = true
                if done >= budget {
                    let hostSeconds = max(0.001, ProcessInfo.processInfo.systemUptime - pacingFrom)
                    shared.status = "STOP: instruction budget exhausted"
                    log("STOP: instruction budget \(budget) exhausted; emulation halted (not a crash). "
                        + String(format: "Guest time %.1fs in %.1fs of host time (guest/wall %.3f%@)",
                                 Double(guestCycles) / rate, hostSeconds,
                                 Double(guestCycles) / rate / hostSeconds,
                                 turbo ? ", Turbo 2" : ""))
                }
            }
            emulation.qualityOfService = .userInteractive
            emulation.name = "BeigeBox emulation"
            emulation.start()
            let started = LaunchSettings(options: survey ? options.merging(["--survey": "on"]) { a, _ in a } : options,
                                         environment: ProcessInfo.processInfo.environment)
            if let window {
                do { try window.begin(shared: shared, machine: machine, settings: started) }
                catch { shared.stop = true; throw error }
                return
            }
            let display = try GuestDisplay(device: device, shared: shared, video: machine.video,
                                           settings: started, machine: machine)
            display.input = machine.cuda
            display.run()
            return
        }
        if survey { bus.surveyLog = [:] }
        if ProcessInfo.processInfo.environment["BEIGEBOX_CUDA_TRACE"] != nil {
            machine.cuda.trace = { print("CUDA[\(machine.cpu.retired)]: \($0)") }
        }
        print("BeigeBox | PowerPC 750 bring-up | \(ramMiB) MiB RAM")
        if survey { print("SURVEY MODE: unmapped accesses are tolerated; results are NOT faithful emulation") }
        print("ROM: \(url.lastPathComponent) | header \(hex(try bus.read(MemoryBus.romBase)))")
        print("SHA-256: \(digest)")
        print("Reset PC: \(hex(cpu.pc)) | budget: \(steps)")
        if let start = ProcessInfo.processInfo.environment["BEIGEBOX_MMIO_TRACE"].flatMap({ UInt64($0) }) {
            var printed = 0
            let filter = UInt32(ProcessInfo.processInfo.environment["BEIGEBOX_MMIO_PREFIX"] ?? "", radix: 16)
            bus.accessHook = { address, width, write, value in
                guard cpu.retired >= start, printed < 40_000_000 else { return }
                if let f = filter, address & 0xFFFF_FF00 != f { return }
                printed += 1
                print("MMIO[\(cpu.retired)] pc=\(hex(cpu.pc)) \(write ? "W" : "R")\(width * 8) \(hex(address)) = \(hex(value))")
            }
        }
        let ring = DiagRing()
        let diagEvery = UInt64(ProcessInfo.processInfo.environment["BEIGEBOX_DIAG_EVERY"] ?? "0") ?? 0
        if ProcessInfo.processInfo.environment["BEIGEBOX_DIAG"] != nil {
            machine.cuda.trace = { ring.add("[\(cpu.retired)] \($0)") }
        }
        // BEIGEBOX_EXC_LOG=PATH: one line per guest exception other than interrupts, decrementer,
        // FP-unavailable, system calls and trap instructions, plus each change of the current
        // application (CurApName): what a guest program was doing when it died.
        let exceptionLog = ProcessInfo.processInfo.environment["BEIGEBOX_EXC_LOG"].flatMap { path -> FileHandle? in
            FileManager.default.createFile(atPath: path, contents: nil)
            return FileHandle(forWritingAtPath: path)
        }
        var currentApp = ""
        func appName() -> String {
            let length = min(Int(cpu.peek(0x910) ?? 0), 31)
            return String(decoding: (0..<length).map { UInt8(cpu.peek(0x911 + UInt32($0)) ?? 63) }, as: UTF8.self)
        }
        if let exceptionLog {
            cpu.exceptionHook = { vector, pc, bits in
                if [0x500, 0x800, 0x900, 0xC00].contains(vector) || (vector == 0x700 && bits == 0x20000) { return }
                exceptionLog.write(Data("[\(cpu.retired)] \(String(vector, radix: 16)) pc \(hex(pc)) instr \(hex(cpu.peek(pc, width: 4) ?? 0)) dar \(hex(cpu.dar)) dsisr \(hex(cpu.dsisr)) bits \(hex(bits)) msr \(hex(cpu.msr)) 68k \(hex(cpu.gpr[24])) lr \(hex(cpu.lr)) app \(appName())\n".utf8))
            }
        }
        // BEIGEBOX_IO_LOG=PATH: MESH sequence commands, CDBs, outcomes and DBDMA channel 0 inputs.
        if let path = ProcessInfo.processInfo.environment["BEIGEBOX_IO_LOG"], FileManager.default.createFile(atPath: path, contents: nil),
           let ioLog = FileHandle(forWritingAtPath: path) {
            var pendingLines = ""
            let write: (String) -> Void = { pendingLines += "[\(cpu.retired)] \($0)\n"; if $0.hasPrefix("MESH CDB") || $0.hasPrefix("MESH exception") { ioLog.write(Data(pendingLines.utf8)); pendingLines = "" } }
            machine.heathrow.mesh.trace = { write("MESH \($0)") }
            machine.heathrow.dbdma[0].trace = { write("DMA \($0)") }
        }
        // BEIGEBOX_ATI_LOG=PATH: writes to display-control and drawing-engine registers.
        var flushATILog: () -> Void = {}
        if let path = ProcessInfo.processInfo.environment["BEIGEBOX_ATI_LOG"], FileManager.default.createFile(atPath: path, contents: nil),
           let atiLog = FileHandle(forWritingAtPath: path) {
            var pendingLines = ""
            machine.video.trace = { offset, value in
                guard offset >= 0x100 || offset <= 0x1C || offset == 0xA0 else { return }
                pendingLines += "\(cpu.retired) \(String(offset, radix: 16)) \(String(value, radix: 16)) pc \(hex(cpu.pc))\n"
                if offset == 0 && machine.video.displayWidth > 2048 {
                    pendingLines += "GPR \((0..<32).map { hex(cpu.gpr[$0]) }.joined(separator: " "))\n"
                    for k in -8...8 {
                        let pc = cpu.pc &+ UInt32(bitPattern: Int32(k * 4))
                        pendingLines += "CODE \(hex(pc)) \(hex(cpu.peek(pc, width: 4) ?? 0))\n"
                    }
                }
                if offset <= 0x1C || pendingLines.utf8.count > 60_000 { atiLog.write(Data(pendingLines.utf8)); pendingLines = "" }
            }
            flushATILog = { atiLog.write(Data(pendingLines.utf8)); pendingLines = "" }
        }
        // BEIGEBOX_SOUND_WAV=PATH: what the guest plays, as a 16-bit stereo WAV file.
        // BEIGEBOX_SOUND_LOG=1: print sound register writes and every block of frames played.
        // BEIGEBOX_SOUND_PLAY=1: play it on the host as the live window does (the sound chip then
        // runs on the host's clock, whatever the speed of emulation) and report what reached the
        // host mixer.
        // BEIGEBOX_SOUND_CLOCK=x: the sound chip takes x times the frames in a guest second, which
        // is what a guest emulated at 1/x of real time sees of a chip on the host's clock; 2 is
        // a guest at half speed. For checking, repeatably, that a guest's driver keeps up with it.
        // Guest time then stays the chip's clock with BEIGEBOX_SOUND_PLAY too (x = 1: the way
        // sound was played until 2026-12-11, to compare with).
        let soundFile = ProcessInfo.processInfo.environment["BEIGEBOX_SOUND_WAV"].flatMap { WAVFile(path: $0) }
        let soundLog = ProcessInfo.processInfo.environment["BEIGEBOX_SOUND_LOG"] != nil
        let soundPlay = ProcessInfo.processInfo.environment["BEIGEBOX_SOUND_PLAY"] != nil ? AudioOutput() : nil
        soundPlay?.measureMixer()
        soundPlay?.keepClock(of: machine)
        if let factor = Double(ProcessInfo.processInfo.environment["BEIGEBOX_SOUND_CLOCK"] ?? ""), factor > 0 {
            let sound = machine.heathrow.sound, channels = [machine.heathrow.dbdma[8], machine.heathrow.dbdma[9]], paced = sound.onRateChange
            sound.onRateChange = { rate in
                paced?(rate)
                for channel in channels { channel.bytesPerSecond = Int(Double(rate * 4) * factor) }
            }
            for channel in channels { channel.hostCredit = nil }
            sound.onRateChange?(sound.sampleRate)
        }
        if soundLog { machine.heathrow.sound.trace = { print("SOUND[\(cpu.retired)] \($0)") } }
        if soundFile != nil || soundLog || soundPlay != nil {
            machine.heathrow.sound.output = { samples, rate in
                if soundLog { print("SOUND[\(cpu.retired)] \(samples.count / 2) frames at \(rate) Hz, peak \(samples.map { abs(Int($0)) }.max() ?? 0)") }
                soundFile?.append(samples, rate: rate)
                soundPlay?.play(samples, rate: rate)
            }
        }
        let sampleFrom = UInt64(ProcessInfo.processInfo.environment["BEIGEBOX_SAMPLE_FROM"] ?? "") ?? .max
        let scriptAt = UInt64(ProcessInfo.processInfo.environment["BEIGEBOX_SCRIPT_AT"] ?? "") ?? .max // TEMP-SCRIPT
        let script = ((try? String(contentsOfFile: ProcessInfo.processInfo.environment["BEIGEBOX_SCRIPT"] ?? "", encoding: .utf8)) ?? "").split(separator: "\n").map { $0.split(separator: " ").map(String.init) }.filter { !$0.isEmpty }
        let scriptUsesElapsedCycles = ProcessInfo.processInfo.environment["BEIGEBOX_SCRIPT_CLOCK"] == "elapsed"
        var scriptPC = 0, scriptWait: UInt64 = 0, scriptButton = false, scriptOtherButtons: UInt8 = 0
        var samples: [UInt32: Int] = [:]
        var ppcSamples: [UInt32: Int] = [:]
        if let from = UInt64(ProcessInfo.processInfo.environment["BEIGEBOX_SCC_TRACE"] ?? "") {
            var last = "", repeats = 0, lines = 0
            machine.heathrow.scc.trace = { text in
                guard cpu.retired >= from, lines < 3000 else { return }
                let line = "\(hex(cpu.gpr[24])) \(text)"
                if line == last { repeats += 1; return }
                if repeats > 0 { print("SCC    (repeated \(repeats) more)") }
                last = line; repeats = 0; lines += 1
                print("SCC[\(cpu.retired)] sr=\(hex(cpu.gpr[26]))/\(hex(cpu.gpr[25])) \(line)")
            }
        }
        let dumpDiag: () -> Void = {
            keepNVRAM(machine)
            flushATILog()
            // BEIGEBOX_SERIAL=PATH: everything the guest sent to the serial ports (the last
            // 64 KiB), which is where Open Firmware and a kernel without a display print.
            if let path = ProcessInfo.processInfo.environment["BEIGEBOX_SERIAL"] {
                try? Data(machine.serialOutput).write(to: URL(fileURLWithPath: path))
            }
            soundFile?.close()
            if let soundPlay { usleep(400_000); print("DIAG " + soundPlay.report) }
            print(machine.diagnostics())
            print("DIAG " + cpu.m68kState)
            if let spec = ProcessInfo.processInfo.environment["BEIGEBOX_DUMP"] {
                let parts = spec.split(separator: ",").compactMap { UInt32($0, radix: 16) }
                if parts.count == 2 {
                    // A loop, not a closure: Swift 6.1 rejects capturing `cpu` in one here.
                    var bytes: [UInt8] = []
                    for offset in 0..<parts[1] { bytes.append(UInt8(cpu.peek(parts[0] &+ offset) ?? 0)) }
                    try? Data(bytes).write(to: URL(fileURLWithPath: "/tmp/guest-dump.bin"))
                    print("Dumped \(bytes.count) bytes from \(hex(parts[0])) to /tmp/guest-dump.bin")
                }
            }
            // BEIGEBOX_RAM=PATH: all of guest RAM at the end of the run, for searching the
            // values the guest computed (the clock frequencies the ROM publishes, for one).
            if let path = ProcessInfo.processInfo.environment["BEIGEBOX_RAM"] {
                try? Data(bytes: bus.ramPointer, count: bus.ramSize).write(to: URL(fileURLWithPath: path))
                print("Wrote \(bus.ramSize) bytes of guest RAM to \(path)")
            }
            if !samples.isEmpty {
                var pages: [UInt32: Int] = [:]
                for (pc, n) in samples { pages[pc & ~0xFF, default: 0] += n }
                let topPages: [String] = pages.sorted { $0.value > $1.value }.prefix(16).map { "\(hex($0.key)):\($0.value)" }
                print("68k PC samples (page: count): " + topPages.joined(separator: " "))
                for (pc, n) in samples.sorted(by: { $0.value > $1.value }).prefix(24) {
                    var words: [String] = []
                    for k in 0..<16 {
                        words.append(cpu.peek(pc &- 4 &+ UInt32(k * 2), width: 2).map { String(format: "%04X", $0) } ?? "????")
                    }
                    print("  68k \(hex(pc)) x\(n): [-4] \(words.joined(separator: " "))")
                }
                let topPPC: [String] = ppcSamples.sorted { $0.value > $1.value }.prefix(12).map { "\(hex($0.key)):\($0.value)" }
                print("PPC PC samples outside emulator: " + topPPC.joined(separator: " "))
                var name = ""
                for k in 0..<32 {
                    guard let c = cpu.peek(0x910 + UInt32(k)) else { continue }
                    name += c >= 32 && c < 127 ? String(UnicodeScalar(UInt8(c))) : "."
                }
                print("CurApName(0x910): \(name)")
            }
            if !ring.lines.isEmpty { print("CUDA trace tail:"); for line in ring.lines.suffix(60) { print("  " + line) } }
        }
        // BEIGEBOX_RING=N: keep PC, LR, CTR, CR, XER, MSR, the instruction and r0-r31 for the last N
        // instructions (from instruction BEIGEBOX_RING_FROM on) and write them, and guest RAM (.ram),
        // to BEIGEBOX_RING_FILE (default /tmp/beigebox-ring.bin) at a stop.
        let ringSize = Int(ProcessInfo.processInfo.environment["BEIGEBOX_RING"] ?? "") ?? 0
        let ringFrom = UInt64(ProcessInfo.processInfo.environment["BEIGEBOX_RING_FROM"] ?? "") ?? 0
        let ringStore = UnsafeMutablePointer<UInt32>.allocate(capacity: max(1, ringSize) * 40)
        var ringCount = 0
        let dumpRing = {
            guard ringSize > 0 else { return }
            var data = Data()
            for k in max(0, ringCount - ringSize)..<ringCount {
                data.append(UnsafeBufferPointer(start: ringStore + (k % ringSize) * 40, count: 40))
            }
            let path = ProcessInfo.processInfo.environment["BEIGEBOX_RING_FILE"] ?? "/tmp/beigebox-ring.bin"
            try? data.write(to: URL(fileURLWithPath: path))
            print("Ring: \(data.count / 160) instructions written to \(path)")
            try? Data(bytes: bus.ramPointer, count: bus.ramSize).write(to: URL(fileURLWithPath: path + ".ram"))
        }
        let breakpoints = Set((ProcessInfo.processInfo.environment["BEIGEBOX_BREAK"] ?? "")
            .split(separator: ",").compactMap { UInt32($0.replacingOccurrences(of: "0x", with: ""), radix: 16) })
        // BEIGEBOX_WATCH=hexPC,...: log up to 256 exact guest-PC hits without stopping.
        // Unlike breakpoints, watches use the normal run loop and report callback arguments.
        let watchpoints = Set((ProcessInfo.processInfo.environment["BEIGEBOX_WATCH"] ?? "")
            .split(separator: ",").compactMap { UInt32($0.replacingOccurrences(of: "0x", with: ""), radix: 16) })
        var watchHits = 0
        var recent = [(UInt32, UInt32)](repeating: (0, 0), count: 32)
        var cursor = 0, executed = 0
        let started = Date()
        do {
            var traceFrom = UInt64(ProcessInfo.processInfo.environment["BEIGEBOX_TRACE_FROM"] ?? "0") ?? 0
            let traceAtPC = UInt32(ProcessInfo.processInfo.environment["BEIGEBOX_TRACE_PC"] ?? "", radix: 16)
            var hits = Int(ProcessInfo.processInfo.environment["BEIGEBOX_TRACE_HIT"] ?? "1") ?? 1
            if traceAtPC != nil { traceFrom = .max }
            let slow = trace > 0 || !breakpoints.isEmpty
            let snapEvery = UInt64(ProcessInfo.processInfo.environment["BEIGEBOX_SNAP_EVERY"] ?? "0") ?? 0
            // BEIGEBOX_FAST=1: run in 400,000-instruction chunks and call the per-instruction hooks only once
            // per chunk (scripts and snapshots keep working; traces, samples and the ring see one in 400,000).
            let fast = ProcessInfo.processInfo.environment["BEIGEBOX_FAST"] != nil && watchpoints.isEmpty
            let body: (PowerPC750) -> Void = { cpu in
                if watchHits < 256 && watchpoints.contains(cpu.pc) {
                    watchHits += 1
                    print("WATCH[\(cpu.retired)] pc=\(hex(cpu.pc)) lr=\(hex(cpu.lr)) msr=\(hex(cpu.msr)) srr0=\(hex(cpu.srr0)) dar=\(hex(cpu.dar)) " +
                          (0...10).map { "r\($0)=\(hex(cpu.gpr[$0]))" }.joined(separator: " "))
                    var stack = cpu.gpr[1], frames: [String] = []
                    for _ in 0..<16 {
                        guard stack & 3 == 0, let next = cpu.peek(stack, width: 4),
                              let link = cpu.peek(stack &+ 8, width: 4) else { break }
                        frames.append("\(hex(stack)):\(hex(link))")
                        guard next > stack, UInt64(next) - UInt64(stack) <= 0x100000 else { break }
                        stack = next
                    }
                    print("WATCH stack " + frames.joined(separator: " "))
                    fflush(stdout)
                }
                if snapEvery > 0 && cpu.retired % snapEvery == 0 && cpu.retired > 0 {
                    screenshot(machine, "/tmp/snap-\(cpu.retired / 1_000_000_000)B.png")
                    print("MESH CDBs so far: \(machine.heathrow.mesh.log.count)"); fflush(stdout)
                }
                if diagEvery > 0 && cpu.retired % diagEvery == 0 {
                    print("PROGRESS \(cpu.retired / 1_000_000)M sccB_R0 \(machine.heathrow.scc.stats["B R0", default: 0]) CDBs \(machine.heathrow.mesh.cdbCount) cudaPackets \(machine.cuda.packetCount) ticks \((try? bus.read(0x16A)) ?? 0) irq500 \(cpu.exceptionCounts[0x500, default: 0]) pc \(hex(cpu.pc))")
                }
                let scriptClock = scriptUsesElapsedCycles ? cpu.elapsedCycles : cpu.retired
                if scriptClock >= scriptAt && (fast || scriptUsesElapsedCycles || cpu.retired % 400_000 == 0) && scriptPC < script.count && scriptClock >= scriptWait { // TEMP-SCRIPT
                    let c = script[scriptPC]
                    switch c[0] {
                    case "wait": scriptWait = scriptClock + (UInt64(c[1]) ?? 1) * 1_000_000; scriptPC += 1
                    case "moveto":
                        let v = Int(cpu.peek(0x830, width: 2) ?? 0), h = Int(cpu.peek(0x832, width: 2) ?? 0)
                        let dx = (Int(c[1]) ?? 0) - h, dy = (Int(c[2]) ?? 0) - v
                        if abs(dx) <= 1 && abs(dy) <= 1 { scriptPC += 1 } else {
                            func s(_ d: Int) -> Int { abs(d) > 40 ? (d > 0 ? 8 : -8) : abs(d) > 6 ? (d > 0 ? 3 : -3) : d.signum() }
                            machine.cuda.mouse(dx: s(dx), dy: s(dy), buttons: (scriptButton ? 1 : 0) | scriptOtherButtons)
                        }
                        scriptWait = scriptClock + 800_000
                    case "rel": machine.cuda.mouse(dx: Int(c[1]) ?? 0, dy: Int(c[2]) ?? 0, buttons: (scriptButton ? 1 : 0) | scriptOtherButtons); scriptPC += 1; scriptWait = scriptClock + 800_000
                    case "down", "up": scriptButton = c[0] == "down"; machine.cuda.mouse(dx: 0, dy: 0, buttons: (scriptButton ? 1 : 0) | scriptOtherButtons); scriptPC += 1; scriptWait = scriptClock + 3_000_000
                    case "rdown", "rup": // the mouse's second (right) button
                        scriptOtherButtons = c[0] == "rdown" ? 2 : 0
                        machine.cuda.mouse(dx: 0, dy: 0, buttons: (scriptButton ? 1 : 0) | scriptOtherButtons); scriptPC += 1; scriptWait = scriptClock + 3_000_000
                    case "keydown", "keyup": machine.cuda.key(UInt8(c[1], radix: 16) ?? 0, down: c[0] == "keydown"); scriptPC += 1; scriptWait = scriptClock + 2_000_000
                    case "hrel": // host window motion in points, as the live window sends it
                        machine.cuda.hostMouse(dx: Double(c[1]) ?? 0, dy: Double(c[2]) ?? 0, buttons: (scriptButton ? 1 : 0) | scriptOtherButtons)
                        scriptPC += 1; scriptWait = scriptClock + 800_000
                    case "pos": // the hardware cursor's position, for measuring the guest's pointer
                        if let d = machine.displayState() {
                            print("SCRIPT pos \(c.count > 1 ? c[1] : "") cycles \(cpu.elapsedCycles) cursor \(d.cursorVisible ? 1 : 0) x \(d.cursorLeft - d.cursorSkipX) y \(d.cursorTop - d.cursorSkipY)")
                        }
                        fflush(stdout); scriptPC += 1
                    case "snap":
                        print("SCRIPT snap \(c[1]) at \(cpu.retired / 1_000_000)M mouse v\(cpu.peek(0x830, width: 2) ?? 0) h\(cpu.peek(0x832, width: 2) ?? 0) IDE " + machine.heathrow.ide[0].commandCounts.sorted { $0.key < $1.key }.map { String(format: "%02Xx%d", $0.key, $0.value) }.joined(separator: " "))
                        screenshot(machine, c[1]); fflush(stdout); scriptPC += 1
                    default: scriptPC += 1
                    }
                }
                if let exceptionLog, cpu.retired % 2_000_000 == 0 {
                    let name = appName()
                    if name != currentApp { currentApp = name; exceptionLog.write(Data("[\(cpu.retired)] APP \(name)\n".utf8)) }
                }
                if cpu.retired >= sampleFrom && cpu.retired & 1023 == 0 {
                    if cpu.pc >> 24 == 0x68 { samples[cpu.gpr[24], default: 0] += 1 } else { ppcSamples[cpu.pc & ~0xFF, default: 0] += 1 }
                }
                if ringSize > 0 && cpu.retired >= ringFrom {
                    if ringCount > 0 { ringStore[((ringCount - 1) % ringSize) * 40 + 6] = cpu.lastInstruction }
                    let entry = ringStore + (ringCount % ringSize) * 40
                    entry[0] = cpu.pc; entry[1] = cpu.lr; entry[2] = cpu.ctr; entry[3] = cpu.cr; entry[4] = cpu.xer; entry[5] = cpu.msr
                    entry[6] = 0; entry[7] = UInt32(truncatingIfNeeded: cpu.retired)
                    cpu.gpr.withUnsafeBufferPointer { registers in
                        guard let base = registers.baseAddress else { return }
                        (entry + 8).update(from: base, count: 32)
                    }
                    ringCount += 1
                }
                recent[cursor] = (cpu.pc, 0)
                cursor = (cursor + 1) & 31
                guard slow else { return }
                if let at = traceAtPC, cpu.pc == at, traceFrom == .max { hits -= 1; if hits == 0 { traceFrom = cpu.retired } }
                if breakpoints.contains(cpu.pc) { print("BREAK at \(hex(cpu.pc))"); dump(cpu) }
                if cpu.retired >= traceFrom && executed < trace { executed += 1; print("\(hex(cpu.pc)): \(hex((try? cpu.fetchInstruction()) ?? 0))") }
            }
            let instrumented = slow || snapEvery > 0 || diagEvery > 0 || sampleFrom != .max ||
                ringSize > 0 || !watchpoints.isEmpty || exceptionLog != nil || (!script.isEmpty && scriptAt != .max)
            // BEIGEBOX_PACE=<1...60>: after BEIGEBOX_PACE_FROM steps, run the rest of the budget
            // the way the live window does — one frame of guest time per pass, executing
            // 1/<share> of it and letting the rest pass as skipped time — and sleep to a
            // deadline taken from the guest cycles that actually elapsed. Without a display
            // this is the only way to exercise idle skipping and to measure the guest-to-wall
            // ratio, so the figure is reported at the end. It is not the live window's
            // heuristic: the share here is fixed, not chosen from guest activity.
            let paceShare = Int(ProcessInfo.processInfo.environment["BEIGEBOX_PACE"] ?? "") ?? 0
            let paceFrom = UInt64(ProcessInfo.processInfo.environment["BEIGEBOX_PACE_FROM"] ?? "") ?? 0
            if paceShare > 0 {
                let rate = Double(machine.cuda.instructionsPerSecond)
                let frame = max(1, machine.cuda.instructionsPerSecond / 60)
                let executing = max(1, frame / min(60, paceShare))
                var done = 0
                while done < steps && !machine.poweredOff {
                    let count = min(400_000, steps - done)
                    try machine.run(count - 1)
                    try machine.run(1, perInstruction: body)
                    done += count
                    if cpu.elapsedCycles >= paceFrom { break }
                }
                let ticksBefore = (try? bus.read(0x16A)) ?? 0
                let cyclesBefore = cpu.elapsedCycles, retiredBefore = cpu.retired
                let startedPacing = ProcessInfo.processInfo.systemUptime
                var deadline = startedPacing
                while done < steps && !machine.poweredOff {
                    let before = cpu.elapsedCycles
                    try machine.run(executing, perInstruction: instrumented ? body : nil)
                    machine.idle(frame - executing)
                    done += executing
                    deadline += Double(cpu.elapsedCycles - before) / rate
                    let wait = deadline - ProcessInfo.processInfo.systemUptime
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                }
                let host = ProcessInfo.processInfo.systemUptime - startedPacing
                let guestSeconds = Double(cpu.elapsedCycles - cyclesBefore) / rate
                let ticks = ((try? bus.read(0x16A)) ?? 0) &- ticksBefore
                print(String(format: "PACED: %.2f guest seconds in %.2f host seconds (guest/wall %.3f), 1/%d of each frame executed",
                             guestSeconds, host, guestSeconds / max(host, 0.001), min(60, paceShare)))
                print(String(format: "PACED: guest Ticks +%u = %.2f per guest second (60 expected); %u instructions executed, %.1f MIPS of host time",
                             ticks, Double(ticks) / max(guestSeconds, 0.001),
                             cpu.retired - retiredBefore, Double(cpu.retired - retiredBefore) / max(host, 0.001) / 1e6))
            } else if fast {
                var done = 0
                while done < steps && !machine.poweredOff {
                    let count = min(400_000, steps - done)
                    try machine.run(count - 1)
                    try machine.run(1, perInstruction: body)
                    done += count
                }
            } else {
                try machine.run(steps, perInstruction: instrumented ? body : nil)
            }
            print(machine.poweredOff ? "SHUTDOWN: guest switched the machine off (CUDA power-down command) after \(cpu.retired) instructions."
                  : "Instruction budget exhausted; this is not a successful OS boot.")
        } catch {
            print("STOP: \(error)")
            let instruction = (try? cpu.fetchInstruction()).map(hex) ?? "unavailable"
            print("Fault instruction: pc=\(hex(cpu.pc)) opcode=\(instruction)")
            let code = (0..<16).map { offset in
                cpu.peek(cpu.pc &+ UInt32(offset * 4), width: 4).map(hex) ?? "unmapped"
            }
            print("Fault code: " + code.joined(separator: " "))
            var stack = cpu.gpr[1]
            for _ in 0..<16 {
                guard stack & 3 == 0, let next = cpu.peek(stack, width: 4),
                      let link = cpu.peek(stack &+ 8, width: 4) else { break }
                print("Fault stack: \(hex(stack)) lr=\(hex(link))")
                guard next > stack, UInt64(next) - UInt64(stack) <= 0x100000 else { break }
                stack = next
            }
            dumpRing()
            print("Recent attempted instructions:")
            for k in 0..<32 {
                let pc = recent[(cursor + k) & 31].0
                let saved = cpu.pc; cpu.pc = pc
                let instruction = (try? cpu.fetchInstruction()) ?? 0
                cpu.pc = saved
                print("  \(hex(pc)): \(hex(instruction))")
            }
            dump(cpu)
            if let processors = machine.processorReport { print(processors) }
            summary(machine, started); dumpDiag()
            report(bus)
            exit(2)
        }
        dump(cpu)
        if let processors = machine.processorReport { print(processors) }
        summary(machine, started); dumpDiag()
        report(bus)
        if let path = options["--screenshot"] { screenshot(machine, path) }
    }

    /// The card's scanout, kept between screenshots so that the pipeline is built once
    /// however many pictures a run writes (`BEIGEBOX_SNAP_EVERY`, scripted `snap`).
    static var scanout: MetalScanout?

    /// The host's Open Firmware client interface while --direct-boot is in use, so that the
    /// run's summary can report what the loaded program asked of it.
    static var firmware: OpenFirmwareClient?
    nonisolated(unsafe) static var directBootAgain: ((Machine) -> Bool)?

    /// Write the guest's screen to a PNG. The GPU draws it with the same pipeline and the
    /// same shader the live window uses (`MetalScanout.render`, no window needed); the
    /// processor's own scanout (`ATIRage.snapshot`) stands in where there is no Metal device.
    /// The line says which drew it, because the two are separate implementations of one
    /// picture (`Tests/BeigeBoxCoreTests/MetalScanoutTests.swift` checks that they agree).
    static func screenshot(_ machine: Machine, _ path: String) {
        machine.radeon7000?.syncMetal("screenshot")
        guard let state = machine.displayState() else { print("Screenshot: CRTC disabled, nothing written"); return }
        print("Video: \(machine.displayCard.rawValue) \(state.width)x\(state.height) depth code \(state.depth)")
        if scanout == nil, let device = MTLCreateSystemDefaultDevice() {
            let memory = machine.displayMemory
            scanout = try? MetalScanout(device: device, vram: memory.pointer, size: memory.size)
        }
        var drawnBy = "GPU"
        var frame = try? scanout?.render(state)
        if frame == nil, machine.displayCard == .mach64 { drawnBy = "processor"; frame = machine.video.snapshot() }
        guard let (w, h, pixels) = frame else { print("Screenshot: nothing drawn"); return }
        var data = pixels
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                  let image = context.makeImage(),
                  let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else { return false }
            CGImageDestinationAddImage(dest, image, nil)
            return CGImageDestinationFinalize(dest)
        }
        print(ok ? "Screenshot written: \(path) (\(w)x\(h), drawn by the \(drawnBy))" : "Screenshot failed")
    }


    static func summary(_ machine: Machine, _ started: Date) {
        let seconds = Date().timeIntervalSince(started)
        let cpu = machine.cpu
        print("Graphics: software INIT patches \(machine.softwareDrawingPatches), host QuickDraw spans \(machine.acceleratedSpans), Mach64 rectangles \(machine.video.rectangleCount)")
        if let card = machine.radeon7000 {
            print("Radeon drawing: \(card.rectangles) 2D rectangles (\(card.gpuRectangleCount) on GPU), \(card.primitives3D) 3D primitives, \(card.gpuTriangleCount) GPU triangles (\(card.gpuTexturedTriangleCount) textured), \(card.gpuSubmissions) Metal submissions, emulator waited on the GPU \(card.gpuWaits) times")
            let reasons = card.metalFlushReasons.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key) \($0.value)" }
            if !reasons.isEmpty { print("Radeon Metal flushes: " + reasons.joined(separator: ", ")) }
            let waits = card.metalWaitReasons.sorted { $0.value > $1.value }.prefix(10).map { "\($0.key) \($0.value)" }
            if !waits.isEmpty { print("Radeon GPU waits: " + waits.joined(separator: ", ")) }
        }
        if !machine.guestRoutines.enabled.isEmpty {
            print("Host routines run: " + machine.guestRoutines.enabled.map { "\($0.name) \(machine.guestRoutines.runs[$0.name] ?? 0)" }.joined(separator: ", "))
        }
        print(String(format: "Elapsed %.2fs, %.1f MIPS", seconds, Double(cpu.retired) / max(seconds, 0.001) / 1e6))
        print("SRR0=\(hex(cpu.srr0)) SRR1=\(hex(cpu.srr1)) DAR=\(hex(cpu.dar)) DSISR=\(hex(cpu.dsisr)) SDR1=\(hex(cpu.sdr1)) HID0=\(hex(cpu.hid0)) DEC=\(hex(cpu.decrementer))")
        print("Exceptions: " + cpu.exceptionCounts.sorted { $0.key < $1.key }.map { "\(String(format: "0x%X", $0.key))×\($0.value)" }.joined(separator: " "))
        print("Illegal opcodes: " + cpu.illegalOpcodes.sorted { $0.value > $1.value }.prefix(12).map { "\(hex($0.key))×\($0.value)" }.joined(separator: " "))
        let h = machine.heathrow, via = h.via
        print("Heathrow: events \(hex(h.interruptEvents[0]))/\(hex(h.interruptEvents[1])) enables \(hex(h.interruptEnables[0]))/\(hex(h.interruptEnables[1])) levels \(hex(h.interruptLevels[0]))/\(hex(h.interruptLevels[1])) FCR \(h.featureControl.map { hex($0) })")
        print("VIA: IFR \(String(via.interruptFlags, radix: 16)) IER \(String(via.interruptEnable, radix: 16)) ACR \(String(via.auxiliary, radix: 16)) PB \(String(via.portBValue, radix: 16)) DIRB \(String(via.directionB, radix: 16))")
        print("Unmodeled Heathrow blocks: \(h.unmodeledAccesses.sorted { $0.key < $1.key }.map { "\(hex($0.key))×\($0.value)" })  ROM writes: \(machine.bus.romWrites)")
        if !machine.heathrow.mesh.log.isEmpty { print("MESH: " + machine.heathrow.mesh.log.suffix(70).joined(separator: " | ")) }
        if !machine.cuda.log.isEmpty { print("CUDA packets: " + machine.cuda.log.suffix(12).joined(separator: " | ")) }
        if !machine.serialOutput.isEmpty {
            let text = machine.serialOutput.suffix(600).map { $0 >= 32 && $0 < 127 || $0 == 10 ? String(UnicodeScalar($0)) : String(format: "<%02X>", $0) }.joined()
            print("Serial output: \(text)")
        }
        if let firmware {
            print("Client interface calls: " + (firmware.calls.isEmpty ? "none"
                : firmware.calls.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: " ")))
            if !firmware.unimplemented.isEmpty {
                print("Client interface not implemented: "
                      + firmware.unimplemented.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: " "))
            }
            for text in firmware.interpreted.prefix(40) { print("Client Forth: \(text)") }
            if !firmware.consoleOutput.isEmpty {
                print("Client console: " + String(asciiOf: firmware.consoleOutput.suffix(1200)))
            }
        }
    }

    static func report(_ bus: MemoryBus) {
        guard let log = bus.surveyLog else { return }
        print("Survey: \(log.count) distinct unmapped accesses tolerated")
        for (access, count) in log.sorted(by: { $0.key < $1.key }) { print("  \(access) ×\(count)") }
    }

    static func dump(_ cpu: PowerPC750) {
        print("Retired: \(cpu.retired) | PC=\(hex(cpu.pc)) MSR=\(hex(cpu.msr)) CR=\(hex(cpu.cr))")
        let jit = cpu.jitCounts
        if jit.compiled > 0 {
            print("JIT: \(jit.compiled) blocks compiled, \(jit.runs) runs, \(jit.instructions) instructions (\(String(format: "%.1f", Double(jit.instructions) * 100 / Double(max(1, cpu.retired))))% of those retired)")
            print("JIT compiles: " + cpu.jitCompileReport)
        }
        print("LR=\(hex(cpu.lr)) CTR=\(hex(cpu.ctr)) XER=\(hex(cpu.xer))")
        for row in stride(from: 0, to: 32, by: 4) {
            print((row..<(row + 4)).map { "r\($0)=\(hex(cpu.gpr[$0]))" }.joined(separator: " "))
        }
    }
}

final class MachineBox: @unchecked Sendable {
    let machine: Machine
    init(_ machine: Machine) { self.machine = machine }
}

final class DiagRing {
    var lines: [String] = []
    func add(_ line: String) { lines.append(line); if lines.count > 400 { lines.removeFirst(200) } }
}
