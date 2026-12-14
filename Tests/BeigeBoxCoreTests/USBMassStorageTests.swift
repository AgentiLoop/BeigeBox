import XCTest
@testable import BeigeBoxCore

final class USBMassStorageTests: XCTestCase {
    private final class Medium: USBStorageMedium {
        var bytes = [UInt8](repeating: 0, count: 1024)
        var size: UInt64 { UInt64(bytes.count) }
        var readOnly = false
        var failRead = false, failWrite = false, failFlush = false
        var writes = 0, flushes = 0
        func read(offset: UInt64, count: Int) throws -> [UInt8] {
            if failRead { throw USBStorageError.io }
            return Array(bytes[Int(offset)..<(Int(offset) + count)])
        }
        func write(offset: UInt64, bytes: [UInt8]) throws {
            if failWrite { throw USBStorageError.io }
            writes += 1
            self.bytes.replaceSubrange(Int(offset)..<(Int(offset) + bytes.count), with: bytes)
        }
        func synchronize() throws {
            if failFlush { throw USBStorageError.io }
            flushes += 1
        }
    }

    private func le(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }
    private func cbw(_ cdb: [UInt8], count: UInt32 = 0, input: Bool = false) -> [UInt8] {
        le(0x43425355) + le(0x12345678) + le(count) + [input ? 0x80 : 0, 0, UInt8(cdb.count)]
            + cdb + [UInt8](repeating: 0, count: 16 - cdb.count)
    }
    private func csw(_ status: UInt8 = 0, residue: UInt32 = 0) -> USBMassStorage.Packet {
        .data(le(0x53425355) + le(0x12345678) + le(residue) + [status])
    }
    private func rw(_ opcode: UInt8, lba: UInt8 = 0, blocks: UInt8 = 1) -> [UInt8] {
        [opcode, 0, 0, 0, 0, lba, 0, 0, blocks, 0]
    }
    private func sense(_ device: USBMassStorage, key: UInt8, asc: UInt8) {
        XCTAssertEqual(device.bulkOut(cbw([3, 0, 0, 0, 18, 0], count: 18, input: true)), .ack)
        guard case .data(let bytes) = device.bulkIn() else { return XCTFail("No sense data") }
        XCTAssertEqual(bytes.count, 18)
        XCTAssertEqual(bytes[2], key); XCTAssertEqual(bytes[12], asc)
        XCTAssertEqual(device.bulkIn(), csw())
    }

    func testInquiryAndCapacity() throws {
        let device = try USBMassStorage(medium: Medium())
        XCTAssertEqual(device.bulkOut(cbw([0x12, 0, 0, 0, 36, 0], count: 36, input: true)), .ack)
        guard case .data(let bytes) = device.bulkIn() else { return XCTFail("No inquiry") }
        XCTAssertEqual(bytes.count, 36)
        XCTAssertEqual(Array(bytes[8..<16]), Array("BeigeBox".utf8))
        XCTAssertEqual(device.bulkIn(), csw())
        XCTAssertEqual(device.bulkOut(cbw([0x25] + Array(repeating: 0, count: 9), count: 8, input: true)), .ack)
        XCTAssertEqual(device.bulkIn(), .data([0, 0, 0, 1, 0, 0, 2, 0]))
        XCTAssertEqual(device.bulkIn(), csw())
        XCTAssertEqual(device.bulkIn(), .nak)
    }

    func testWriteReadAndFlush() throws {
        let medium = Medium(), pattern = [UInt8](repeating: 0xA5, count: 64)
        let device = try USBMassStorage(medium: medium)
        XCTAssertEqual(device.bulkOut(cbw(rw(0x2A, lba: 1), count: 512)), .ack)
        for _ in 0..<7 { XCTAssertEqual(device.bulkOut(pattern), .ack) }
        XCTAssertEqual(medium.writes, 0)
        XCTAssertEqual(device.bulkOut(pattern), .ack)
        XCTAssertEqual(device.bulkIn(), csw())
        XCTAssertEqual(medium.writes, 1); XCTAssertEqual(medium.flushes, 1)
        XCTAssertEqual(Array(medium.bytes.prefix(512)), Array(repeating: 0, count: 512))
        XCTAssertEqual(device.bulkOut(cbw(rw(0x28, lba: 1), count: 512, input: true)), .ack)
        for _ in 0..<8 { XCTAssertEqual(device.bulkIn(), .data(pattern)) }
        XCTAssertEqual(device.bulkIn(), csw())
        XCTAssertEqual(device.bulkOut(cbw([0x35] + Array(repeating: 0, count: 9))), .ack)
        XCTAssertEqual(device.bulkIn(), csw()); XCTAssertEqual(medium.flushes, 2)
    }

    func testResetDropsIncompleteWrite() throws {
        let medium = Medium(), device = try USBMassStorage(medium: medium)
        XCTAssertEqual(device.bulkOut(cbw(rw(0x2A), count: 512)), .ack)
        XCTAssertEqual(device.bulkOut(Array(repeating: 1, count: 64)), .ack)
        device.bulkOnlyReset()
        XCTAssertEqual(medium.writes, 0)
        XCTAssertEqual(device.bulkOut(cbw([0, 0, 0, 0, 0, 0])), .ack)
        XCTAssertEqual(device.bulkIn(), csw())
    }

    func testMalformedWrapperNeedsResetThenClearBothHalts() throws {
        let device = try USBMassStorage(medium: Medium())
        XCTAssertEqual(device.bulkOut([0]), .stall)
        device.clearHalt(input: true); device.clearHalt(input: false)
        XCTAssertEqual(device.bulkIn(), .stall)
        XCTAssertEqual(device.bulkOut(cbw([0, 0, 0, 0, 0, 0])), .stall)
        device.bulkOnlyReset()
        XCTAssertTrue(device.inputHalted); XCTAssertTrue(device.outputHalted)
        device.clearHalt(input: true); device.clearHalt(input: false)
        XCTAssertEqual(device.bulkOut(cbw([0, 0, 0, 0, 0, 0])), .ack)
        XCTAssertEqual(device.bulkIn(), csw())
    }

    func testWrongDirectionAndShortHostLengthDoNotWrite() throws {
        for input in [true, false] {
            let medium = Medium(), device = try USBMassStorage(medium: medium)
            XCTAssertEqual(device.bulkOut(cbw(rw(0x2A), count: input ? 512 : 64, input: input)), .ack)
            device.clearHalt(input: input)
            XCTAssertEqual(device.bulkIn(), csw(2, residue: input ? 512 : 64))
            XCTAssertTrue(device.recoveryRequired)
            XCTAssertEqual(device.bulkOut(cbw([0, 0, 0, 0, 0, 0])), .nak)
            XCTAssertEqual(medium.writes, 0)
        }
    }

    func testEarlyShortWriteDoesNotCommit() throws {
        let medium = Medium(), device = try USBMassStorage(medium: medium)
        XCTAssertEqual(device.bulkOut(cbw(rw(0x2A), count: 512)), .ack)
        XCTAssertEqual(device.bulkOut([1, 2]), .stall)
        XCTAssertEqual(device.bulkIn(), csw(2, residue: 512))
        XCTAssertEqual(medium.writes, 0)
    }

    func testExcessInputAndOutputHaveResidue() throws {
        let medium = Medium(), device = try USBMassStorage(medium: medium)
        XCTAssertEqual(device.bulkOut(cbw(rw(0x28), count: 1024, input: true)), .ack)
        for _ in 0..<8 { XCTAssertEqual(device.bulkIn(), .data(Array(repeating: 0, count: 64))) }
        XCTAssertEqual(device.bulkIn(), .stall)
        device.clearHalt(input: true)
        XCTAssertEqual(device.bulkIn(), csw(residue: 512))
        XCTAssertEqual(device.bulkOut(cbw(rw(0x2A), count: 1024)), .ack)
        for _ in 0..<8 { XCTAssertEqual(device.bulkOut(Array(repeating: 7, count: 64)), .ack) }
        XCTAssertEqual(device.bulkOut([7]), .stall)
        device.clearHalt(input: false)
        XCTAssertEqual(device.bulkIn(), csw(residue: 512))
        XCTAssertEqual(medium.writes, 1)
    }

    func testBoundsReadOnlyAndUnknownCommandSense() throws {
        let medium = Medium(), device = try USBMassStorage(medium: medium)
        XCTAssertEqual(device.bulkOut(cbw(rw(0x28, lba: 2), count: 512, input: true)), .ack)
        device.clearHalt(input: true)
        XCTAssertEqual(device.bulkIn(), csw(1, residue: 512))
        sense(device, key: 5, asc: 0x21)
        medium.readOnly = true
        XCTAssertEqual(device.bulkOut(cbw(rw(0x2A), count: 512)), .ack)
        device.clearHalt(input: false)
        XCTAssertEqual(device.bulkIn(), csw(1, residue: 512))
        sense(device, key: 7, asc: 0x27)
        XCTAssertEqual(device.bulkOut(cbw([0xFF])), .ack)
        XCTAssertEqual(device.bulkIn(), csw(1))
        sense(device, key: 5, asc: 0x20)
        sense(device, key: 0, asc: 0)
    }

    func testIOFailuresNeverReturnSuccess() throws {
        for failure in 0..<3 {
            let medium = Medium(), device = try USBMassStorage(medium: medium)
            medium.failRead = failure == 0; medium.failWrite = failure == 1; medium.failFlush = failure == 2
            let input = failure == 0
            XCTAssertEqual(device.bulkOut(cbw(rw(input ? 0x28 : 0x2A), count: 512, input: input)), .ack)
            if input { device.clearHalt(input: true) }
            else { for _ in 0..<8 { XCTAssertEqual(device.bulkOut(Array(repeating: 1, count: 64)), .ack) } }
            XCTAssertEqual(device.bulkIn(), csw(1, residue: 512))
            sense(device, key: 3, asc: input ? 0x11 : 0x0C)
        }
    }

    func testImageRoundTripAndSafetyChecks() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let link = url.appendingPathExtension("link")
        try Data(repeating: 0, count: 1024).write(to: url)
        defer { try? FileManager.default.removeItem(at: link); try? FileManager.default.removeItem(at: url) }
        do {
            let image = try USBStorageImage(url: url)
            XCTAssertThrowsError(try USBStorageImage(url: url))
            try image.write(offset: 512, bytes: Array(repeating: 0x5A, count: 512))
            try image.synchronize()
            XCTAssertEqual(try image.read(offset: 512, count: 512), Array(repeating: 0x5A, count: 512))
            XCTAssertThrowsError(try image.write(offset: 1024, bytes: [1]))
            XCTAssertThrowsError(try image.read(offset: UInt64.max, count: 1))
            XCTAssertThrowsError(try image.read(offset: 0, count: -1))
        }
        do {
            let image = try USBStorageImage(url: url, readOnly: true)
            XCTAssertThrowsError(try image.write(offset: 0, bytes: [1]))
            XCTAssertEqual(try image.read(offset: 512, count: 1), [0x5A])
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertThrowsError(try USBStorageImage(url: link))
        XCTAssertThrowsError(try USBStorageImage(url: URL(fileURLWithPath: "/dev/null")))
        try Data(repeating: 0, count: 513).write(to: url)
        XCTAssertThrowsError(try USBStorageImage(url: url))
    }
}
