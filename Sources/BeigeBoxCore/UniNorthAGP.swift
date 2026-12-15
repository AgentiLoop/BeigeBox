import Foundation

/// An Apple UniNorth AGP host bridge, added to the emulated Beige G3 (which never had
/// AGP) so Tiger's AppleMacRiscAGP driver can give an AGP card an IOAGPDevice nub.
///
/// Programming model from AppleMacRiscPCI-3.0.4 (apple-oss-distributions), the driver
/// Tiger runs for it:
/// - Configuration mechanism at I/O base + 0x800000 (address) and + 0xC00000 (data),
///   both little-endian. A type-0 address is (1 << device) | (function << 8) | offset;
///   devices below 11 are never addressed; bit 0 set selects a type-1 (other bus) cycle,
///   which no device answers here. The data offset supplies the low address bits
///   (driver: `offset & configDataOffsetMask`, mask 7 for a 'uni-north' bridge).
/// - The bridge itself is device 11 (kPCIBridgeSelfDevice): address select at 0x48
///   (coarse 256 MiB mask in bits 31:16, fine 16 MiB mask for 0xFn000000 in 15:0), an
///   AGP capability, and the GART registers GART_BASE 0x8C (table physical address |
///   aperture size in 4 MiB units), AGP_BASE 0x90 (aperture base index << 28),
///   GART_CTRL 0x94, INTERNAL_STATUS 0x98 (bit 0 = idle).
/// - GART entries (non-U3): little-endian (physical page | 1), one per 4 KiB of aperture.
public final class UniNorthAGP: PCIMemoryTarget {
    public static let ioBase: UInt32 = 0xF000_0000
    public static let configAddress: UInt32 = ioBase + 0x80_0000
    public static let configData: UInt32 = ioBase + 0xC0_0000
    public static let selfDevice = 11
    public static let agpCapability: UInt32 = 0x80
    /// The 256 MiB memory window this bridge forwards to its AGP bus (address select).
    public let memoryWindow: UInt32

    private var address: UInt32 = 0
    private var devices: [Int: any MemoryMappedDevice] = [:]
    private var command: UInt32 = 0x0006
    private var agpCommand: UInt32 = 0
    public private(set) var gartBase: UInt32 = 0
    public private(set) var agpBase: UInt32 = 0
    public private(set) var gartControl: UInt32 = 0
    /// Reads a big-endian word of guest physical memory (for GART entries).
    public var systemMemory: ((UInt32) throws -> UInt32)?
    public private(set) var configCycles = 0

    public init(memoryWindow: UInt32) { self.memoryWindow = memoryWindow & 0xF000_0000 }

    public func attach(device: Int, configuration: any MemoryMappedDevice) throws {
        guard device > Self.selfDevice, device < 32, devices[device] == nil else {
            throw EmulationError.configuration("UniNorth AGP: invalid device \(device)")
        }
        devices[device] = configuration
    }

    public func reset() {
        address = 0; command = 0x0006; agpCommand = 0
        gartBase = 0; agpBase = 0; gartControl = 0
    }

    // MARK: Bus

    public func decodes(_ address: UInt32) -> Bool {
        (address & ~3) == Self.configAddress || (address & ~7) == Self.configData
    }

    public func memoryRead(_ bus: UInt32, width: Int) throws -> UInt32 {
        if (bus & ~3) == Self.configAddress {
            return lanes(address, offset: Int(bus & 3), width: width)
        }
        configCycles += 1
        guard let (target, register) = selected(bus) else { return width == 4 ? 0xFFFF_FFFF : (1 << (8 * width)) - 1 }
        if target == Self.selfDevice { return lanes(selfWord(register & ~3), offset: register & 3, width: width) }
        return try devices[target]!.read(offset: UInt32(register), width: width)
    }

    public func memoryWrite(_ bus: UInt32, width: Int, value: UInt32) throws {
        if (bus & ~3) == Self.configAddress {
            address = merge(address, offset: Int(bus & 3), width: width, value: value)
            return
        }
        configCycles += 1
        guard let (target, register) = selected(bus) else { return }
        if target == Self.selfDevice {
            let base = register & ~3
            writeSelf(base, merge(selfWord(base), offset: register & 3, width: width, value: value))
            return
        }
        try devices[target]!.write(offset: UInt32(register), width: width, value: value)
    }

    /// The device and register a data-port access at `bus` reaches, or nil for nobody.
    private func selected(_ bus: UInt32) -> (Int, Int)? {
        guard address & 1 == 0 else { return nil }
        let select = address >> 11
        guard select != 0, select & (select - 1) == 0 else { return nil }
        let device = select.trailingZeroBitCount + 11
        guard (address >> 8 & 7) == 0 else { return nil } // function 0 only
        let register = Int(address & 0xF8) | Int(bus & 7)
        guard device == Self.selfDevice || devices[device] != nil else { return nil }
        return (device, register)
    }

    // MARK: Bridge configuration (device 11)

    private func selfWord(_ offset: Int) -> UInt32 {
        switch offset {
        case 0x00: return 0x0020_106B                  // Apple UniNorth AGP (vendor 106B, device 0020)
        case 0x04: return 0x0010 << 16 | command       // status: capability list
        case 0x08: return 0x0600_0000                  // host bridge
        case 0x34: return Self.agpCapability
        case 0x48: return (1 << (memoryWindow >> 28)) << 16
        case 0x80: return 0x0010_0002                  // AGP capability, revision 1.0, last
        case 0x84: return 0x1F00_0207                  // RQ 32, SBA, 4x/2x/1x
        case 0x88: return agpCommand
        case 0x8C: return gartBase
        case 0x90: return agpBase
        case 0x94: return gartControl
        case 0x98: return 1                            // INTERNAL_STATUS: idle
        default: return 0
        }
    }

    private func writeSelf(_ offset: Int, _ word: UInt32) {
        switch offset {
        case 0x04: command = word & 0x0147
        case 0x88: agpCommand = word & 0xFF00_0337
        case 0x8C: gartBase = word
        case 0x90: agpBase = word
        case 0x94: gartControl = word & ~1             // invalidate completes at once
        default: break
        }
    }

    // MARK: GART

    /// Aperture: (AGP_BASE >> 28) << 28, length GART_BASE[11:0] × 4 MiB.
    public var aperture: (base: UInt32, length: UInt32) {
        ((agpBase >> 28) << 28, (gartBase & 0xFFF) << 22)
    }

    /// Bus address inside the AGP aperture → guest physical address, through the GART.
    public func translate(_ bus: UInt32) throws -> UInt32 {
        let (base, length) = aperture
        guard gartControl & 0x100 != 0, bus >= base, bus - base < length, let read = systemMemory else {
            throw EmulationError.configuration(String(format: "UniNorth AGP: bus address 0x%08X outside the enabled aperture (AGP_BASE 0x%08X GART_BASE 0x%08X CTRL 0x%08X)",
                                                      bus, agpBase, gartBase, gartControl))
        }
        let entry = try read((gartBase & ~0xFFF) &+ ((bus - base) >> 12) * 4).byteSwapped
        guard entry & 1 != 0 else {
            throw EmulationError.configuration(String(format: "UniNorth AGP: invalid GART entry for bus address 0x%08X", bus))
        }
        return (entry & ~0xFFF) | (bus & 0xFFF)
    }

    // MARK: Helpers (little-endian registers, bytes in address order on the bus)

    private func lanes(_ word: UInt32, offset: Int, width: Int) -> UInt32 {
        var result: UInt32 = 0
        for lane in 0..<width { result = result << 8 | (word >> ((offset + lane) * 8) & 0xFF) }
        return result
    }

    private func merge(_ word: UInt32, offset: Int, width: Int, value: UInt32) -> UInt32 {
        var result = word
        for lane in 0..<width {
            let shift = (offset + lane) * 8
            result = (result & ~(0xFF << shift)) | (value >> ((width - 1 - lane) * 8) & 0xFF) << shift
        }
        return result
    }
}
