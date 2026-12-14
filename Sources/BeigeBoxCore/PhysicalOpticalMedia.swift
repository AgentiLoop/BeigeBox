import Foundation
import Darwin
import IOKit

/// The data-sector view of a CD/DVD. Physical discs never accept writes.
public protocol OpticalMedia: AnyObject {
    var size: UInt64 { get }
    var isPresent: Bool { get }
    func readBytes(_ offset: UInt64, count: Int) throws -> [UInt8]
}

extension BlockImage: OpticalMedia {
    public var isPresent: Bool { true }
    public func readBytes(_ offset: UInt64, count: Int) throws -> [UInt8] { try readExact(offset, count: count) }
}

public enum OpticalMediaError: Error {
    case notReady, readFailure
}

/// macOS IOCDMedia/IODVDMedia data discs, including media in USB SuperDrives.
/// Only the cooked 2048-byte data view is exposed, not audio or MMC passthrough.
public final class PhysicalOpticalMedia: OpticalMedia {
    public struct Disc: Equatable {
        public let path: String
        public let size: UInt64
        let registryID: UInt64
    }

    public let size: UInt64
    public let path: String
    private let registryID: UInt64
    private let descriptor: Int32

    /// Empty drives have no media service. Read whole CD/DVD discs like MacXT,
    /// converting raw Mode 1 CD sectors to their 2048-byte data payloads.
    public static func availableDiscs() throws -> [Disc] {
        var discs: [Disc] = []
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMedia"), &iterator) == KERN_SUCCESS else {
            throw EmulationError.configuration("Cannot enumerate macOS CD/DVD discs")
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard IOObjectConformsTo(service, "IOCDMedia") != 0 ||
                  IOObjectConformsTo(service, "IODVDMedia") != 0 ||
                  IOObjectConformsTo(service, "IOBDMedia") != 0 else { continue }
            var properties: Unmanaged<CFMutableDictionary>?
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS,
                  IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let values = properties?.takeRetainedValue() as? [String: Any],
                  values["Whole"] as? Bool == true,
                  let name = values["BSD Name"] as? String,
                  let block = (values["Preferred Block Size"] as? NSNumber)?.uint64Value,
                  block == 2048 || block == 2352,
                  let bytes = (values["Size"] as? NSNumber)?.uint64Value,
                  bytes > 0, bytes % block == 0, bytes <= UInt64(Int64.max) else { continue }
            discs.append(Disc(path: "/dev/" + name, size: bytes / block * 2048, registryID: id))
        }
        return discs.sorted { $0.path < $1.path }
    }

    private let deviceBlock: Int

    public init(path: String) throws {
        let normalized = path.hasPrefix("/dev/rdisk") ? "/dev/" + path.dropFirst(6) : path
        guard let disc = try Self.availableDiscs().first(where: { $0.path == normalized }) else {
            throw EmulationError.configuration("\(path) is not an inserted whole CD/DVD. Use a path from --list-optical; hard disks and image files are not accepted.")
        }
        let rawPath = "/dev/r" + disc.path.dropFirst(5)
        let fd = open(String(rawPath), O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            throw EmulationError.configuration("Cannot open \(rawPath) read-only: \(String(cString: strerror(errno))). Check device read permissions.")
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFCHR else {
            close(fd)
            throw EmulationError.configuration("\(rawPath) is not a raw CD/DVD device")
        }
        var blockSize: UInt32 = 0, blockCount: UInt64 = 0
        // DKIOCGETBLOCKSIZE and DKIOCGETBLOCKCOUNT, as in MacXT's Media.
        guard ioctl(fd, 0x4004_6418, &blockSize) == 0,
              ioctl(fd, 0x4008_6419, &blockCount) == 0,
              blockSize == 2048 || blockSize == 2352,
              blockCount > 0, blockCount <= UInt64(Int64.max) / UInt64(blockSize) else {
            close(fd)
            throw EmulationError.configuration("Cannot obtain supported CD/DVD sector geometry for \(rawPath)")
        }
        guard Self.present(disc.registryID) else {
            close(fd)
            throw OpticalMediaError.notReady
        }
        self.path = disc.path
        size = blockCount * 2048
        deviceBlock = Int(blockSize)
        registryID = disc.registryID
        descriptor = fd
    }

    deinit { close(descriptor) }

    private static func present(_ id: UInt64) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        guard service != 0 else { return false }
        IOObjectRelease(service)
        return true
    }

    public var isPresent: Bool { Self.present(registryID) }

    private var readCache = ReadCache()

    public func readBytes(_ offset: UInt64, count: Int) throws -> [UInt8] {
        try readCache.read(size: size, offset: offset, count: count, present: isPresent) { offset, count in
            try Self.readData(descriptor: descriptor, size: size, offset: offset, count: count, deviceBlock: deviceBlock)
        }
    }

    /// Emulation-thread-only, bounded FIFO of successful sector reads. No speculative I/O:
    /// cache misses read only the sectors the guest actually requested.
    struct ReadCache {
        private var entries: [(offset: UInt64, bytes: [UInt8])] = []
        private var byteCount = 0
        private let capacity = 4 * 1024 * 1024

        mutating func read(size: UInt64, offset: UInt64, count: Int, present: Bool,
                           backing: (UInt64, Int) throws -> [UInt8]) throws -> [UInt8] {
            guard present else {
                entries.removeAll(); byteCount = 0
                throw OpticalMediaError.notReady
            }
            guard count >= 0, count <= 32 * 1024 * 1024, offset <= size,
                  UInt64(count) <= size - offset else { throw OpticalMediaError.readFailure }
            if count == 0 { return [] }
            let start = offset / 2048 * 2048
            let skip = Int(offset - start)
            let length = (skip + count + 2047) / 2048 * 2048
            guard UInt64(length) <= size - start else { throw OpticalMediaError.readFailure }
            for entry in entries.reversed() where offset >= entry.offset {
                let relative = offset - entry.offset
                if relative <= UInt64(entry.bytes.count), UInt64(count) <= UInt64(entry.bytes.count) - relative {
                    return Array(entry.bytes[Int(relative)..<(Int(relative) + count)])
                }
            }
            // Oversized requests keep the original read limit and do not evict useful data.
            if length > capacity {
                return try backing(offset, count)
            }
            let bytes = try backing(start, length)
            guard bytes.count == length else { throw OpticalMediaError.readFailure }
            while entries.count >= 32 || byteCount + length > capacity {
                byteCount -= entries.removeFirst().bytes.count
            }
            entries.append((start, bytes)); byteCount += length
            return Array(bytes[skip..<(skip + count)])
        }
    }

    /// Align host reads and strip Mode 1 headers/trailers, including for 512-byte guest reads.
    /// Never turn a short read or a host error into successful, zero-filled guest data.
    static func readData(descriptor: Int32, size: UInt64, offset: UInt64, count: Int, deviceBlock: Int = 2048) throws -> [UInt8] {
        guard deviceBlock == 2048 || deviceBlock == 2352,
              count >= 0, count <= 32 * 1024 * 1024, offset <= size,
              UInt64(count) <= size - offset,
              size / 2048 <= UInt64(Int64.max) / UInt64(deviceBlock) else {
            throw OpticalMediaError.readFailure
        }
        if count == 0 { return [] }
        let first = offset / 2048
        let skip = Int(offset % 2048)
        let sectors = (skip + count + 2047) / 2048
        guard UInt64(sectors) <= size / 2048 - first else { throw OpticalMediaError.readFailure }
        let start = first * UInt64(deviceBlock)
        let length = sectors * deviceBlock
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 4096)
        defer { buffer.deallocate() }
        var done = 0
        while done < length {
            let n = pread(descriptor, buffer + done, length - done, off_t(start) + off_t(done))
            if n < 0 && errno == EINTR { continue }
            guard n > 0, n % deviceBlock == 0 else { throw OpticalMediaError.readFailure }
            done += n
        }
        let bytes = UnsafeBufferPointer(start: buffer.assumingMemoryBound(to: UInt8.self), count: length)
        if deviceBlock == 2048 { return Array(bytes[skip..<(skip + count)]) }
        var data: [UInt8] = []
        data.reserveCapacity(sectors * 2048)
        for sector in stride(from: 0, to: length, by: 2352) {
            guard bytes[sector] == 0, bytes[sector + 11] == 0, bytes[sector + 15] == 1,
                  bytes[(sector + 1)..<(sector + 11)].allSatisfy({ $0 == 0xFF }) else {
                throw OpticalMediaError.readFailure
            }
            data.append(contentsOf: bytes[(sector + 16)..<(sector + 2064)])
        }
        return Array(data[skip..<(skip + count)])
    }
}
