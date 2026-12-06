/// MPC106 (Grackle) map-B configuration transport, identification and PICR subset.
/// Motorola MPC106UM rev. 2, sections 3.2.1–3.2.3 and 7.4.5.2.
/// Unimplemented bridge controls stop rather than behaving like writable RAM.
public final class Grackle: MemoryMappedDevice {
    public static let base: UInt32 = 0xFEC0_0000
    public static let size: UInt32 = 0x0030_0000
    public private(set) var configurationAddress: UInt32 = 0
    // MPC106UM Table 3-38. Board model straps: map B, ROM on memory bus.
    // PROC_TYPE resets to 601 encoding; firmware selects 750 timing later.
    public private(set) var processorInterfaceConfiguration1: UInt32 = 0xFF10_0010
    // Table 3-40: snoop, L2-hit and address-phase wait states reset to 3.
    public private(set) var processorInterfaceConfiguration2: UInt32 = 0x000C_060C
    // MPC106UM Tables 3-16–3-18: PMCR1=0, PMCR2=0, ODCR=0xCD.
    // Packed in PCI little-endian register order (0x70 through 0x73).
    private var powerAndDriverConfiguration: UInt32 = 0xCD00_0000
    private let header: [UInt8] = [
        0x57, 0x10, 0x02, 0x00, 0x06, 0x00, 0x80, 0x00,
        0x40, 0x00, 0x00, 0x06, 0x08, 0x00, 0x00, 0x00
    ] // Revision 4.0 is the selected model, not a measurement of a physical board.

    private var pciConfigurations: [UInt32: any MemoryMappedDevice] = [:]

    public init() {}

    /// Attach a local PCI function's 256-byte configuration space. Access values
    /// use MemoryMappedDevice's CPU-visible big-endian byte order; the endpoint
    /// owns its PCI little-endian register layout and all register side effects.
    /// MPC106UM Table 7-4: external IDSEL targets are devices 10 through 30.
    public func attachPCIConfiguration(device: Int, function: Int = 0,
                                       configuration: any MemoryMappedDevice) throws {
        guard (10...30).contains(device), (0...7).contains(function) else {
            throw EmulationError.configuration("Invalid Grackle local PCI device/function \(device)/\(function)")
        }
        let target = UInt32(device << 11 | function << 8)
        guard pciConfigurations[target] == nil else {
            throw EmulationError.configuration("Duplicate Grackle PCI function \(device)/\(function)")
        }
        pciConfigurations[target] = configuration
    }

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        try validate(offset, width: width, write: false)
        if offset < 0x0020_0000 { return configurationAddress.byteSwapped }
        if let target = try configurationTarget() {
            return try target.read(offset: (configurationAddress & 0xFC) + (offset & 3), width: width)
        }
        let register = Int(configurationAddress & 0xFC) + Int(offset & 3)
        if (register >= 0x70 && register + width <= 0x74) ||
           (register >= 0xA8 && register + width <= 0xB0) {
            let contents = register < 0x74 ? powerAndDriverConfiguration :
                (register < 0xAC ? processorInterfaceConfiguration1 : processorInterfaceConfiguration2)
            var value: UInt32 = 0
            for lane in 0..<width {
                let shift = ((register & 3) + lane) * 8
                value = (value << 8) | ((contents >> shift) & 0xFF)
            }
            return value
        }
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
        if let target = try configurationTarget() {
            try target.write(offset: (configurationAddress & 0xFC) + (offset & 3), width: width, value: value)
            return
        }
        let register = Int(configurationAddress & 0xFC) + Int(offset & 3)
        if register >= 0x70 && register + width <= 0x74 {
            var candidate = powerAndDriverConfiguration
            for lane in 0..<width {
                let shift = ((register & 3) + lane) * 8
                let byte = (value >> ((width - 1 - lane) * 8)) & 0xFF
                candidate = (candidate & ~(UInt32(0xFF) << shift)) | (byte << shift)
            }
            // Reserved PMCR1 bits 8/6 and PMCR2 bits 7:1 read zero.
            candidate &= 0xFF01_FEBF
            // Power-state transitions and wake handshakes are not implemented.
            // Reject PM enable before mutating any of the three registers.
            guard candidate & 0x80 == 0 else {
                throw EmulationError.configuration("Grackle power management enable not implemented")
            }
            guard candidate & 0x1100_0000 != 0 else {
                throw EmulationError.configuration("Reserved Grackle ODCR memory driver encoding")
            }
            // Mode preferences are inert with PM=0. Clock-output selection,
            // MCP sharing and electrical drive strengths are retained only;
            // there is no pin/electrical model or guest MCP delivery yet.
            powerAndDriverConfiguration = candidate
            return
        }
        if register >= 0xA8 && register + width <= 0xB0 {
            var candidate = register < 0xAC ? processorInterfaceConfiguration1 : processorInterfaceConfiguration2
            for lane in 0..<width {
                let shift = ((register & 3) + lane) * 8
                let byte = (value >> ((width - 1 - lane) * 8)) & 0xFF
                candidate = (candidate & ~(UInt32(0xFF) << shift)) | (byte << shift)
            }
            if register >= 0xAC {
                // No bridge-managed L2 is present. Reject enable/update requests.
                // CF_FLUSH_L2 is inert when L2_EN=0 (Table 3-40), so retain it.
                guard candidate & 0xC000_0000 == 0 else {
                    throw EmulationError.configuration("Unsupported Grackle PICR2 L2 operation \(hex(candidate))")
                }
                // Reserved bit 15 reads zero. Flash lockout is sticky until hard reset.
                candidate &= ~UInt32(0x8000)
                candidate |= processorInterfaceConfiguration2 & 0x0200_0000
                // Other fields control timing, snooping, or an absent bridge L2.
                // FF0_LOCAL has no effect with this board's RCS0=1 strap.
                processorInterfaceConfiguration2 = candidate
                return
            }
            // RCS0 (20) and CF_MP_ID (15:14) are read-only.
            let readOnly: UInt32 = 0x0010_C000
            candidate = (candidate & ~readOnly) | (processorInterfaceConfiguration1 & readOnly)
            // This machine only implements map B, big endian, one CPU and no
            // bridge-managed L2/local-bus slave/flash programming. Reject before
            // changing state; retaining these bits would imply nonexistent hardware.
            guard candidate & 0x0001_3123 == 0 else {
                throw EmulationError.configuration("Unsupported Grackle PICR1 mode \(hex(candidate)) (map A, little endian, L2/multiprocessor, local bus or flash writes)")
            }
            let processorType = candidate & 0x0006_0000
            guard processorType == 0 || processorType == 0x0004_0000 else {
                throw EmulationError.configuration("Unsupported Grackle PICR1 processor timing \(hex(processorType))")
            }
            // Arbitration/wait-state controls are retained in the synchronous,
            // cacheless bus model. MCP/TEA enables are retained, but bus errors
            // still stop diagnostically; guest error delivery is not implemented.
            processorInterfaceConfiguration1 = candidate
            return
        }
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

    private func configurationTarget() throws -> (any MemoryMappedDevice)? {
        guard configurationAddress & 0x8000_0000 != 0 else {
            throw EmulationError.configuration("Grackle disabled configuration cycle is not modeled")
        }
        let target = configurationAddress & 0x00FF_FF00
        if target == 0 { return nil }
        guard let configuration = pciConfigurations[target] else {
            let bus = (target >> 16) & 255
            let device = (target >> 11) & 31
            let function = (target >> 8) & 7
            throw EmulationError.configuration("PCI target \(hex(configurationAddress)) not implemented (bus \(bus), device \(device), function \(function)); no fabricated absent-device response")
        }
        return configuration
    }
}
