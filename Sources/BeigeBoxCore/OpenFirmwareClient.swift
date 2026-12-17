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
    /// IEEE 1275-1994 6.3.2.4: /mmu's claim allocates virtual addresses, which are a
    /// separate space from the physical ones /memory hands out. Mac OS X Server 1.2's
    /// loader claims a range from each for the same address, so one allocator for both
    /// rejects its second request.
    private let virtualMemory: FirmwareMemory
    private let bootMedium: FileHandle
    private let bootMediumSize: UInt64
    /// The same medium, for reading its file systems (UFSVolume).
    private let medium: BlockImage
    private struct Stream {
        let start: UInt64
        let size: UInt64
        var position: UInt64 = 0
        /// A file read out of the medium's file system, rather than a range of it.
        var bytes: [UInt8]?
    }
    private let partitions: [ApplePartitionMap.Entry]
    private var streams: [UInt32: Stream] = [:]
    private let stringBase: UInt32
    private var stringNext: UInt32
    private var stringSlot = 0
    private var packagePaths: [String: UInt32] = ["/": 1, "/chosen": 2, "/memory": 3, "/openprom": 4, "/boot-disk": 5,
                                                  "/ATY,mach64_3DUPro": 6, "/mac-io/escc": 7, "/mac-io/mesh": 8, "/mac-io/davbus": 9,
                                                  "/mac-io/floppy": 10, "/mac-io/via-cuda": 11, "/mac-io/ide": 12,
                                                  "/mac-io": 13, "/packages": 14,
                                                  "/packages/obp-tftp": 15, "/packages/mac-parts": 16,
                                                  "/options": 17, "/mmu": 18, "/aliases": 19, "/mac-io/nvram": 20, "/pci": 21,
                                                  "/PowerPC,750": 22, "/mac-io/ata-4": 23, "/mac-io/ata-3": 24,
                                                  "/mac-io/bmac": 26]
    /// The mac-io controller is PCI device 16; its on-chip devices remain its children.
    private var parents: [UInt32: UInt32] = [2: 1, 3: 1, 4: 1, 5: 1, 6: 21,
                                             7: 13, 8: 13, 9: 13, 10: 13, 11: 13, 12: 13, 13: 21, 14: 1,
                                             15: 14, 16: 14, 17: 1, 18: 1, 19: 1, 20: 13, 21: 1, 22: 1, 23: 13, 24: 13, 26: 13]
    /// Where this firmware puts the mac-io controller. A firmware assignment, not a
    /// measured board reset: `boot` programs the same value into Heathrow's BAR, and
    /// the /mac-io node publishes it as AAPL,address.
    public static let platformIOBase: UInt32 = 0xF300_0000
    /// Where this firmware puts the display's 16 MiB memory aperture, and the mode it
    /// leaves set: Rhapsody's IOOFFramebuffer draws into the frame buffer the firmware
    /// published and does not program the CRTC itself.
    public static let displayBase: UInt32 = 0x8100_0000
    public static let displayFramebufferBase: UInt32 = displayBase + 0x0080_0000
    public static let displayRegisterBase: UInt32 = 0x8080_0000
    public static let rage128Base: UInt32 = 0x9000_0000
    public static let rage128RegisterBase: UInt32 = 0x9400_0000
    public static let rage128FramebufferBase: UInt32 = rage128Base + UInt32(ATIRage128Pro.vramSize)
    public static let radeonBase: UInt32 = 0x9000_0000
    public static let radeonRegisterBase: UInt32 = 0x9800_0000
    /// Aperture 1, which setFirmwareMode byte-swaps for big-endian pixel words.
    public static let radeonFramebufferBase: UInt32 = radeonBase + ATIRadeon7000.viewSize
    /// The AGP Radeon's BARs, inside the UniNorth bridge's forwarded 256 MiB window.
    public static let agpRadeonBase: UInt32 = 0xB000_0000
    public static let agpRadeonRegisterBase: UInt32 = 0xB800_0000
    public static let agpRadeonFramebufferBase: UInt32 = agpRadeonBase + ATIRadeon7000.viewSize
    private static let agpBridgePackage: UInt32 = 25
    public static let displayWidth = 1024, displayHeight = 768, displayDepth = 32
    private var properties: [UInt32: [String: [UInt8]]] = [:]
    private var propertyAddresses: [UInt32: [String: UInt32]] = [:]
    private var instances: [UInt32: UInt32] = [:]
    private var nextInstance: UInt32 = 0x1_0000
    private var chosenMemory: UInt32 = 0

    private init(machine: Machine, handlerAddress: UInt32, stackPointer: UInt32,
                 argumentsAddress: UInt32, arguments: String, medium: BlockImage,
                 bootMedium: FileHandle, bootMediumSize: UInt64,
                 partitions: [ApplePartitionMap.Entry]) {
        self.machine = machine
        self.medium = medium
        self.bootMedium = bootMedium
        self.bootMediumSize = bootMediumSize
        self.partitions = partitions
        // DR2 consumes this hexadecimal partition suffix before opening the raw device;
        // its own reader adds the APM start. Do not offset the firmware stream as well.
        // An empty filename takes DR2's raw-partition path rather than UFS lookup.
        let bootFile = partitions.first(where: { $0.type == "Apple_Rhapsody_UFS" })
            .map { "/boot-disk:" + String($0.index, radix: 16) + ",mach_kernel" }
            ?? partitions.first(where: { $0.type == "Apple_HFS" })
                .map { "/boot-disk:\($0.index),\\mach_kernel" }
            ?? "/boot-disk,"
        forth = Forth(bootFile: bootFile)
        self.handlerAddress = handlerAddress
        self.stackPointer = stackPointer
        self.argumentsAddress = argumentsAddress
        self.arguments = arguments
        stringBase = UInt32(machine.bus.ramSize - 0x10_0000)
        stringNext = stringBase + 0x2_0000
        memory = FirmwareMemory(limit: stringBase)
        virtualMemory = FirmwareMemory(limit: stringBase)
        func text(_ value: String) -> [UInt8] { Array(value.utf8) + [0] }
        func cell(_ value: UInt32) -> [UInt8] {
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
        }
        // Server 1.2 treats bootargs as a kernel pathname, but reads kernel flags
        // from machargs. Keep DR2's flags-only argument convention unchanged.
        let bootWords = arguments.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        let hasKernelPath = arguments.hasPrefix("/")
        let bootPathArgument = hasKernelPath ? String(bootWords[0]) : arguments
        let kernelArguments = hasKernelPath ? (bootWords.count > 1 ? String(bootWords[1]) : "") : arguments
        // The display's identity as its PCI configuration space gives it (lane order).
        let displayID = ((try? machine.video.read(offset: 0x00, width: 4)) ?? 0).byteSwapped
        let displayClass = ((try? machine.video.read(offset: 0x08, width: 4)) ?? 0).byteSwapped
        let macIOID = ((try? machine.heathrow.read(offset: 0x00, width: 4)) ?? 0).byteSwapped
        let macIOClass = ((try? machine.heathrow.read(offset: 0x08, width: 4)) ?? 0).byteSwapped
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
            2: ["name": text("chosen"), "bootargs": text(bootPathArgument), "machargs": text(kernelArguments),
                // IEEE 1275-1994 3.5: the path the kernel is loaded from. Mac OS X Server
                // 1.2's loader prefers it over boot-file, and parses the partition suffix
                // in hexadecimal, so it has to be the same string boot-file carries: the
                // UFS partition that holds mach_kernel, not the loader's own partition.
                "bootpath": text(bootFile)],
            3: ["name": text("memory"), "device_type": text("memory"),
                "reg": cell(0) + cell(UInt32(machine.bus.ramSize))],
            22: ["name": text("PowerPC,750"), "device_type": text("cpu"),
                 "reg": cell(0), "state": text("running"),
                 "clock-frequency": cell(UInt32(machine.cuda.instructionsPerSecond)),
                 "timebase-frequency": cell(UInt32(machine.cuda.instructionsPerSecond / 9))],
            4: ["name": text("openprom"), "model": text("BeigeBox original firmware")],
            5: ["name": text("boot-disk"), "device_type": text("block")],
            // The platform nodes Rhapsody's kernel walks. It finds the I/O base from a
            // dbdma node's AAPL,address, then each controller's own offset from its reg,
            // and adds the two. The offsets are this machine's modeled Heathrow decodes;
            // the base is the firmware assignment `boot` writes to Heathrow's BAR.
            13: ["name": text("mac-io"), "device_type": text("dbdma"),
                "compatible": text("heathrow"),
                "ranges": cell(0) + cell(0x0200_0000) + cell(0) + cell(Self.platformIOBase) + cell(0x8_0000),
                "#address-cells": cell(1), "#size-cells": cell(1),
                "AAPL,address": cell(Self.platformIOBase),
                "reg": cell(0x8000) + cell(0) + cell(0) + cell(0) + cell(0),
                "assigned-addresses": cell(0x8200_8010) + cell(0) + cell(Self.platformIOBase) + cell(0) + cell(0x8_0000),
                // PCI Bus Binding to IEEE 1275, 2.5. Tiger's System Profiler display
                // reporter dereferences every IOPCIDevice's class-code unchecked.
                "vendor-id": cell(macIOID & 0xFFFF), "device-id": cell(macIOID >> 16),
                "revision-id": cell(macIOClass & 0xFF), "class-code": cell(macIOClass >> 8)],
            21: ["name": text("pci"), "device_type": text("pci"), "compatible": text("grackle"),
                 "#address-cells": cell(3), "#size-cells": cell(2), "bus-range": cell(0) + cell(0),
                 "ranges": cell(0x0100_0000) + cell(0) + cell(0) + cell(Grackle.base - 0x00C0_0000) + cell(0) + cell(0x1_0000)
                    + cell(0x0200_0000) + cell(0) + cell(0x8000_0000) + cell(0x8000_0000) + cell(0) + cell(0x7E00_0000)],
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
            // The name the machine's own firmware gives the onboard Rage Pro (ATIRage's
            // FCode, the Mac OS ROM's driver). The loader attaches the disk's native
            // driver of the same name: Mac OS X Server 1.2 has one for ATY,mach64 (the
            // GX card, which programs an external RAMDAC and clock chip this chip does
            // not have: it left the pixel mask 0 and the screen white), one for
            // ATY,mach64_3DU and one for ATY,mach64_3DUPro. The kernel matches its own
            // framebuffer driver on device_type display.
            6: ["name": text(machine.softwareDrawing ? "display" : "ATY,mach64_3DUPro"), "device_type": text("display"),
                 "compatible": text(machine.softwareDrawing ? "display" : "ATY,mach64_3DUPro"),
                 "reg": cell(0x9000) + cell(0) + cell(0) + cell(0) + cell(0),
                 "assigned-addresses": cell(0x8200_9010) + cell(0) + cell(Self.displayBase) + cell(0) + cell(0x100_0000)
                    + cell(0x8200_9018) + cell(0) + cell(Self.displayRegisterBase) + cell(0) + cell(0x1000),
                 "interrupts": cell(UInt32(Machine.videoInterrupt)), "AAPL,interrupts": cell(UInt32(Machine.videoInterrupt)),
                 // A real Beige G3's firmware gives the onboard Rage Pro (@12) slot name F1
                 // and a card at @E B1 (macrumors.com thread 2303689, page 3, .properties
                 // dump). Tiger's ATI NDRV reads it at open and reports "Get interrupt
                 // function error" / "Not usable" when it is missing.
                 "AAPL,slot-name": text("F1"),
                 "AAPL,address": cell(Self.displayFramebufferBase), "address": cell(Self.displayFramebufferBase),
                 "width": cell(UInt32(Self.displayWidth)), "height": cell(UInt32(Self.displayHeight)),
                 "depth": cell(UInt32(Self.displayDepth)),
                 "linebytes": cell(UInt32(Self.displayWidth * Self.displayDepth / 8)),
                 // PCI Bus Binding to IEEE 1275, 2.5: every PCI device node carries these.
                 // Mac OS X Server 1.2's Rage Pro driver ends its Initialize by reading
                 // vendor-id and fails with nrNotFoundErr (-2539) without it.
                 "vendor-id": cell(displayID & 0xFFFF), "device-id": cell(displayID >> 16),
                 "revision-id": cell(displayClass & 0xFF), "class-code": cell(displayClass >> 8)],
            12: ["name": text("ide"), "device_type": text("ide"),
                 // Two (offset, size) pairs, one per channel: a third, zero-sized pair
                 // made the kernel's bus reject the node ("couldn't get physical range").
                 "reg": cell(0x2_0000) + cell(0x1000) + cell(0x2_1000) + cell(0x1000),
                 "interrupts": cell(13) + cell(14),
                 "AAPL,interrupts": cell(13) + cell(14),
                 "AAPL,address": cell(Self.platformIOBase + 0x2_0000) + cell(Self.platformIOBase + 0x2_1000)],
            23: ["name": text("ata-4"), "device_type": text("ata"),
                 "compatible": Array("heathrow-ata".utf8),
                 "reg": cell(0x2_1000) + cell(0x1000) + cell(0x8C00) + cell(0x100),
                 "interrupts": cell(14) + cell(12), "AAPL,interrupts": cell(14) + cell(12)],
            24: ["name": text("ata-3"), "device_type": text("ata"),
                 "compatible": Array("heathrow-ata".utf8),
                 "reg": cell(0x2_0000) + cell(0x1000) + cell(0x8B00) + cell(0x100),
                 "interrupts": cell(13) + cell(11), "AAPL,interrupts": cell(13) + cell(11)],
            // IEEE 1275-1994 3.3: the standard home of support packages. Mac OS X
            // Server 1.2's loader selects it with find-device before it reads anything
            // and gives up when it is not there.
            14: ["name": text("packages"), "device_type": text("packages")],
            // The two support packages Apple's firmware publishes that this loader
            // selects by name: it patches obp-tftp's loader word and renames mac-parts
            // before installing its own partition reader.
            15: ["name": text("obp-tftp"), "device_type": text("tftp")],
            16: ["name": text("mac-parts"), "device_type": text("mac-parts")],
            // IEEE 1275-1994 3.5: /options publishes the configuration variables.
            // Mac OS X Server 1.2's loader reads them and stops when the node is absent.
            17: ["name": text("options"), "boot-device": text("/boot-disk"), "boot-file": text(""), "boot-args": text(kernelArguments),
                 "default-boot-device": text("/boot-disk"), "input-device": text("kbd"),
                 "output-device": text("screen"), "auto-boot?": text("true"),
                 "use-nvramrc?": text("false"), "nvramrc": text("")],
            // The memory-management package /chosen's mmu handle refers to. The client
            // runs under the BAT identity mapping this firmware leaves in place.
            18: ["name": text("mmu"), "device_type": text("mmu")],
            // IEEE 1275-1994 3.3: /aliases maps short names to device paths. The loader
            // looks the display up as "screen" and the boot medium as the boot device.
            19: ["name": text("aliases"), "screen": text("/ATY,mach64_3DUPro"),
                 "disk": text("/boot-disk"), "cd": text("/boot-disk")],
            // Server 1.2's get_nvram_addr_offset reads reg[0]; ReadNVRAM uses
            // that offset with the same 16-byte stride HeathrowIO implements.
            20: ["name": text("nvram"), "device_type": text("nvram"),
                 "reg": cell(0x6_0000) + cell(0x2_0000)],
            // The BMAC Ethernet (BMAC.swift). Tiger's AppleBMacEthernet name-matches
            // "bmac", maps reg entries 0-2 as controller, transmit DMA and receive DMA,
            // and registers interrupts 0-2 as device, transmit DMA and receive DMA
            // (BMacEnet.cpp start). Sources are this machine's wiring (Machine.swift).
            26: ["name": text("bmac"), "device_type": text("network"), "compatible": text("bmac"),
                 "reg": cell(BMAC.base) + cell(0x1000) + cell(0x8200) + cell(0x100) + cell(0x8300) + cell(0x100),
                 "interrupts": cell(42) + cell(32) + cell(33),
                 "AAPL,interrupts": cell(42) + cell(32) + cell(33),
                 "built-in": [],
                 "AAPL,address": cell(Self.platformIOBase + BMAC.base)
                    + cell(Self.platformIOBase + 0x8200) + cell(Self.platformIOBase + 0x8300)]
        ]
        // The card's FCode publishes the attached display's EDID as "EDID" (ATIRage
        // makeExpansionROM); direct boot never runs that FCode. Tiger's ATI NDRV carries
        // the same "EDID" string and without it fell back to the sense code, naming the
        // display "Multiple Scan Display" instead of the EDID's "BeigeBox 21".
        if machine.displayCard == .mach64 && !machine.video.edid.isEmpty {
            properties[6]?["EDID"] = machine.video.edid
        }
        let agpRadeon = machine.displayCard == .radeon7000AGP
        let radeonBase = agpRadeon ? Self.agpRadeonBase : Self.radeonBase
        let radeonRegisterBase = agpRadeon ? Self.agpRadeonRegisterBase : Self.radeonRegisterBase
        let radeonFramebufferBase = agpRadeon ? Self.agpRadeonFramebufferBase : Self.radeonFramebufferBase
        if agpRadeon {
            // The emulated UniNorth AGP host bridge (UniNorthAGP), as AppleMacRiscAGP
            // expects it: name pci, compatible uni-north, I/O space at 0xF0000000 (the
            // driver finds its configuration registers at +0x800000/+0xC00000 from it),
            // and the 256 MiB memory window the bridge forwards.
            let window = UniNorthAGP.ioBase
            properties[Self.agpBridgePackage] = [
                "name": text("pci"), "device_type": text("pci"), "compatible": text("uni-north"),
                "model": text("AGP"), "#address-cells": cell(3), "#size-cells": cell(2),
                "bus-range": cell(0) + cell(0),
                "reg": cell(window) + cell(0x0100_0000),
                "ranges": cell(0x0100_0000) + cell(0) + cell(0) + cell(window) + cell(0) + cell(0x0080_0000)
                    + cell(0x0200_0000) + cell(0) + cell(Self.agpRadeonBase) + cell(Self.agpRadeonBase) + cell(0) + cell(0x1000_0000)]
            packagePaths["/pci@f0000000"] = Self.agpBridgePackage
            parents[Self.agpBridgePackage] = 1
        }
        if machine.displayCard == .radeon7000 || agpRadeon {
            // Stage 1 publishes one node, named after the Tiger NDRV container that
            // drives RV100 boards ("ATY,RV100ad" in ATIRuntimeDriver). A real Radeon
            // 7000 Mac Edition's FCode builds /ATY,RV100Parent@slot with display
            // children ATY,RV100ad_A/_B; that two-level tree is not reproduced yet.
            let path = agpRadeon ? "/pci@f0000000/ATY,RV100ad@10" : "/pci/ATY,RV100ad@F"
            packagePaths.removeValue(forKey: "/ATY,mach64_3DUPro")
            packagePaths[path] = 6
            properties[19]?["screen"] = text(path)
            properties[6]?["name"] = text("ATY,RV100ad")
            properties[6]?["compatible"] = text("ATY,RV100ad") + text("pci1002,5159")
            properties[6]?["model"] = text("ATY,RV100")
            properties[6]?["vendor-id"] = cell(0x1002)
            properties[6]?["device-id"] = cell(UInt32(ATIRadeon7000.deviceID))
            properties[6]?["class-code"] = cell(0x030000)
            properties[6]?["revision-id"] = cell(UInt32(ATIRadeon7000.revision))
            if agpRadeon { parents[6] = Self.agpBridgePackage }
            let slot = UInt32((agpRadeon ? Machine.agpSlot : Machine.radeon7000Slot) << 11)
            properties[6]?["reg"] = cell(slot) + cell(0) + cell(0) + cell(0) + cell(0)
            let radeonAssigned: [[UInt8]] = [
                cell(0xC200_0010 | slot), cell(0), cell(radeonBase), cell(0), cell(ATIRadeon7000.apertureSize),
                cell(0x8200_0018 | slot), cell(0), cell(radeonRegisterBase), cell(0), cell(ATIRadeon7000.registerApertureSize)]
            properties[6]?["assigned-addresses"] = Array(radeonAssigned.joined())
            properties[6]?["address"] = cell(radeonFramebufferBase)
            properties[6]?["AAPL,address"] = cell(radeonFramebufferBase)
            // @F = third slot, C1; 0x19 follows @D 0x17 and @E 0x18 in a real Beige G3
            // dump (macrumors thread 2303689) — inferred, not observed for @F.
            properties[6]?["AAPL,slot-name"] = text(agpRadeon ? "SLOT-1" : "C1")
            properties[6]?["interrupts"] = cell(0x19)
            properties[6]?["AAPL,interrupts"] = cell(0x19)
            if !machine.video.edid.isEmpty { properties[6]?["EDID"] = machine.video.edid }
            machine.radeon7000?.monitorEDID = machine.video.edid
        }
        if machine.displayCard == .rage128Pro {
            let path = "/pci/ATY,Rage128Ps@E"
            packagePaths.removeValue(forKey: "/ATY,mach64_3DUPro")
            packagePaths[path] = 6
            properties[19]?["screen"] = text(path)
            properties[6]?["name"] = text("ATY,Rage128Ps")
            properties[6]?["compatible"] = text("ATY,Rage128Ps") + text("pci1002,5046")
            properties[6]?["vendor-id"] = cell(0x1002)
            properties[6]?["device-id"] = cell(UInt32(ATIRage128Pro.deviceID))
            properties[6]?["class-code"] = cell(0x038000)
            properties[6]?["revision-id"] = cell(0)
            let slot = UInt32(Machine.rage128ProSlot << 11)
            properties[6]?["reg"] = cell(slot) + cell(0) + cell(0) + cell(0) + cell(0)
            let rage128Assigned: [[UInt8]] = [
                cell(0x8200_0010 | slot), cell(0), cell(Self.rage128Base), cell(0), cell(ATIRage128Pro.apertureSize),
                cell(0x8200_0018 | slot), cell(0), cell(Self.rage128RegisterBase), cell(0), cell(ATIRage128Pro.registerApertureSize)]
            properties[6]?["assigned-addresses"] = Array(rage128Assigned.joined())
            properties[6]?["address"] = cell(Self.rage128FramebufferBase)
            properties[6]?["AAPL,address"] = cell(Self.rage128FramebufferBase)
            properties[6]?["AAPL,slot-name"] = text("B1")
            properties[6]?.removeValue(forKey: "interrupts")
            properties[6]?.removeValue(forKey: "AAPL,interrupts")
        }
        // The extra processors of `Machine.addProcessors`, beside the first: each a cpu node
        // whose reg is its number, which is what gives the kernel one IOCPU each.
        for number in 1..<(machine.secondaryCores.count + 1) {
            let package = UInt32(40 + number)
            properties[package] = properties[22]
            properties[package]?["reg"] = cell(UInt32(number))
            properties[package]?["state"] = text("stopped")
            packagePaths["/PowerPC,750@\(number)"] = package
            parents[package] = 1
        }
        chosenMemory = openDevice("/memory")
        properties[2]?["memory"] = cell(chosenMemory)
        // IEEE 1275-1994 3.5: /chosen's stdout is the console's open instance. It is how
        // an OS finds the display the firmware was using, so it points at /display.
        let stdout = openDevice("screen")
        properties[2]?["stdout"] = cell(stdout)
        // IEEE 1275-1994 3.5: /chosen's mmu is the open instance of the memory-management
        // package. Mac OS X Server 1.2's loader asks for it before it maps anything.
        properties[2]?["mmu"] = cell(openDevice("/mmu"))
        forth.milliseconds = { [unowned self] in self.milliseconds }
        forth.delayMilliseconds = { [unowned machine] duration in
            let perMillisecond = UInt64(max(1, machine.cuda.instructionsPerSecond / 1000))
            // Machine.run accounts for these cycles once the host call returns.
            machine.cpu.skipTime(Int(UInt64(duration) * perMillisecond))
        }
        forth.findPackage = { [unowned self] path in self.packagePaths[path] }
        forth.findDevice = { [unowned self] path in self.devicePackage(path) }
        forth.note = { [unowned self] message in self.log?(message) }
        forth.findDevicePath = { [unowned self] package in
            self.packagePaths.first(where: { $0.value == package })?.key
        }
        forth.createDevice = { [unowned self] parent in try self.createDevice(parent: parent) }
        forth.nameDevice = { [unowned self] package, name in try self.nameDevice(package, name: name) }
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
        let mmuAllocation = forth.memoryMethods(
            claim: { [unowned self] address, size, alignment in
                self.virtualMemory.claim(address: address, size: size, alignment: alignment)
            },
            release: { [unowned self] address, size in
                self.virtualMemory.release(address: address, size: size)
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
            if machine.displayCard == .rage128Pro, let card = machine.rage128Pro {
                let colors = try (0..<Int(count) * 3).map { UInt8(try machine.cpu.load(address + UInt32($0), 1)) }
                try card.setFirmwarePalette(start: Int(start), colors: colors)
            } else if machine.displayCard == .radeon7000 || machine.displayCard == .radeon7000AGP, let card = machine.radeon7000 {
                let colors = try (0..<Int(count) * 3).map { UInt8(try machine.cpu.load(address + UInt32($0), 1)) }
                try card.setFirmwarePalette(start: Int(start), colors: colors)
            } else {
                for index in 0..<Int(count) * 3 {
                    machine.video.palette[Int(start) * 3 + index] = UInt8(try machine.cpu.load(address + UInt32(index), 1))
                }
            }
        }
        let framebuffer = machine.displayCard == .rage128Pro ? Self.rage128FramebufferBase
            : machine.displayCard == .radeon7000 ? Self.radeonFramebufferBase
            : machine.displayCard == .radeon7000AGP ? Self.agpRadeonFramebufferBase : Self.displayFramebufferBase
        forth.frameBufferAddress = { framebuffer }
        forth.setPackageProperty = { [unowned self] package, name, bytes in
            guard self.properties[package] != nil else {
                throw Forth.Fault(code: -9, description: "invalid property package")
            }
            self.properties[package]?[name] = bytes
            self.propertyAddresses[package]?.removeValue(forKey: name)
        }
        let pageTable = FirmwarePageTable(machine: machine, limit: stringBase)
        memory.reserve(address: pageTable.base, size: pageTable.size)
        virtualMemory.reserve(address: pageTable.base, size: pageTable.size)
        let mmuMethods = forth.mmuMethods(
            map: { physical, virtual, size, mode in
                try pageTable.map(physical: physical, virtual: virtual, size: size, mode: mode)
            },
            unmap: { virtual, size in try pageTable.unmap(virtual: virtual, size: size) },
            translate: { [unowned machine] virtual in
                guard let physical = try? machine.cpu.translate(virtual, kind: .read) else { return nil }
                return (physical, 0)
            })
        forth.findMethod = { package, name in
            switch package {
            case 3: return memoryMethods[name]
            case 5: return streamMethods[name]
            case 6: return displayMethods[name]
            case 18: return mmuMethods[name] ?? mmuAllocation[name]
            default: return nil
            }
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
                || (address >= Self.displayFramebufferBase && UInt64(address) + UInt64(width) <= UInt64(Self.displayFramebufferBase) + UInt64(Self.displayWidth * Self.displayHeight * Self.displayDepth / 8)) else {
                throw Forth.Fault(code: -9, description: "Forth read outside RAM")
            }
            return try machine.cpu.load(address, width)
        }
        forth.write = { [unowned machine] address, width, value in
            guard UInt64(address) + UInt64(width) <= UInt64(machine.bus.ramSize)
                || (address >= Self.displayFramebufferBase && UInt64(address) + UInt64(width) <= UInt64(Self.displayFramebufferBase) + UInt64(Self.displayWidth * Self.displayHeight * Self.displayDepth / 8)) else {
                throw Forth.Fault(code: -9, description: "Forth write outside RAM")
            }
            try machine.cpu.store(address, width, value)
        }
        forth.storeString = { [unowned self] bytes, persistent in
            guard persistent || bytes.count <= 65536 else {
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
            self.machine.bus.touched(Int(address), bytes.count)
            return address
        }
        // IEEE 1275-1994 7.4.3: stdout is a firmware variable holding the console's
        // instance handle, so the name pushes the address of that cell. Mac OS X Server
        // 1.2's loader reads it, and writes zero into it to silence the console.
        if let store = forth.storeString, let console = properties[2]?["stdout"],
           let address = try? store(console, true) {
            forth.defineConstant("stdout", address)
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
                                        argumentsAddress: handler + 0x40, arguments: arguments, medium: medium,
                                        bootMedium: try FileHandle(forReadingFrom: url), bootMediumSize: medium.size,
                                        partitions: map.entries)
        client.log = log
        client.attachDisplayDriver(medium: medium, partitions: map.entries)

        var segments: [String] = []
        var entry = partition.bootEntry
        let image = MachOImage(code)
        switch mode {
        case .flat:
            guard UInt64(partition.bootLoad) + UInt64(code.count) <= UInt64(client.stringBase) else {
                throw EmulationError.configuration("Boot code does not fit in RAM at \(hex(partition.bootLoad))")
            }
            code.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                memcpy(ram + Int(partition.bootLoad), base, code.count)
            }
            client.memory.reserve(address: partition.bootLoad, size: UInt32(code.count))
            // Identity mapping: the image occupies the same virtual addresses.
            client.virtualMemory.reserve(address: partition.bootLoad, size: UInt32(code.count))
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
                client.virtualMemory.reserve(address: segment.address, size: segment.size)
                let count = min(Int(segment.fileSize), max(0, code.count - Int(segment.offset)))
                if count > 0 {
                    code.withUnsafeBytes { bytes in
                        guard let base = bytes.baseAddress else { return }
                        memcpy(ram + Int(segment.address), base + Int(segment.offset), count)
                    }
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
        text.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            memcpy(ram + Int(client.argumentsAddress), base, text.count)
        }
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
        if machine.displayCard == .rage128Pro, let card = machine.rage128Pro {
            try card.write(offset: 0x10, width: 4, value: rage128Base.byteSwapped)
            try card.write(offset: 0x18, width: 4, value: rage128RegisterBase.byteSwapped)
            try card.write(offset: 4, width: 2, value: 0x0200)
            try card.setFirmwareMode(width: displayWidth, height: displayHeight, depth: displayDepth)
        } else if machine.displayCard == .radeon7000 || machine.displayCard == .radeon7000AGP, let card = machine.radeon7000 {
            let agp = machine.displayCard == .radeon7000AGP
            try card.write(offset: 0x10, width: 4, value: (agp ? agpRadeonBase : radeonBase).byteSwapped)
            try card.write(offset: 0x18, width: 4, value: (agp ? agpRadeonRegisterBase : radeonRegisterBase).byteSwapped)
            try card.write(offset: 4, width: 2, value: 0x0200)
            try card.setFirmwareMode(width: displayWidth, height: displayHeight, depth: displayDepth)
        } else {
            try machine.video.write(offset: 0x10, width: 4, value: displayBase.byteSwapped)
            try machine.video.write(offset: 0x18, width: 4, value: displayRegisterBase.byteSwapped)
            try machine.video.write(offset: 4, width: 2, value: 0x0200)
            machine.video.setFirmwareMode(width: displayWidth, height: displayHeight, depth: displayDepth)
        }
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
        machine.bus.touchedAll()   // the loader, its segments and arguments were copied in directly
        return (client, Loaded(partition: partition, mode: mode, entry: entry, bytes: code.count, segments: segments))
    }

    private var milliseconds: UInt32 {
        let perMillisecond = UInt64(max(1, machine.cuda.instructionsPerSecond / 1000))
        return UInt32(truncatingIfNeeded: machine.cpu.elapsedCycles / perMillisecond)
    }

/// IEEE 1275 find-device selects a node by path. A bare name is taken relative to
    /// the root, which is how the loader names the display it is about to patch.
    /// Where Rhapsody keeps the native display drivers on its own file system.
    private static let displayDriverDirectory = "/private/Drivers/ppc/IONDRV.config"

    /// Publish the display's native driver, the way a real machine's Open Firmware
    /// publishes the one in its ROM: IEEE 1275 names the property
    /// driver,AAPL,MacOS,PowerPC, and Rhapsody's IONDRVFramebuffer runs that code.
    /// Rhapsody ships the drivers in IONDRV.config without the table its loader would
    /// need to match one to a device ("Open failed for .../IONDRV.config/Default.table"),
    /// so the firmware reads them from the boot medium and picks the driver whose own
    /// code names this display.
    private func attachDisplayDriver(medium: BlockImage, partitions: [ApplePartitionMap.Entry]) {
        // No verified Rage 128 NDRV is supplied; never attach the onboard driver's code.
        guard machine.displayCard == .mach64 else { return }
        guard let nameBytes = properties[6]?["name"],
              let name = String(bytes: nameBytes.prefix(while: { $0 != 0 }), encoding: .utf8) else { return }
        for partition in partitions where partition.type == "Apple_Rhapsody_UFS" {
            let start = UInt64(partition.start) * UInt64(ApplePartitionMap.blockSize)
            guard start < medium.size, let volume = UFSVolume(image: medium, partitionStart: start) else { continue }
            for file in volume.names(in: Self.displayDriverDirectory).sorted() where file.hasSuffix("_ndrv") {
                guard let code = volume.file(at: Self.displayDriverDirectory + "/" + file),
                      code.starts(with: Array("Joy!peff".utf8)),
                      Self.contains(code, Array(name.utf8)) else { continue }
                properties[6]?["driver,AAPL,MacOS,PowerPC"] = code
                propertyAddresses[6]?.removeValue(forKey: "driver,AAPL,MacOS,PowerPC")
                log?("display driver \(file), \(code.count) bytes, published on \(name) as driver,AAPL,MacOS,PowerPC")
                return
            }
        }
        log?("no native display driver for \(name) in \(Self.displayDriverDirectory) on the boot medium")
    }

    private static func contains(_ bytes: [UInt8], _ pattern: [UInt8]) -> Bool {
        guard !pattern.isEmpty, bytes.count >= pattern.count else { return false }
        for start in 0...(bytes.count - pattern.count) where bytes[start] == pattern[0] {
            if Array(bytes[start..<(start + pattern.count)]) == pattern { return true }
        }
        return false
    }

    /// IEEE 1275 find-device selects a node by path. A bare name is taken relative to
    /// the root, and then looked up in /aliases, which is how this loader asks for the
    /// display ("screen") and the boot medium.
    private func devicePackage(_ path: String) -> UInt32? {
        if path == "/" { return 1 }
        if let package = packagePaths[path.hasPrefix("/") ? path : "/" + path] { return package }
        // A full boot path carries the partition and file after a colon; the node is
        // what comes before it.
        let device = String(path.prefix(while: { $0 != ":" }))
        if !device.isEmpty, device != path, let package = packagePaths[device] { return package }
        guard !path.isEmpty, !path.hasPrefix("/"),
              let alias = properties[19]?[device],
              let target = String(bytes: alias.prefix(while: { $0 != 0 }), encoding: .utf8) else { return nil }
        return packagePaths[target]
    }

    /// new-device: an unnamed child of the given package. It gets its path from
    /// device-name, so until then it is only reachable through active-package.
    private func createDevice(parent: UInt32) throws -> UInt32 {
        guard properties[parent] != nil else {
            throw Forth.Fault(code: -9, description: "invalid parent package")
        }
        guard properties.count < 64, let handle = properties.keys.max().map({ $0 + 1 }) else {
            throw Forth.Fault(code: -21, description: "device tree full")
        }
        properties[handle] = [:]
        parents[handle] = parent
        return handle
    }

    private func nameDevice(_ package: UInt32, name: String) throws {
        guard let parent = parents[package], properties[package] != nil,
              !name.isEmpty, !name.contains("/") else {
            throw Forth.Fault(code: -9, description: "invalid device name")
        }
        guard let parentPath = packagePaths.first(where: { $0.value == parent })?.key else {
            throw Forth.Fault(code: -9, description: "parent package has no path")
        }
        let path = (parentPath == "/" ? "" : parentPath) + "/" + name
        guard packagePaths[path] == nil else {
            throw Forth.Fault(code: -9, description: "device already exists: \(path)")
        }
        packagePaths.removeValue(forKey: packagePaths.first(where: { $0.value == package })?.key ?? "")
        packagePaths[path] = package
        properties[package]?["name"] = Array(name.utf8) + [0]
        propertyAddresses[package]?.removeValue(forKey: "name")
        log?("new device \(path) phandle=\(hex(package)) parent=\(hex(parent))")
    }

    

    /// Every open, from the client interface or from Forth, with its result.
    private func openDevice(_ path: String) -> UInt32 {
        let handle = resolveOpen(path)
        log?("open \(path) -> \(hex(handle))")
        return handle
    }

    private func resolveOpen(_ path: String) -> UInt32 {
        // /boot-disk:N selects a decimal, 1-based APM entry; zero selects the raw medium.
        // ":N,\file" opens that file in the partition's UFS, the way Open Firmware's
        // partition and file system packages do. Short names come from /aliases.
        guard instances.count < 256, nextInstance < UInt32.max else { return 0 }
        let package: UInt32
        var stream: Stream?
        if devicePackage(path) == 6 {
            package = 6
        } else if path == "/memory" {
            package = 3
        } else if path == "/boot-disk" || path.hasPrefix("/boot-disk:") {
            package = 5
            let specifier = path == "/boot-disk" ? "0" : String(path.dropFirst("/boot-disk:".count))
            let fields = specifier.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
            let suffix = String(fields[0])
            let file = fields.count == 2 ? String(fields[1]) : ""
            guard !suffix.isEmpty, suffix.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                  let index = UInt32(suffix) else { return 0 }
            if index == 0 {
                guard file.isEmpty else { return 0 }
                stream = Stream(start: 0, size: bootMediumSize)
            } else {
                guard let entry = partitions.first(where: { $0.index == Int(index) }) else { return 0 }
                let start = UInt64(entry.start) * UInt64(ApplePartitionMap.blockSize)
                let size = UInt64(entry.blocks) * UInt64(ApplePartitionMap.blockSize)
                guard size > 0, start <= bootMediumSize, size <= bootMediumSize - start else { return 0 }
                if file.isEmpty {
                    stream = Stream(start: start, size: size)
                } else {
                    // "\mach_kernel" is an Open Firmware path: backslashes separate it.
                    let name = "/" + file.split(separator: "\\").joined(separator: "/")
                    guard let volume = UFSVolume(image: medium, partitionStart: start),
                          let bytes = volume.file(at: name) else {
                        log?("boot-disk open \(path): no \(name) in p\(index)")
                        return 0
                    }
                    stream = Stream(start: start, size: UInt64(bytes.count), bytes: bytes)
                }
            }
        } else if let known = packagePaths[path] {
            // Any other node in the tree opens as a plain instance with no stream,
            // which is what a support package under /packages is.
            package = known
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
        guard let stream = streams[handle],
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
            let bytes: [UInt8]
            if let file = stream.bytes {
                // A file stream: its bytes were read out of the file system at open.
                bytes = Array(file[Int(stream.position)..<(Int(stream.position) + length)])
            } else {
                try bootMedium.seek(toOffset: absolute)
                var data = Data()
                while data.count < length {
                    let chunk = try bootMedium.read(upToCount: min(0x10_0000, length - data.count)) ?? Data()
                    if chunk.isEmpty { break }
                    data.append(chunk)
                }
                bytes = Array(data)
            }
            try writeClientBytes(address, bytes: bytes)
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
            results = [devicePackage(path) ?? .max]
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
            do { try writeClientBytes(args[1], bytes: Array(bytes.prefix(written)) + [0]) }
            catch { results = [.max]; break }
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
            do { try writeClientBytes(args[2], bytes: bytes) }
            catch { results = [.max]; break }
            results = [flag]
        case "setprop":
            guard args.count == 4, returns == 1,
                  let property = string(at: args[1]) else { cpu.gpr[3] = .max; return }
            guard properties[args[0]] != nil,
                  UInt64(args[2]) + UInt64(args[3]) <= UInt64(machine.bus.ramSize) else {
                results = [.max]; break
            }
            guard let bytes = try? readClientBytes(args[2], count: Int(args[3])) else {
                results = [.max]; break
            }
            properties[args[0]]?[property] = bytes
            propertyAddresses[args[0]]?.removeValue(forKey: property)
            results = [args[3]]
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
                do { if count > 0 { try writeClientBytes(args[2], bytes: Array(bytes.prefix(count))) } }
                catch { cpu.gpr[3] = .max; return }
            }
            results = [UInt32(bytes.count)]
        case "write":
            guard args.count == 3, returns == 1 else { cpu.gpr[3] = .max; return }
            if instances[args[0]] == 5 { results = [.max]; break }
            // ihandle, address, length: the console the loader prints through.
            let length = Int(args.count > 2 ? args[2] : 0)
            var text: [UInt8] = []
            for k in 0..<min(length, 4096) {
                guard let byte = try? machine.cpu.load(args[1] &+ UInt32(k), 1) else { break }
                text.append(UInt8(byte))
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
            do { try cpu.store(array + 12 + UInt32((count + k) * 4), 4, value) }
            catch { cpu.gpr[3] = .max; return }
        }
        cpu.gpr[3] = failed ? UInt32(bitPattern: -1) : 0
    }

    private func word(_ address: UInt32) -> UInt32? {
        try? machine.cpu.load(address, 4)
    }

    private func clientBuffer(_ address: UInt32, count: Int, writing: Bool) throws -> [(UInt32, Int)] {
        guard count >= 0, UInt64(address) + UInt64(count) <= UInt64(machine.bus.ramSize) else {
            throw Forth.Fault(code: -9, description: "client buffer outside RAM")
        }
        var pages: [(UInt32, Int)] = []
        var offset = 0
        while offset < count {
            let virtual = address + UInt32(offset)
            let length = min(count - offset, 4096 - Int(virtual & 0xFFF))
            let physical = try machine.cpu.translate(virtual, kind: writing ? .write : .read)
            guard UInt64(physical) + UInt64(length) <= UInt64(machine.bus.ramSize) else {
                throw Forth.Fault(code: -9, description: "client buffer maps outside RAM")
            }
            pages.append((physical, length))
            offset += length
        }
        return pages
    }

    private func writeClientBytes(_ address: UInt32, bytes: [UInt8]) throws {
        let pages = try clientBuffer(address, count: bytes.count, writing: true)
        var offset = 0
        for (physical, length) in pages {
            machine.bus.writeDMA(physical, bytes: bytes[offset..<(offset + length)])
            offset += length
        }
    }

    private func readClientBytes(_ address: UInt32, count: Int) throws -> [UInt8] {
        let pages = try clientBuffer(address, count: count, writing: false)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count)
        for (physical, length) in pages {
            bytes.append(contentsOf: UnsafeBufferPointer(start: machine.bus.ramPointer + Int(physical), count: length))
        }
        return bytes
    }

    /// Require a terminator within 64 KiB of RAM. Forth source must retain newlines
    /// (word separators and line comments), not the diagnostic ASCII replacement.
    private func string(at address: UInt32) -> String? {
        var bytes: [UInt8] = []
        for k in 0..<65536 {
            guard UInt64(address) + UInt64(k) < UInt64(machine.bus.ramSize),
                  let value = try? machine.cpu.load(address + UInt32(k), 1) else { return nil }
            let byte = UInt8(value)
            if byte == 0 { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
        return nil
    }
}
