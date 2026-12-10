import Foundation

/// The Apple partition map of a disk or CD image: 512-byte entries from block 1, each
/// signed 'PM' (0x504D), the first entry's pmMapBlkCnt saying how many entries follow it
/// (Inside Macintosh: Devices, chapter 3, "The Driver Descriptor Record and Partition Maps").
///
/// A partition whose pmBootSize is not zero carries boot code: pmBootSize bytes starting
/// pmLgBootStart blocks into the partition, loaded at pmBootAddr and entered at
/// pmBootEntry. That is how an Apple_Rhapsody_Loader partition publishes its secondary
/// loader, and the figures are read from the medium, never assumed.
public struct ApplePartitionMap {
    public static let blockSize = 512

    public struct Entry {
        /// 1-based, as the entries are numbered on the medium.
        public let index: Int
        public let name: String        // pmPartName
        public let type: String        // pmParType, e.g. Apple_HFS, Apple_Rhapsody_Loader
        public let start: UInt32       // pmPyPartStart, blocks from the start of the medium
        public let blocks: UInt32      // pmPartBlkCnt
        public let status: UInt32      // pmPartStatus
        public let bootStart: UInt32   // pmLgBootStart, blocks from the partition's start
        public let bootSize: UInt32    // pmBootSize, bytes of boot code
        public let bootLoad: UInt32    // pmBootAddr, where the boot code is loaded
        public let bootEntry: UInt32   // pmBootEntry, where it is entered
        public let processor: String   // pmProcessor

        public var description: String {
            "p\(index) '\(name)' \(type) start=\(start) blocks=\(blocks) status=\(hex(status))"
                + (bootSize == 0 ? "" : " boot=\(bootSize) bytes at \(hex(bootLoad)), entry \(hex(bootEntry)), \(processor)")
        }
    }

    public let entries: [Entry]

    /// Read the map. Throws when block 1 is not a partition entry.
    public init(image: BlockImage) throws {
        let first = image.read(UInt64(Self.blockSize), Self.blockSize)
        guard first.count == Self.blockSize, Self.be16(first, 0) == 0x504D else {
            throw EmulationError.configuration("No Apple partition map at block 1 of \(image.url.lastPathComponent)")
        }
        let count = min(Int(Self.be32(first, 4)), 64)
        var entries: [Entry] = []
        for index in 1...max(1, count) {
            let block = index == 1 ? first : image.read(UInt64(index * Self.blockSize), Self.blockSize)
            guard block.count == Self.blockSize, Self.be16(block, 0) == 0x504D else { break }
            entries.append(Entry(index: index,
                                 name: Self.text(block, 16, 32),
                                 type: Self.text(block, 48, 32),
                                 start: Self.be32(block, 8),
                                 blocks: Self.be32(block, 12),
                                 status: Self.be32(block, 88),
                                 bootStart: Self.be32(block, 92),
                                 bootSize: Self.be32(block, 96),
                                 bootLoad: Self.be32(block, 100),
                                 bootEntry: Self.be32(block, 108),
                                 processor: Self.text(block, 120, 16)))
        }
        self.entries = entries
    }

    /// The first partition of `type`, if the medium has one.
    public func first(type: String) -> Entry? { entries.first { $0.type == type } }

    /// The partition's boot code, read from the medium: pmBootSize bytes from
    /// pmPyPartStart + pmLgBootStart. Empty when the partition has none.
    public func bootCode(_ entry: Entry, from image: BlockImage) -> [UInt8] {
        guard entry.bootSize > 0 else { return [] }
        let offset = (UInt64(entry.start) + UInt64(entry.bootStart)) * UInt64(Self.blockSize)
        return image.read(offset, Int(entry.bootSize))
    }

    private static func be16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1])
    }

    private static func be32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
    }

    private static func text(_ bytes: [UInt8], _ at: Int, _ length: Int) -> String {
        let field = bytes[at..<(at + length)].prefix { $0 != 0 }
        return String(asciiOf: field)
    }
}

extension String {
    /// A fixed-length field of the medium as text: the printable ASCII of it.
    public init(asciiOf bytes: some Sequence<UInt8>) {
        self = String(bytes.map { $0 >= 32 && $0 < 127 ? Character(UnicodeScalar($0)) : "." })
    }
}

/// A PowerPC Mach-O executable: its segments and the pc its thread state starts at
/// (NeXTSTEP/Rhapsody `loader.h`: mach_header 0xFEEDFACE, LC_SEGMENT 1, LC_UNIXTHREAD 5).
/// Rhapsody's secondary loader is one of these, so loading it either flat (as Open
/// Firmware's partition boot does) or segment by segment are both describable from the file.
public struct MachOImage {
    public struct Segment {
        public let name: String
        public let address: UInt32   // vmaddr
        public let size: UInt32      // vmsize
        public let offset: UInt32    // fileoff
        public let fileSize: UInt32  // filesize
    }
    public let segments: [Segment]
    /// The pc of the LC_UNIXTHREAD state, the Mach-O's own entry point.
    public let entry: UInt32?

    public init?(_ bytes: [UInt8]) {
        guard bytes.count >= 28, Self.be32(bytes, 0) == 0xFEED_FACE else { return nil }
        let commands = Int(Self.be32(bytes, 16))
        var offset = 28
        var segments: [Segment] = []
        var entry: UInt32?
        for _ in 0..<min(commands, 64) {
            guard offset + 8 <= bytes.count else { break }
            let command = Self.be32(bytes, offset), size = Int(Self.be32(bytes, offset + 4))
            guard size >= 8, offset + size <= bytes.count else { break }
            if command == 1, size >= 56 {
                segments.append(Segment(name: String(asciiOf: bytes[(offset + 8)..<(offset + 24)].prefix { $0 != 0 }),
                                        address: Self.be32(bytes, offset + 24),
                                        size: Self.be32(bytes, offset + 28),
                                        offset: Self.be32(bytes, offset + 32),
                                        fileSize: Self.be32(bytes, offset + 36)))
            } else if command == 5, size >= 20 {
                // flavor, count, then the state: PPC_THREAD_STATE starts with srr0 (the pc).
                entry = Self.be32(bytes, offset + 16)
            }
            offset += size
        }
        self.segments = segments
        self.entry = entry
    }

    private static func be32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
    }
}
