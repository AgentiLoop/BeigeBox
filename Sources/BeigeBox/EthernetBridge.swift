import Foundation
import Darwin
import CPacket
import BeigeBoxCore

/// The guest's Ethernet port bridged onto a host interface through BPF
/// (`/dev/bpf*`, bpf(4)): the guest's frames go out of the host's network
/// adapter unchanged, and frames addressed to the guest come back in. The guest
/// has its own MAC address and gets its own address from the LAN's DHCP server;
/// nothing is translated or proxied here.
///
/// The host interface is put in promiscuous mode, which is what makes a frame
/// addressed to the guest reach this process at all. A kernel filter keeps only
/// frames addressed to the guest or to a group address, so the emulator does not
/// have to look at every frame on the network.
///
/// `/dev/bpf*` belongs to root by default; the device must be readable and
/// writable by the user running BeigeBox (that is what Wireshark's ChmodBPF
/// helper arranges). Without that permission this fails with a plain message
/// instead of pretending there is a network.
final class BPFEthernetLink: EthernetLink {
    private let fd: Int32
    private var buffer: [UInt8]
    private var pending: [[UInt8]] = []
    let interface: String

    /// Darwin's ioctl request encoding (sys/ioccom.h): direction, length, group, number.
    private static func request(_ direction: UInt32, _ group: Character, _ number: UInt32, _ length: Int) -> UInt {
        UInt(direction | ((UInt32(length) & 0x1FFF) << 16) | (UInt32(group.asciiValue!) << 8) | number)
    }
    private static let read: UInt32 = 0x4000_0000, write: UInt32 = 0x8000_0000, void: UInt32 = 0x2000_0000

    init(interface: String, macAddress: [UInt8]) throws {
        self.interface = interface
        var descriptor: Int32 = -1
        var failure = EACCES
        for unit in 0..<256 {
            descriptor = open("/dev/bpf\(unit)", O_RDWR)
            if descriptor >= 0 { break }
            failure = errno
            if errno != EBUSY { break } // EACCES, ENOENT: no point trying the next one
        }
        guard descriptor >= 0 else {
            let reason = failure == EACCES
                ? "no permission for /dev/bpf* (run: sudo chmod g+rw /dev/bpf*, or install Wireshark's ChmodBPF)"
                : String(cString: strerror(failure))
            throw EmulationError.configuration("Ethernet: cannot open a BPF device: \(reason)")
        }
        fd = descriptor
        buffer = []

        func control(_ request: UInt, _ pointer: UnsafeMutableRawPointer?, _ what: String) throws {
            guard beigebox_ioctl(descriptor, request, pointer) >= 0 else {
                let message = String(cString: strerror(errno))
                close(descriptor)
                throw EmulationError.configuration("Ethernet: \(what) failed on \(interface): \(message)")
            }
        }
        // BIOCSETIF takes a struct ifreq: a 16-byte interface name and a 16-byte union.
        var name = [UInt8](repeating: 0, count: 32)
        let bytes = Array(interface.utf8)
        guard bytes.count < 16 else { throw EmulationError.configuration("Ethernet: interface name too long") }
        name.replaceSubrange(0..<bytes.count, with: bytes)
        try name.withUnsafeMutableBytes { try control(Self.request(Self.write, "B", 108, 32), $0.baseAddress, "attaching") }
        var one: UInt32 = 1
        try control(Self.request(Self.write, "B", 112, 4), &one, "immediate mode")      // BIOCIMMEDIATE
        try control(Self.request(Self.write, "B", 117, 4), &one, "header complete")     // BIOCSHDRCMPLT
        var zero: UInt32 = 0
        _ = beigebox_ioctl(descriptor, Self.request(Self.write, "B", 119, 4), &zero)    // BIOCSSEESENT: not our own frames
        try control(Self.request(Self.void, "B", 105, 0), nil, "promiscuous mode")      // BIOCPROMISC
        var length: UInt32 = 0
        try control(Self.request(Self.read, "B", 102, 4), &length, "buffer size")       // BIOCGBLEN
        buffer = [UInt8](repeating: 0, count: Int(length))
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        installFilter(macAddress)
    }


    deinit { close(fd) }

    /// Keep frames addressed to the guest, or to a group (broadcast/multicast)
    /// address. Classic BPF, as read by the kernel's interpreter.
    private func installFilter(_ mac: [UInt8]) {
        guard mac.count == 6 else { return }
        let high = UInt32(mac[0]) << 8 | UInt32(mac[1])
        let low = UInt32(mac[2]) << 24 | UInt32(mac[3]) << 16 | UInt32(mac[4]) << 8 | UInt32(mac[5])
        // code, jt, jf, k
        let program: [(UInt16, UInt8, UInt8, UInt32)] = [
            (0x30, 0, 0, 0),        // ldb [0]
            (0x45, 4, 0, 1),        // jset #1 -> accept (group address)
            (0x28, 0, 0, 0),        // ldh [0]
            (0x15, 0, 3, high),     // jeq #mac[0..1] else reject
            (0x20, 0, 0, 2),        // ld [2]
            (0x15, 0, 1, low),      // jeq #mac[2..5] else reject
            (0x06, 0, 0, 262_144),  // ret #262144 (keep the whole frame)
            (0x06, 0, 0, 0)         // ret #0
        ]
        var instructions = [UInt8]()
        for (code, jt, jf, k) in program {
            withUnsafeBytes(of: code.littleEndian) { instructions += $0 }
            instructions += [jt, jf]
            withUnsafeBytes(of: k.littleEndian) { instructions += $0 }
        }
        instructions.withUnsafeMutableBufferPointer { insns in
            var filter = [UInt8](repeating: 0, count: 16) // struct bpf_program
            withUnsafeBytes(of: UInt32(program.count).littleEndian) { filter.replaceSubrange(0..<4, with: $0) }
            withUnsafeBytes(of: UInt(bitPattern: insns.baseAddress)) { filter.replaceSubrange(8..<16, with: $0) }
            filter.withUnsafeMutableBytes {
                _ = beigebox_ioctl(fd, Self.request(Self.write, "B", 103, 16), $0.baseAddress) // BIOCSETF
            }
        }
    }

    func send(_ frame: [UInt8]) {
        _ = frame.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }

    func receive() -> [UInt8]? {
        if pending.isEmpty { drain() }
        return pending.isEmpty ? nil : pending.removeFirst()
    }

    /// One read returns several frames, each behind a `struct bpf_hdr`: an
    /// eight-byte timestamp, the captured and original lengths, then the header
    /// length; the next header starts at the next four-byte boundary.
    private func drain() {
        let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard count > 0 else { return }
        var offset = 0
        buffer.withUnsafeBytes { raw in
            while offset + 18 <= count {
                let captured = Int(raw.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self))
                let headerLength = Int(raw.loadUnaligned(fromByteOffset: offset + 16, as: UInt16.self))
                guard headerLength >= 18, offset + headerLength + captured <= count else { return }
                let start = offset + headerLength
                pending.append(Array(buffer[start..<(start + captured)]))
                offset = (start + captured + 3) & ~3
            }
        }
    }
}
