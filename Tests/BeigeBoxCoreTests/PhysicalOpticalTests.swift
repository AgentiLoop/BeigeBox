import XCTest
import Darwin
@testable import BeigeBoxCore

final class PhysicalOpticalTests: XCTestCase {
    private final class Media: OpticalMedia {
        var size: UInt64 = 4096
        var isPresent = true
        var failure: OpticalMediaError?
        var shortRead = false
        var offset: UInt64 = 0
        func readBytes(_ offset: UInt64, count: Int) throws -> [UInt8] {
            self.offset = offset
            if let failure { throw failure }
            return [UInt8](repeating: 0xA5, count: shortRead ? 0 : count)
        }
    }

    private func command(_ op: UInt8, _ fields: [Int: UInt8] = [:]) -> [UInt8] {
        var c = [UInt8](repeating: 0, count: MESH.cdbLength(op))
        c[0] = op
        for (index, value) in fields { c[index] = value }
        return c
    }

    private func sense(_ drive: SCSICDROM, key: UInt8, asc: UInt8) {
        let data = drive.execute(command(0x03, [4: 18])).dataIn
        XCTAssertEqual(data[2], key)
        XCTAssertEqual(data[12], asc)
    }

    func testCapacityAndReadsIncluding512ByteGuestBlocks() {
        let media = Media(), drive = SCSICDROM(media: Media())
        XCTAssertEqual(drive.execute(command(0x25)).dataIn, [0, 0, 0, 1, 0, 0, 8, 0])
        let target = SCSICDROM(media: media)
        XCTAssertEqual(target.execute(command(0x28, [5: 1, 8: 1])).dataIn.count, 2048)
        XCTAssertEqual(media.offset, 2048)
        XCTAssertEqual(target.execute(command(0x15, [4: 12])).dataOutLength, 12)
        target.receive([0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 2, 0])
        XCTAssertEqual(target.execute(command(0x25)).dataIn, [0, 0, 0, 7, 0, 0, 2, 0])
        XCTAssertEqual(target.execute(command(0x08, [3: 3, 4: 1])).dataIn, [UInt8](repeating: 0xA5, count: 512))
        XCTAssertEqual(media.offset, 1536)
        XCTAssertEqual(target.execute(command(0xA8, [5: 7, 9: 1])).dataIn.count, 512)
        XCTAssertEqual(target.execute(command(0x28, [5: 8, 8: 1])).status, 2)
        sense(target, key: 5, asc: 0x21)
    }

    func testErrorsRemovalAndWriteProtection() {
        let media = Media(), drive = SCSICDROM(media: Media())
        let target = SCSICDROM(media: media)
        for failure in [OpticalMediaError.readFailure, .notReady] {
            media.failure = failure
            let r = target.execute(command(0x28, [8: 1]))
            XCTAssertEqual(r.status, 2); XCTAssertTrue(r.dataIn.isEmpty)
            sense(target, key: failure == .notReady ? 2 : 3, asc: failure == .notReady ? 0x3A : 0x11)
        }
        media.failure = nil; media.shortRead = true
        XCTAssertEqual(target.execute(command(0x28, [8: 1])).status, 2)
        sense(target, key: 3, asc: 0x11)
        media.isPresent = false
        XCTAssertEqual(target.execute(command(0)).status, 2)
        sense(target, key: 2, asc: 0x3A)
        XCTAssertEqual(target.execute(command(0x12, [4: 36])).dataIn.count, 36)
        for op: UInt8 in [0x0A, 0x2A, 0xAA] {
            XCTAssertEqual(drive.execute(command(op)).status, 2)
            sense(drive, key: 7, asc: 0x27)
        }
    }

    func testGuestEjectLockAndReload() {
        let drive = SCSICDROM(media: Media())
        XCTAssertEqual(drive.execute(command(0x1E, [4: 1])).status, 0)
        XCTAssertEqual(drive.execute(command(0x1B, [4: 2])).status, 2)
        sense(drive, key: 5, asc: 0x53)
        _ = drive.execute(command(0x1E))
        XCTAssertEqual(drive.execute(command(0x1B, [4: 2])).status, 0)
        XCTAssertEqual(drive.execute(command(0x25)).status, 2)
        sense(drive, key: 2, asc: 0x3A)
        XCTAssertEqual(drive.execute(command(0x1B, [4: 3])).status, 0)
        XCTAssertEqual(drive.execute(command(0)).status, 2)
        sense(drive, key: 6, asc: 0x28)
        XCTAssertEqual(drive.execute(command(0)).status, 0)
    }

    func testDVDSizeTOCAndMalformedCommands() {
        let media = Media(); media.size = 8 * 1024 * 1024 * 1024
        let drive = SCSICDROM(media: media)
        XCTAssertEqual(drive.execute(command(0x25)).dataIn, [0, 0x3F, 0xFF, 0xFF, 0, 0, 8, 0])
        XCTAssertEqual(drive.execute(command(0x43, [8: 32])).dataIn.count, 20)
        XCTAssertEqual(drive.execute(command(0x43, [6: 0xAA, 8: 32])).dataIn.count, 12)
        XCTAssertEqual(drive.execute(command(0x43, [1: 2, 8: 32])).status, 2)
        sense(drive, key: 5, asc: 0x24)
        XCTAssertEqual(drive.execute([]).status, 2)
        XCTAssertEqual(drive.execute([0x28]).status, 2)
        XCTAssertEqual(drive.execute(command(0xA8, [7: 1])).status, 2)
    }

    func testAlignedPhysicalReadAndNoZeroPadding() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bytes = (0..<4096).map { UInt8(truncatingIfNeeded: $0 / 7) }
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        XCTAssertEqual(try PhysicalOpticalMedia.readData(descriptor: file.fileDescriptor, size: 4096, offset: 1536, count: 1024), Array(bytes[1536..<2560]))
        XCTAssertEqual(try PhysicalOpticalMedia.readData(descriptor: file.fileDescriptor, size: 4096, offset: 3584, count: 512), Array(bytes[3584...]))
        XCTAssertThrowsError(try PhysicalOpticalMedia.readData(descriptor: file.fileDescriptor, size: 8192, offset: 4096, count: 2048))
        XCTAssertThrowsError(try PhysicalOpticalMedia.readData(descriptor: -1, size: 4096, offset: 0, count: 2048))
        XCTAssertThrowsError(try PhysicalOpticalMedia.readData(descriptor: file.fileDescriptor, size: 4096, offset: .max, count: 1))
        XCTAssertThrowsError(try PhysicalOpticalMedia.readData(descriptor: file.fileDescriptor, size: 4096, offset: 0, count: -1))
        XCTAssertThrowsError(try PhysicalOpticalMedia(path: url.path))
        XCTAssertThrowsError(try PhysicalOpticalMedia(path: "/dev/null"))
    }

    func testRawMode1ReadsAndInvalidSectors() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let payload = (0..<4096).map { UInt8(truncatingIfNeeded: $0 / 7) }
        var raw = [UInt8](repeating: 0, count: 4704)
        for sector in 0..<2 {
            let start = sector * 2352
            for index in 1...10 { raw[start + index] = 0xFF }
            raw[start + 15] = 1
            raw.replaceSubrange((start + 16)..<(start + 2064), with: payload[(sector * 2048)..<((sector + 1) * 2048)])
        }
        try Data(raw).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        func read(_ offset: UInt64, _ count: Int, size: UInt64 = 4096) throws -> [UInt8] {
            try PhysicalOpticalMedia.readData(descriptor: file.fileDescriptor, size: size, offset: offset, count: count, deviceBlock: 2352)
        }
        XCTAssertEqual(try read(0, 4096), payload)
        XCTAssertEqual(try read(1536, 1024), Array(payload[1536..<2560]))
        XCTAssertEqual(try read(3584, 512), Array(payload[3584...]))
        XCTAssertEqual(try read(4096, 0), [])
        XCTAssertThrowsError(try read(4096, 1))
        XCTAssertThrowsError(try read(4096, 2048, size: 6144))
        for index in [0, 1, 11, 15] {
            var invalid = raw
            invalid[index] ^= 3
            try file.seek(toOffset: 0)
            try file.write(contentsOf: Data(invalid))
            XCTAssertThrowsError(try read(0, 512))
        }
        try file.truncate(atOffset: 2351)
        XCTAssertThrowsError(try read(0, 2048))
    }

    func testInsertedOpticalDiscWhenRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["BEIGEBOX_TEST_OPTICAL"] else {
            throw XCTSkip("Set BEIGEBOX_TEST_OPTICAL to test a physical data disc")
        }
        let media = try PhysicalOpticalMedia(path: path)
        let bytes = try media.readBytes(0, count: 4096)
        XCTAssertEqual(bytes.count, 4096)
        XCTAssertEqual(try media.readBytes(1536, count: 1024), Array(bytes[1536..<2560]))
        print("Physical optical read succeeded: \(media.path), \(media.size) data bytes")
    }

    func testImageBackendStillWorks() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 0x42, count: 4096).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let drive = SCSICDROM(image: try BlockImage(url: url, readOnly: true))
        XCTAssertEqual(drive.execute(command(0x28, [8: 1])).dataIn, [UInt8](repeating: 0x42, count: 2048))
    }
}
