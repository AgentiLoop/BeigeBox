import XCTest
@testable import BeigeBoxCore

final class ATAPITOCTests: XCTestCase {
    func testFullTOCAndLegacyFormatSelection() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("toc-\(UUID().uuidString).img")
        try BlockImage.createBlank(url: url, mebibytes: 16)
        defer { try? FileManager.default.removeItem(at: url) }
        let channel = ATAChannel()
        let device = ATADevice(kind: .cdrom, image: try BlockImage(url: url, readOnly: true))
        channel.devices[0] = device
        channel.reset()
        device.mediaChanged = false
        func readTOC(format: UInt8, legacy: UInt8 = 0, track: UInt8 = 0, allocation: UInt8 = 48) -> [UInt8] {
            channel.write(register: 4, width: 1, value: 128)
            channel.write(register: 5, width: 1, value: 0)
            channel.write(register: 7, width: 1, value: 0xA0)
            let packet: [UInt8] = [0x43, 2, format, 0, 0, 0, track, 0, allocation, legacy, 0, 0]
            for i in stride(from: 0, to: 12, by: 2) {
                channel.writeDataWord(UInt16(packet[i]) | UInt16(packet[i + 1]) << 8)
            }
            let length = Int(channel.cylinderLow) | Int(channel.cylinderHigh) << 8
            var bytes: [UInt8] = []
            for _ in 0..<(length / 2) {
                let word = channel.readDataWord()
                bytes += [UInt8(word & 0xFF), UInt8(word >> 8)]
            }
            XCTAssertEqual(channel.status[0], 0x50)
            XCTAssertEqual(channel.count, 3)
            return bytes
        }
        let full = readTOC(format: 2)
        XCTAssertEqual(full.count, 48)
        XCTAssertEqual(Array(full.prefix(4)), [0, 46, 1, 1])
        XCTAssertEqual([full[7], full[18], full[29], full[40]], [0xA0, 0xA1, 0xA2, 1])
        XCTAssertEqual(Array(full[12...14]), [1, 0, 0])
        XCTAssertEqual(Array(full[23...25]), [1, 0, 0])
        XCTAssertEqual(Array(full[34...36]), [1, 51, 17])
        XCTAssertEqual(Array(full[45...47]), [0, 2, 0])
        XCTAssertEqual(readTOC(format: 0, legacy: 0x80), full)
        XCTAssertEqual(readTOC(format: 0, legacy: 0x80, allocation: 4), [0, 46, 1, 1])
        XCTAssertEqual(readTOC(format: 0), [0, 18, 1, 1, 0, 0x14, 1, 0, 0, 0, 2, 0, 0, 0x14, 0xAA, 0, 0, 1, 51, 17])
        XCTAssertEqual(readTOC(format: 0, track: 0xAA), [0, 10, 1, 1, 0, 0x14, 0xAA, 0, 0, 1, 51, 17])
        XCTAssertEqual(readTOC(format: 1), [0, 10, 1, 1, 0, 0x14, 1, 0, 0, 0, 2, 0])
    }
}
