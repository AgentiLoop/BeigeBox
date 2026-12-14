import XCTest
@testable import BeigeBoxCore

final class CDDVDHotSwapTests: XCTestCase {
    private final class Disc: OpticalMedia {
        var size: UInt64 = 4096
        var isPresent = true
        var failure: OpticalMediaError?
        var short = false
        let byte: UInt8
        init(_ byte: UInt8) { self.byte = byte }
        func readBytes(_ offset: UInt64, count: Int) throws -> [UInt8] {
            if let failure { throw failure }
            return [UInt8](repeating: byte, count: short ? 0 : count)
        }
    }

    private func packet(_ op: UInt8, _ fields: [Int: UInt8] = [:]) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 12)
        bytes[0] = op
        for (index, byte) in fields { bytes[index] = byte }
        return bytes
    }

    @discardableResult
    private func send(_ channel: ATAChannel, _ op: UInt8, _ fields: [Int: UInt8] = [:], drain: Bool = true) -> [UInt8] {
        channel.write(register: 4, width: 1, value: 0)
        channel.write(register: 5, width: 1, value: 8)
        channel.write(register: 7, width: 1, value: 0xA0)
        let bytes = packet(op, fields)
        for i in stride(from: 0, to: 12, by: 2) {
            channel.writeDataWord(UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8)
        }
        var result: [UInt8] = []
        if drain {
            while channel.status[0] & 8 != 0 && result.count < 65536 {
                let word = channel.readDataWord()
                result += [UInt8(truncatingIfNeeded: word), UInt8(word >> 8)]
            }
        }
        return result
    }

    private func sense(_ channel: ATAChannel, _ key: UInt8, _ asc: UInt8) {
        let bytes = send(channel, 3, [4: 18])
        XCTAssertEqual(bytes.count, 18)
        guard bytes.count == 18 else { return }
        XCTAssertEqual(bytes[2], key); XCTAssertEqual(bytes[12], asc)
    }

    func testATAPIReplacementEmptyDriveAndUnitAttention() throws {
        let channel = ATAChannel(), drive = ATADevice(cdrom: Disc(0x11))
        channel.devices[0] = drive; channel.reset(); drive.mediaChanged = false
        XCTAssertEqual(send(channel, 0x28, [8: 1]), [UInt8](repeating: 0x11, count: 2048))
        let next = Disc(0x22); next.size = 8192
        try channel.replaceCDMedia(next)
        send(channel, 0); sense(channel, 6, 0x28)
        XCTAssertTrue(channel.devices[0] === drive)
        XCTAssertEqual(send(channel, 0x25), [0, 0, 0, 3, 0, 0, 8, 0])
        XCTAssertEqual(send(channel, 0x28, [8: 1]), [UInt8](repeating: 0x22, count: 2048))
        try channel.replaceCDMedia(nil)
        send(channel, 0); sense(channel, 6, 0x28)
        send(channel, 0); sense(channel, 2, 0x3A)
        XCTAssertEqual(send(channel, 0x12, [4: 36]).count, 36)
        try channel.replaceCDMedia(Disc(0x33))
        send(channel, 0); sense(channel, 6, 0x28)
        XCTAssertEqual(send(channel, 0x28, [8: 1]).first, 0x33)
    }

    func testATAPILockBusyReadFailureAndPhysicalRemoval() throws {
        let medium = Disc(0x44), channel = ATAChannel()
        let drive = ATADevice(cdrom: medium)
        channel.devices[0] = drive; channel.reset(); drive.mediaChanged = false
        send(channel, 0x1E, [4: 1])
        XCTAssertThrowsError(try channel.replaceCDMedia(nil))
        send(channel, 0x1B, [4: 2]); sense(channel, 5, 0x53)
        send(channel, 0x1E)
        send(channel, 0x28, [8: 1], drain: false)
        XCTAssertThrowsError(try channel.replaceCDMedia(nil))
        for _ in 0..<1024 { _ = channel.readDataWord() }
        for failure in [OpticalMediaError.readFailure, .notReady] {
            medium.failure = failure
            XCTAssertTrue(send(channel, 0x28, [8: 1]).isEmpty)
            sense(channel, failure == .notReady ? 2 : 3, failure == .notReady ? 0x3A : 0x11)
        }
        medium.failure = nil; medium.short = true
        send(channel, 0x28, [8: 1]); sense(channel, 3, 0x11)
        medium.short = false; medium.isPresent = false
        send(channel, 0); sense(channel, 2, 0x3A)
        try channel.replaceCDMedia(Disc(0x55))
        send(channel, 0); sense(channel, 6, 0x28)
        send(channel, 0x1B, [4: 2])
        send(channel, 0); sense(channel, 6, 0x28)
        send(channel, 0); sense(channel, 2, 0x3A)
    }

    func testSCSIReplacementAndBusyProtection() throws {
        let mesh = MESH(), drive = SCSICDROM(media: Disc(0x11))
        mesh.targets[3] = drive
        mesh.busy = true
        XCTAssertThrowsError(try mesh.replaceCDMedia(nil))
        mesh.busy = false
        _ = drive.execute(packet(0x1E, [4: 1]))
        XCTAssertThrowsError(try mesh.replaceCDMedia(nil))
        _ = drive.execute(packet(0x1E))
        try mesh.replaceCDMedia(Disc(0x22))
        XCTAssertEqual(drive.execute(packet(0)).status, 2)
        XCTAssertEqual(drive.execute(packet(3, [4: 18])).dataIn[2], 6)
        XCTAssertEqual(drive.execute(packet(0x28, [8: 1])).dataIn.first, 0x22)
        try mesh.replaceCDMedia(nil)
        XCTAssertEqual(drive.execute(packet(0)).status, 2)
        XCTAssertEqual(drive.execute(packet(3, [4: 18])).dataIn[2], 6)
        XCTAssertEqual(drive.execute(packet(0)).status, 2)
        XCTAssertEqual(drive.execute(packet(3, [4: 18])).dataIn[12], 0x3A)
        XCTAssertTrue(mesh.targets[3] === drive)
    }

    func testISOReplacementAndTruncatedImageReadFailure() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("first.iso"), second = folder.appendingPathComponent("second.iso")
        try Data(repeating: 0x11, count: 4096).write(to: first)
        try Data(repeating: 0x22, count: 4096).write(to: second)
        let channel = ATAChannel(), drive = ATADevice(kind: .cdrom, image: try BlockImage(url: first, readOnly: true))
        channel.devices[0] = drive; channel.reset(); drive.mediaChanged = false
        XCTAssertEqual(send(channel, 0x28, [8: 1]).first, 0x11)
        let image = try BlockImage(url: second, readOnly: true)
        try channel.replaceCDMedia(image)
        send(channel, 0); sense(channel, 6, 0x28)
        XCTAssertEqual(send(channel, 0x28, [8: 1]).first, 0x22)
        let writer = try FileHandle(forWritingTo: second)
        try writer.truncate(atOffset: 0); try writer.close()
        XCTAssertThrowsError(try image.readBytes(0, count: 2048))
        send(channel, 0x28, [8: 1]); sense(channel, 3, 0x11)
    }

    func testPhysicalSuperDriveThroughATAPIWhenRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_TEST_OPTICAL"] else {
            throw XCTSkip("Set BEIGEBOX_TEST_OPTICAL to test an inserted CD/DVD")
        }
        let disc = try PhysicalOpticalMedia(path: path)
        let expected = try disc.readBytes(0, count: 2048)
        let drive = ATADevice(cdrom: nil), channel = ATAChannel()
        channel.devices[0] = drive; channel.reset()
        try channel.replaceCDMedia(disc)
        send(channel, 0); sense(channel, 6, 0x28)
        XCTAssertEqual(send(channel, 0x28, [8: 1]), expected)
        try channel.replaceCDMedia(nil)
        send(channel, 0); sense(channel, 6, 0x28)
        send(channel, 0); sense(channel, 2, 0x3A)
        try channel.replaceCDMedia(try PhysicalOpticalMedia(path: path))
        send(channel, 0); sense(channel, 6, 0x28)
        XCTAssertEqual(send(channel, 0x28, [8: 1]), expected)
    }

    func testInvalidReplacementRetainsDiscAndDVDTocDoesNotOverflow() throws {
        let original = Disc(0x11), drive = ATADevice(cdrom: Disc(0x11)), channel = ATAChannel()
        try drive.replaceMedia(original)
        let invalid = Disc(0); invalid.size = 1
        XCTAssertThrowsError(try drive.replaceMedia(invalid))
        XCTAssertTrue(drive.media === original)
        channel.devices[0] = drive; channel.reset(); drive.mediaChanged = false
        original.size = 8 * 1024 * 1024 * 1024
        send(channel, 0x43, [1: 2, 8: 48]); sense(channel, 5, 0x24)
        XCTAssertEqual(send(channel, 0x25), [0, 0x3F, 0xFF, 0xFF, 0, 0, 8, 0])
    }
}