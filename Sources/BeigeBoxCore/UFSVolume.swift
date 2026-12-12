import Foundation

/// Read-only lookup in a 4.4BSD fast file system (UFS1, big-endian), as Rhapsody
/// writes it. Written from the published on-disk format: a superblock 8192 bytes into
/// the partition (magic 0x011954 at offset 0x55C), fixed 128-byte inodes in each
/// cylinder group, and directory blocks of (inode, record length, type, name length,
/// name) entries.
///
/// Why the firmware needs it: Open Firmware on a real beige G3 publishes the display's
/// native driver in the device tree, and Rhapsody's loader has no table that would let
/// it attach one. This reads that driver out of the boot medium's own file system so
/// the firmware can publish it (OpenFirmwareClient.displayDriver).
public struct UFSVolume {
    private let image: BlockImage
    private let base: UInt64
    private let blockSize: Int
    private let fragmentSize: Int
    private let inodeBlock: Int
    private let inodesPerGroup: Int
    private let fragmentsPerGroup: Int
    private let groupOffset: Int
    private let groupMask: Int

    private static let superBlockOffset: UInt64 = 8192
    private static let magic: UInt32 = 0x0001_1954

    /// `partitionStart` is a byte offset. The superblock is normally 8192 bytes into the
    /// partition; media written with a different lead-in are found by a bounded search.
    public init?(image: BlockImage, partitionStart: UInt64, searchLimit: UInt64 = 1 << 21) {
        var candidate = partitionStart
        var superBlock = image.read(candidate + Self.superBlockOffset, 2048)
        while Self.be32(superBlock, 0x55C) != Self.magic {
            candidate += 512
            guard candidate - partitionStart <= searchLimit,
                  candidate + Self.superBlockOffset + 2048 <= image.size else { return nil }
            superBlock = image.read(candidate + Self.superBlockOffset, 2048)
        }
        self.image = image
        base = candidate
        inodeBlock = Int(Int32(bitPattern: Self.be32(superBlock, 16)))
        blockSize = Int(Int32(bitPattern: Self.be32(superBlock, 48)))
        fragmentSize = Int(Int32(bitPattern: Self.be32(superBlock, 52)))
        inodesPerGroup = Int(Int32(bitPattern: Self.be32(superBlock, 184)))
        fragmentsPerGroup = Int(Int32(bitPattern: Self.be32(superBlock, 188)))
        groupOffset = Int(Int32(bitPattern: Self.be32(superBlock, 24)))
        groupMask = Int(Int32(bitPattern: Self.be32(superBlock, 28)))
        guard blockSize >= 512, blockSize <= 1 << 20, fragmentSize > 0, fragmentSize <= blockSize,
              inodesPerGroup > 0, fragmentsPerGroup > 0, inodeBlock >= 0 else { return nil }
    }

    /// The bytes of a file, by absolute path, or nil when the path is not a readable file.
    public func file(at path: String) -> [UInt8]? {
        guard let inode = lookup(path), let node = inode.node, node.isFile else { return nil }
        return contents(of: node)
    }

    /// The names in a directory, by absolute path.
    public func names(in path: String) -> [String] {
        guard let inode = lookup(path), let node = inode.node, node.isDirectory else { return [] }
        return entries(of: node).map(\.name).filter { $0 != "." && $0 != ".." }
    }

    private struct Inode {
        let mode: UInt16
        let size: UInt64
        let direct: [UInt32]
        let indirect: [UInt32]
        var isFile: Bool { mode & 0xF000 == 0x8000 }
        var isDirectory: Bool { mode & 0xF000 == 0x4000 }
    }

    private func read(_ offset: UInt64, _ count: Int) -> [UInt8] {
        image.read(base + offset, count)
    }

    private func inode(_ number: Int) -> Inode? {
        guard number >= 2 else { return nil }
        let group = number / inodesPerGroup
        let start = fragmentsPerGroup * group + groupOffset * (group & ~groupMask) + inodeBlock
        let offset = UInt64(start) * UInt64(fragmentSize) + UInt64(number % inodesPerGroup) * 128
        let bytes = read(offset, 128)
        guard bytes.count == 128 else { return nil }
        let size = UInt64(Self.be32(bytes, 8)) << 32 | UInt64(Self.be32(bytes, 12))
        guard size <= 1 << 30 else { return nil }
        return Inode(mode: UInt16(truncatingIfNeeded: Self.be32(bytes, 0) >> 16),
                     size: size,
                     direct: (0..<12).map { Self.be32(bytes, 40 + $0 * 4) },
                     indirect: (0..<2).map { Self.be32(bytes, 88 + $0 * 4) })
    }

    /// Direct blocks, then the single and double indirect chains, in file order.
    private func blocks(of node: Inode) -> [UInt32] {
        var list = node.direct
        let needed = (Int(node.size) + blockSize - 1) / max(1, blockSize)
        func pointers(_ block: UInt32) -> [UInt32] {
            guard block != 0 else { return [] }
            let bytes = read(UInt64(block) * UInt64(fragmentSize), blockSize)
            return (0..<(blockSize / 4)).map { Self.be32(bytes, $0 * 4) }
        }
        if list.count < needed, node.indirect[0] != 0 {
            list += pointers(node.indirect[0])
        }
        if list.count < needed, node.indirect[1] != 0 {
            for block in pointers(node.indirect[1]) where list.count < needed && block != 0 {
                list += pointers(block)
            }
        }
        return Array(list.prefix(max(needed, 0)))
    }

    private func contents(of node: Inode) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(node.size))
        for block in blocks(of: node) {
            let want = min(blockSize, Int(node.size) - bytes.count)
            guard want > 0 else { break }
            bytes += block == 0 ? [UInt8](repeating: 0, count: want)
                                : read(UInt64(block) * UInt64(fragmentSize), want)
        }
        return bytes
    }

    private func entries(of node: Inode) -> [(name: String, inode: Int)] {
        let data = contents(of: node)
        var result: [(String, Int)] = []
        var offset = 0
        while offset + 8 <= data.count {
            let number = Int(Self.be32(data, offset))
            let length = Int(Self.be32(data, offset + 4) >> 16)
            let nameLength = Int(data[offset + 7])
            guard length >= 12, offset + length <= data.count, offset + 8 + nameLength <= data.count else { break }
            if number != 0, let name = String(bytes: data[(offset + 8)..<(offset + 8 + nameLength)], encoding: .utf8) {
                result.append((name, number))
            }
            offset += length
        }
        return result
    }

    private func lookup(_ path: String) -> (number: Int, node: Inode?)? {
        var number = 2
        var node = inode(number)
        for component in path.split(separator: "/") {
            guard let current = node, current.isDirectory,
                  let match = entries(of: current).first(where: { $0.name == component }) else { return nil }
            number = match.inode
            node = inode(number)
        }
        return (number, node)
    }

    private static func be32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
    }
}
