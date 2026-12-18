import Foundation

/// Beige Power Macintosh G3 board: MPC750 + MPC106 (Grackle) + Heathrow
/// (VIA/CUDA, interrupts, DBDMA, NVRAM) + board ID latch.
/// VIA scheduling converts elapsed guest cycles to 783,360 ticks per guest second.
/// The default CPU and remaining device clocks retain legacy timing during migration.
public final class Machine {
    public let bus: MemoryBus
    public let cpu: PowerPC750
    /// Processors beyond `cpu`, which a Beige G3 never had (`addProcessors`, Multiprocessor.swift).
    public private(set) var secondaryCores: [PowerPC750] = []
    /// Starts the extra processors and carries interrupts between them; nil with one processor.
    private(set) var multiprocessor: Multiprocessor?
    public let grackle = Grackle()
    public let heathrow = Heathrow()
    public let pciMemory = PCIMemorySpace()
    public let pciIO = PCIIOSpace()
    public let board: BoardRegisters
    public let video = ATIRage()
    public let cuda: Cuda
    /// Heathrow interrupt number of the VIA/CUDA source.
    public static let viaInterrupt = 18
    /// Heathrow interrupt number of the onboard video (PCI device 18, INTA#). Inferred:
    /// Mac OS enables source 22 once its ATI driver has installed the vertical-blank handler.
    public static let videoInterrupt = 22

    /// A fingerprint of the code the processor has run since `forgetPath()`: bit k is set
    /// when it was in a sixteen-byte stretch whose address ends in k, sampled once per
    /// slice. A guest doing new work lights new bits; one going round the same waiting
    /// loop repeats exactly the same fingerprint, which is how the live window tells them
    /// apart without looking at what the code means.
    public private(set) var path: UInt64 = 0

    public func forgetPath() { path = 0 }

    private var viaPhase: UInt64 = 0
    private var ethernetPhase: UInt64 = 0
    private var videoBlank = false
    private let guestCyclesPerSecond: UInt64
    /// The drive channels and the DMA channels as the instruction loop reaches them after
    /// every slice: without counting references. Walking the arrays of objects themselves
    /// retained and released each one, 64 instructions apart, which was a fifth of the
    /// time once the instructions between were compiled. Heathrow owns them for as long as
    /// the machine exists.
    private let driveChannels: [Unmanaged<ATAChannel>]
    private let dmaChannels: [Unmanaged<DBDMAChannel>]
    /// Where in guest RAM the video driver's memory-size tables were found and given the
    /// card's real size (VideoMemoryPatch), one address for each time it happened.
    public private(set) var videoMemoryPatches: [Int] = []
    /// Where its colour-depth limit table was found and raised (VideoMemoryPatch.patchBandwidth).
    public private(set) var videoBandwidthPatches: [Int] = []
    /// The driver's mode records that carry the attached display's wide sizes
    /// (`DisplayModePatch.hd` for "BeigeBox HD", `.xhd` for "BeigeBox XHD"): they are re-aimed
    /// in guest RAM each time the driver loads. Empty for the 21-inch display.
    public var displayModes: [DisplayModePatch.Mode] = []
    /// A line for each mode record re-aimed so far, with the address it was found at.
    public private(set) var displayModePatches: [String] = []

    /// `instructionsPerTimeBaseTick` is the guest processor's speed. The time base ticks
    /// 16,705,000 times a guest second whatever it is, so 2 (the default) is 33,410,000
    /// instructions a guest second, 3 is half as many again and 4 is twice as many. Every
    /// device clock is derived from that rate, so guest time itself does not change.
    public init(rom: [UInt8], ramSize: Int, machineID: UInt16 = 0x00EC, instructionsPerTimeBaseTick: UInt32 = 2) throws {
        bus = try MemoryBus(ramSize: ramSize, rom: rom)
        board = BoardRegisters(machineID: machineID)
        cpu = PowerPC750(bus: bus)
        cuda = Cuda(via: heathrow.via)
        driveChannels = heathrow.ide.map { Unmanaged.passUnretained($0) }
        dmaChannels = heathrow.dbdma.map { Unmanaged.passUnretained($0) }
        try grackle.attachPCIConfiguration(device: 16, configuration: heathrow)
        pciMemory.attach(heathrow)
        try grackle.attachPCIConfiguration(device: 18, configuration: video)
        pciMemory.attach(video)
        pciIO.attach(video)
        try bus.map(base: PCIIOSpace.base, size: PCIIOSpace.size, device: pciIO)
        try bus.map(base: PCIMemorySpace.base, size: PCIMemorySpace.size, device: pciMemory)
        try bus.map(base: Grackle.base, size: Grackle.size, device: grackle)
        try bus.map(base: BoardRegisters.base, size: BoardRegisters.size, device: board)
        cpu.timeBaseDivider = instructionsPerTimeBaseTick
        cuda.instructionsPerSecond = 16_705_000 * Int(cpu.timeBaseDivider)
        // Keep the legacy CPU rate until all peripheral clocks and pacing have migrated.
        guestCyclesPerSecond = UInt64(cuda.instructionsPerSecond)
        // The raster is a clock, not a work counter: exception entry advances it like any
        // other elapsed guest time, and an idle skip moves it by the time skipped.
        video.clock = { [unowned self] in self.cpu.elapsedCycles }
        video.instructionsPerFrame = UInt64(cuda.instructionsPerSecond / 60)
        video.memorySizeRead = { [unowned self] in
            let before = videoMemoryPatches.count + videoBandwidthPatches.count + displayModePatches.count
            defer { if videoMemoryPatches.count + videoBandwidthPatches.count + displayModePatches.count != before { bus.touchedAll() } }
            videoMemoryPatches += VideoMemoryPatch.patch(ram: bus.ramPointer, size: bus.ramSize,
                                                         videoMemory: ATIRage.vramSize, code: ATIRage.memorySizeCode)
            videoBandwidthPatches += VideoMemoryPatch.patchBandwidth(ram: bus.ramPointer, size: bus.ramSize,
                                                                     memoryType: Int(video.registers[0xE4 / 4] & 7))
            if !displayModes.isEmpty {
                displayModePatches += DisplayModePatch.patch(ram: bus.ramPointer, size: bus.ramSize, modes: displayModes)
            }
        }
        cuda.onReset = { [unowned self] in self.resetRequested = true }
        cuda.onPowerDown = { [unowned self] in self.poweredOff = true }
        // Sound output/input DMA (channels 8/9) stream 16-bit stereo frames at the codec's sample rate.
        let sound = heathrow.sound, cyclesPerSecond = cuda.instructionsPerSecond
        for channel in heathrow.dbdma { channel.cyclesPerSecond = cyclesPerSecond }
        sound.onRateChange = { [unowned heathrow] rate in
            for k in [8, 9] { heathrow.dbdma[k].bytesPerSecond = rate * 4 }
        }
        sound.onRateChange?(sound.sampleRate)
        heathrow.dbdma[8].output = { [unowned sound] bytes, _ in sound.dmaOutput(bytes) }
        // Serial receive DMA (channels 5 and 7): nothing is connected to the ports, so no byte arrives.
        for k in [5, 7] { heathrow.dbdma[k].input = { _ in nil } }
        let mesh = heathrow.mesh
        mesh.dma = heathrow.dbdma[0]
        mesh.onInterrupt = { [unowned self] asserted in self.heathrow.setInterrupt(12, asserted) }
        heathrow.dbdma[0].input = { [unowned mesh] n in mesh.dmaInput(n) }
        heathrow.dbdma[0].output = { [unowned mesh] bytes, _ in mesh.dmaOutput(bytes) }
        // Heathrow Ethernet DMA channels 2/3 use interrupt sources 32/33;
        // the controller's STATUS interrupt is source 42.
        let ethernet = heathrow.ethernet
        ethernet.onInterrupt = { [unowned self] asserted in self.heathrow.setInterrupt(42, asserted) }
        heathrow.dbdma[2].output = { [unowned ethernet] bytes, last in ethernet.dmaOutput(bytes, last: last) }
        heathrow.dbdma[3].input = { [unowned ethernet] n in ethernet.dmaInput(n) }
        // BMacEnet::_resetChip selects S6 for receive branch/interrupt on end-of-frame.
        heathrow.dbdma[3].inputStatus = { 0x40 }
        for (k, channel) in heathrow.ide.enumerated() {
            channel.onInterrupt = { [unowned self] asserted in self.heathrow.setInterrupt(13 + k, asserted) }
            channel.completionDelay = max(2048, cuda.instructionsPerSecond / 20_000) // 50 µs minimum, retaining the request-start safety window
            channel.reset()
        }
        // ATA DMA (SSD mode): channel 0 uses DBDMA 11 (+0x8B00), channel 1 DBDMA 12
        // (+0x8C00), with interrupt sources 11 and 12, as the ata-3/ata-4 nodes publish.
        for (k, channel) in heathrow.ide.enumerated() {
            let dma = heathrow.dbdma[11 + k]
            dma.input = { [unowned channel] n in channel.dmaInput(n) }
            dma.output = { [unowned channel] bytes, _ in channel.dmaOutput(bytes) }
            dma.outputReady = { [unowned channel] in channel.dmaOutputReady }
        }
        // Describe RAM as up to three SDRAM DIMMs (SPD at I²C 0xA0, 0xA2, 0xA4).
        var remaining = ramSize >> 20
        for slot in 0..<3 where remaining >= 16 {
            var rank = 128
            while rank > remaining { rank >>= 1 }
            let ranks = remaining >= rank * 2 ? 2 : 1
            cuda.i2c[UInt8(0xA0 + slot * 2)] = Cuda.spd(rankMiB: rank, ranks: ranks)
            remaining -= rank * ranks
        }
        heathrow.scc.onTransmit = { [unowned self] _, byte in
            self.serialOutput.append(byte)
            if self.serialOutput.count > 65536 { self.serialOutput.removeFirst(32768) }
        }
    }

    /// Give the board `total` processors, 1 to 4, before it starts. The extra ones share the
    /// bus and memory and stay stopped until the guest starts them; only Mac OS X 10.4.11's
    /// kernel knows how (Multiprocessor.swift), so any other system runs on the first alone.
    public func addProcessors(_ total: Int) throws {
        guard (1...4).contains(total) else { throw EmulationError.configuration("--cpus requires 1, 2, 3 or 4") }
        guard total > 1, secondaryCores.isEmpty else { return }
        secondaryCores = (1..<total).map { _ in
            let core = PowerPC750(bus: bus, usesCoreClock: cpu.usesCoreClock)
            core.timeBaseDivider = cpu.timeBaseDivider
            core.pllConfiguration = cpu.pllConfiguration
            if cpu.jit != nil { core.enableJIT() }
            return core
        }
        let multiprocessor = Multiprocessor(cores: [cpu] + secondaryCores)
        multiprocessor.interruptChanged = { [unowned self] index in
            let pending = self.multiprocessor?.pending[index] == true
            if index == 0 { cpu.externalInterrupt = heathrow.interruptPending || pending } else { secondaryCores[index - 1].externalInterrupt = pending }
        }
        self.multiprocessor = multiprocessor
        // A tlbie on the bus reaches every processor's translation buffer.
        for core in [cpu] + secondaryCores {
            core.onTLBInvalidate = { [unowned self, unowned core] in
                if cpu !== core { cpu.flushTLB() }
                for other in secondaryCores where other !== core { other.flushTLB() }
            }
        }
    }

    /// Run extra processor `index` until its clock reaches the first processor's: the same
    /// guest time each, so their time bases stay level (Multiprocessor.swift).
    private func runSecondary(_ core: PowerPC750, index: Int, compiled: Bool, multiprocessor: Multiprocessor) throws {
        let end = cpu.elapsedCycles
        while core.elapsedCycles < end {
            let budget = Int(clamping: end - core.elapsedCycles)
            let enabled = core.msr & PowerPC750.msrEE != 0
            if core.msr & PowerPC750.msrPOW != 0 && core.hid0 & 0x00C0_0000 != 0,
               !(enabled && (core.externalInterrupt || core.decrementerPending)) {
                let divider = core.usesCoreClock ? PowerPC750.cyclesPerTimeBaseTick : UInt64(core.timeBaseDivider)
                let untilTimer = enabled ? max(1, UInt64(core.decrementer) * divider) : UInt64(budget)
                core.skipTime(min(budget, Int(clamping: untilTimer)))
                continue
            }
            if Multiprocessor.watches(core.pc), multiprocessor.take(core, index: index) { continue }
            #if arch(arm64)
            if compiled, let jit = core.jitReference, let host = core.codeAtPC() {
                let count = jit._withUnsafeGuaranteedRef { $0.run(core, host: host, pc: core.pc, limit: budget) }
                if let fault = core.jitFault { core.jitFault = nil; throw fault }
                if count > 0 { continue }
            }
            #endif
            try core.step()
        }
        path |= 1 << UInt64((core.pc >> 4) & 63)
    }

    /// One line on the extra processors for a run's summary: which the guest started, what
    /// each retired and the kernel entry points the host took part in. Nil with one processor.
    public var processorReport: String? {
        guard let multiprocessor else { return nil }
        let cores = secondaryCores.enumerated().map { k, core in
            "cpu\(k + 1) \(multiprocessor.running[k + 1] ? "running" : "stopped") retired \(core.retired) PC=\(String(format: "%08X", core.pc))"
                + (core.jit == nil ? "" : " JIT \(core.jitCounts.compiled) blocks, \(core.jitCounts.instructions) instructions (\(String(format: "%.1f", Double(core.jitCounts.instructions) * 100 / Double(max(1, core.retired))))%)")
        }
        let hooks = multiprocessor.taken.sorted { $0.key < $1.key }.map { String(format: "%X", $0.key) + "×\($0.value)" }
        return "Processors: \(secondaryCores.count + 1); " + cores.joined(separator: "; ")
            + "; IOCPUs \(multiprocessor.processors.count); kernel hooks " + (hooks.isEmpty ? "none" : hooks.joined(separator: " "))
    }

    /// Attach a disk or CD image to IDE `channel` (0 or 1), unit 0 (master) or 1 (slave).
    public func attach(_ kind: ATADevice.Kind, image: URL, channel: Int, unit: Int = 0) throws {
        let device = ATADevice(kind: kind, image: try BlockImage(url: image, readOnly: kind == .cdrom))
        heathrow.ide[channel].devices[unit] = device
        heathrow.ide[channel].reset()
    }

    /// The optional USB card (OHCIController.swift): present only once USB storage is attached.
    public private(set) var usb: OHCIController?
    /// The PCI device number of the USB card: the first of the three slots the ROM probes
    /// on the Grackle bus after its built-in functions (assumed slot IDSEL; see Docs/USB-STORAGE.md).
    public static let usbSlot = 13
    /// Heathrow source of that slot's INTA#. Measured, not documented: the ROM leaves the
    /// card's interrupt-line register 0, and Mac OS X 10.1 with the card in device 13 enables
    /// source 23 besides its usual ones (enables 0x00D4700C, against 0x0054700C without it).
    public static let usbInterrupt = 23

    /// Put a USB card in a PCI slot with `medium` as a mass-storage device on its first
    /// port. Call before the machine starts: Open Firmware finds PCI cards when it boots.
    /// The card's INTA# drives Heathrow source `usbInterrupt`.
    public func attachUSBStorage(_ medium: any USBStorageMedium) throws {
        guard usb == nil else { throw EmulationError.configuration("A USB storage device is already attached") }
        let controller = OHCIController(bus: bus, cyclesPerSecond: cuda.instructionsPerSecond)
        try grackle.attachPCIConfiguration(device: Self.usbSlot, configuration: controller)
        pciMemory.attach(controller)
        controller.onInterrupt = { [unowned self] asserted in
            self.heathrow.setInterrupt(Self.usbInterrupt, asserted)
        }
        controller.connect(USBStorageDevice(storage: try USBMassStorage(medium: medium)), port: 0)
        usb = controller
    }

    /// Optional experimental PCI card, separate from onboard mach64.
    public private(set) var rage128Pro: ATIRage128Pro?
    /// Optional experimental PCI Radeon 7000 Mac Edition (RV100).
    public private(set) var radeon7000: ATIRadeon7000?
    public enum DisplayCard: String, Sendable { case mach64, rage128Pro = "rage128p", radeon7000, radeon7000AGP = "radeon7000-agp" }
    /// Emulated UniNorth AGP bridge (a Beige G3 has none), present with the AGP Radeon.
    public private(set) var uniNorth: UniNorthAGP?
    public static let agpSlot = 16
    public private(set) var displayCard: DisplayCard = .mach64

    /// Choose before boot and before creating a renderer over the selected VRAM.
    public func selectDisplay(_ card: DisplayCard) throws {
        if card == .rage128Pro && rage128Pro == nil { try attachRage128Pro() }
        if card == .radeon7000 && radeon7000 == nil { try attachRadeon7000() }
        if card == .radeon7000AGP && radeon7000 == nil { try attachRadeon7000(agp: true) }
        displayCard = card
        // The Radeon cards run Mac OS X (10.4), whose pointer acceleration the host can then
        // undo (PointerCurve); other systems keep the plain counts.
        cuda.pointerCurve = card == .radeon7000 || card == .radeon7000AGP
            ? PointerCurve(resolution: ADBBus.extendedResolution, tracking: 0.3125) : nil
    }

    public var displayMemory: (pointer: UnsafeMutablePointer<UInt8>, size: Int) {
        if displayCard == .rage128Pro, let card = rage128Pro { return (card.vram, ATIRage128Pro.vramSize) }
        if displayCard == .radeon7000 || displayCard == .radeon7000AGP, let card = radeon7000 { return (card.vram, ATIRadeon7000.vramSize) }
        return (video.vram, ATIRage.vramSize)
    }

    public func displayState() -> DisplayState? {
        switch displayCard {
        case .rage128Pro: return rage128Pro?.displayState()
        case .radeon7000, .radeon7000AGP: return radeon7000?.displayState()
        case .mach64: return video.displayState()
        }
    }

    public var displayDrawCount: UInt64 {
        switch displayCard {
        case .rage128Pro: return rage128Pro?.drawCount ?? 0
        case .radeon7000, .radeon7000AGP: return radeon7000?.drawCount ?? 0
        case .mach64: return video.drawCount &+ UInt64(video.rectangleCount)
        }
    }

    /// Model-assigned slot, separate from onboard video (18) and USB (13).
    public static let rage128ProSlot = 14
    /// Third slot (@F, slot name C1), so it never collides with the Rage 128 Pro (@E).
    public static let radeon7000Slot = 15
    /// Heathrow input for slot @F, published as its AAPL,interrupts (0x19).
    public static let radeon7000Interrupt = 0x19

    /// Attach before boot so PCI enumeration can discover the card.
    /// Attachment alone leaves the onboard display selected.
    public func attachRadeon7000(agp: Bool = false) throws {
        guard radeon7000 == nil else {
            throw EmulationError.configuration("A Radeon 7000 card is already attached")
        }
        let card = ATIRadeon7000(agp: agp)
        card.clock = { [unowned self] in self.cpu.elapsedCycles }
        card.instructionsPerFrame = UInt64(cuda.instructionsPerSecond / 60)
        card.systemMemory = { [unowned self] physical in
            guard UInt64(physical) + 4 <= UInt64(self.bus.ramSize) else {
                throw EmulationError.configuration(String(format: "Radeon 7000: bus-master read outside RAM at 0x%08X", physical))
            }
            let p = self.bus.ramPointer + Int(physical)
            return UInt32(p[0]) << 24 | UInt32(p[1]) << 16 | UInt32(p[2]) << 8 | UInt32(p[3])
        }
        card.systemCopy = { [unowned self] physical, destination, count in
            guard count >= 0, UInt64(physical) + UInt64(count) <= UInt64(self.bus.ramSize) else {
                throw EmulationError.configuration(String(format: "Radeon 7000: bus-master read outside RAM at 0x%08X", physical))
            }
            destination.copyMemory(from: self.bus.ramPointer + Int(physical), byteCount: count)
        }
        card.systemStore = { [unowned self] physical, value in
            guard UInt64(physical) + 4 <= UInt64(self.bus.ramSize) else {
                throw EmulationError.configuration(String(format: "Radeon 7000: bus-master write outside RAM at 0x%08X", physical))
            }
            let p = self.bus.ramPointer + Int(physical)
            p[0] = UInt8(value >> 24); p[1] = UInt8(value >> 16 & 0xFF); p[2] = UInt8(value >> 8 & 0xFF); p[3] = UInt8(value & 0xFF)
            self.bus.touched(Int(physical), 4)
        }
        if agp {
            let bridge = UniNorthAGP(memoryWindow: 0xB000_0000)
            bridge.systemMemory = card.systemMemory
            try bridge.attach(device: Self.agpSlot, configuration: card)
            pciMemory.attach(bridge)
            card.agpTranslate = { [unowned bridge] bus in try bridge.translate(bus) }
            uniNorth = bridge
        } else {
            try grackle.attachPCIConfiguration(device: Self.radeon7000Slot, configuration: card)
        }
        pciMemory.attach(card)
        pciIO.attach(card)
        radeon7000 = card
    }

    /// Attach before boot so PCI enumeration can discover the card.
    /// Attachment alone leaves the onboard display selected.
    public func attachRage128Pro() throws {
        guard rage128Pro == nil else {
            throw EmulationError.configuration("A Rage 128 Pro card is already attached")
        }
        let card = ATIRage128Pro()
        try grackle.attachPCIConfiguration(device: Self.rage128ProSlot, configuration: card)
        pciMemory.attach(card)
        pciIO.attach(card)
        rage128Pro = card
    }

    /// Attach a CD image as a SCSI CD-ROM on the internal MESH bus.
    public func attachSCSICDROM(image: URL, id: Int = 3) throws {
        heathrow.mesh.targets[id] = SCSICDROM(image: try BlockImage(url: image, readOnly: true))
    }

    /// Set when the guest asks CUDA to reset the system (Restart); `run` then resets.
    public var resetRequested = false
    /// System resets performed since power-on.
    public private(set) var resetCount = 0
    /// Set when the guest asks CUDA to switch the power off (Shut Down). `run` executes
    /// nothing more from then on: the machine is off.
    public private(set) var poweredOff = false

    /// System reset, as when CUDA pulses the reset line: processor, bridge, Heathrow and its
    /// cells, video and the CUDA transaction return to their power-on state. RAM contents,
    /// PRAM, NVRAM, the clock and attached media are kept.
    public func reset() {
        resetRequested = false
        resetCount += 1
        cpu.reset(); grackle.reset(); heathrow.reset(); video.reset(); cuda.reset(); usb?.reset(); rage128Pro?.reset(); radeon7000?.reset(); uniNorth?.reset()
        for core in secondaryCores { core.reset() }
        multiprocessor?.reset()
        viaPhase = 0; ethernetPhase = 0; videoBlank = false
        afterReset?(self)
    }
    /// Called after every reset (the guest restarting the machine), e.g. to redo a direct boot.
    public var afterReset: ((Machine) -> Void)?

    public private(set) var serialOutput: [UInt8] = []

    /// Request the verified software QuickDraw path without changing guest media.
    public var softwareDrawing: Bool {
        get { cpu.softwareDrawing }
        set { cpu.softwareDrawing = newValue }
    }
    public var softwareDrawingPatches: Int { cpu.softwareDrawingPatches }
    /// The stretches of guest code the host runs in one go (GuestRoutines.swift).
    public let guestRoutines = GuestRoutines()
    /// "Standard" graphics: QuickDraw's software fill span run by the host.
    public var standardDrawing: Bool {
        get { guestRoutines.isEnabled(QuickDrawAcceleration.routine.name) }
        set {
            if newValue { try? guestRoutines.enable([QuickDrawAcceleration.routine.name]) }
            else { guestRoutines.disable(QuickDrawAcceleration.routine.name) }
        }
    }
    /// Run straight-line guest code as compiled host code (PowerPC750+JIT.swift) instead of
    /// interpreting it. Setting it has no effect on a host that cannot do that.
    public var compilesBlocks: Bool {
        get { cpu.jit != nil }
        set {
            for core in [cpu] + secondaryCores {
                if newValue { core.enableJIT() } else { core.disableJIT() }
            }
        }
    }
    public var acceleratedSpans: UInt64 { guestRoutines.runs[QuickDrawAcceleration.routine.name] ?? 0 }

    /// Instructions per device pass while compiled blocks run (64 when interpreting).
    public var jitSliceLength = 256
    /// Run up to `count` instructions; throws on emulator-level stops.
    public func run(_ count: Int, perInstruction: ((PowerPC750) -> Void)? = nil) throws {
        var remaining = count
        // Compiled blocks stand in for the interpreter only when nothing watches single
        // instructions or device accesses.
        let compiled = cpu.jit != nil && perInstruction == nil && bus.accessHook == nil
        let drives = driveChannels, dma = dmaChannels
        // Host routines, like compiled blocks, stand aside for whoever watches instructions.
        let routines = perInstruction == nil && !guestRoutines.enabled.isEmpty
        // Devices, DMA and interrupt lines are serviced once per slice. Compiled code runs
        // longer slices (fewer device passes per instruction); DMA keeps its rate per
        // instruction by running one descriptor per 64 instructions of slice.
        // While CUDA is mid-transfer, slices stay at 64: its byte handshake with the guest's
        // driver stalls (and ADB input dies) when it is serviced only every 256 instructions.
        while remaining > 0 && !poweredOff {
            // Long slices only outside ROM code: the ROM's power-on self test fails into the
            // death chime (as after a guest restart) when devices are serviced every 256
            // instructions. Mac OS X runs from RAM, so it keeps the faster slices.
            // Classic Mac OS's 68K emulator runs at the ROM's logical 0x68xxxxxx mapping:
            // with 256-instruction slices Mac OS 9.2.1's startup hangs there (Ticks stay 0,
            // the disk is never read), so it counts as ROM code too.
            let inROM = cpu.pc >= 0xFF80_0000 || cpu.pc & 0xFF00_0000 == 0x6800_0000
            let slice = min(remaining, compiled && !inROM && !cuda.busy ? jitSliceLength : 64)
            let startCycles = cpu.elapsedCycles
            var executed = 0
            while executed < slice {
                // Doze/nap stop execution while the time base and devices keep running.
                let enabled = cpu.msr & PowerPC750.msrEE != 0
                if cpu.msr & PowerPC750.msrPOW != 0 && cpu.hid0 & 0x00C0_0000 != 0,
                   !(enabled && (cpu.externalInterrupt || cpu.decrementerPending)) {
                    let divider = cpu.usesCoreClock ? PowerPC750.cyclesPerTimeBaseTick : UInt64(cpu.timeBaseDivider)
                    let untilTimer = enabled ? max(1, UInt64(cpu.decrementer) * divider) : UInt64(slice)
                    let waiting = min(slice - executed, Int(clamping: untilTimer))
                    cpu.skipTime(waiting)
                    executed += waiting
                    continue
                }
                if let multiprocessor, Multiprocessor.watches(cpu.pc), multiprocessor.take(cpu, index: 0) {
                    executed += 1
                    continue
                }
                if (routines || compiled), (cpu.hostCall == nil || cpu.pc != cpu.hostCallAddress),
                   let host = cpu.codeAtPC() {
                    if routines, cpu.hostCall == nil,
                       guestRoutines.mayStart(with: UInt32(bigEndian: UnsafeRawPointer(host).load(as: UInt32.self))) {
                        let count = guestRoutines.run(self, host: host, budget: slice - executed)
                        if count > 0 { executed += count; continue }
                    }
                    #if arch(arm64)
                    if compiled, let jit = cpu.jitReference {
                        let count = jit._withUnsafeGuaranteedRef {
                            $0.run(cpu, host: host, pc: cpu.pc, limit: slice - executed)
                        }
                        if let fault = cpu.jitFault { cpu.jitFault = nil; throw fault }
                        if count > 0 { executed += count; continue }
                    }
                    #endif
                }
                perInstruction?(cpu)
                try cpu.step()
                executed += 1
            }

            if let multiprocessor {
                for (k, core) in secondaryCores.enumerated() where multiprocessor.running[k + 1] {
                    try runSecondary(core, index: k + 1, compiled: compiled, multiprocessor: multiprocessor)
                }
            }
            remaining -= slice
            path |= 1 << UInt64((cpu.pc >> 4) & 63)
            let cycles = cpu.elapsedCycles - startCycles
            advanceVIA(cycles)
            // CUDA's handshake delays, autopoll and one-second clock run on elapsed guest
            // time, so exception entry counts as time even though nothing retired.
            cuda.tick(Int(clamping: cycles))
            pollEthernet(cycles)
            let elapsed = Int(clamping: cycles)
            for index in 0..<drives.count { drives[index]._withUnsafeGuaranteedRef { $0.tick(elapsed) } }
            usb?.tick(elapsed)
            let blank = video.inVerticalBlank
            if blank && !videoBlank { video.verticalBlank(); radeon7000?.verticalBlank() }
            videoBlank = blank
            for index in 0..<dma.count {
                dma[index]._withUnsafeGuaranteedRef { channel in
                    guard channel.status & 0x0400 != 0 else { return }
                    channel.accrue(elapsed)
                    channel.run(bus: bus, budget: max(1, executed / 64))
                    if channel.interruptRaised {
                        channel.interruptRaised = false
                        let source = index == 2 || index == 3 ? index + 30 : index
                        heathrow.setInterrupt(source, true, edge: true)
                        // The pulse ends; the event it latched stays until it is acknowledged.
                        heathrow.setInterrupt(source, false, edge: true)
                    }
                }
            }
            updateInterrupts()
            if resetRequested { reset() }
        }
    }

    /// Let the time of `count` instructions pass without running the processor: the time
    /// base, decrementer, VIA, CUDA, the drives' completion delays, transfers in progress
    /// and the raster all move on as they would have. The live window uses this when the
    /// guest is only polling, so that executing less of its idle loop neither slows the
    /// guest's clock nor holds up a transfer it is waiting for.
    public func idle(_ count: Int) {
        guard count > 0, !poweredOff else { return }
        // Let at most one frame of guest time pass per pass: a device deadline inside a
        // longer skip — a blanking edge, an ADB poll, a block of audio the channel has
        // earned credit for — must not be swallowed by one bulk advance.
        let chunk = max(1, Int(video.instructionsPerFrame))
        var remaining = count
        while remaining > 0 && !poweredOff {
            let step = min(remaining, chunk)
            remaining -= step
            idleChunk(step)
        }
    }

    private func idleChunk(_ count: Int) {
        let startFrame = cpu.elapsedCycles / video.instructionsPerFrame
        let wasBlank = video.inVerticalBlank
        let startCycles = cpu.elapsedCycles
        cpu.skipTime(count)
        if let multiprocessor {
            for (k, core) in secondaryCores.enumerated() where multiprocessor.running[k + 1] { core.skipTime(count) }
        }
        let cycles = cpu.elapsedCycles - startCycles
        advanceVIA(cycles)
        cuda.tick(Int(clamping: cycles))
        pollEthernet(cycles)
        for channel in heathrow.ide { channel.tick(Int(clamping: cycles)) }
        usb?.tick(Int(clamping: cycles))
        let blank = video.inVerticalBlank
        let frames = cpu.elapsedCycles / video.instructionsPerFrame - startFrame
        // Latch a blanking edge even when the skipped interval ends in active scanout.
        if frames > 1 || (frames == 1 && (!wasBlank || blank)) || (!wasBlank && blank) {
            video.verticalBlank()
            radeon7000?.verticalBlank()
        }
        videoBlank = blank
        // A running channel is given the same number of chances to move bytes as it would
        // have had: one for each 64-cycle slice `run` would have executed.
        for (index, channel) in heathrow.dbdma.enumerated() where channel.status & 0x0400 != 0 {
            channel.accrue(Int(clamping: cycles))
            channel.run(bus: bus, budget: max(1, Int(clamping: cycles / 64)))
            if channel.interruptRaised {
                channel.interruptRaised = false
                let source = index == 2 || index == 3 ? index + 30 : index
                heathrow.setInterrupt(source, true, edge: true)
                heathrow.setInterrupt(source, false, edge: true)
            }
        }
        updateInterrupts()
    }

    private func advanceVIA(_ cycles: UInt64) {
        // Split whole seconds before multiplication and retain sub-tick credit across batches.
        var phase = viaPhase + (cycles % guestCyclesPerSecond) * 783_360
        var ticks = (cycles / guestCyclesPerSecond) * 783_360
        // A slice is a few dozen cycles and owes at most a tick or two, so count them off
        // rather than dividing: the same arithmetic, without a 64-bit divide per slice.
        if phase >= guestCyclesPerSecond {
            if phase < guestCyclesPerSecond * 4 {
                repeat { phase -= guestCyclesPerSecond; ticks += 1 } while phase >= guestCyclesPerSecond
            } else {
                ticks += phase / guestCyclesPerSecond
                phase %= guestCyclesPerSecond
            }
        }
        viaPhase = phase
        // VIA's bulk timer implementation accepts a UInt32 tick count internally.
        while ticks > 0 {
            let batch = min(ticks, UInt64(UInt32.max))
            heathrow.via.tick(Int(batch))
            ticks -= batch
        }
    }

    /// Take what the link has received, so the host side never backs up while the guest's
    /// receive channel is stopped. The shared-networking link does its socket work on a
    /// thread of its own, so this only looks at a queue; every 4,096 cycles is about 8,000
    /// times a guest second, and the receive path does not depend on it: DBDMA channel 3
    /// polls the controller itself.
    private static let cyclesPerEthernetPoll: UInt64 = 4096
    private func pollEthernet(_ cycles: UInt64) {
        ethernetPhase += cycles
        guard ethernetPhase >= Self.cyclesPerEthernetPoll else { return }
        ethernetPhase = 0
        heathrow.ethernet.poll()
    }

    public func updateInterrupts() {
        heathrow.setInterrupt(Self.viaInterrupt, heathrow.via.irq)
        heathrow.setInterrupt(Self.videoInterrupt, video.interruptAsserted)
        // The device tree gives the card interrupt 0x19 in the PCI and the AGP slot alike.
        // Without it Tiger's vblank-paced gamma fades never finish: the CLUT stays a solid
        // fade colour and the driver gamma-corrects the colour cursor into that colour.
        if let card = radeon7000 { heathrow.setInterrupt(Self.radeon7000Interrupt, card.interruptAsserted) }
        cpu.externalInterrupt = heathrow.interruptPending || multiprocessor?.pending[0] == true
    }
}
