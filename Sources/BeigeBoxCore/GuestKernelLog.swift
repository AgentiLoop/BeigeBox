/// Read-only observer of the 32-bit big-endian XNU msgbuf ring.
/// Layout: xnu-792.6.70/bsd/sys/msgbuf.h. The address is physical, supplied by the caller.
public struct GuestKernelLog {
    private var cursor: Int?
    private var pending: [UInt8] = []
    public init() {}

    public mutating func reset() { cursor = nil; pending.removeAll(keepingCapacity: true) }

    /// Call on the emulation thread between execution slices. Never consumes the guest's read pointer.
    /// A complete ring overwritten between polls cannot be distinguished from no new output.
    public mutating func poll(bus: MemoryBus, address: UInt32) -> [String] {
        let size = 4096 - 12
        guard UInt64(address) + 4096 <= UInt64(bus.ramSize),
              (try? bus.read(address)) == 0x063061,
              let index = try? bus.read(address + 4), index < UInt32(size) else {
            reset()
            return []
        }
        let end = Int(index)
        var start = cursor ?? end
        // First observation starts at the oldest retained byte; zero padding is skipped.
        let count = cursor == nil ? size : (end - start + size) % size
        var lines: [String] = []
        for _ in 0..<count {
            let byte = bus.ramPointer[Int(address) + 12 + start]
            start = (start + 1) % size
            if byte == 0 || byte == 13 { continue }
            if byte == 10 {
                lines.append(String(decoding: pending, as: UTF8.self))
                pending.removeAll(keepingCapacity: true)
            } else {
                pending.append(byte)
                if pending.count == size {
                    lines.append(String(decoding: pending, as: UTF8.self) + " [partial]")
                    pending.removeAll(keepingCapacity: true)
                }
            }
        }
        cursor = end
        return lines
    }
}
