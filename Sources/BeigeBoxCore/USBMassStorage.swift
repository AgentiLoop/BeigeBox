import Foundation
import Darwin

/// Exact I/O contract for the USB storage transport; not the ATA disk path.
public protocol USBStorageMedium: AnyObject {
    var size: UInt64 { get }
    var readOnly: Bool { get }
    /// False once the medium has gone (a physical stick pulled out on the host).
    var isPresent: Bool { get }
    func read(offset: UInt64, count: Int) throws -> [UInt8]
    func write(offset: UInt64, bytes: [UInt8]) throws
    func synchronize() throws
}

extension USBStorageMedium {
    public var isPresent: Bool { true }
}

public enum USBStorageError: Error { case invalidImage, io, bounds, readOnly }

/// Disk-image backend: a regular file, never a device node (USBPhysicalMedium owns those).
/// The exclusive lock is advisory: it keeps two BeigeBox instances off the same file.
public final class USBStorageImage: USBStorageMedium {
    public let size: UInt64
    public let readOnly: Bool
    private let descriptor: Int32

    public init(url: URL, readOnly: Bool = false) throws {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG else { throw USBStorageError.invalidImage }
        let fd = open(url.path, (readOnly ? O_RDONLY : O_RDWR) | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK)
        guard fd >= 0 else { throw USBStorageError.io }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 512, info.st_size % 512 == 0,
              UInt64(info.st_size) / 512 <= UInt64(UInt32.max) + 1 else {
            close(fd)
            throw USBStorageError.invalidImage
        }
        descriptor = fd
        size = UInt64(info.st_size)
        self.readOnly = readOnly
    }

    deinit { close(descriptor) }

    private func validate(_ offset: UInt64, _ count: Int) throws {
        guard count >= 0, count <= 32 * 1024 * 1024,
              offset <= size, UInt64(count) <= size - offset else { throw USBStorageError.bounds }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size >= 0,
              UInt64(info.st_size) == size else { throw USBStorageError.io }
    }

    public func read(offset: UInt64, count: Int) throws -> [UInt8] {
        try validate(offset, count)
        var bytes = [UInt8](repeating: 0, count: count)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var done = 0
            while done < count {
                let n = pread(descriptor, base + done, count - done, off_t(offset) + off_t(done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw USBStorageError.io }
                done += n
            }
        }
        return bytes
    }

    public func write(offset: UInt64, bytes: [UInt8]) throws {
        guard !readOnly else { throw USBStorageError.readOnly }
        try validate(offset, bytes.count)
        try bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var done = 0
            while done < bytes.count {
                let n = pwrite(descriptor, base + done, bytes.count - done, off_t(offset) + off_t(done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw USBStorageError.io }
                done += n
            }
        }
    }

    public func synchronize() throws {
        while fsync(descriptor) != 0 {
            if errno != EINTR { throw USBStorageError.io }
        }
    }
}

/// Isolated full-speed, single-LUN Bulk-Only Transport engine (64-byte packets).
/// USB-IF Bulk-Only Transport 1.0, sections 5–6; USB MSC Bootability 1.0,
/// command layouts in sections 3, 4.2 and 6.3; MODE SENSE per SPC-2. Packet level only.
final class USBMassStorage {
    enum Packet: Equatable { case ack, nak, stall, data([UInt8]) }
    private enum Phase { case command, input, output, status }
    private struct Sense: Error { let key: UInt8; let asc: UInt8 }
    private enum Command {
        case data([UInt8]), read(UInt64, Int), write(UInt64, Int), synchronize, ready
        var count: Int {
            switch self {
            case .data(let bytes): return bytes.count
            case .read(_, let count), .write(_, let count): return count
            default: return 0
            }
        }
        var isInput: Bool {
            switch self { case .data, .read: return true; default: return false }
        }
    }

    private let medium: any USBStorageMedium
    private var phase: Phase = .command
    private var tag: UInt32 = 0, hostCount: UInt32 = 0, processed: UInt32 = 0
    private var hostInput = false
    private var status: UInt8 = 0
    private var data: [UInt8] = []
    private var index = 0, writeCount = 0
    private var writeOffset: UInt64 = 0
    private var sense = Sense(key: 0, asc: 0)
    private var invalidWrapper = false
    private(set) var inputHalted = false, outputHalted = false
    private(set) var recoveryRequired = false
    /// Commands received, by operation code (diagnostics only).
    private(set) var commands: [UInt8: Int] = [:]

    init(medium: any USBStorageMedium) throws {
        guard medium.size >= 512, medium.size % 512 == 0,
              medium.size / 512 <= UInt64(UInt32.max) + 1 else { throw USBStorageError.invalidImage }
        self.medium = medium
    }

    /// Class reset aborts buffered writes but does not clear endpoint HALT.
    func bulkOnlyReset() {
        phase = .command; data = []; index = 0; writeCount = 0
        tag = 0; hostCount = 0; processed = 0; status = 0
        invalidWrapper = false; recoveryRequired = false
    }

    func clearHalt(input: Bool) {
        guard !invalidWrapper else { return }
        if input { inputHalted = false } else { outputHalted = false }
    }

    func bulkOut(_ packet: [UInt8]) -> Packet {
        guard !outputHalted else { return .stall }
        if phase == .output {
            guard !packet.isEmpty, packet.count <= 64,
                  data.count + packet.count <= Int(hostCount) else { return phaseError(input: false) }
            let remaining = writeCount - data.count
            data.append(contentsOf: packet.prefix(remaining))
            if data.count < writeCount {
                if packet.count < 64 { return phaseError(input: false) }
                return .ack
            }
            do {
                try medium.write(offset: writeOffset, bytes: data)
                try medium.synchronize()
                processed = UInt32(writeCount)
            } catch {
                sense = Sense(key: 3, asc: 0x0C); status = 1
            }
            data = []; phase = .status
            if UInt32(writeCount) < hostCount { outputHalted = true }
            return .ack
        }
        guard phase == .command, !recoveryRequired else { return .nak }
        guard packet.count == 31, Self.little(packet, 0) == 0x43425355,
              packet[12] & 0x7F == 0, packet[13] == 0,
              (1...16).contains(packet[14]) else {
            invalidWrapper = true; recoveryRequired = true
            inputHalted = true; outputHalted = true
            return .stall
        }
        tag = Self.little(packet, 4); hostCount = Self.little(packet, 8)
        hostInput = packet[12] & 0x80 != 0
        processed = 0; status = 0; index = 0; data = []
        let cdb = Array(packet[15..<(15 + Int(packet[14]))])
        commands[cdb[0], default: 0] += 1
        do {
            let command = try decode(cdb)
            if command.count > 0 && (hostCount == 0 || hostInput != command.isInput || Int(hostCount) < command.count) {
                _ = phaseError(input: hostInput && hostCount > 0)
                return .ack
            }
            switch command {
            case .data(let bytes): data = bytes
            case .read(let offset, let count):
                data = try medium.read(offset: offset, count: count)
                guard data.count == count else { throw USBStorageError.io }
            case .write(let offset, let count) where count > 0:
                writeOffset = offset; writeCount = count; phase = .output
                return .ack
            case .synchronize: try medium.synchronize()
            default: break
            }
            if data.isEmpty {
                phase = .status
                haltUntransferredData()
            } else { phase = .input }
        } catch let error as Sense {
            sense = error; status = 1; phase = .status
            haltUntransferredData()
        } catch {
            sense = Sense(key: 3, asc: cdb.first == 0x35 ? 0x0C : 0x11)
            status = 1; phase = .status; data = []
            haltUntransferredData()
        }
        return .ack
    }

    func bulkIn() -> Packet {
        guard !inputHalted else { return .stall }
        switch phase {
        case .input:
            let end = min(index + 64, data.count)
            let packet = Array(data[index..<end])
            index = end; processed += UInt32(packet.count)
            if index == data.count {
                data = []; phase = .status
                if processed < hostCount { inputHalted = true }
            }
            return .data(packet)
        case .status:
            let csw = Self.le(0x53425355) + Self.le(tag) + Self.le(hostCount - processed) + [status]
            phase = .command
            return .data(csw)
        default: return .nak
        }
    }

    private func haltUntransferredData() {
        if hostCount > 0 {
            if hostInput { inputHalted = true } else { outputHalted = true }
        }
    }

    private func phaseError(input: Bool) -> Packet {
        data = []; status = 2; phase = .status; recoveryRequired = true
        if hostCount > 0 {
            if input { inputHalted = true } else { outputHalted = true }
        }
        return .stall
    }

    private func decode(_ cdb: [UInt8]) throws -> Command {
        let previousSense = sense
        sense = Sense(key: 0, asc: 0)
        let length: Int
        switch cdb[0] {
        case 0x00, 0x03, 0x12, 0x1A, 0x1B, 0x1E: length = 6
        case 0x25, 0x28, 0x2A, 0x35, 0x5A: length = 10
        default: throw Sense(key: 5, asc: 0x20)
        }
        guard cdb.count >= length, cdb.dropFirst(length).allSatisfy({ $0 == 0 }),
              cdb[length - 1] == 0 else { throw Sense(key: 5, asc: 0x24) }
        // Byte 1 bits 7-5 carry the LUN for SCSI-2 hosts; only LUN 0 exists.
        guard cdb[1] & 0xE0 == 0 else { throw Sense(key: 5, asc: 0x25) }
        if !medium.isPresent && cdb[0] != 0x12 && cdb[0] != 0x03 { throw Sense(key: 2, asc: 0x3A) }
        switch cdb[0] {
        case 0x12:
            guard cdb[1...3].allSatisfy({ $0 == 0 }) else { throw Sense(key: 5, asc: 0x24) }
            let bytes: [UInt8] = [0, 0x80, 2, 2, 31, 0, 0, 0] + Array("BeigeBoxUSB Storage     0001".utf8)
            return .data(Array(bytes.prefix(Int(cdb[4]))))
        case 0x03:
            guard cdb[1...3].allSatisfy({ $0 == 0 }) else { throw Sense(key: 5, asc: 0x24) }
            var bytes = [UInt8](repeating: 0, count: 18)
            bytes[0] = 0x70; bytes[2] = previousSense.key; bytes[7] = 10; bytes[12] = previousSense.asc
            return .data(Array(bytes.prefix(Int(cdb[4]))))
        case 0x1A, 0x5A:
            // MODE SENSE: header only (no pages), with the write-protect bit (SPC-2 7.8.3).
            let protect: UInt8 = medium.readOnly ? 0x80 : 0
            if cdb[0] == 0x1A {
                return .data(Array([3, 0, protect, 0].prefix(Int(cdb[4]))))
            }
            let allocation = Int(cdb[7]) << 8 | Int(cdb[8])
            return .data(Array([0, 6, 0, protect, 0, 0, 0, 0].prefix(allocation)))
        case 0x1B, 0x1E:
            // START STOP UNIT / PREVENT ALLOW MEDIUM REMOVAL: accepted; the host owns ejection.
            return .ready
        case 0x25:
            guard cdb[1..<10].allSatisfy({ $0 == 0 }) else { throw Sense(key: 5, asc: 0x24) }
            return .data(Self.be(UInt32(medium.size / 512 - 1)) + Self.be(512))
        case 0x28, 0x2A:
            guard cdb[1] & ~UInt8(0x18) == 0, cdb[6] == 0 else { throw Sense(key: 5, asc: 0x24) }
            let blocks = Int(cdb[7]) << 8 | Int(cdb[8])
            if blocks == 0 { return .ready }
            let offset = UInt64(cdb[2..<6].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }) * 512
            let count = blocks * 512
            guard offset <= medium.size, UInt64(count) <= medium.size - offset else { throw Sense(key: 5, asc: 0x21) }
            if cdb[0] == 0x28 { return .read(offset, count) }
            guard !medium.readOnly else { throw Sense(key: 7, asc: 0x27) }
            return .write(offset, count)
        case 0x35:
            return .synchronize // whole-medium flush whatever range was named
        default:
            guard cdb[1..<length].allSatisfy({ $0 == 0 }) else { throw Sense(key: 5, asc: 0x24) }
            return .ready
        }
    }

    private static func little(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << ($1 * 8) }
    }
    private static func le(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }
    private static func be(_ value: UInt32) -> [UInt8] { Array(le(value).reversed()) }
}
