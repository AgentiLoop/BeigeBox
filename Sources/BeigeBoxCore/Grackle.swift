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

    // Memory-boundary, error, emulation-support and MCCR registers
    // (MPC106UM 1997, Tables 3-25–3-34 and 3-38–3-41), stored in PCI
    // little-endian byte order. Masks: writable bits; clear: write-1-to-clear.
    private var file = [UInt8](repeating: 0, count: 256)
    private var writable = [UInt8](repeating: 0, count: 256)
    private var implemented = [Bool](repeating: false, count: 256)
    private var writeOneClears = Set<Int>()

    public init() { reset() }

    /// Hard reset: every register returns to its reset value; PCI functions stay attached.
    public func reset() {
        configurationAddress = 0
        processorInterfaceConfiguration1 = 0xFF10_0010
        processorInterfaceConfiguration2 = 0x000C_060C
        powerAndDriverConfiguration = 0xCD00_0000
        file = [UInt8](repeating: 0, count: 256)
        func define(_ offset: Int, reset: UInt32, mask: UInt32, bytes: Int = 4) {
            for lane in 0..<bytes {
                file[offset + lane] = UInt8(truncatingIfNeeded: reset >> (lane * 8))
                writable[offset + lane] = UInt8(truncatingIfNeeded: mask >> (lane * 8))
                implemented[offset + lane] = true
            }
        }
        define(0x80, reset: 0, mask: .max)            // Memory starting address 1
        define(0x84, reset: 0, mask: .max)            // Memory starting address 2
        define(0x88, reset: 0, mask: 0x0303_0303)     // Extended starting address 1
        define(0x8C, reset: 0, mask: 0x0303_0303)     // Extended starting address 2
        define(0x90, reset: 0, mask: .max)            // Memory ending address 1
        define(0x94, reset: 0, mask: .max)            // Memory ending address 2
        define(0x98, reset: 0, mask: 0x0303_0303)     // Extended ending address 1
        define(0x9C, reset: 0, mask: 0x0303_0303)     // Extended ending address 2
        define(0xA0, reset: 0, mask: 0xFF00_00FF)     // Bank enable (0xA0), page mode (0xA3)
        define(0xB8, reset: 0x0400_0000, mask: 0x0127_FFFF) // ECC counter/trigger, alt OS 1/2
        define(0xC0, reset: 0, mask: 0x0000_00FF, bytes: 1) // ErrEnR1
        define(0xC1, reset: 0, mask: 0, bytes: 3)           // ErrDR1, reserved, 60x error status
        define(0xC4, reset: 0, mask: 0x0000_00B9, bytes: 1) // ErrEnR2
        define(0xC5, reset: 0, mask: 0, bytes: 3)           // ErrDR2, reserved, PCI error status
        define(0xC8, reset: 0, mask: 0)                     // 60x/PCI error address
        define(0xE0, reset: 0x0FFF_0042, mask: 0x0FFF_FF7D) // ESCR1; EMULATION_MODE_HW read-only
        define(0xE4, reset: 0, mask: 0)                     // Modified memory status (no clear)
        define(0xE8, reset: 0, mask: 0x0000_00FF)           // ESCR2
        define(0xEC, reset: 0, mask: 0)                     // Modified memory status (read clear)
        // MCCR1: ROMNAL/ROMFAL all ones, RAM_TYPE=1; 8N64 (bit 21) strap selected
        // as 64-bit ROM bank 0 (0). Bit 22 reserved.
        define(0xF0, reset: 0xFF82_0000, mask: 0xFF9F_FFFF)
        define(0xF4, reset: 0x0000_0002, mask: 0x0003_FFFF) // MCCR2: BUF_MODE=1
        define(0xF8, reset: 0, mask: .max)                  // MCCR3
        define(0xFC, reset: 0x0010_0000, mask: 0xFF3F_FFFF) // MCCR4: RCBUF=1
        writeOneClears = [0xC1, 0xC3, 0xC5, 0xC7]
    }

    /// PMCR1 PM (bit 7): firmware armed the bridge's power-management logic.
    /// Arming alone keeps the bridge in full-power mode (MPC106UM section 9.1).
    public var powerManagementEnabled: Bool { powerAndDriverConfiguration & 0x80 != 0 }

    /// MCCR1 MEMGO: RAM interface enabled by firmware.
    public var memoryInterfaceEnabled: Bool { file[0xF2] & 0x08 != 0 }

    /// Enabled RAM banks as half-open byte ranges (MPC106UM section 3.2.6.1).
    public var enabledMemoryBanks: [Range<UInt64>] {
        (0..<8).compactMap { bank in
            guard file[0xA0] & (1 << bank) != 0 else { return nil }
            let group = bank < 4 ? 0 : 4, lane = bank & 3
            let start = UInt64(file[0x88 + group + lane] & 3) << 28 | UInt64(file[0x80 + group + lane]) << 20
            let end = (UInt64(file[0x98 + group + lane] & 3) << 28 | UInt64(file[0x90 + group + lane]) << 20) | 0xFFFFF
            return end >= start ? start..<(end + 1) : nil
        }
    }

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
        if isAbsentTarget { return width == 4 ? 0xFFFF_FFFF : (1 << UInt32(width * 8)) - 1 } // master abort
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
        if (register..<(register + width)).allSatisfy({ $0 < 256 && implemented[$0] }) {
            var value: UInt32 = 0
            for index in register..<(register + width) { value = value << 8 | UInt32(file[index]) }
            if register <= 0xEC && register + width > 0xEC {
                for index in max(register, 0xEC)..<min(register + width, 0xF0) { file[index] = 0 }
            }
            return value
        }
        guard register + width <= header.count else { return 0 } // reserved registers read zero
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
        if isAbsentTarget { return } // master abort: write discarded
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
            guard candidate & 0x1100_0000 != 0 else {
                throw EmulationError.configuration("Reserved Grackle ODCR memory driver encoding")
            }
            // PM (PMCR1 bit 7) only arms the bridge's low-power logic; the bridge
            // leaves full-power mode when the processor requests doze/nap/sleep
            // (MPC106UM section 9.1). This interpreter never enters a processor
            // power-saving mode, so the arming bit is retained and reported via
            // powerManagementEnabled without a power-state transition.
            // Mode preferences, clock-output selection, MCP sharing and electrical
            // drive strengths are retained only; there is no pin/electrical model
            // or guest MCP delivery yet.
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
                // Bridge L2 controls are retained; no cache is modeled, so enabling
                // it is behaviorally equivalent to an always-missing, coherent L2.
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
            // Address map A and little-endian bridge mode change the processor's
            // view of memory and are not implemented; everything else (L2 mode,
            // wait states, parking, flash write enable) is retained.
            guard candidate & 0x0001_0020 == 0 else {
                throw EmulationError.configuration("Unsupported Grackle PICR1 mode \(hex(candidate)) (address map A or little endian)")
            }
            // Arbitration/wait-state controls are retained in the synchronous,
            // cacheless bus model. MCP/TEA enables are retained, but bus errors
            // still stop diagnostically; guest error delivery is not implemented.
            processorInterfaceConfiguration1 = candidate
            return
        }
        if (register..<(register + width)).allSatisfy({ $0 < 256 && implemented[$0] }) {
            for lane in 0..<width {
                let index = register + lane
                let byte = UInt8(truncatingIfNeeded: value >> ((width - 1 - lane) * 8))
                if writeOneClears.contains(index) {
                    file[index] &= ~byte
                } else {
                    file[index] = (file[index] & ~writable[index]) | (byte & writable[index])
                }
            }
            return
        }
        // Read-only identification and reserved registers ignore writes.
        return
    }

    private func validate(_ offset: UInt32, width: Int, write: Bool) throws {
        guard [1, 2, 4].contains(width), UInt64(offset) + UInt64(width) <= UInt64(Self.size),
              offset & UInt32(width - 1) == 0,
              (offset >= 0x0020_0000 || width == 4) else {
            throw EmulationError.bus(address: Self.base &+ offset, width: width, write: write)
        }
    }

    /// A type-0 cycle to a device with nothing attached (or another bus):
    /// the bridge master-aborts (MPC106UM 7.4.5.2); reads return all ones.
    private var isAbsentTarget: Bool {
        let target = configurationAddress & 0x00FF_FF00
        return configurationAddress & 0x8000_0000 != 0 && target != 0 && pciConfigurations[target] == nil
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
