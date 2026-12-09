import XCTest
import Darwin
@testable import BeigeBoxCore

final class SharedEthernetTests: XCTestCase {
    private let mac: [UInt8] = [0x02, 0xBE, 0x16, 0xB0, 0, 1]
    private let guest: [UInt8] = [10, 0, 2, 15]
    private let router: [UInt8] = [10, 0, 2, 2]
    private let routerMAC: [UInt8] = [0x52, 0x55, 10, 0, 2, 2]

    private func word(_ n: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)] }
    private func udp(_ payload: [UInt8], source: [UInt8], destination: [UInt8],
                     sourcePort: Int, destinationPort: Int, broadcast: Bool = false) -> [UInt8] {
        var ip: [UInt8] = [0x45, 0] + word(28 + payload.count) + [0, 1, 0, 0, 64, 17, 0, 0] + source + destination
        var sum = stride(from: 0, to: 20, by: 2).reduce(0) { $0 + (Int(ip[$1]) << 8) + Int(ip[$1 + 1]) }
        while sum > 65535 { sum = (sum & 65535) + (sum >> 16) }
        ip.replaceSubrange(10..<12, with: word(sum ^ 65535))
        return (broadcast ? [UInt8](repeating: 255, count: 6) : routerMAC) + mac + [8, 0] + ip
            + word(sourcePort) + word(destinationPort) + word(8 + payload.count) + [0, 0] + payload
    }
    private func dhcp(_ type: UInt8) -> [UInt8] {
        // RFC 2131 BOOTP header followed by RFC 2132 options.
        var bootp = [UInt8](repeating: 0, count: 236)
        bootp.replaceSubrange(0..<8, with: [1, 1, 6, 0, 0x12, 0x34, 0x56, 0x78])
        bootp[10] = 0x80
        bootp.replaceSubrange(28..<34, with: mac)
        bootp += [99, 130, 83, 99, 53, 1, type, 55, 3, 1, 3, 6]
        if type == 3 { bootp += [50, 4] + guest + [54, 4] + router }
        bootp += [255]
        return udp(bootp, source: [0, 0, 0, 0], destination: [255, 255, 255, 255],
                   sourcePort: 68, destinationPort: 67, broadcast: true)
    }
    private func options(_ reply: [UInt8]) -> [UInt8: [UInt8]] {
        var result: [UInt8: [UInt8]] = [:], i = 42 + 240
        while i < reply.count {
            let code = reply[i]; i += 1
            if code == 255 { break }
            if code == 0 { continue }
            guard i < reply.count else { break }
            let length = Int(reply[i]); i += 1
            guard i + length <= reply.count else { break }
            result[code] = Array(reply[i..<(i + length)]); i += length
        }
        return result
    }
    private func controller() throws -> BMAC {
        let controller = BMAC()
        controller.link = try SharedEthernetLink()
        controller.write(offset: BMAC.txcfg, width: 2, value: 0x0100)
        controller.write(offset: BMAC.rxcfg, width: 2, value: 0x0100)
        return controller
    }
    private func receive(_ controller: BMAC, matching predicate: ([UInt8]) -> Bool) throws -> [UInt8] {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if let reply = controller.dmaInput(2048), predicate(reply) { return reply }
            usleep(1_000)
        }
        throw NSError(domain: "SharedEthernetTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "No matching Ethernet reply within 3 seconds"])
    }
    func testWorkerHandlesPacketBurstsAndRepeatedShutdown() throws {
        let request = [UInt8](repeating: 255, count: 6) + mac + [8, 6, 0, 1, 8, 0, 6, 4, 0, 1]
            + mac + guest + [UInt8](repeating: 0, count: 6) + router
        for _ in 0..<3 {
            let controller = try controller()
            for _ in 0..<64 { controller.dmaOutput(request, last: true) }
            for _ in 0..<64 {
                let reply = try receive(controller) { $0.count >= 42 && Array($0[12..<14]) == [8, 6] }
                XCTAssertEqual(Array(reply[20..<22]), [0, 2])
                XCTAssertEqual(Array(reply[28..<32]), router)
            }
            XCTAssertEqual(controller.framesSent, 64)
            XCTAssertEqual(controller.framesReceived, 64)
        }
    }

    func testDHCPDiscoverOfferRequestAckThroughBMAC() throws {
        let controller = try controller()
        for (request, expected): (UInt8, UInt8) in [(1, 2), (3, 5)] {
            controller.dmaOutput(dhcp(request), last: true)
            let reply = try receive(controller) { self.options($0)[53] == [expected] }
            XCTAssertEqual(Array(reply[46..<50]), [0x12, 0x34, 0x56, 0x78])
            XCTAssertEqual(Array(reply[58..<62]), guest)
            XCTAssertEqual(options(reply)[1], [255, 255, 255, 0])
            XCTAssertEqual(options(reply)[3], router)
            XCTAssertEqual(options(reply)[6], [10, 0, 2, 3])
        }
        XCTAssertEqual(controller.framesSent, 2)
        XCTAssertEqual(controller.framesReceived, 2)
    }
    func testARPAndHostUDPRoundTrip() throws {
        let controller = try controller()
        let request = [UInt8](repeating: 255, count: 6) + mac + [8, 6, 0, 1, 8, 0, 6, 4, 0, 1]
            + mac + guest + [UInt8](repeating: 0, count: 6) + router
        controller.dmaOutput(request, last: true)
        let arp = try receive(controller) { $0.count >= 42 && Array($0[12..<14]) == [8, 6] }
        XCTAssertEqual(Array(arp[20..<22]), [0, 2])
        XCTAssertEqual(Array(arp[22..<28]), routerMAC)
        XCTAssertEqual(Array(arp[28..<32]), router)

        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(bound, 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        XCTAssertEqual(named, 0)
        let payload = Array("BeigeBox Ethernet round trip".utf8)
        controller.dmaOutput(udp(payload, source: guest, destination: router,
                                 sourcePort: 12345, destinationPort: Int(address.sin_port.bigEndian)), last: true)
        var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&ready, 1, 1000), 1)
        guard ready.revents & Int16(POLLIN) != 0 else { return }
        var bytes = [UInt8](repeating: 0, count: 2048), peer = sockaddr_in()
        length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &peer) { peer in
            peer.withMemoryRebound(to: sockaddr.self, capacity: 1) { peer in
                bytes.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, 0, peer, &length) }
            }
        }
        XCTAssertEqual(Array(bytes.prefix(max(0, count))), payload)
        let sent = withUnsafePointer(to: &peer) { peer in
            peer.withMemoryRebound(to: sockaddr.self, capacity: 1) { peer in
                payload.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, peer, length) }
            }
        }
        XCTAssertEqual(sent, payload.count)
        let reply = try receive(controller) { $0.count >= 42 && Array($0[36..<38]) == self.word(12345) }
        XCTAssertEqual(Array(reply[42..<(42 + payload.count)]), payload)
    }
}
