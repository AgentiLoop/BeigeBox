/// Original bounded allocator for direct-boot real RAM. Firmware and loaded-image
/// reservations cannot be released by client calls. No MMU mappings are created.
final class FirmwareMemory {
    private let limit: UInt64
    private var reserved: [Range<UInt64>] = []
    private var claimed: [Range<UInt64>] = []

    init(limit: UInt32) { self.limit = UInt64(limit) }

    /// Called while loading the image, before client allocation begins.
    func reserve(address: UInt32, size: UInt32) {
        guard size > 0 else { return }
        reserved.append(UInt64(address)..<(UInt64(address) + UInt64(size)))
    }

    /// Zero-sized claims are rejected as a subset policy. At most 1024 live ranges.
    func claim(address: UInt32, size: UInt32, alignment: UInt32) -> UInt32? {
        guard size > 0, claimed.count < 1024 else { return nil }
        let size = UInt64(size)
        let occupied = (reserved + claimed).sorted { $0.lowerBound < $1.lowerBound }
        let start: UInt64
        if alignment == 0 {
            start = UInt64(address)
        } else {
            var boundary: UInt64 = 1
            while boundary < UInt64(alignment) { boundary <<= 1 }
            // Highest fitting aligned gap, preserving low RAM for fixed requests.
            var ceiling = limit
            var candidate: UInt64?
            for range in occupied.reversed() {
                if ceiling >= size {
                    let base = (ceiling - size) & ~(boundary - 1)
                    if base >= range.upperBound { candidate = base; break }
                }
                ceiling = min(ceiling, range.lowerBound)
            }
            if candidate == nil, ceiling >= size {
                candidate = (ceiling - size) & ~(boundary - 1)
            }
            guard let candidate else { return nil }
            start = candidate
        }
        let range = start..<(start + size)
        guard range.upperBound <= limit, !occupied.contains(where: { $0.overlaps(range) }) else { return nil }
        claimed.append(range)
        return UInt32(start)
    }

    /// Release a subrange of one live claim, splitting it if necessary. Invalid,
    /// reserved, zero-sized, or cross-claim requests leave all ownership unchanged.
    @discardableResult
    func release(address: UInt32, size: UInt32) -> Bool {
        guard size > 0 else { return false }
        let start = UInt64(address), end = UInt64(address) + UInt64(size)
        guard let index = claimed.firstIndex(where: { $0.lowerBound <= start && end <= $0.upperBound }) else {
            return false
        }
        let old = claimed[index]
        var pieces: [Range<UInt64>] = []
        if old.lowerBound < start { pieces.append(old.lowerBound..<start) }
        if end < old.upperBound { pieces.append(end..<old.upperBound) }
        guard claimed.count - 1 + pieces.count <= 1024 else { return false }
        claimed.remove(at: index)
        claimed.append(contentsOf: pieces)
        return true
    }
}