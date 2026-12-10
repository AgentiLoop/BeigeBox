import Foundation

/// The Open Firmware client interface, as the host, for a client program the emulator loaded
/// itself (`OpenFirmwareClient.boot`): Rhapsody's and Mac OS X Server's secondary loader.
///
/// Why it exists: the beige G3 ROM's own firmware cannot read the CD in this emulator (see
/// Docs/MacOSXServer12Boot.md — three CDBs, 174,630 FIFO polls, a five-second timeout and an
/// abort), so nothing in the machine ever loads the Apple_Rhapsody_Loader partition. This
/// loads it the way the firmware's partition boot would, and answers the client interface
/// calls the loaded program makes.
///
/// Calling convention (IEEE 1275-1994 section 6.3.1, "Client interface"): the client program
/// is entered with r5 = the address of the client interface handler, r6 and r7 = the boot
/// argument string and its length. It calls the handler with r3 = the address of an array of
/// cells: the service name's address, the number of arguments, the number of return values,
/// then the arguments, then room for the return values. The handler returns 0 in r3 when the
/// call was made and -1 when it was not.
///
/// The direct-boot tree includes memory and read-only /boot-disk partition streams.
/// Filesystem loading and MMU methods are not yet supported.
public final class OpenFirmwareClient {
    /// How the boot code is placed in memory.
    public enum Mode: String {
        /// pmBootSize bytes at pmBootAddr, entered at pmBootEntry: what Open Firmware's
        /// partition boot does with the partition map's own figures.
        case flat
        /// Each Mach-O segment at its vmaddr, entered at the LC_UNIXTHREAD pc.
        case machO = "macho"
    }

    /// What `boot` loaded, for the run's log.
    public struct Loaded {
        public let partition: ApplePartitionMap.Entry
        public let mode: Mode
        public let entry: UInt32
        public let bytes: Int
        public let segments: [String]
    }

    /// Where the handler sits in guest memory: reaching it is the call (PowerPC750.hostCall).
    public let handlerAddress: UInt32
    /// The stack the client program is entered with, below the handler, as the firmware's own
    /// memory at the top of RAM would be.
    public let stackPointer: UInt32
    /// The boot argument string in guest memory (r6/r7).
    public let argumentsAddress: UInt32
    public let arguments: String

    /// One line per client interface call.
    public var log: ((String) -> Void)?
    /// How often each service was called.
    public private(set) var calls: [String: Int] = [:]
    /// The services that were called and are not implemented, with their counts.
    public private(set) var unimplemented: [String: Int] = [:]
    /// Recent console bytes from the `write` service and Forth output.
    public private(set) var consoleOutput: [UInt8] = []
    /// The Forth text the client asked the firmware to `interpret`, in order.
    public private(set) var interpreted: [String] = []
    /// Set when the client called `exit` or `boot`.
    public private(set) var exited = false

    /// BEIGEBOX_OF_PRETEND_INTERPRET=1: see the `interpret` case in `handle`.
    private let pretendsInterpret = ProcessInfo.processInfo.environment["BEIGEBOX_OF_PRETEND_INTERPRET"] == "1"
    private let forth: Forth
    private unowned let machine: Machine
    /// Real-mode RAM ownership shared by client claim/release calls.
    private let memory: FirmwareMemory
    private let bootMedium: FileHandle
    private let bootMediumSize: UInt64
    private struct Stream {
        let start: UInt64
        let size: UInt64
        var position: UInt64 = 0
    }
    private let partitions: [ApplePartitionMap.Entry]
    private var streams: [UInt32: Stream] = [:]
    private let stringBase: UInt32
    private var stringNext: UInt32
    private var stringSlot = 0
    private let packagePaths: [String: UInt32] = ["/": 1, "/chosen": 2, "/memory": 3, "/openprom": 4, "/boot-disk": 5,
                                                  "/ATY,mach64": 6, "/mac-io/escc": 7, "/mac-io/mesh": 8, "/mac-io/davbus": 9,
                                                  "/mac-io/floppy": 10, "/mac-io/via-cuda": 11, "/mac-io/ide": 12,
                                                  "/mac-io": 13]
    /// Each package's parent. Rhapsody's autoconf matches its driver config table
    /// against the names of the root's children (observed: it compares each entry's
    /// "Matching" value with "memory", "dbdma", ... at 0x15C4B4), so the mac-io devices
    /// are published as children of the root rather than of /mac-io.
    private let parents: [UInt32: UInt32] = [2: 1, 3: 1, 4: 1, 5: 1, 6: 1,
                                             7: 13, 8: 13, 9: 13, 10: 13, 11: 13, 12: 13, 13: 1]
    /// Where this firmware puts the mac-io controller. A firmware assignment, not a
    /// measured board reset: `boot` programs the same value into Heathrow's BAR, and
    /// the /mac-io node publishes it as AAPL,address.
    public static let platformIOBase: UInt32 = 0xF300_0000
    /// Where this firmware puts the display's 16 MiB memory aperture, and the mode it
    /// leaves set: Rhapsody's IOOFFramebuffer draws into the frame buffer the firmware
    /// published and does not program the CRTC itself.
    public static let displayBase: UInt32 = 0x8100_0000
    public static let displayRegisterBase: UInt32 = 0x8080_0000
    public static let displayWidth = 640, displayHeight = 480, displayDepth = 8
    private var properties: [UInt32: [String: [UInt8]]] = [:]
    private var propertyAddresses: [UInt32: [String: UInt32]] = [:]
    private var instances: [UInt32: UInt32] = [:]
    private var nextInstance: UInt32 = 0x1_0000
    private var chosenMemory: UInt32 = 0

    private init(machine: Machine, handlerAddress: UInt32, stackPointer: UInt32,
                 argumentsAddress: UInt32, arguments: String, bootMedium: FileHandle, bootMediumSize: UInt64,
                 partitions: [ApplePartitionMap.Entry]) {
        self.machine = machine
        self.bootMedium = bootMedium
        self.bootMediumSize = bootMediumSize
        self.partitions = partitions
        // DR2 consumes this hexadecimal partition suffix before opening the raw device;
        // its own reader adds the APM start. Do not offset the firmware stream as well.
        // An empty filename takes DR2's raw-partition path rather than UFS lookup.
        let bootFile = partitions.first(where: { $0.type == "Apple_Rhapsody_UFS" })
            .map { "/boot-disk:" + String($0.index, radix: 16) + ",mach_kernel" } ?? "/boot-disk,"
        forth = Forth(bootFile: bootFile)
        self.handlerAddress = handlerAddress
        self.stackPointer = stackPointer
        self.argumentsAddress = argumentsAddress
        self.arguments = arguments
        stringBase = UInt32(machine.bus.ramSize - 0x10_0000)
        stringNext = stringBase + 0x2_0000
        memory = FirmwareMemory(limit: stringBase)
        func text(_ value: String) -> [UInt8] { Array(value.utf8) + [0] }
        func cell(_ value: UInt32) -> [UInt8] {
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
        }
        properties = [
            // IEEE 1275-1994: the root node's name is "device-tree". Rhapsody's kernel
            // matches its IODeviceTreeBus driver on that name, and that bus is what
            // enumerates every other node, so the root cannot be called "/".
            1: ["name": text("device-tree"), "#address-cells": cell(1), "#size-cells": cell(1),
                "compatible": text("AAPL,Gossamer"), "model": text("AAPL,Gossamer"),
                ],
            // DR2's loader reads the kernel's arguments from /chosen's machargs property
            // (its Forth: `" /chosen" find-package if " machargs" rot GPP$ ...`), so the
            // run's --boot-args have to appear there as well as in bootargs.
            2: ["name": text("chosen"), "bootargs": text(arguments), "machargs": text(arguments)],
            3: ["name": text("memory"), "device_type": text("memory"),
                "reg": cell(0) + cell(UInt32(machine.bus.ramSize))],
            4: ["name": text("openprom"), "model": text("BeigeBox original firmware")],
            5: ["name": text("boot-disk"), "device_type": text("block")],
            // The platform nodes Rhapsody's kernel walks. It finds the I/O base from a
            // dbdma node's AAPL,address, then each controller's own offset from its reg,
            // and adds the two. The offsets are this machine's modeled Heathrow decodes;
            // the base is the firmware assignment `boot` writes to Heathrow's BAR.
            13: ["name": text("pci106b,7"), "device_type": text("dbdma"),
                "ranges": cell(0) + cell(Self.platformIOBase) + cell(0x8_0000),
                "#address-cells": cell(1), "#size-cells": cell(1),
                "AAPL,address": cell(Self.platformIOBase),
                "reg": cell(0x8000) + cell(0xD00) + cell(0)],
            // The serial offset is the kernel's own constant; this node only has to exist.
            7: ["name": text("escc"), "device_type": text("escc"),
                "AAPL,address": cell(Self.platformIOBase + 0x1_2000)],
            // This machine's own Heathrow wiring (Machine.swift): MESH 12, IDE channels
            // 13 and 14, VIA 18. Rhapsody's device-tree bus reads AAPL,interrupts (its
            // strings: "AAPL,interrupts", "%s: couldn't get interrupts."), so publish both
            // that and the IEEE 1275 name.
            8: ["name": text("mesh"), "reg": cell(0x1_0000) + cell(0x100) + cell(0x8000),
                "interrupts": cell(12), "AAPL,interrupts": cell(12),
                "AAPL,address": cell(Self.platformIOBase + 0x1_0000)],
            9: ["name": text("davbus"), "device_type": text("davbus"),
                "reg": cell(0x1_4000) + cell(0x100) + cell(0),
                "AAPL,address": cell(Self.platformIOBase + 0x1_4000)],
            10: ["name": text("floppy"), "AAPL,connector": text("floppy"),
                 "reg": cell(0x1_5000) + cell(0x1000) + cell(0),
                 "AAPL,address": cell(Self.platformIOBase + 0x1_5000)],
            11: ["name": text("via-cuda"), "device_type": text("cuda"),
                 "reg": cell(0x1_6000) + cell(0x2000) + cell(0), "interrupts": cell(18), "AAPL,interrupts": cell(18),
                 "AAPL,address": cell(Self.platformIOBase + 0x1_6000)],
            // The loader looks for this node by name when it loads a native display
            // driver ("Looking for device ATY,mach64"), and the kernel matches its own
            // framebuffer driver on device_type display.
            6: ["name": text("ATY,mach64"), "device_type": text("display"),
                 "AAPL,address": cell(Self.displayBase), "address": cell(Self.displayBase),
                 "width": cell(UInt32(Self.displayWidth)), "height": cell(UInt32(Self.displayHeight)),
                 "depth": cell(UInt32(Self.displayDepth)),
                 "linebytes": cell(UInt32(Self.displayWidth * Self.displayDepth / 8))],
            12: ["name": text("ide"), "device_type": text("ide"),
                 // Two (offset, size) pairs, one per channel: a third, zero-sized pair
                 // made the kernel's bus reject the node ("couldn't get physical range").
                 "reg": cell(0x2_0000) + cell(0x1000) + cell(0x2_1000) + cell(0x1000),
                 "interrupts": cell(13) + cell(14),
                 "AAPL,interrupts": cell(13) + cell(14),
                 "AAPL,address": cell(Self.platformIOBase + 0x2_0000) + cell(Self.platformIOBase + 0x2_1000)]
        ]
        chosenMemory = openDevice("/memory")
        properties[2]?["memory"] = cell(chosenMemory)
        // IEEE 1275-1994 3.5: /chosen's stdout is the console's open instance. It is how
        // an OS finds the display the firmware was using, so it points at /display.
        properties[2]?["stdout"] = cell(openDevice("/ATY,mach64"))
        forth.milliseconds = { [unowned self] in self.milliseconds }
        forth.delayMilliseconds = { [unowned machine] duration in
            let perMillisecond = UInt64(max(1, machine.cuda.instructionsPerSecond / 1000))
            // Machine.run accounts for these cycles once the host call returns.
            machine.cpu.skipTime(Int(UInt64(duration) * perMillisecond))
        }
        forth.findPackage = { [unowned self] path in self.packagePaths[path] }
        forth.openDevice = { [unowned self] path in self.openDevice(path) }
        forth.closeDevice = { [unowned self] handle in self.closeDevice(handle) }
        forth.instancePackage = { [unowned self] handle in self.instances[handle] }
        let memoryMethods = forth.memoryMethods(
            claim: { [unowned self] address, size, alignment in
                self.memory.claim(address: address, size: size, alignment: alignment)
            },
            release: { [unowned self] address, size in
                self.memory.release(address: address, size: size)
            })
        let streamMethods = forth.streamMethods(
            read: { [unowned self] handle, address, count in
                self.readStream(handle, address: address, count: count)
            },
            seek: { [unowned self] handle, position in self.seekStream(handle, position: position) })
        let displayMethods = forth.displayMethods { [unowned machine] address, start, count in
            guard start <= 256, count <= 256 - start,
                  UInt64(address) + UInt64(count) * 3 <= UInt64(machine.bus.ramSize) else {
                throw Forth.Fault(code: -9, description: "invalid display palette")
            }
            for index in 0..<Int(count) * 3 {
                machine.video.palette[Int(start) * 3 + index] = machine.bus.ramPointer[Int(address) + index]
            }
        }
        forth.frameBufferAddress = { Self.displayBase }
        forth.setPackageProperty = { [unowned self] package, name, bytes in
            guard self.properties[package] != nil else {
                throw Forth.Fault(code: -9, description: "invalid property package")
            }
            self.properties[package]?[name] = bytes
            self.propertyAddresses[package]?.removeValue(forKey: name)
        }
        forth.findMethod = { package, name in
            package == 3 ? memoryMethods[name] : (package == 5 ? streamMethods[name] : (package == 6 ? displayMethods[name] : nil))
        }
        forth.packageProperty = { [unowned self] handle, name in
            guard let bytes = self.properties[handle]?[name] else { return nil }
            if let address = self.propertyAddresses[handle]?[name] {
                return (address, UInt32(bytes.count))
            }
            guard let store = self.forth.storeString else {
                throw Forth.Fault(code: -9, description: "no property storage")
            }
            let address = try store(bytes, true)
            self.propertyAddresses[handle, default: [:]][name] = address
            return (address, UInt32(bytes.count))
        }
        forth.output = { [unowned self] bytes in
            self.consoleOutput += bytes
            if self.consoleOutput.count > 65536 {
                self.consoleOutput.removeFirst(self.consoleOutput.count - 65536)
            }
            self.log?("Forth output: " + String(asciiOf: bytes))
        }
        forth.read = { [unowned machine] address, width in
            guard UInt64(address) + UInt64(width) <= UInt64(machine.bus.ramSize)
                || (address >= Self.displayBase && UInt64(address) + UInt64(width) <= UInt64(Self.displayBase) + UInt64(Self.displayWidth * Self.displayHeight)) else {
                throw Forth.Fault(code: -9, description: "Forth read outside RAM")
            }
            return try machine.bus.read(address, width: width)
        }
        forth.write = { [unowned machine] address, width, value in
            guard UInt64(address) + UInt64(width) <= UInt64(machine.bus.ramSize)
                || (address >= Self.displayBase && UInt64(address) + UInt64(width) <= UInt64(Self.displayBase) + UInt64(Self.displayWidth * Self.displayHeight)) else {
                throw Forth.Fault(code: -9, description: "Forth write outside RAM")
            }
            try machine.bus.write(address, width: width, value: value)
        }
        forth.storeString = { [unowned self] bytes, persistent in
            guard bytes.count <= 65536 else {
                throw Forth.Fault(code: -18, description: "Forth string too long")
            }
            let address: UInt32
            if persistent {
                let size = UInt32(max(1, bytes.count))
                guard UInt64(self.stringNext) + UInt64(size) <= UInt64(self.stackPointer - 0x1_0000) else {
                    throw Forth.Fault(code: -8, description: "Forth string dictionary full")
                }
                address = self.stringNext
                self.stringNext += size
            } else {
                address = self.stringBase + UInt32(self.stringSlot * 65536)
                self.stringSlot ^= 1
            }
            for (offset, byte) in bytes.enumerated() {
                self.machine.bus.ramPointer[Int(address) + offset] = byte
            }
            return address
        }
    }

    /// Load the medium's Apple_Rhapsody_Loader partition into guest memory and leave the
    /// processor at its entry point with the client interface installed. Throws when the
    /// medium has no such partition or it does not fit in RAM.
    @discardableResult
    public static func boot(machine: Machine, image url: URL, mode: Mode, arguments: String = "",
                            log: ((String) -> Void)? = nil) throws -> (OpenFirmwareClient, Loaded) {
        let medium = try BlockImage(url: url, readOnly: true)
        let map = try ApplePartitionMap(image: medium)
        guard let partition = map.first(type: "Apple_Rhapsody_Loader") else {
            throw EmulationError.configuration("\(url.lastPathComponent) has no Apple_Rhapsody_Loader partition: "
                + map.entries.map(\.type).joined(separator: ", "))
        }
        let code = map.bootCode(partition, from: medium)
        guard code.count == Int(partition.bootSize), partition.bootSize > 0 else {
            throw EmulationError.configuration("Could not read \(partition.bootSize) bytes of boot code from p\(partition.index)")
        }
        let ram = machine.bus.ramPointer, ramSize = machine.bus.ramSize
        // The firmware's own memory sits at the top of RAM; put the handler, the stack and
        // the argument string there, where the loader's segments cannot reach them.
        guard ramSize >= 32 * 1024 * 1024 else {
            throw EmulationError.configuration("Direct boot needs at least 32 MiB of RAM")
        }
        let handler = UInt32(ramSize - 0x8000)
        let client = OpenFirmwareClient(machine: machine, handlerAddress: handler,
                                        stackPointer: UInt32(ramSize - 0x1_0000),
                                        argumentsAddress: handler + 0x40, arguments: arguments,
                                        bootMedium: try FileHandle(forReadingFrom: url), bootMediumSize: medium.size,
                                        partitions: map.entries)
        client.log = log

        var segments: [String] = []
        var entry = partition.bootEntry
        let image = MachOImage(code)
        switch mode {
        case .flat:
            guard UInt64(partition.bootLoad) + UInt64(code.count) <= UInt64(client.stringBase) else {
                throw EmulationError.configuration("Boot code does not fit in RAM at \(hex(partition.bootLoad))")
            }
            code.withUnsafeBytes { memcpy(ram + Int(partition.bootLoad), $0.baseAddress!, code.count) }
            client.memory.reserve(address: partition.bootLoad, size: UInt32(code.count))
            segments.append("flat \(code.count) bytes at \(hex(partition.bootLoad))")
        case .machO:
            guard let image else {
                throw EmulationError.configuration("p\(partition.index)'s boot code is not a PowerPC Mach-O executable")
            }
            for segment in image.segments where segment.size > 0 {
                guard UInt64(segment.address) + UInt64(segment.size) <= UInt64(client.stringBase) else {
                    throw EmulationError.configuration("Segment \(segment.name) does not fit in RAM at \(hex(segment.address))")
                }
                memset(ram + Int(segment.address), 0, Int(segment.size))
                client.memory.reserve(address: segment.address, size: segment.size)
                let count = min(Int(segment.fileSize), max(0, code.count - Int(segment.offset)))
                if count > 0 {
                    code.withUnsafeBytes { memcpy(ram + Int(segment.address), $0.baseAddress! + Int(segment.offset), count) }
                }
                segments.append("\(segment.name) \(count) bytes at \(hex(segment.address)) of \(hex(segment.size))")
            }
            guard let machOEntry = image.entry else {
                throw EmulationError.configuration("p\(partition.index)'s Mach-O has no LC_UNIXTHREAD entry point")
            }
            entry = machOEntry
        }

        // The argument string the client is handed, then the handler's own word: an illegal
        // instruction, so that reaching it any other way than through the host call is loud.
        let text = [UInt8](arguments.utf8) + [0]
        text.withUnsafeBytes { memcpy(ram + Int(client.argumentsAddress), $0.baseAddress!, text.count) }
        for k in 0..<4 { ram[Int(handler) + k] = 0 }

        try machine.bus.installClientScratch()
        // Put the mac-io controller where the /mac-io node says it is and enable its memory
        // decode, before the client program or the kernel it loads reads either. Firmware
        // policy, not a measured board reset. Config space is little-endian.
        try machine.heathrow.write(offset: 0x10, width: 4, value: platformIOBase.byteSwapped)
        try machine.heathrow.write(offset: 4, width: 2, value: 0x0200)
        // The display the firmware leaves running: aperture and register BARs, memory
        // decode, and a CRTC mode matching the /display node's own properties. A real
        // Open Firmware hands its client a display already showing something.
        try machine.video.write(offset: 0x10, width: 4, value: displayBase.byteSwapped)
        try machine.video.write(offset: 0x18, width: 4, value: displayRegisterBase.byteSwapped)
        try machine.video.write(offset: 4, width: 2, value: 0x0200)
        machine.video.setFirmwareMode(width: displayWidth, height: displayHeight, depth: displayDepth)
        let cpu = machine.cpu
        // The mapping Open Firmware leaves behind for its client: BAT0 identity-maps the
        // first 256 MiB of RAM, BAT1 the guarded 0xF0000000 I/O window. The client is still
        // entered in real mode (MSR below); these only matter once it enables the MMU, which
        // Rhapsody's kernel does on its first instruction. Sizes are firmware choices.
        cpu.ibat = [0x1FFE, 2, 0, 0, 0, 0, 0, 0]
        cpu.dbat = [0x1FFE, 2, 0xF000_1FFE, 0xF000_003A, 0, 0, 0, 0]
        // The caches the ROM's firmware leaves enabled: HID0[ICE] and HID0[DCE]
        // (MPC750UM Table 2-6). Rhapsody's kernel zeroes pages with dcbz, which takes an
        // alignment exception on a 750 while the data cache is disabled, so a client
        // entered with HID0 = 0 cannot get past its first page zero.
        cpu.hid0 |= 0x0000_C000
        cpu.hostCallAddress = handler
        cpu.hostCall = { [unowned client] in client.handle($0) }
        cpu.msr = 0                       // real mode, interrupts off: the firmware's own state
        cpu.pc = entry
        cpu.lr = handler                  // a client that returns lands in the handler
        cpu.gpr[1] = client.stackPointer
        cpu.gpr[3] = 0
        cpu.gpr[4] = 0
        cpu.gpr[5] = handler
        cpu.gpr[6] = arguments.isEmpty ? 0 : client.argumentsAddress
        cpu.gpr[7] = UInt32(arguments.utf8.count)
        return (client, Loaded(partition: partition, mode: mode, entry: entry, bytes: code.count, segments: segments))
    }

    private var milliseconds: UInt32 {
        let perMillisecond = UInt64(max(1, machine.cuda.instructionsPerSecond / 1000))
        return UInt32(truncatingIfNeeded: machine.cpu.elapsedCycles / perMillisecond)
    }

    private func openDevice(_ path: String) -> UInt32 {
        // /boot-disk:N selects a decimal, 1-based APM entry; zero selects the raw medium.
        // Aliases and filenames are not supported.
        guard instances.count < 256, nextInstance < UInt32.max else { return 0 }
        let package: UInt32
        var stream: Stream?
        if path == "/ATY,mach64" {
            package = 6
        } else if path == "/memory" {
            package = 3
        } else if path == "/boot-disk" || path.hasPrefix("/boot-disk:") {
            package = 5
            let suffix = path == "/boot-disk" ? "0" : String(path.dropFirst("/boot-disk:".count))
            guard !suffix.isEmpty, suffix.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let index = UInt32(suffix) else { return 0 }
            if index == 0 {
                stream = Stream(start: 0, size: bootMediumSize)
            } else {
                guard let entry = partitions.first(where: { $0.index == Int(index) }) else { return 0 }
                let start = UInt64(entry.start) * UInt64(ApplePartitionMap.blockSize)
                let size = UInt64(entry.blocks) * UInt64(ApplePartitionMap.blockSize)
                guard size > 0, start <= bootMediumSize, size <= bootMediumSize - start else { return 0 }
                stream = Stream(start: start, size: size)
            }
        } else {
            return 0
        }
        let handle = nextInstance
        nextInstance += 1
        instances[handle] = package
        if let stream {
            streams[handle] = stream
            log?("boot-disk open \(path) handle=\(hex(handle)) start=\(stream.start) size=\(stream.size)")
        }
        return handle
    }

    private func closeDevice(_ handle: UInt32) {
        instances.removeValue(forKey: handle)
        streams.removeValue(forKey: handle)
        if handle == chosenMemory {
            properties[2]?.removeValue(forKey: "memory")
            propertyAddresses[2]?.removeValue(forKey: "memory")
            chosenMemory = 0
        }
    }

    private func seekStream(_ handle: UInt32, position: UInt64) -> UInt32 {
        guard let stream = streams[handle], position <= stream.size else {
            log?("boot-disk seek rejected handle=\(hex(handle)) position=\(position)")
            return .max
        }
        streams[handle]?.position = position
        log?("boot-disk seek handle=\(hex(handle)) position=\(position) absolute=\(stream.start + position)")
        return 0
    }

    private func readStream(_ handle: UInt32, address: UInt32, count: UInt32) -> UInt32 {
        // Bound each host operation, and validate the full requested guest buffer first.
        guard let stream = streams[handle], count <= 0x10_0000,
              UInt64(address) + UInt64(count) <= UInt64(machine.bus.ramSize) else {
            log?("boot-disk read rejected handle=\(hex(handle)) address=\(hex(address)) requested=\(count)")
            return .max
        }
        let absolute = stream.start + stream.position
        let length = Int(min(UInt64(count), stream.size - stream.position))
        if length == 0 {
            log?("boot-disk read handle=\(hex(handle)) position=\(stream.position) absolute=\(absolute) address=\(hex(address)) requested=\(count) actual=0")
            return 0
        }
        do {
            try bootMedium.seek(toOffset: absolute)
            let data = try bootMedium.read(upToCount: length) ?? Data()
            let bytes = Array(data)
            machine.bus.writeDMA(address, bytes: bytes[...])
            streams[handle]?.position = stream.position + UInt64(bytes.count)
            if let log {
                let prefix = bytes.prefix(16).map { String(format: "%02X", $0) }.joined()
                log("boot-disk read handle=\(hex(handle)) position=\(stream.position) absolute=\(absolute) address=\(hex(address)) requested=\(count) actual=\(bytes.count) prefix=\(prefix)")
            }
            return UInt32(bytes.count)
        } catch {
            log?("boot-disk read failed handle=\(hex(handle)) position=\(stream.position) absolute=\(absolute) address=\(hex(address)) requested=\(count): \(error)")
            return .max
        }
    }

    /// One client interface call: the argument array is at r3, the result goes in r3.
    func handle(_ cpu: PowerPC750) {
        let array = cpu.gpr[3]
        guard let namePointer = word(array), let name = string(at: namePointer) else {
            log?("CI call with unreadable argument array at \(hex(array))")
            cpu.gpr[3] = UInt32(bitPattern: -1)
            return
        }
        guard UInt64(array) + 12 <= UInt64(machine.bus.ramSize),
              let countWord = word(array + 4), let returnWord = word(array + 8),
              countWord <= 16, returnWord <= 16,
              UInt64(array) + 12 + UInt64(countWord + returnWord) * 4 <= UInt64(machine.bus.ramSize) else {
            cpu.gpr[3] = .max
            return
        }
        let count = Int(countWord), returns = Int(returnWord)
        var args: [UInt32] = []
        for k in 0..<min(count, 16) { args.append(word(array + 12 + UInt32(k * 4)) ?? 0) }
        calls[name, default: 0] += 1

        var results: [UInt32] = []
        var failed = false
        switch name {
        case "open":
            guard args.count == 1, returns == 1, let path = string(at: args[0]) else {
                cpu.gpr[3] = .max; return
            }
            results = [openDevice(path)]
        case "close":
            guard args.count == 1, returns == 0 else { cpu.gpr[3] = .max; return }
            closeDevice(args[0])
        case "call-method":
            guard args.count >= 2, returns >= 1, let method = string(at: args[0]),
                  method.utf8.allSatisfy({ $0 > 32 && $0 != 34 }) else { cpu.gpr[3] = .max; return }
            do {
                results = [0] + (try forth.clientInterpret("\" \(method)\" h# \(String(args[1], radix: 16)) $call-method",
                    arguments: Array(args.dropFirst(2)), results: returns - 1))
            } catch let fault as Forth.Fault {
                results = [UInt32(bitPattern: fault.code)]
                log?("call-method \(method) failed: \(fault.description)")
            } catch {
                results = [UInt32(bitPattern: -9)]
            }
        case "instance-to-package":
            guard args.count == 1, returns == 1 else { cpu.gpr[3] = .max; return }
            results = [instances[args[0]] ?? .max]
        case "finddevice":
            guard args.count == 1, returns == 1, let path = string(at: args[0]) else {
                cpu.gpr[3] = .max; return
            }
            results = [packagePaths[path] ?? .max]
        case "package-to-path":
            // IEEE 1275-1994 6.3.2.2: phandle, buffer, length -> the node's path length.
            // DR2's loader asks for the display's path before it attaches that device's
            // native driver, so without this the display never gets one.
            guard args.count == 3, returns == 1,
                  let path = packagePaths.first(where: { $0.value == args[0] })?.key else {
                results = [.max]; break
            }
            let bytes = Array(path.utf8)
            let room = Int(args[2])
            guard room > 0, UInt64(args[1]) + UInt64(min(bytes.count, room) + 1) <= UInt64(machine.bus.ramSize) else {
                results = [.max]; break
            }
            let written = min(bytes.count, room)
            for offset in 0..<written { machine.bus.ramPointer[Int(args[1]) + offset] = bytes[offset] }
            machine.bus.ramPointer[Int(args[1]) + written] = 0
            results = [UInt32(written)]
        case "peer", "child", "parent":
            guard args.count == 1, returns == 1 else { cpu.gpr[3] = .max; return }
            let handle = args[0]
            if name == "peer" {
                // The next package with the same parent, in handle order.
                results = [handle == 0 ? 1 : (parents[handle].flatMap { parent in
                    parents.keys.filter { parents[$0] == parent && $0 > handle }.min()
                } ?? 0)]
            } else if name == "child" {
                results = [parents.keys.filter { parents[$0] == handle }.min() ?? 0]
            } else {
                results = [parents[handle] ?? 0]
            }
        case "nextprop":
            guard args.count == 3, returns == 1,
                  UInt64(args[2]) + 32 <= UInt64(machine.bus.ramSize),
                  let previous = args[1] == 0 ? "" : string(at: args[1]) else {
                cpu.gpr[3] = .max; return
            }
            // IEEE 1275-1994 6.3.2.2: a null previous starts enumeration;
            // end and invalid previous both write an empty, terminated string.
            let names = properties[args[0]]?.keys.sorted() ?? []
            var next = ""
            var flag: UInt32 = .max
            if properties[args[0]] != nil {
                if previous.isEmpty {
                    next = names.first ?? ""
                    flag = next.isEmpty ? 0 : 1
                } else if let index = names.firstIndex(of: previous) {
                    if index + 1 < names.count { next = names[index + 1] }
                    flag = next.isEmpty ? 0 : 1
                }
            }
            let bytes = Array(next.utf8) + [0]
            for (offset, byte) in bytes.enumerated() {
                machine.bus.ramPointer[Int(args[2]) + offset] = byte
            }
            results = [flag]
        case "getproplen", "getprop":
            guard args.count == (name == "getprop" ? 4 : 2), returns == 1,
                  let property = string(at: args[1]) else { cpu.gpr[3] = .max; return }
            guard let bytes = properties[args[0]]?[property] else {
                results = [.max]; break
            }
            if name == "getprop" {
                let count = min(bytes.count, Int(args[3]))
                guard count == 0 || UInt64(args[2]) + UInt64(count) <= UInt64(machine.bus.ramSize) else {
                    cpu.gpr[3] = .max; return
                }
                for offset in 0..<count { machine.bus.ramPointer[Int(args[2]) + offset] = bytes[offset] }
            }
            results = [UInt32(bytes.count)]
        case "write":
            guard args.count == 3, returns == 1 else { cpu.gpr[3] = .max; return }
            if instances[args[0]] == 5 { results = [.max]; break }
            // ihandle, address, length: the console the loader prints through.
            let length = Int(args.count > 2 ? args[2] : 0)
            var text: [UInt8] = []
            for k in 0..<min(length, 4096) {
                guard let byte = machine.bus.memoryPointer((args[1] &+ UInt32(k)), 1) else { break }
                text.append(byte.pointee)
            }
            consoleOutput += text
            if consoleOutput.count > 1 << 16 { consoleOutput.removeFirst(1 << 15) }
            log?("write \(length): " + String(asciiOf: text))
            results = [UInt32(text.count)]
        case "read":
            guard args.count == 3, returns == 1 else { cpu.gpr[3] = .max; return }
            results = [readStream(args[0], address: args[1], count: args[2])]
        case "seek":
            guard args.count == 3, returns == 1 else { cpu.gpr[3] = .max; return }
            results = [seekStream(args[0], position: UInt64(args[1]) << 32 | UInt64(args[2]))]
        case "milliseconds":
            results = [milliseconds]
        case "claim":
            guard args.count == 3, returns == 1 else { cpu.gpr[3] = .max; return }
            results = [memory.claim(address: args[0], size: args[1], alignment: args[2]) ?? .max]
            log?("claim \(hex(args[0])) size \(hex(args[1])) align \(hex(args[2])) -> \(hex(results[0]))")
        case "release":
            guard args.count == 2, returns == 0 else { cpu.gpr[3] = .max; return }
            guard memory.release(address: args[0], size: args[1]) else { cpu.gpr[3] = .max; return }
            results = []
        case "quiesce":
            results = []
            log?("quiesce")
        case "exit", "boot":
            exited = true
            log?(name)
            machine.cuda.onPowerDown?()
            results = []
        case "interpret" where pretendsInterpret:
            // BEIGEBOX_OF_PRETEND_INTERPRET: answer the Forth with "it ran, without error"
            // (the catch result) while running nothing at all. A measurement aid, so that a
            // run shows what the loader asks for after each snippet; it is not an
            // implementation of anything and the text is still recorded as unimplemented.
            interpreted.append(string(at: args.first ?? 0) ?? "")
            unimplemented[name, default: 0] += 1
            log?("interpret \"\(interpreted.last ?? "")\" — pretended, nothing run")
            results = [UInt32](repeating: 0, count: returns)
        case "interpret":
            guard let address = args.first, returns >= 1, let text = string(at: address) else {
                cpu.gpr[3] = .max
                return
            }
            interpreted.append(text)
            do {
                results = [0] + (try forth.clientInterpret(text, arguments: Array(args.dropFirst()), results: returns - 1))
            } catch let fault as Forth.Fault {
                results = [UInt32(bitPattern: fault.code)]
                log?("interpret failed: \(fault.description)")
            } catch {
                results = [UInt32(bitPattern: -9)]
                log?("interpret failed: \(error)")
            }
        default:
            failed = true
            unimplemented[name, default: 0] += 1
        }
        if failed {
            // `interpret` carries Forth text (IEEE 1275 6.3.2.5): keep it, because what a
            // Forth engine in the emulator would have to run is exactly this list.
            if name == "interpret", let text = string(at: args.first ?? 0) {
                interpreted.append(text)
                log?("interpret \"\(text)\" — not implemented")
            } else {
                log?("\(name)(\(args.map { hex($0) }.joined(separator: ", "))) — not implemented")
            }
        } else if name != "write" && name != "claim" && name != "milliseconds" {
            log?("\(name)(\(args.map { hex($0) }.joined(separator: ", "))) -> \(results.map { hex($0) }.joined(separator: ", "))")
        }
        // The return values go after the arguments, as many as the caller made room for.
        for (k, value) in results.prefix(returns).enumerated() {
            try? machine.bus.write(array + 12 + UInt32((count + k) * 4), value: value)
        }
        cpu.gpr[3] = failed ? UInt32(bitPattern: -1) : 0
    }

    private func word(_ address: UInt32) -> UInt32? {
        try? machine.bus.read(address)
    }

    /// Require a terminator within 64 KiB of RAM. Forth source must retain newlines
    /// (word separators and line comments), not the diagnostic ASCII replacement.
    private func string(at address: UInt32) -> String? {
        var bytes: [UInt8] = []
        for k in 0..<65536 {
            guard UInt64(address) + UInt64(k) < UInt64(machine.bus.ramSize),
                  let pointer = machine.bus.memoryPointer(address + UInt32(k), 1) else { return nil }
            let byte = pointer.pointee
            if byte == 0 { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
        return nil
    }
}
