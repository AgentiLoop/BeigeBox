import Foundation
import Darwin
import IOKit

/// The data-sector view of an optical disc. Physical media never accepts writes.
public protocol OpticalMedia: AnyObject {
    var size: UInt64 { get }
    var isPresent: Bool { get }
    func readBytes(_ offset: UInt64, count: Int) throws -> [UInt8]
}

extension BlockImage: OpticalMedia {
    public var isPresent: Bool { true }
    public func readBytes(_ offset: UInt64, count: Int) throws -> [UInt8] { read(offset, count) }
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

    /// Empty drives have no media service and are not listed. CD whole-media
    /// nodes use 2352-byte raw sectors; select their cooked data-track children.
    public static func availableDiscs() throws -> [Disc] {
        var discs: [Disc] = []
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMedia"), &iterator) == KERN_SUCCESS else {
            throw EmulationError.configuration("Cannot enumerate macOS optical media")
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var properties: Unmanaged<CFMutableDictionary>?
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS,
                  IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let values = properties?.takeRetainedValue() as? [String: Any],
                  let name = values["BSD Name"] as? String,
                  (values["Preferred Block Size"] as? NSNumber)?.intValue == 2048,
                  let bytes = (values["Size"] as? NSNumber)?.uint64Value,
                  bytes > 0, bytes % 2048 == 0, bytes <= UInt64(Int64.max) else { continue }
            let dvd = IOObjectConformsTo(service, "IODVDMedia") != 0 && values["Whole"] as? Bool == true
            var cdTrack = false
            var parent: io_registry_entry_t = 0
            if IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS {
                defer { IOObjectRelease(parent) }
                if IOObjectConformsTo(parent, "IOCDPartitionScheme") != 0 {
                    var media: io_registry_entry_t = 0
                    if IORegistryEntryGetParentEntry(parent, kIOServicePlane, &media) == KERN_SUCCESS {
                        cdTrack = IOObjectConformsTo(media, "IOCDMedia") != 0
                        IOObjectRelease(media)
                    }
                }
            }
            if dvd || cdTrack { discs.append(Disc(path: "/dev/" + name, size: bytes, registryID: id)) }
        }
        return discs.sorted { $0.path < $1.path }
    }

    public init(path: String) throws {
        let normalized = path.hasPrefix("/dev/rdisk") ? "/dev/" + path.dropFirst(6) : path
        guard let disc = try Self.availableDiscs().first(where: { $0.path == normalized }) else {
            throw EmulationError.configuration("\(path) is not an inserted 2048-byte data CD/DVD. Use a path from --list-optical (CDs use a data-track slice); ordinary disks and image files are not accepted.")
        }
        let rawPath = "/dev/r" + disc.path.dropFirst(5)
        let fd = open(String(rawPath), O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            throw EmulationError.configuration("Cannot open \(rawPath) read-only: \(String(cString: strerror(errno))). Unmount the disc's host volumes (do not eject it) and check device read permissions.")
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFCHR else {
            close(fd)
            throw EmulationError.configuration("\(rawPath) is not a raw optical device")
        }
        // Do not attach a different disc if the selected service disappeared while opening.
        guard Self.present(disc.registryID) else {
            close(fd)
            throw OpticalMediaError.notReady
        }
        self.path = disc.path
        size = disc.size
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

    public func readBytes(_ offset: UInt64, count: Int) throws -> [UInt8] {
        guard isPresent else { throw OpticalMediaError.notReady }
        return try Self.readData(descriptor: descriptor, size: size, offset: offset, count: count)
    }

    /// Raw devices require sector-aligned I/O even when the guest selects 512-byte blocks.
    /// Never turn a short read or a host error into successful, zero-filled guest data.
    static func readData(descriptor: Int32, size: UInt64, offset: UInt64, count: Int) throws -> [UInt8] {
        guard count >= 0, count <= 32 * 1024 * 1024, offset <= size,
              UInt64(count) <= size - offset, size <= UInt64(Int64.max) else {
            throw OpticalMediaError.readFailure
        }
        if count == 0 { return [] }
        let start = offset / 2048 * 2048
        let skip = Int(offset - start)
        let length = (skip + count + 2047) / 2048 * 2048
        guard UInt64(length) <= size - start else { throw OpticalMediaError.readFailure }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 4096)
        defer { buffer.deallocate() }
        var done = 0
        while done < length {
            let n = pread(descriptor, buffer + done, length - done, off_t(start) + off_t(done))
            if n < 0 && errno == EINTR { continue }
            guard n > 0, n % 2048 == 0 else { throw OpticalMediaError.readFailure }
            done += n
        }
        return Array(UnsafeBufferPointer(start: (buffer + skip).assumingMemoryBound(to: UInt8.self), count: count))
    }
}
