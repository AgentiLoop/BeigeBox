/// Heathrow PCI identity and BAR0 subset; no MMIO or DMA engine yet.
/// Identity: NetBSD pcidevs (APPLE HEATHROW); revision/class/aperture:
/// physical Beige G3 report, Debian bug 393190 (2006-10-15).
/// BAR sizing follows Sun Writing Device Drivers, PCI Configuration Base Address Registers.
public final class Heathrow: MemoryMappedDevice {
    public static let apertureSize: UInt32 = 0x0008_0000
    // Unassigned startup value is a model choice, not a measured reset value.
    public private(set) var baseAddress: UInt32 = 0

    public init() {}

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        try validate(offset, width: width)
        let contents: UInt32
        switch offset & ~3 {
        case 0x00: contents = 0x0010_106B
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
