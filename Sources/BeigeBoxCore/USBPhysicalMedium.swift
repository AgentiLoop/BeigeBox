import Foundation
import Darwin
import DiskArbitration

/// A physical USB stick of this Mac as the guest's USB storage, read and write.
///
/// Safety, in order: only a whole, external, writable USB disk with 512-byte blocks that does
/// not hold the startup volume is accepted; every volume on it is unmounted through Disk
/// Arbitration (a volume in use makes the attach fail, nothing is forced); the disk is claimed
/// and every mount of it is refused while the guest owns it; the raw device is opened with an
/// exclusive lock, directly when this user may, otherwise through macOS's authopen, which asks
/// for an administrator. A stick that is pulled out is reported to the guest as gone and is
/// never written again through this object.
public final class USBPhysicalMedium: USBStorageMedium {
    public struct Stick: Equatable {
        public let path: String          // /dev/diskN
        public let size: UInt64
        public let name: String
    }

    public let path: String
    public let size: UInt64
    public let readOnly: Bool
    private let descriptor: Int32
    private let session: DASession
    private let queue = DispatchQueue(label: "BeigeBox USB storage arbitration")
    private let disk: DADisk
    private let lock = NSLock()
    private var gone = false

    public var isPresent: Bool { lock.lock(); defer { lock.unlock() }; return !gone }

    // MARK: Choosing a stick

    /// Whether a Disk Arbitration description is a disk BeigeBox may take: whole, external,
    /// on USB, writable, 512-byte blocks. `diskImages` admits attached disk images (tests only).
    static func acceptable(_ description: [String: Any], diskImages: Bool = false) -> Bool {
        let transport = description[kDADiskDescriptionDeviceProtocolKey as String] as? String
        // An attached disk image reports "Virtual Interface" and no internal/external key.
        let image = diskImages && transport == "Virtual Interface"
        guard description[kDADiskDescriptionMediaWholeKey as String] as? Bool == true,
              image || description[kDADiskDescriptionDeviceInternalKey as String] as? Bool == false,
              description[kDADiskDescriptionMediaWritableKey as String] as? Bool == true,
              (description[kDADiskDescriptionMediaBlockSizeKey as String] as? NSNumber)?.intValue == 512,
              let size = (description[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.uint64Value,
              size >= 512, size % 512 == 0, size / 512 <= UInt64(UInt32.max) + 1 else { return false }
        return transport == "USB" || image
    }

    /// The BSD names of the whole disks that hold this Mac's startup volume.
    static func startupDisks() -> Set<String> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["info", "-plist", "/"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return [] }
        var names: Set<String> = []
        if let whole = info["ParentWholeDisk"] as? String { names.insert(whole) }
        for store in info["APFSPhysicalStores"] as? [[String: Any]] ?? [] {
            if let name = store["APFSPhysicalStore"] as? String { names.insert(wholeName(name)) }
        }
        return names
    }

    /// "disk4s2" → "disk4".
    static func wholeName(_ name: String) -> String {
        guard let s = name.dropFirst(4).firstIndex(of: "s") else { return name }
        return String(name[..<s])
    }

    /// The USB sticks that could be given to the guest now.
    public static func availableSticks() -> [Stick] {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return [] }
        let startup = startupDisks()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return names.filter { $0.hasPrefix("disk") && !$0.dropFirst(4).contains("s") }
            .compactMap { name -> Stick? in
                guard !startup.contains(name),
                      let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, name),
                      let description = DADiskCopyDescription(disk) as? [String: Any],
                      acceptable(description),
                      let size = (description[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.uint64Value else { return nil }
                let label = [description[kDADiskDescriptionDeviceVendorKey as String] as? String,
                             description[kDADiskDescriptionDeviceModelKey as String] as? String]
                    .compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
                return Stick(path: "/dev/" + name, size: size, name: label.isEmpty ? name : label)
            }
            .sorted { $0.path.count != $1.path.count ? $0.path.count < $1.path.count : $0.path < $1.path }
    }

    // MARK: Taking it

    public convenience init(path: String) throws {
        try self.init(path: path, diskImages: false)
    }

    init(path: String, diskImages: Bool) throws {
        var name = path.hasPrefix("/dev/") ? String(path.dropFirst(5)) : path
        if name.hasPrefix("rdisk") { name.removeFirst() }
        guard name.hasPrefix("disk"), name.count > 4, name.dropFirst(4).allSatisfy(\.isNumber) else {
            throw EmulationError.configuration("\(path) is not a whole disk; give /dev/diskN of a USB stick")
        }
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, name),
              let description = DADiskCopyDescription(disk) as? [String: Any] else {
            throw EmulationError.configuration("\(path) is not a disk of this Mac")
        }
        guard Self.acceptable(description, diskImages: diskImages) else {
            throw EmulationError.configuration("\(path) is not a whole, writable, external USB disk with 512-byte blocks")
        }
        guard !Self.startupDisks().contains(name) else {
            throw EmulationError.configuration("\(path) holds this Mac's startup volume")
        }
        self.session = session
        self.disk = disk
        self.path = "/dev/" + name
        DASessionSetDispatchQueue(session, queue)

        // Unmount everything on it; a busy volume stops the attach.
        try Self.wait("unmount", on: queue) { context in
            DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionWhole), { _, dissenter, context in
                USBPhysicalMedium.finish(context, dissenter)
            }, context)
        }
        // Claim it, refusing to give it up, and refuse every mount of it from now on.
        try Self.wait("claim", on: queue) { context in
            DADiskClaim(disk, DADiskClaimOptions(kDADiskClaimOptionDefault), { _, _ in
                Unmanaged.passRetained(DADissenterCreate(kCFAllocatorDefault, DAReturn(truncatingIfNeeded: kDAReturnExclusiveAccess),
                                                         "In use by BeigeBox" as CFString))
            }, nil, { _, dissenter, context in
                USBPhysicalMedium.finish(context, dissenter)
            }, context)
        }

        let raw = "/dev/r" + name
        let flags = O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC
        var fd = open(raw, flags)
        if fd < 0 && (errno == EACCES || errno == EPERM) { fd = try Self.authorizedOpen(raw, flags: O_RDWR | O_EXLOCK) }
        guard fd >= 0 else {
            let reason = String(cString: strerror(errno))
            DADiskUnclaim(disk)
            throw EmulationError.configuration("Cannot open \(raw) for exclusive read/write: \(reason)")
        }
        var info = stat(), blockSize: UInt32 = 0, blockCount: UInt64 = 0, writable: UInt32 = 0
        // DKIOCGETBLOCKSIZE, DKIOCGETBLOCKCOUNT, DKIOCISWRITABLE (sys/disk.h).
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFCHR,
              ioctl(fd, 0x4004_6418, &blockSize) == 0, blockSize == 512,
              ioctl(fd, 0x4008_6419, &blockCount) == 0, blockCount > 0, blockCount <= UInt64(UInt32.max) + 1 else {
            close(fd); DADiskUnclaim(disk)
            throw EmulationError.configuration("\(raw) does not have 512-byte blocks this emulator can address")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        readOnly = ioctl(fd, 0x4004_641D, &writable) == 0 && writable == 0
        size = blockCount * 512
        descriptor = fd

        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskMountApprovalCallback(session, nil, Self.refuseMount, context)
        DARegisterDiskDisappearedCallback(session, nil, Self.disappeared, context)
    }

    /// Give the stick back: callbacks off, claim released, device closed. macOS may then
    /// mount its volumes again.
    deinit {
        let context = Unmanaged.passUnretained(self).toOpaque()
        queue.sync {
            DAUnregisterCallback(session, unsafeBitCast(Self.refuseMount, to: UnsafeMutableRawPointer.self), context)
            DAUnregisterCallback(session, unsafeBitCast(Self.disappeared, to: UnsafeMutableRawPointer.self), context)
        }
        DADiskUnclaim(disk)
        DASessionSetDispatchQueue(session, nil)
        _ = fsync(descriptor)
        close(descriptor)
    }

    private static func same(_ candidate: DADisk, as ours: DADisk) -> Bool {
        guard let whole = DADiskCopyWholeDisk(candidate), let a = DADiskGetBSDName(whole), let b = DADiskGetBSDName(ours) else { return false }
        return strcmp(a, b) == 0
    }

    private static let refuseMount: DADiskMountApprovalCallback = { candidate, context in
        guard let context else { return nil }
        let medium = Unmanaged<USBPhysicalMedium>.fromOpaque(context).takeUnretainedValue()
        guard same(candidate, as: medium.disk) else { return nil }
        return Unmanaged.passRetained(DADissenterCreate(kCFAllocatorDefault, DAReturn(truncatingIfNeeded: kDAReturnExclusiveAccess),
                                                        "In use by BeigeBox" as CFString))
    }

    private static let disappeared: DADiskDisappearedCallback = { candidate, context in
        guard let context else { return }
        let medium = Unmanaged<USBPhysicalMedium>.fromOpaque(context).takeUnretainedValue()
        guard let a = DADiskGetBSDName(candidate), let b = DADiskGetBSDName(medium.disk), strcmp(a, b) == 0 else { return }
        medium.markGone()
    }

    private func markGone() { lock.lock(); gone = true; lock.unlock() }

    /// Run a Disk Arbitration request and wait for its callback (on `queue`) for up to 30 s.
    private final class Outcome { var error: String?; let done = DispatchSemaphore(value: 0) }

    private static func wait(_ what: String, on queue: DispatchQueue, _ start: (UnsafeMutableRawPointer) -> Void) throws {
        let outcome = Outcome()
        let context = Unmanaged.passRetained(outcome).toOpaque()
        start(context)
        guard outcome.done.wait(timeout: .now() + 30) == .success else {
            throw EmulationError.configuration("Disk Arbitration did not answer the \(what) request")
        }
        Unmanaged<Outcome>.fromOpaque(context).release()
        if let error = outcome.error { throw EmulationError.configuration("Cannot \(what) the USB disk: \(error)") }
    }

    private static func finish(_ context: UnsafeMutableRawPointer?, _ dissenter: DADissenter?) {
        guard let context else { return }
        let outcome = Unmanaged<Outcome>.fromOpaque(context).takeUnretainedValue()
        if let dissenter {
            let status = DADissenterGetStatus(dissenter)
            let text = DADissenterGetStatusString(dissenter) as String?
            outcome.error = text ?? String(format: "status 0x%08X (a volume may be in use)", UInt32(bitPattern: status))
        }
        outcome.done.signal()
    }

    /// Open `path` through /usr/libexec/authopen, which asks for an administrator and hands
    /// the descriptor back over a socket (SCM_RIGHTS). Nothing here runs as root.
    private static func authorizedOpen(_ path: String, flags: Int32) throws -> Int32 {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return -1 }
        defer { close(pair[0]) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/authopen")
        process.arguments = ["-stdoutpipe", "-o", String(flags), path]
        process.standardOutput = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { close(pair[1]); return -1 }
        var byte: UInt8 = 0
        var received: Int32 = -1
        let control = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 8)
        defer { control.deallocate() }
        withUnsafeMutablePointer(to: &byte) { bytePointer in
            var vector = iovec(iov_base: bytePointer, iov_len: 1)
            withUnsafeMutablePointer(to: &vector) { vectorPointer in
                var message = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: vectorPointer, msg_iovlen: 1,
                                     msg_control: control, msg_controllen: 64, msg_flags: 0)
                while recvmsg(pair[0], &message, 0) < 0 && errno == EINTR {}
                if message.msg_controllen >= MemoryLayout<cmsghdr>.size {
                    let header = control.load(as: cmsghdr.self)
                    if header.cmsg_level == SOL_SOCKET && header.cmsg_type == SCM_RIGHTS {
                        let offset = (MemoryLayout<cmsghdr>.size + 3) & ~3
                        received = control.load(fromByteOffset: offset, as: Int32.self)
                    }
                }
            }
        }
        process.waitUntilExit()
        guard received >= 0 else {
            errno = EACCES
            return -1
        }
        return received
    }

    // MARK: I/O (whole 512-byte blocks; the transport never asks for anything else)

    private func check(_ offset: UInt64, _ count: Int) throws {
        guard isPresent else { throw USBStorageError.io }
        guard count >= 0, count <= 32 * 1024 * 1024, offset % 512 == 0, count % 512 == 0,
              offset <= size, UInt64(count) <= size - offset else { throw USBStorageError.bounds }
    }

    private func failed() -> USBStorageError {
        if errno == ENXIO || errno == ENODEV || errno == EBADF { markGone() }
        return .io
    }

    public func read(offset: UInt64, count: Int) throws -> [UInt8] {
        try check(offset, count)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: max(count, 1), alignment: 4096)
        defer { buffer.deallocate() }
        var done = 0
        while done < count {
            let n = pread(descriptor, buffer + done, count - done, off_t(offset) + off_t(done))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw failed() }
            done += n
        }
        return Array(UnsafeRawBufferPointer(start: buffer, count: count))
    }

    public func write(offset: UInt64, bytes: [UInt8]) throws {
        guard !readOnly else { throw USBStorageError.readOnly }
        try check(offset, bytes.count)
        guard !bytes.isEmpty else { return }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: max(bytes.count, 1), alignment: 4096)
        defer { buffer.deallocate() }
        try bytes.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw USBStorageError.io }
            buffer.copyMemory(from: base, byteCount: bytes.count)
        }
        var done = 0
        while done < bytes.count {
            let n = pwrite(descriptor, buffer + done, bytes.count - done, off_t(offset) + off_t(done))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw failed() }
            done += n
        }
    }

    public func synchronize() throws {
        guard isPresent else { throw USBStorageError.io }
        // DKIOCSYNCHRONIZECACHE: the stick's own write cache, after the kernel's.
        while fsync(descriptor) != 0 { if errno != EINTR { throw failed() } }
        _ = ioctl(descriptor, 0x2000_6416)
    }
}
