/// Heathrow PCI identity, command and BAR0; MMIO decoding lives in HeathrowIO.swift.
/// Identity: NetBSD pcidevs (APPLE HEATHROW); revision/class/aperture:
/// physical Beige G3 report, Debian bug 393190 (2006-10-15).
/// BAR sizing follows Sun Writing Device Drivers, PCI Configuration Base Address Registers.
public final class Heathrow: MemoryMappedDevice {
    public static let apertureSize: UInt32 = 0x0008_0000
    // Unassigned startup value is a model choice, not a measured reset value.
    public private(set) var baseAddress: UInt32 = 0
    // PCI command bits 1/2/4: memory space, bus master, write-invalidate.
    // Zero is the selected disabled startup state. Enables are permissions,
    // not DMA start commands; no transfers or MMIO are fabricated here.
    public private(set) var command: UInt16 = 0
    /// Interrupt line register (0x3C), written by firmware.
    public private(set) var interruptLine: UInt8 = 0
    var latencyTimer: UInt8 = 0, cacheLineSize: UInt8 = 0

    // MMIO state (see HeathrowIO.swift).
    public let via = VIA6522()
    public internal(set) var interruptEvents: [UInt32] = [0, 0]   // [irq 0–31, irq 32–63]
    public internal(set) var interruptEnables: [UInt32] = [0, 0]
    public var interruptLevels: [UInt32] = [0, 0]
    var outputLatch = [false, false]                              // per bank, as the registers are
    var previousActive: [UInt32] = [0, 0]
    public internal(set) var featureControl: [UInt32] = [0, 0, 0, 0] // 0x30–0x3C
    public let dbdma = (0..<13).map { _ in DBDMAChannel() }
    /// IDE channels at +0x20000 and +0x21000 (Heathrow interrupts 13 and 14).
    public let ide = [ATAChannel(), ATAChannel()]
    public internal(set) var nvram = [UInt8](repeating: 0, count: 8192)
    /// Sound cell and codec at +0x14000; its output stream is DBDMA channel 8.
    public let sound = SoundCodec()
    public let scc = SCC85C30()
    public let mesh = MESH()
    /// BMAC Ethernet at +0x11000, with DBDMA channels 2 (transmit) and 3 (receive).
    public let ethernet = BMAC()
    var scratch: [UInt32: UInt32] = [:]
    /// Accesses to not-yet-modeled sub-devices, keyed by 4 KiB block offset.
    public internal(set) var unmodeledAccesses: [UInt32: Int] = [:]
    var unmodeledDetail: [UInt32: Int] = [:]


    /// Hard reset: PCI configuration, the interrupt controller, feature control and every
    /// cell return to their startup state. NVRAM contents and attached media are kept.
    public func reset() {
        baseAddress = 0; command = 0; interruptLine = 0; latencyTimer = 0; cacheLineSize = 0
        via.reset(); scc.reset(); mesh.reset(); ethernet.reset()
        for channel in dbdma { channel.reset() }
        for channel in ide { channel.hardReset() }
        interruptEvents = [0, 0]; interruptEnables = [0, 0]; interruptLevels = [0, 0]
        outputLatch = [false, false]; previousActive = [0, 0]
        featureControl = [0, 0, 0, 0]
        sound.reset()
        scratch = [:]
    }

    public init() {}

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        try validate(offset, width: width)
        let contents: UInt32
        switch offset & ~3 {
        case 0x00: contents = 0x0010_106B
        case 0x04: contents = UInt32(command) // status reads 0: no capabilities or errors
        case 0x08: contents = 0xFF00_0001
        case 0x0C: contents = UInt32(latencyTimer) << 8 | UInt32(cacheLineSize)
        case 0x10: contents = baseAddress
        case 0x14...0x38: contents = 0 // unimplemented BARs, CardBus CIS, subsystem IDs, expansion ROM
        case 0x3C: contents = UInt32(interruptLine)
        default:
            contents = 0 // device-specific space: unused
        }
        var value: UInt32 = 0
        for lane in 0..<width {
            value = (value << 8) | ((contents >> ((Int(offset & 3) + lane) * 8)) & 0xFF)
        }
        return value
    }

    public func write(offset: UInt32, width: Int, value: UInt32) throws {
        try validate(offset, width: width)
        switch offset & ~3 {
        case 0x00, 0x08, 0x14...0x38: return // Read-only identification / hardwired-zero BARs.
        case 0x0C:
            for lane in 0..<width {
                let byte = UInt8(truncatingIfNeeded: value >> ((width - 1 - lane) * 8))
                switch Int(offset & 3) + lane { case 0: cacheLineSize = byte; case 1: latencyTimer = byte; default: break }
            }
        case 0x3C:
            if offset & 3 == 0 { interruptLine = UInt8(truncatingIfNeeded: value >> ((width - 1) * 8)) }
        case 0x04:
            var candidate = UInt32(command)
            for lane in 0..<width {
                let shift = (Int(offset & 3) + lane) * 8
                let byte = (value >> ((width - 1 - lane) * 8)) & 0xFF
                candidate = (candidate & ~(UInt32(0xFF) << shift)) | (byte << shift)
            }
            // Status (upper half) is write-one-to-clear with no error bits set.
            // Command keeps memory space, bus master, MWI, parity and SERR enables.
            command = UInt16(candidate & 0x0156)
        case 0x10:
            var candidate = baseAddress
            for lane in 0..<width {
                let shift = (Int(offset & 3) + lane) * 8
                let byte = (value >> ((width - 1 - lane) * 8)) & 0xFF
                candidate = (candidate & ~(UInt32(0xFF) << shift)) | (byte << shift)
            }
            // 512 KiB alignment, 32-bit non-prefetchable memory. An all-ones
            // sizing write reads back FFF80000; no special probe latch is needed.
            // This stores configuration only; it does not create an MMIO mapping.
            baseAddress = candidate & 0xFFF8_0000
        default:
            return // device-specific space: writes ignored
        }
    }

    private func validate(_ offset: UInt32, width: Int) throws {
        guard [1, 2, 4].contains(width), UInt64(offset) + UInt64(width) <= 256,
              offset & UInt32(width - 1) == 0 else {
            throw EmulationError.configuration("Invalid Heathrow configuration access at \(hex(offset)), width \(width)")
        }
    }
}
