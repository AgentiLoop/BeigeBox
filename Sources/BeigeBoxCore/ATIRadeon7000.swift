import Foundation

/// Experimental PCI ATI Radeon 7000 Mac Edition (RV100, device 0x5159, 32 MiB), separate
/// from the onboard mach64. Identity from a real card's System Profiler report (Apple
/// Community thread 1263298): "ATY,RV100", device 0x5159, revision 0, 32 MB, PCI.
/// Register offsets follow the R100/RV100 MMIO map (Linux drivers/video/fbdev/aty/
/// radeon.h and include/video/radeon.h names are used in comments).
///
/// Stage 1: PCI configuration, a 128 MiB two-view frame buffer aperture over 32 MiB of
/// VRAM, a 64 KiB register aperture, linear CRTC scanout, palette, PLL index/data and a
/// monochrome cursor. No 2D engine, command processor or 3D engine yet: every register
/// not listed here stops the emulation with its offset and value rather than silently
/// accepting work the card cannot perform.
public final class ATIRadeon7000: MemoryMappedDevice, PCIMemoryTarget, PCIIOTarget {
    public static let deviceID: UInt16 = 0x5159
    public static let revision: UInt8 = 0
    public static let vramSize = 32 * 1024 * 1024
    /// BAR0: two 64 MiB views (aperture 0 and 1) with independent byte swapping
    /// (SURFACE_CNTL NONSURF_AP0/AP1 bits); each view mirrors VRAM.
    public static let apertureSize: UInt32 = 0x0800_0000
    public static let viewSize: UInt32 = 0x0400_0000
    public static let registerApertureSize: UInt32 = 0x1_0000
    public let vram: UnsafeMutablePointer<UInt8>
    public private(set) var memoryBase: UInt32 = 0
    public private(set) var registerBase: UInt32 = 0
    public private(set) var ioBase: UInt32 = 0
    public private(set) var command: UInt16 = 0
    public internal(set) var drawCount: UInt64 = 0
    private var config = [UInt8](repeating: 0, count: 256)
    private var registers = [UInt32](repeating: 0, count: 0x4000)
    private var pll = [UInt32](repeating: 0, count: 64)
    private var palette = [UInt8](repeating: 0, count: 768)
    private var paletteIndex = 0, paletteComponent = 0
    /// Bring-up survey (BEIGEBOX_RADEON_SURVEY=1): unmodelled registers are latched and
    /// counted instead of stopping, and CP submissions are marked consumed without being
    /// executed. NOT faithful emulation — a map of what the driver touches next.
    public var survey = false
    public private(set) var surveyLog: [String: (count: Int, first: UInt32, last: UInt32)] = [:]
    func noteSurvey(_ kind: String, _ offset: Int, _ value: UInt32) { note(kind, offset, value) }
    private func note(_ kind: String, _ offset: Int, _ value: UInt32) {
        let key = String(format: "%@%04X", kind, offset)
        if let e = surveyLog[key] { surveyLog[key] = (e.count + 1, e.first, value) }
        else { surveyLog[key] = (1, value, value) }
    }
    public var surveyReport: String {
        surveyLog.sorted { $0.key.dropFirst() == $1.key.dropFirst() ? $0.key < $1.key : $0.key.dropFirst() < $1.key.dropFirst() }
            .map { String(format: "%@ x%d first 0x%08X last 0x%08X", $0.key, $0.value.count, $0.value.first, $0.value.last) }
            .joined(separator: "\n")
    }
    /// CP micro-engine RAM (CP_ME_RAM_ADDR/DATAH/DATAL): stored only, never executed.
    private var microcode = [UInt32](repeating: 0, count: 512)
    var parser = CommandParser()
    var host: HostBlit?
    private var vblankPhase = false
    /// Guest cycle clock and cycles per frame, set by the machine, for the raster position.
    public var clock: (() -> UInt64)?
    public var instructionsPerFrame: UInt64 = 0
    /// CRTC_VLINE_CRNT_VLINE reads (diagnostic).
    public internal(set) var vlineReads: UInt64 = 0
    /// Current scanline (vertical total from CRTC_V_TOTAL_DISP) and whether it is in blank.
    func rasterLine() -> (line: UInt32, vblank: Bool)? {
        guard let clock, instructionsPerFrame > 0 else { return nil }
        let vtd = reg(0x208), display = UInt64(vtd >> 16 & 0xFFF) + 1
        let total = max(display + 1, UInt64(vtd & 0xFFF) + 1)
        let line = clock() % instructionsPerFrame * total / instructionsPerFrame
        return (UInt32(line), line >= display)
    }
    /// 2D rectangles drawn (fills, copies and host blits started).
    public internal(set) var rectangles: UInt64 = 0
    /// The attached display, answering DDC on GPIO_VGA_DDC (the VGA connector). The DVI
    /// DDC and MONID pins have nothing attached: their lines float high.
    private var monitor = DDCMonitor(edid: ATIRage.displayEDID)
    public var monitorEDID: [UInt8] {
        get { monitor.edid }
        set { monitor = DDCMonitor(edid: newValue) }
    }
    private var ddcLines = (clock: true, data: true)
    /// Nothing attached: these only count the driver's probes (empty EEPROM never ACKs).
    private var emptyPorts = [DDCMonitor(edid: []), DDCMonitor(edid: [])]
    public var ddcReport: String {
        String(format: "VGA starts %d acks %d bytes %d; DVI starts %d; MONID starts %d",
               monitor.starts, monitor.acknowledged, monitor.bytesSent, emptyPorts[0].starts, emptyPorts[1].starts)
    }
    /// Indirect buffers executed (CP_IB_BUFSZ writes).
    public internal(set) var indirectBuffers: UInt64 = 0
    /// Reads a big-endian word of guest physical memory, for CP and GART fetches.
    public var systemMemory: ((UInt32) throws -> UInt32)?
    /// Copies `count` bytes of guest physical memory from `physical`, in bus order, into
    /// the pointer (one page or less at a time): bulk reads for 2D uploads.
    public var systemCopy: ((UInt32, UnsafeMutableRawPointer, Int) throws -> Void)?
    /// Writes a big-endian word of guest physical memory (scratch write-back).
    public var systemStore: ((UInt32, UInt32) throws -> Void)?
    /// Scratch register write-backs performed.
    public internal(set) var scratchWritebacks: UInt64 = 0
    /// 3D primitives (immediate packets) rasterized.
    public internal(set) var primitives3D: UInt64 = 0
    /// Host-GPU (Metal) triangle rasterizer over VRAM; nil keeps every triangle on the CPU.
    var metal3D: MetalRadeon3D?
    /// Triangles whose bounding box is smaller than this stay on the CPU: a synchronous
    /// Metal submit costs ~200 µs, which the CPU path matches at about 220×220 pixels
    /// (measured, release build, blended flat triangles).
    var metal3DMinimumPixels = 0
    /// Bilinear textured, blended triangles break even near a 96-pixel triangle (CPU 235 µs,
    /// GPU 253 µs); at 512 pixels the GPU is 10x faster (6.6 ms vs 0.67 ms).
    var metal3DMinimumTexturedPixels = 0
    /// Standalone 2D rectangles (nothing queued) go to the GPU from this many pixels: a
    /// 256x256 32-bit copy costs the CPU 289 µs and the GPU 314 µs, 512x512 1155 vs 638 µs.
    /// Inside a batch with queued GPU work every eligible rectangle is queued, which saves
    /// a ~200 µs flush.
    var metal2DMinimumPixels = 0
    /// Plain fills (no source or destination reads) never win standalone (512x512: CPU
    /// 329 µs, GPU 416 µs), so they only join an existing batch.
    var metal2DMinimumFillPixels = 0
    /// Indirect buffers being run; while positive, GPU triangles accumulate in one
    /// Metal command buffer that is flushed before anything else can touch VRAM.
    var metalBatchDepth = 0
    /// Waits for queued GPU triangles. Every CPU-side VRAM access inside command
    /// processing calls this first; outside it nothing is ever left queued.
    /// Hands queued GPU work to the GPU without waiting (end of a batch).
    func flushMetal3D(_ reason: @autoclosure () -> String = "other") {
        guard let gpu = metal3D, gpu.hasPendingWork else { return }
        metalFlushReasons[reason(), default: 0] += 1
        gpu.flush()
    }
    /// Waits until the GPU is done with VRAM. Every CPU-side VRAM access calls this first.
    @inline(__always) public func syncMetal(_ reason: @autoclosure () -> String = "cpu access") {
        guard let gpu = metal3D, gpu.busy else { return }
        if gpu.hasPendingWork { metalFlushReasons[reason(), default: 0] += 1 }
        let before = gpu.waits
        gpu.sync()
        if gpu.waits != before { metalWaitReasons[reason(), default: 0] += 1 }
    }
    /// Waits only if [low, high) of VRAM may be read or written by queued GPU work.
    @inline(__always) func syncMetal(_ low: Int, _ high: Int, _ reason: @autoclosure () -> String) {
        guard let gpu = metal3D, gpu.busy, gpu.overlaps(low, high) else { return }
        syncMetal(reason())
    }
    /// What made the emulation thread block on the GPU (diagnostic).
    public internal(set) var metalWaitReasons: [String: Int] = [:]
    /// Times the emulation thread blocked on the GPU.
    public var gpuWaits: Int { metal3D?.waits ?? 0 }
    /// Why queued GPU work was flushed (diagnostic, only counted when work was pending).
    public internal(set) var metalFlushReasons: [String: Int] = [:]
    /// Triangles rasterized by the host GPU.
    public var gpuTriangleCount: Int { metal3D?.triangles ?? 0 }
    public var gpuTexturedTriangleCount: Int { metal3D?.texturedTriangles ?? 0 }
    public var gpuRectangleCount: Int { metal3D?.rectangles ?? 0 }
    public var gpuSubmissions: Int { metal3D?.submissions ?? 0 }
    /// Enable host-GPU rasterization of supported 3D triangles.
    @discardableResult public func enableMetalDrawing() -> Bool {
        if metal3D == nil { metal3D = MetalRadeon3D(pointer: vram, size: Self.vramSize) }
        return metal3D != nil
    }
    /// Called for every register write (offset, register-order value) when set; for
    /// bring-up traces (BEIGEBOX_RADEON_TRACE).
    public var writeTrace: ((Int, UInt32) -> Void)?
    /// Called for every register read (offset, register-order value) when set
    /// (BEIGEBOX_RADEON_READS): what a driver waits for.
    public var readTrace: ((Int, UInt32) -> Void)?
    /// Survey diagnostics: the first PACKET3 bodies with 3D state (BEIGEBOX_RADEON_P3LOG).
    public var packetLog: ((String) -> Void)?
    var packetsLogged = 0

    /// True when the card sits in the emulated UniNorth AGP slot: it then reports an AGP
    /// capability (Radeon 7000 cards were sold in both PCI and AGP versions).
    public let agp: Bool
    private var agpCommand: UInt32 = 0
    /// AGP bus reads (through the bridge's GART); set by the machine for the AGP slot.
    public var agpTranslate: ((UInt32) throws -> UInt32)?

    public convenience init() { self.init(agp: false) }

    public init(agp: Bool) {
        self.agp = agp
        vram = UnsafeMutableRawPointer.allocate(byteCount: Self.vramSize, alignment: 16384)
            .bindMemory(to: UInt8.self, capacity: Self.vramSize)
        vram.initialize(repeating: 0, count: Self.vramSize)
        reset()
    }

    deinit { vram.deallocate() }

    /// Keep VRAM; disable decoding and scanout. CONFIG_MEMSIZE reports the fixed 32 MiB.
    public func reset() {
        memoryBase = 0; registerBase = 0; ioBase = 0; command = 0
        config = [UInt8](repeating: 0, count: 256)
        registers = [UInt32](repeating: 0, count: 0x4000)
        pll = [UInt32](repeating: 0, count: 64)
        palette = [UInt8](repeating: 0, count: 768)
        paletteIndex = 0; paletteComponent = 0; drawCount = 0
        microcode = [UInt32](repeating: 0, count: 512)
        parser = CommandParser(); indirectBuffers = 0; host = nil; rectangles = 0
        monitor = DDCMonitor(edid: monitor.edid); ddcLines = (true, true)
        put(0xF8, UInt32(Self.vramSize))
    }

    // MARK: PCI configuration (little-endian lanes)

    private func configWord(_ offset: UInt32) -> UInt32 {
        switch offset {
        case 0: return UInt32(Self.deviceID) << 16 | 0x1002
        // PCI version: no capability list. AGP version: one AGP capability at 0x58
        // (revision 2.0; status: request queue 32, SBA, 4x/2x/1x), no PM capability.
        case 4: return (agp ? 0x0210_0000 : 0x0200_0000) | UInt32(command)
        case 0x34: return agp ? 0x58 : 0
        case 0x58: return agp ? 0x0020_0002 : 0
        case 0x5C: return agp ? 0x1F00_0207 : 0
        case 0x60: return agp ? agpCommand : 0
        case 8: return 0x0300_0000 | UInt32(Self.revision) // VGA-compatible display controller
        case 0x0C: return UInt32(config[12]) | UInt32(config[13]) << 8
        case 0x10: return memoryBase | 8                    // 32-bit prefetchable memory
        case 0x14: return ioBase | 1
        case 0x18: return registerBase
        case 0x2C: return UInt32(Self.deviceID) << 16 | 0x1002
        case 0x3C: return UInt32(config[0x3C]) | 1 << 8     // INTA
        default: return 0
        }
    }

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        try validate(offset, width: width, limit: 256, write: false)
        return busValue(configWord(offset & ~3), offset: Int(offset & 3), width: width)
    }

    public func write(offset: UInt32, width: Int, value: UInt32) throws {
        try validate(offset, width: width, limit: 256, write: true)
        let base = offset & ~3
        let word = merge(configWord(base), offset: Int(offset & 3), width: width, value: value)
        switch base {
        case 4: command = UInt16(word & 0x7)
        case 0x0C: config[12] = UInt8(truncatingIfNeeded: word); config[13] = UInt8(truncatingIfNeeded: word >> 8)
        case 0x10: memoryBase = word & ~(Self.apertureSize - 1)
        case 0x14: ioBase = word & ~0xFF
        case 0x18: registerBase = word & ~(Self.registerApertureSize - 1)
        case 0x3C: config[0x3C] = UInt8(truncatingIfNeeded: word)
        case 0x60 where agp: agpCommand = word & 0xFF00_0337
        default: break
        }
    }

    // MARK: Bus decoding

    private func contains(_ address: UInt32, base: UInt32, size: UInt32) -> Bool {
        base != 0 && address >= base && address - base < size
    }

    public func decodes(_ address: UInt32) -> Bool {
        command & 2 != 0 && (contains(address, base: registerBase, size: Self.registerApertureSize)
            || contains(address, base: memoryBase, size: Self.apertureSize))
    }

    public func memoryRead(_ address: UInt32, width: Int) throws -> UInt32 {
        guard decodes(address) else { throw EmulationError.bus(address: address, width: width, write: false) }
        if contains(address, base: registerBase, size: Self.registerApertureSize) {
            let offset = address - registerBase
            try validate(offset, width: width, limit: Self.registerApertureSize, write: false)
            return try readRegister(Int(offset), width: width)
        }
        let offset = address - memoryBase
        try validate(offset, width: width, limit: Self.apertureSize, write: false, register: false)
        var addresses: (Int, Int, Int, Int) = (0, 0, 0, 0)
        addresses.0 = try pixelAddress(offset)
        if width > 1 { addresses.1 = try pixelAddress(offset + 1) }
        if width > 2 { addresses.2 = try pixelAddress(offset + 2); addresses.3 = try pixelAddress(offset + 3) }
        return withUnsafeBytes(of: addresses) { raw in
            let lanes = raw.bindMemory(to: Int.self)
            if metal3D?.busy == true {
                let (low, high) = (0..<width).reduce((Int.max, Int.min)) { (min($0.0, lanes[$1]), max($0.1, lanes[$1] + 1)) }
                syncMetal(low, high, String(format: "guest VRAM read 0x%07X", low & ~0xFFFF))
            }
            var value: UInt32 = 0
            for lane in 0..<width { value = value << 8 | UInt32(vram[lanes[lane]]) }
            return value
        }
    }

    public func memoryWrite(_ address: UInt32, width: Int, value: UInt32) throws {
        guard decodes(address) else { throw EmulationError.bus(address: address, width: width, write: true) }
        if contains(address, base: registerBase, size: Self.registerApertureSize) {
            let offset = address - registerBase
            try validate(offset, width: width, limit: Self.registerApertureSize, write: true)
            try writeRegister(Int(offset), width: width, value: value)
            return
        }
        let offset = address - memoryBase
        try validate(offset, width: width, limit: Self.apertureSize, write: true, register: false)
        // Resolve every lane before storing any (a faulting lane writes nothing), without
        // allocating: this runs for every guest store into the frame buffer.
        var addresses: (Int, Int, Int, Int) = (0, 0, 0, 0)
        addresses.0 = try pixelAddress(offset)
        if width > 1 { addresses.1 = try pixelAddress(offset + 1) }
        if width > 2 { addresses.2 = try pixelAddress(offset + 2); addresses.3 = try pixelAddress(offset + 3) }
        withUnsafeBytes(of: addresses) { raw in
            let lanes = raw.bindMemory(to: Int.self)
            if metal3D?.busy == true {
                let (low, high) = (0..<width).reduce((Int.max, Int.min)) { (min($0.0, lanes[$1]), max($0.1, lanes[$1] + 1)) }
                syncMetal(low, high, String(format: "guest VRAM write 0x%07X", low & ~0xFFFF))
            }
            for lane in 0..<width { vram[lanes[lane]] = UInt8(truncatingIfNeeded: value >> ((width - 1 - lane) * 8)) }
        }
        drawCount &+= 1
    }

    /// SURFACE_CNTL (0xB00): NONSURF_AP0_SWP_16BPP bit 20, _32BPP bit 21; AP1 bits 22/23.
    /// Surfaces (SURFACE0..7 ranges) are not modelled; setting any rejects in writeRegister.
    private func pixelAddress(_ offset: UInt32) throws -> Int {
        let view = offset / Self.viewSize
        let linear = Int(offset % UInt32(Self.vramSize))
        var swap = reg(0xB00) >> (20 + view * 2) & 3
        var address = linear
        // SURFACE0–7: CPU accesses inside [LOWER, UPPER] use that surface's swap and,
        // with a pitch, its macro tiling (on R100 tile mode 0 = COLOR_MACRO; Linux
        // r100_set_surface_reg sets pitch/16 in bits 9:0).
        if reg(0xB00) & 0x100 == 0 {
            for i in 0..<8 {
                let info = reg(0xB0C + i * 16), lower = Int(reg(0xB04 + i * 16)), upper = Int(reg(0xB08 + i * 16))
                guard info != 0 || lower != 0 || upper != 0, linear >= lower, linear <= upper else { continue }
                swap = info >> (20 + view * 2) & 3
                let pitch = Int(info & 0x3FF) * 16
                if pitch > 0 {
                    guard info >> 16 & 3 == 0 else { throw unsupported(0xB0C + i * 16, width: 4, value: info, write: false) }
                    // Relative to the surface's start, as the 2D and 3D engines tile
                    // relative to their buffer offsets (2D address(), 3D writePixel()).
                    address = lower + Self.macroTiled((linear - lower) & ~3, pitch: pitch) | linear & 3
                }
                break
            }
        }
        guard swap != 3 else { throw unsupported(0xB00, width: 4, value: reg(0xB00), write: false) }
        return address ^ (swap == 1 ? 1 : swap == 2 ? 3 : 0)
    }

    /// Macro tiling as modelled: 256-byte by 8-row tiles (2 KiB), tiles of a band laid
    /// out left to right, bands top to bottom, applied to the offset from the buffer's
    /// start (row = offset / pitch). The CPU surface path and the 2D engine use this same
    /// function, so data written through one reads back correctly through the other.
    /// The real RV100 tile geometry is NOT established; scanout and 3D of tiled
    /// surfaces will need it.
    static func macroTiled(_ linear: Int, pitch: Int) -> Int {
        guard pitch % 256 == 0 else { return linear }
        let y = linear / pitch, x = linear % pitch
        return (y / 8) * pitch * 8 + (x / 256) * 2048 + (y % 8) * 256 + x % 256
    }

    public func decodesIO(_ port: UInt32) -> Bool {
        command & 1 != 0 && contains(port, base: ioBase, size: 256)
    }

    public func ioRead(_ port: UInt32, width: Int) throws -> UInt32 {
        guard decodesIO(port) else { throw EmulationError.bus(address: port, width: width, write: false) }
        let offset = port - ioBase
        try validate(offset, width: width, limit: 256, write: false)
        return try readRegister(Int(offset), width: width)
    }

    public func ioWrite(_ port: UInt32, width: Int, value: UInt32) throws {
        guard decodesIO(port) else { throw EmulationError.bus(address: port, width: width, write: true) }
        let offset = port - ioBase
        try validate(offset, width: width, limit: 256, write: true)
        try writeRegister(Int(offset), width: width, value: value)
    }

    // MARK: Registers (little-endian, as on the PCI bus)

    func reg(_ offset: Int) -> UInt32 { registers[offset / 4] }
    func put(_ offset: Int, _ value: UInt32) {
        registers[offset / 4] = value
        // Packed writes also update the full-precision, separate surface registers.
        if offset == 0x1428 || offset == 0x142C {
            let base = offset == 0x1428 ? 0x15AC : 0x1404
            registers[base / 4] = (value & 0x3F_FFFF) << 10
            registers[(base + 4) / 4] = (value >> 22 & 0xFF) * 64
        }
    }

    func unsupported(_ offset: Int, width: Int, value: UInt32, write: Bool) -> EmulationError {
        .configuration(String(format: "Radeon 7000: unsupported register %@ offset=0x%04X width=%d value=0x%08X; outside the implemented stage-1 subset (scanout, palette, PLL, cursor).",
                              write ? "write" : "read", offset, width, value))
    }

    /// Registers whose stored value is the whole model (no side effects yet).
    private static let latched: Set<Int> = [
        0x30,   // BUS_CNTL
        0x50,   // CRTC_GEN_CNTL
        0x54,   // CRTC_EXT_CNTL
        0x58,   // DAC_CNTL
        0x148,  // MC_FB_LOCATION
        0x14C,  // MC_AGP_LOCATION
        0x200, 0x204, 0x208, 0x20C, // CRTC_H/V_TOTAL_DISP, H/V_SYNC_STRT_WID
        0x224,  // CRTC_OFFSET
        0x228,  // CRTC_OFFSET_CNTL
        0x22C,  // CRTC_PITCH
        0x23C,  // DISPLAY_BASE_ADDR
        0x260, 0x264, 0x268, 0x26C, 0x270, // CUR_OFFSET, POSN, OFF, CLR0, CLR1
        0xB00,  // SURFACE_CNTL (non-surface swaps only)
        0xB04, 0xB08, 0xB0C, 0xB14, 0xB18, 0xB1C, 0xB24, 0xB28, 0xB2C, 0xB34, 0xB38, 0xB3C, // SURFACE0–3
        0xB44, 0xB48, 0xB4C, 0xB54, 0xB58, 0xB5C, 0xB64, 0xB68, 0xB6C, 0xB74, 0xB78, 0xB7C, // SURFACE4–7
        0x17C,  // MEM_IO_CNTL_A1 (ATI M6 RRG pp. 2-72–73): latched pad/clock controls; no electrical timing model.
        0x178,  // MEM_REFRESH_CNTL (memory timing; nothing to refresh in this model)
        0x188,  // memory-controller latch Tiger's ATIRadeon driver writes (0x007C0000) after
                // ~30 min of a live session; stored and read back, no timing model.
        0x154,  // MEM_INIT_LAT_TIMER: per-client memory latency timers (Tiger writes 0x77777777); stored only.
        0x18C,  // memory-controller register next to 0x188; Tiger's driver writes 0x66000000 in a
                // live session (stopped one 2026-12-17); stored and read back, no timing model.
        0x140, 0x144, 0x158, // MEM_CNTL, MEM_TIMING_CNTL, MEM_SDRAM_MODE_REG (read as programmed; 0 at reset)
        0x210, 0x300, // CRTC_VLINE_CRNT_VLINE, CRTC2_* (read by the NDRV; stored)
        // Command processor configuration. Stored only: the CP does not execute, so a
        // write that would hand it work (CP_RB_WPTR ahead of CP_RB_RPTR while CP_CSQ_CNTL
        // enables a queue) stops in writeRegister instead.
        0x700,  // CP_RB_BASE
        0x704,  // CP_RB_CNTL
        0x70C,  // CP_RB_RPTR_ADDR
        0x710,  // CP_RB_RPTR
        0x770,  // SCRATCH_UMSK
        0x774,  // SCRATCH_ADDR
        0x1720, // WAIT_UNTIL (no wait condition is ever pending: no engine work exists)
        0x738,  // CP_IB_BASE
        // Configuration Tiger's ATIRadeon.kext and RV100 NDRV program (Linux radeon_reg.h
        // names). Stored only: it routes or times outputs this model does not simulate
        // separately (one CRT on the primary DAC, synchronous memory controller).
        0x10, 0x14, 0x18, 0x1C,         // BIOS_0–3_SCRATCH
        0x34,   // BUS_CNTL1
        0x40,   // GEN_INT_CNTL (no interrupt is raised yet)
        0x7C,   // DAC_CNTL2
        0xEC,   // RBBM_CNTL
        0x130,  // HOST_PATH_CNTL
        0x168,  // PAD_CTLR_STRENGTH
        0x170, 0x174, // AGP_BASE, AGP_CNTL
        0x1C0,  // MPP_TB_CONFIG
        0x1D0, 0x1D8, 0x1DC, 0x1E0, // AIC_CNTL, AIC_PT_BASE, AIC_LO/HI_ADDR (PCI GART, used by the CP)
        0x218,  // CRTC_GUI_TRIG_VLINE
        0x230, 0x234, 0x238, // OVR_CLR, OVR_WID_LEFT_RIGHT, OVR_WID_TOP_BOTTOM
        0x250, 0x254, 0x258, 0x25C, 0x278, 0x27C, 0x284, 0x28C, 0x290, 0x294, 0x2A4, 0x2C4, 0x2C8,
                // FP_*/CRT_* timing copies, CRTC_MORE_CNTL, FP_GEN_CNTL, TMDS (no flat panel)
        0x2F0, 0x3F0, // GRPH_BUFFER_CNTL, GRPH2_BUFFER_CNTL
        0x328, 0x33C, 0x3F8, // CRTC2_OFFSET_CNTL, CRTC2_DISPLAY_BASE_ADDR, CRTC2_GEN_CNTL (second head unused)
        0x43C,  // OV0_BASE_ADDR (overlay not modelled)
        0x800, 0x88C, // TV_MASTER_CNTL, TV_DAC_CNTL (no TV attached: comparator reads 0)
        0x910,  // FCP_CNTL
        0xD00, 0xD04, 0xD14, 0xD64, // DISP_MISC_CNTL, DAC_MACRO_CNTL, DISP_HW_DEBUG, DISP_OUTPUT_CNTL
        0x1710, 0x1724, // FLUSH_4, CACHE_CNTL (synchronous: nothing to flush)
        // 3D state stored for the 3D stage: SE_VF_CNTL, SE_CNTL_STATUS, RB3D_DSTCACHE_MODE.
        0x2084, 0x2140, 0x3258,
        // Unnamed in the Linux headers; written by ATIRadeon.kext, stored only.
        0x790, 0x7B0, 0x7D0, 0x19E4, 0x3268,
        // Read (never written) by Tiger's RV100 NDRV while re-probing outputs after a
        // wake from system sleep, next to the TV DAC and DISP_HW_DEBUG accesses; reads 0.
        0x280,
        // Next to TV_DAC_CNTL: the same output re-probe saves it, writes 0x01F56667, reads it
        // back and restores it (no TV attached); stored and read back.
        0x888,
    ]

    /// Engine set-up registers ATIRadeon::stop_promo4_engine and its successor clear
    /// before loading CP microcode (Tiger 10.4.11 ATIRadeon.kext text 0x18B48–0x18BC8):
    /// 3D render backend 0x1C38/0x1C3C/0x1C4C, 0x19D8, 0x26F0 and 0x1700, 0x1704 (others
    /// in that list now have their own models). Zero is the disabled/default state and is
    /// accepted; any other value configures engine behaviour that is not modelled and
    /// stops. Reads return the stored zero.
    private static let zeroOnly: Set<Int> = [0x1700, 0x1704, 0x19D8]

    /// 3D pipeline state read by ATIRadeon7000+3D (PP_*, RB3D_*, RE_*, SE_*), stored as
    /// written; the rasterizer interprets the fields it supports and stops on others.
    /// Unnamed offsets (0x1CC4–0x1CDC, 0x1D60, 0x2694, 0x26F0, 0x2D64, 0x3230, 0x3234)
    /// are written by Tiger's ATIRadeon with Quartz Extreme active and are stored only.
    static let threeDState: Set<Int> = Set(stride(from: 0x1C14, through: 0x1DBC, by: 4))
        .union([0x2080, 0x2084, 0x2264, 0x2694, 0x26C0, 0x26F0, 0x2D64, 0x3230, 0x3234, 0x3254, 0x3290])

    private func registerWord(_ offset: Int) throws -> UInt32 {
        // DAC_CNTL: with DAC_CMP_EN (bit 3) set the primary DAC's load comparator reports
        // in DAC_CMP_OUTPUT (bit 7); a monitor is attached to the VGA connector, so it
        // reports a load. Tiger's RV100 NDRV powers the DAC down and leaves the CRTC
        // disabled when it reads no load.
        if offset == 0x58 { return reg(0x58) & ~0x80 | (reg(0x58) & 0x8 != 0 ? 0x80 : 0) }
        // CRTC_VLINE_CRNT_VLINE (bits 26:16): always the first line of vertical blank.
        // Quartz beam-syncs window updates against it; emulated drawing is far slower than
        // the emulated raster, so a moving (or frozen visible) line split Dashboard's zoom
        // and fade into horizontal bands. In blank, every region is clear to update now.
        if offset == 0x210 {
            vlineReads &+= 1
            return reg(0x210) & 0x7FF | (reg(0x208) >> 16 & 0x7FF) << 16
        }
        if Self.latched.contains(offset) || Self.zeroOnly.contains(offset) || Self.engineRegisters.contains(offset)
            || Self.threeDState.contains(offset) { return reg(offset) }
        if let alias = engineAlias(offset) { return alias }
        if (0x17C0...0x17E0).contains(offset) { return 0 }
        if (0xF00..<0x1000).contains(offset) { return configWord(UInt32(offset - 0xF00)) }
        if (0x15E0...0x15F4).contains(offset) { return reg(offset) }
        switch offset {
        case 0x00: return reg(0)                                  // MM_INDEX
        case 0x08: return reg(0x08)                               // CLOCK_CNTL_INDEX
        case 0x0C: return pll[Int(reg(0x08) & 0x3F)]              // CLOCK_CNTL_DATA
        case 0xB0: return UInt32(paletteIndex)                    // PALETTE_INDEX
        case 0xF8: return reg(0xF8)                               // CONFIG_MEMSIZE
        case 0xB8: return 0                                       // PALETTE_30_DATA (write-only here)
        // RBBM_STATUS: CMDFIFO_AVAIL = 64, GUI_ACTIVE clear. True of this model: no
        // engine register is accepted yet, so nothing is ever queued or running.
        case 0xE40: return 0x40
        case 0x714: return reg(0x714)                             // CP_RB_WPTR
        // GPIO_VGA_DDC / GPIO_DVI_DDC / GPIO_MONID (Linux radeon_reg.h): A_0/A_1 output
        // values (bits 0, 1), EN_0/EN_1 drive enables (16, 17), Y_0/Y_1 line levels (8, 9).
        // Pin 0 is data and pin 1 clock (radeon_combios.c i2c masks).
        // Clock is pin 1 and data pin 0, as Linux radeon_combios.c sets up DDC_VGA.
        case 0x60: return reg(0x60) | (ddcLines.clock ? 0x200 : 0) | (ddcLines.data ? 0x100 : 0)
        case 0x64, 0x68:
            let low = { (n: Int) in self.reg(offset) >> (16 + n) & 1 != 0 && self.reg(offset) >> n & 1 == 0 }
            return reg(offset) | (low(0) ? 0 : 0x100) | (low(1) ? 0 : 0x200)
        // CP_CSQ_CNTL: mode bits 31:28; CSQ_CNT_PRIMARY (7:0) = free PIO entries, all of
        // them, since every packet executes on arrival.
        case 0x740: return reg(0x740) & 0xF000_0000 | (primaryPIO ? Self.pioCapacity : 0)
        case 0x73C: return reg(0x73C)                             // CP_IB_BUFSZ
        case 0x7F8: return 0                                      // CP_CSQ_STAT: queue empty, pointers 0
        case 0x7C0: return 0                                      // CP_STAT: idle
        case 0xE7C: return 0                                      // RBBM_CMDFIFO_STAT
        case 0x1D4: return 0                                      // AIC_STAT: no faults
        // MC_STATUS: MEM_PWRUP_COMPL_A/B (bits 0, 1) and MC_IDLE (bit 2). Memory power-up is
        // instant here. Tiger's RV100 NDRV polls the power-up bits after pulsing
        // MEM_SDRAM_RESET (0x158 bit 31) when waking from system sleep; with MC_IDLE alone
        // it polled forever and the display never came back.
        case 0x150: return 0x7
        case 0x44: return reg(0x44)                               // GEN_INT_STATUS
        // CRTC_STATUS: VBLANK_CUR from the raster when the machine provides a clock;
        // otherwise it alternates on every read so a wait-for-vblank loop still ends.
        case 0x5C:
            if let line = rasterLine() { return (line.vblank ? 1 : 0) | 2 }
            vblankPhase.toggle()
            return (vblankPhase ? 1 : 0) | 2
        case 0x7D4, 0x7D8: return reg(offset)                     // CP_ME_RAM_ADDR / RADDR
        case 0x7DC: return microcode[Int(reg(0x7D8) & 0xFF) * 2]  // CP_ME_RAM_DATAH
        case 0x7E0:                                               // CP_ME_RAM_DATAL
            let index = Int(reg(0x7D8) & 0xFF); put(0x7D8, UInt32((index + 1) & 0xFF))
            return microcode[index * 2 + 1]
        case 0x100: return memoryBase                             // CONFIG_APER_0_BASE
        case 0x104: return memoryBase + Self.viewSize             // CONFIG_APER_1_BASE
        case 0x108: return Self.viewSize                          // CONFIG_APER_SIZE
        case 0x10C: return registerBase                           // CONFIG_REG_1_BASE
        case 0x110: return Self.registerApertureSize              // CONFIG_REG_APER_SIZE
        default:
            guard survey else { throw unsupported(offset, width: 4, value: 0, write: false) }
            note("R", offset, reg(offset))
            return reg(offset)
        }
    }

    private func readRegister(_ offset: Int, width: Int) throws -> UInt32 {
        let base = offset & ~3
        if base == 0x04 { // MM_DATA: indirect register access through MM_INDEX
            let index = Int(reg(0) & 0x7FFF_FFFC)
            guard index != 4, index < Int(Self.registerApertureSize) else {
                throw unsupported(offset, width: width, value: reg(0), write: false)
            }
            return try readRegister(index | offset & 3, width: width)
        }
        if base == 0xB4 { // PALETTE_DATA: 8-8-8 read of the current index
            guard width == 4 else { throw unsupported(offset, width: width, value: 0, write: false) }
            let i = paletteIndex * 3
            let word = UInt32(palette[i]) << 16 | UInt32(palette[i + 1]) << 8 | UInt32(palette[i + 2])
            return busValue(word, offset: 0, width: 4)
        }
        let word = try registerWord(base)
        if let readTrace, !(0x60...0x6B).contains(base) { readTrace(base, word) }
        return busValue(word, offset: offset & 3, width: width)
    }

    func writeRegister(_ offset: Int, width: Int, value: UInt32) throws {
        if let writeTrace, !(0x60...0x6B).contains(offset) { writeTrace(offset, width == 4 ? value.byteSwapped : value) }
        let base = offset & ~3
        if base == 0x04 {
            let index = Int(reg(0) & 0x7FFF_FFFC)
            guard index != 4, index < Int(Self.registerApertureSize) else {
                throw unsupported(offset, width: width, value: value, write: true)
            }
            try writeRegister(index | offset & 3, width: width, value: value)
            return
        }
        if base == 0xB4 { // PALETTE_DATA: 0x00RRGGBB, advances PALETTE_INDEX
            guard width == 4 else { throw unsupported(offset, width: width, value: value, write: true) }
            let word = value.byteSwapped
            let i = paletteIndex * 3
            palette[i] = UInt8(word >> 16 & 0xFF); palette[i + 1] = UInt8(word >> 8 & 0xFF); palette[i + 2] = UInt8(word & 0xFF)
            paletteIndex = (paletteIndex + 1) & 255
            drawCount &+= 1
            return
        }
        if (0x1000..<0x1200).contains(base) { // CP_CSQ_APER_PRIMARY: PIO packet stream
            guard width == 4, primaryPIO else {
                throw cpFault(String(format: "PIO write 0x%08X at 0x%04X with CSQ mode %d", value, offset, reg(0x740) >> 28))
            }
            try pushCommand(value.byteSwapped)
            return
        }
        guard let previous = try? registerWord(base) else {
            throw unsupported(offset, width: width, value: value, write: true)
        }
        let word = merge(previous, offset: offset & 3, width: width, value: value)
        switch base {
        case 0x00: put(0, word)
        case 0x08: put(0x08, word & 0xBF)              // PLL_ADDR 5:0, PLL_WR_EN bit 7
        case 0x0C:
            guard reg(0x08) & 0x80 != 0 else { throw unsupported(offset, width: width, value: value, write: true) }
            // Clocks are latched only: no timing is simulated. PPLL_REF_DIV (index 3)
            // ATOMIC_UPDATE_R (bit 15) reads back clear, the update having completed.
            let index = Int(reg(0x08) & 0x3F)
            pll[index] = index == 3 ? word & ~0x8000 : word
        case 0xB0: paletteIndex = Int(word & 0xFF)     // PALETTE_W_INDEX (write index)
        case 0x15E0, 0x15E4, 0x15E8, 0x15EC, 0x15F0, 0x15F4:
            // SCRATCH_REG0–5. With the register's SCRATCH_UMSK bit set the card also
            // copies it to SCRATCH_ADDR + 4n in system memory (Linux radeon_cp.c sets
            // UMSK 7 and polls those copies). Tiger's ATIRadeon writes a submission stamp
            // to SCRATCH_REG0 after each indirect buffer and reads it back from memory.
            put(base, word)
            let n = (base - 0x15E0) / 4
            if reg(0x770) >> n & 1 != 0 { try scratchWriteback(n, word) }
        case 0x44:
            // GEN_INT_STATUS: writing 1 acknowledges (Linux radeon_reg.h *_STAT_ACK bits);
            // SW_INT_FIRE (bit 26) raises SW_INT_TEST (bit 25).
            put(base, reg(base) & ~(word & 0x0208_0611) | (word & 0x0400_0000 != 0 ? 0x0200_0000 : 0))
        case 0x5C: break                               // CRTC_STATUS: VBLANK_SAVE_CLEAR
        case 0xB8:                                     // PALETTE_30_DATA: 10-10-10, advances
            let i = paletteIndex * 3
            palette[i] = UInt8(word >> 22 & 0xFF); palette[i + 1] = UInt8(word >> 12 & 0xFF); palette[i + 2] = UInt8(word >> 2 & 0xFF)
            paletteIndex = (paletteIndex + 1) & 255
            drawCount &+= 1
        case 0x714:
            if survey && reg(0x740) >> 28 != 0 && word != reg(0x710) {
                note("CP", 0x714, word); put(base, word); put(0x710, word); return
            }
            guard reg(0x740) >> 28 == 0 || word == reg(0x710) else {
                throw EmulationError.configuration(String(format:
                    "Radeon 7000: command processor submission (CP_RB_WPTR=0x%X, RPTR=0x%X, CSQ_CNTL=0x%08X, RB_BASE=0x%08X) — the CP is not implemented yet.",
                    word, reg(0x710), reg(0x740), reg(0x700)))
            }
            put(base, word)
        case 0x740:
            // Modes this model's queues can serve: disabled, or primary PIO with the
            // indirect buffer disabled (1), bus-mastered (3) or PIO (7). Primary bus
            // master (ring in memory) is not implemented.
            guard word & 0x0FFF_FFFF == 0, [0, 1, 3, 7].contains(word >> 28) else {
                throw unsupported(offset, width: width, value: value, write: true)
            }
            put(base, word)
            parser = CommandParser()
        case 0x73C:
            put(base, word & 0x7F_FFFF)
            try runIndirectBuffer(base: reg(0x738), dwords: Int(word & 0x7F_FFFF))
        case 0x60, 0x64, 0x68:
            put(base, word & 0x0003_0003)
            if base != 0x60 {
                let w = reg(base), i = base == 0x64 ? 0 : 1
                _ = emptyPorts[i].update(clockLow: w & 0x2_0000 != 0 && w & 2 == 0, dataLow: w & 0x1_0000 != 0 && w & 1 == 0)
            }
            if base == 0x60 {
                let w = reg(0x60)
                ddcLines = monitor.update(clockLow: w & 0x2_0000 != 0 && w & 2 == 0,
                                          dataLow: w & 0x1_0000 != 0 && w & 1 == 0)
            }
        case 0x7D4: put(base, word & 0xFF); put(0x7D8, word & 0xFF)
        case 0x7D8: put(base, word & 0xFF)
        case 0x7DC: microcode[Int(reg(0x7D4)) * 2] = word
        case 0x7E0:                                    // DATAL write advances the address
            let index = Int(reg(0x7D4)); microcode[index * 2 + 1] = word
            put(0x7D4, UInt32((index + 1) & 0xFF))
        case 0xB00:
            // Non-surface aperture swaps (bits 20–23) and SURF_TRANSLATION_DIS (bit 8).
            guard word & ~0x00F0_0100 == 0 else { throw unsupported(offset, width: width, value: value, write: true) }
            put(base, word)
        case 0xF8, 0x100, 0x104, 0x108, 0x10C, 0x110: break // read-only configuration
        case _ where Self.threeDState.contains(base) && !Self.engineRegisters.contains(base):
            put(base, word)
        case _ where Self.zeroOnly.contains(base):
            if survey && word != 0 { note("W", base, word); put(base, word); return }
            guard word == 0 else { throw unsupported(offset, width: width, value: value, write: true) }
            put(base, 0)
        default:
            if try engineWrite(base, word) { return }
            if survey && !Self.latched.contains(base) { note("W", base, word); put(base, word); return }
            guard Self.latched.contains(base) else { throw unsupported(offset, width: width, value: value, write: true) }
            put(base, word)
            if survey { note("L", base, word) }
            drawCount &+= 1
        }
    }

    // MARK: Interrupts

    /// Start of vertical blank, paced by the machine's frame clock: CRTC_VBLANK_STAT.
    public func verticalBlank() { put(0x44, reg(0x44) | 1) }

    /// The card's INTA: any GEN_INT_STATUS source whose GEN_INT_CNTL enable is set
    /// (CRTC/CRTC2 vblank, FP detect, GUI idle, software interrupt).
    public var interruptAsserted: Bool { reg(0x44) & reg(0x40) & 0x0208_0611 != 0 }

    // MARK: Host firmware support (direct boot)

    /// Direct-boot setup in place of the card's FCode: a linear mode in aperture 0's VRAM,
    /// big-endian pixel words through aperture 1, grey-ramp palette.
    public func setFirmwareMode(width: Int, height: Int, depth: Int) throws {
        guard width > 0, width <= 2048, width % 8 == 0, height > 0, height <= 2048,
              [8, 15, 16, 32].contains(depth) else {
            throw EmulationError.configuration("Radeon 7000: unsupported firmware display mode")
        }
        let code: UInt32 = depth == 8 ? 2 : depth == 15 ? 3 : depth == 16 ? 4 : 6
        let bytes = depth == 15 ? 2 : depth / 8
        guard width * height * bytes <= Self.vramSize else {
            throw EmulationError.configuration("Radeon 7000: firmware display exceeds VRAM")
        }
        put(0x50, 0x0300_0000 | code << 8)
        put(0x54, 0)
        put(0x200, UInt32(width / 8 - 1) << 16)
        put(0x208, UInt32(height - 1) << 16)
        put(0x224, 0); put(0x228, 0); put(0x22C, UInt32(width / 8))
        put(0xB00, (bytes == 4 ? 2 : bytes == 2 ? 1 : 0) << 22)
        for index in 0..<256 { for c in 0..<3 { palette[index * 3 + c] = UInt8(index) } }
        drawCount &+= 1
    }

    public func setFirmwarePalette(start: Int, colors: [UInt8]) throws {
        guard (0...256).contains(start), colors.count % 3 == 0, colors.count / 3 <= 256 - start else {
            throw EmulationError.configuration("Radeon 7000: invalid firmware palette")
        }
        palette.replaceSubrange(start * 3..<start * 3 + colors.count, with: colors)
        drawCount &+= 1
    }

    /// Linear, non-interlaced, untiled scanout with the 2-bpp (AND/XOR) cursor.
    public func displayState() -> DisplayState? {
        let control = reg(0x50)
        // CRTC_EN (25) and CRTC_EXT_DISP_EN (24) set, display requests not disabled (26),
        // no interlace/double scan; CRTC_DISPLAY_DIS (CRTC_EXT_CNTL bit 10) clear; no tiling.
        guard control & 0x0700_0000 == 0x0300_0000, control & 0x3 == 0,
              reg(0x54) & 0x400 == 0, reg(0x228) & 0x8000 == 0 else { return nil }
        let depth = Int(control >> 8 & 0xF)
        guard (2...6).contains(depth) else { return nil }
        let bytes = [0, 0, 1, 2, 2, 3, 4][depth]
        var state = DisplayState()
        state.width = (Int(reg(0x200) >> 16 & 0x1FF) + 1) * 8
        state.height = Int(reg(0x208) >> 16 & 0xFFF) + 1
        state.depth = depth
        state.start = Int(reg(0x224) & 0x07FF_FFF0) % Self.vramSize
        state.pitch = Int(reg(0x22C) & 0x7FF) * 8 * bytes
        guard state.pitch >= state.width * bytes,
              state.start + (state.height - 1) * state.pitch + state.width * bytes <= Self.vramSize else { return nil }
        state.palette = palette
        state.cursorPlanar = true
        // CRTC_CUR_MODE (bits 22:20): 0 = monochrome planes, 2 = 24/32-bit colour with
        // alpha (Linux radeon_reg.h RADEON_CRTC_CUR_MODE_24BPP). Tiger's RV100 NDRV uses 3,
        // with straight (not premultiplied) alpha: it writes transparent pixels as the
        // desktop colour with alpha 0 (0x00537CB9) and shadow pixels such as 0x54BFBFBF,
        // whose colour exceeds their alpha. Both modes are drawn as an alpha blend.
        let cursorMode = control >> 20 & 7
        guard [0, 2, 3].contains(cursorMode) || control & 0x10000 == 0 else { return nil }
        state.cursorARGB = cursorMode == 2 || cursorMode == 3 ? 1 : 0
        state.cursorVisible = control & 0x10000 != 0
        state.cursorBase = Int(reg(0x260) & 0x07FF_FFF0) % Self.vramSize
        state.cursorLeft = Int(reg(0x264) >> 16 & 0x3FFF)
        state.cursorTop = Int(reg(0x264) & 0x3FFF)
        state.cursorSkipX = Int(reg(0x268) >> 16 & 0x3F)
        state.cursorSkipY = Int(reg(0x268) & 0x3F)
        state.cursorColor0 = reg(0x26C) << 8
        state.cursorColor1 = reg(0x270) << 8
        if state.cursorVisible,
           state.cursorBase + (64 - state.cursorSkipY) * (state.cursorARGB != 0 ? 256 : 16) > Self.vramSize { return nil }
        return state
    }

    // MARK: Helpers

    private func validate(_ address: UInt32, width: Int, limit: UInt32, write: Bool, register: Bool = true) throws {
        guard [1, 2, 4].contains(width), UInt64(address) + UInt64(width) <= UInt64(limit),
              !register || Int(address & 3) + width <= 4 else {
            throw EmulationError.bus(address: address, width: width, write: write)
        }
    }

    /// Register words are stored as the little-endian value the card holds; a CPU access
    /// of `width` bytes at `offset` sees its bytes in address order.
    private func busValue(_ word: UInt32, offset: Int, width: Int) -> UInt32 {
        var result: UInt32 = 0
        for lane in 0..<width { result = result << 8 | (word >> ((offset + lane) * 8) & 0xFF) }
        return result
    }

    private func merge(_ word: UInt32, offset: Int, width: Int, value: UInt32) -> UInt32 {
        var result = word
        for lane in 0..<width {
            let shift = (offset + lane) * 8
            let byte = value >> ((width - 1 - lane) * 8) & 0xFF
            result = (result & ~(0xFF << shift)) | byte << shift
        }
        return result
    }
}
