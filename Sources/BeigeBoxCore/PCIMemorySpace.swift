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
    /// The function that claimed the last cycle, tried first: a guest moving a sector or
    /// drawing goes back to the same card for thousands of cycles in a row.
    private var recent = 0

    public init() {}

    /// The video card among the targets, for `writePictureWord`.
    private var picture: Unmanaged<ATIRage>?
    private var pictureIndex = -1

    public func attach(_ target: any PCIMemoryTarget) {
        targets.append(target)
        if let card = target as? ATIRage {
            picture = Unmanaged.passUnretained(card)
            pictureIndex = targets.count - 1
        }
    }

    /// The short way for the commonest cycle there is while the guest draws: an aligned
    /// 32-bit write into the video card's picture, when the card claimed the cycle before
    /// this one too (so `target(for:)` would ask it first and get the same answer). It
    /// goes straight to the card, with no search and no reference counted. False, with
    /// nothing done, for any other cycle: `write` then takes it the long way.
    @inline(__always)
    func writePictureWord(_ address: UInt32, _ value: UInt32) -> Bool {
        guard recent == pictureIndex, let picture else { return false }
        return picture._withUnsafeGuaranteedRef { $0.writePictureWord(address, value) }
    }

    /// The function that claims `address`, or nil if none does.
    @inline(__always)
    private func target(for address: UInt32) -> (any PCIMemoryTarget)? {
        if recent < targets.count, targets[recent].decodes(address) { return targets[recent] }
        for index in targets.indices where targets[index].decodes(address) {
            recent = index
            return targets[index]
        }
        return nil
    }

    /// The video card claimed the last cycle, so it is asked first about the next one.
    var pictureClaimedLast: Bool { recent == pictureIndex }

    /// Whether a cycle at processor address `address` would go to `function`.
    func claims(_ address: UInt32, for function: AnyObject) -> Bool {
        guard address >= Self.base, address - Self.base < Self.size, let target = target(for: address) else { return false }
        return target === function
    }

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        let address = Self.base &+ offset
        guard let target = target(for: address) else {
            throw EmulationError.bus(address: address, width: width, write: false)
        }
        return try target.memoryRead(address, width: width)
    }

    public func write(offset: UInt32, width: Int, value: UInt32) throws {
        let address = Self.base &+ offset
        guard let target = target(for: address) else {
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
