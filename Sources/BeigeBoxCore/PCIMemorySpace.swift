/// A PCI function that claims memory cycles through its BARs and command register.
public protocol PCIMemoryTarget: AnyObject {
    func decodes(_ address: UInt32) -> Bool
    func memoryRead(_ address: UInt32, width: Int) throws -> UInt32
    func memoryWrite(_ address: UInt32, width: Int, value: UInt32) throws
}

/// MPC106 address map B PCI memory space as seen from the processor:
/// 0x80000000–0xFCFFFFFF passes to PCI memory (MPC106UM Table 3-4).
/// Cycles nobody claims stop diagnostically (master abort is not modeled).
public final class PCIMemorySpace: MemoryMappedDevice {
    public static let base: UInt32 = 0x8000_0000
    public static let size: UInt32 = 0x7D00_0000
    private var targets: [any PCIMemoryTarget] = []

    public init() {}

    public func attach(_ target: any PCIMemoryTarget) { targets.append(target) }

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        let address = Self.base &+ offset
        guard let target = targets.first(where: { $0.decodes(address) }) else {
            throw EmulationError.bus(address: address, width: width, write: false)
        }
        return try target.memoryRead(address, width: width)
    }

    public func write(offset: UInt32, width: Int, value: UInt32) throws {
        let address = Self.base &+ offset
        guard let target = targets.first(where: { $0.decodes(address) }) else {
            throw EmulationError.bus(address: address, width: width, write: true)
        }
        try target.memoryWrite(address, width: width, value: value)
    }
}

/// A PCI function that claims I/O cycles through an I/O BAR.
public protocol PCIIOTarget: AnyObject {
    func decodesIO(_ port: UInt32) -> Bool
    func ioRead(_ port: UInt32, width: Int) throws -> UInt32
    func ioWrite(_ port: UInt32, width: Int, value: UInt32) throws
}

/// MPC106 address map B PCI I/O space: processor 0xFE000000–0xFEBFFFFF maps to
/// PCI I/O addresses 0x000000–0xBFFFFF (MPC106UM Table 3-4).
public final class PCIIOSpace: MemoryMappedDevice {
    public static let base: UInt32 = 0xFE00_0000
    public static let size: UInt32 = 0x00C0_0000
    private var targets: [any PCIIOTarget] = []
    public init() {}
    public func attach(_ target: any PCIIOTarget) { targets.append(target) }

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        guard let target = targets.first(where: { $0.decodesIO(offset) }) else {
            return width == 4 ? 0xFFFF_FFFF : (1 << UInt32(width * 8)) - 1 // master abort
        }
        return try target.ioRead(offset, width: width)
    }

    public func write(offset: UInt32, width: Int, value: UInt32) throws {
        guard let target = targets.first(where: { $0.decodesIO(offset) }) else { return }
        try target.ioWrite(offset, width: width, value: value)
    }
}
