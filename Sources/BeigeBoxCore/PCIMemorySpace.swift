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
