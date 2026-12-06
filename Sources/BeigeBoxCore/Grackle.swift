/// MPC106 (Grackle) map-B configuration transport and identification subset.
/// Motorola MPC106UM rev. 2, sections 3.2.1–3.2.3 and 7.4.5.2.
/// Unimplemented bridge controls stop rather than behaving like writable RAM.
public final class Grackle: MemoryMappedDevice {
    public static let base: UInt32 = 0xFEC0_0000
    public static let size: UInt32 = 0x0030_0000
    public private(set) var configurationAddress: UInt32 = 0
    private let header: [UInt8] = [
        0x57, 0x10, 0x02, 0x00, 0x06, 0x00, 0x80, 0x00,
        0x40, 0x00, 0x00, 0x06, 0x08, 0x00, 0x00, 0x00
    ] // Revision 4.0 is the selected model, not a measurement of a physical board.

    public init() {}

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        try validate(offset, width: width, write: false)
        if offset < 0x0020_0000 { return configurationAddress.byteSwapped }
        try validateTarget()
        let register = Int(configurationAddress & 0xFC) + Int(offset & 3)
        guard register + width <= header.count else {
            throw EmulationError.configuration("Grackle config read at \(hex(UInt32(register))) not implemented")
        }
        var value: UInt32 = 0
        for index in register..<(register + width) { value = value << 8 | UInt32(header[index]) }
        return value
    }

    public func write(offset: UInt32, width: Int, value: UInt32) throws {
        try validate(offset, width: width, write: true)
        if offset < 0x0020_0000 {
            configurationAddress = value.byteSwapped & 0x80FF_FFFC
            return
        }
        try validateTarget()
        let register = Int(configurationAddress & 0xFC) + Int(offset & 3)
        // Implemented read-only identification fields ignore writes.
        if register + width <= 4 || (register >= 8 && register + width <= 16) { return }
        throw EmulationError.configuration("Grackle config write at \(hex(UInt32(register))) not implemented")
    }

    private func validate(_ offset: UInt32, width: Int, write: Bool) throws {
        guard [1, 2, 4].contains(width), UInt64(offset) + UInt64(width) <= UInt64(Self.size),
              offset & UInt32(width - 1) == 0,
              (offset >= 0x0020_0000 || width == 4) else {
            throw EmulationError.bus(address: Self.base &+ offset, width: width, write: write)
        }
    }

    private func validateTarget() throws {
        guard configurationAddress & 0x8000_0000 != 0 else {
            throw EmulationError.configuration("Grackle disabled configuration cycle is not modeled")
        }
        guard configurationAddress & 0x00FF_FF00 == 0 else {
            throw EmulationError.configuration("PCI target \(hex(configurationAddress)) not implemented; no fabricated absent-device response")
        }
    }
}
