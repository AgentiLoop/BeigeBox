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

    // MMIO state (see HeathrowIO.swift).
    public let via = VIA6522()
    public internal(set) var interruptEvents: [UInt32] = [0, 0]   // [irq 0–31, irq 32–63]
    public internal(set) var interruptEnables: [UInt32] = [0, 0]
    public var interruptLevels: [UInt32] = [0, 0]
    public internal(set) var featureControl: [UInt32] = [0, 0, 0, 0] // 0x30–0x3C
    public let dbdma = (0..<12).map { _ in DBDMAChannel() }
    public internal(set) var nvram = [UInt8](repeating: 0, count: 8192)
    var soundRegisters = [UInt32](repeating: 0, count: 16)
    public let scc = SCC85C30()
    /// Sound codec revision reported in the status register (model choice).
    static let codecRevision: UInt32 = 3

    public init() {}

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        try validate(offset, width: width)
        let contents: UInt32
        switch offset & ~3 {
        case 0x00: contents = 0x0010_106B
        case 0x04 where offset + UInt32(width) <= 6: contents = UInt32(command)
        case 0x08: contents = 0xFF00_0001
        case 0x10: contents = baseAddress
        default:
            throw EmulationError.configuration("Heathrow config read at \(hex(offset)) not implemented")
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
        case 0x00, 0x08: return // Read-only identification.
        case 0x04:
            var candidate = UInt32(command)
            for lane in 0..<width {
                let shift = (Int(offset & 3) + lane) * 8
                let byte = (value >> ((width - 1 - lane) * 8)) & 0xFF
                candidate = (candidate & ~(UInt32(0xFF) << shift)) | (byte << shift)
            }
            // PCI status is read-only / write-one-to-clear: zero lanes are
            // inert, including the upper half of the ROM's word write.
            // Nonzero status writes and all status reads remain diagnostic
            // until Heathrow status capabilities/error delivery are modeled.
            guard candidate & 0xFFFF_0000 == 0 else {
                throw EmulationError.configuration("Heathrow nonzero status write not implemented")
            }
            // Deliberately narrow policy, not a claim these other bits trap
            // on hardware. Validate the entire access before changing state.
            guard candidate & ~UInt32(0x0016) == 0 else {
                throw EmulationError.configuration("Unsupported Heathrow command \(hex(candidate))")
            }
            command = UInt16(candidate)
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
            throw EmulationError.configuration("Heathrow config write at \(hex(offset)) not implemented")
        }
    }

    private func validate(_ offset: UInt32, width: Int) throws {
        guard [1, 2, 4].contains(width), UInt64(offset) + UInt64(width) <= 256,
              offset & UInt32(width - 1) == 0 else {
            throw EmulationError.configuration("Invalid Heathrow configuration access at \(hex(offset)), width \(width)")
        }
    }
}
