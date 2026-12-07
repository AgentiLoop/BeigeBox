import XCTest
@testable import BeigeBoxCore

final class BlockImageIOTests: XCTestCase {
    func testPositionalReadsWritesAndZeroPadding() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) }).write(to: url)
        let image = try BlockImage(url: url, readOnly: false)
        XCTAssertEqual(image.read(4088, 16), Array(248...255).map(UInt8.init) + [UInt8](repeating: 0, count: 8))
        XCTAssertEqual(image.read(4096, 8), [UInt8](repeating: 0, count: 8))
        XCTAssertEqual(image.read(7, 0), [])
        image.write(1024, [1, 2, 3, 4])
        image.write(0, [9, 8])
        XCTAssertEqual(image.read(1023, 6), [255, 1, 2, 3, 4, 4])
        XCTAssertEqual(image.read(0, 4), [9, 8, 2, 3])
        image.write(4095, [7, 7])
        XCTAssertEqual(image.read(4095, 1), [255])
        let readOnly = try BlockImage(url: url, readOnly: true)
        readOnly.write(0, [0, 0])
        XCTAssertEqual(readOnly.read(0, 2), [9, 8])
    }

    func testSectorIOCost() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 0, count: 1 << 20).write(to: url)
        let image = try BlockImage(url: url, readOnly: false)
        let sector = [UInt8](repeating: 0x5A, count: 512)
        let start = DispatchTime.now().uptimeNanoseconds
        for n in 0..<10000 { image.write(UInt64(n % 2048 * 512), sector) }
        let written = DispatchTime.now().uptimeNanoseconds
        var checksum = 0
        for n in 0..<10000 { checksum += Int(image.read(UInt64(n % 2048 * 512), 512)[0]) }
        let read = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(checksum, 900000)
        print("Disk 10k sector writes: \(Double(written - start) / 1e6) ms; reads: \(Double(read - written) / 1e6) ms")
    }
}
