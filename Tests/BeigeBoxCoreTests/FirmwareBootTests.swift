import Foundation
import XCTest
@testable import BeigeBoxCore

final class FirmwareBootTests: XCTestCase {
    private func word(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
    }

    private func string(_ bytes: [UInt8], _ index: Int) -> String {
        let descriptor = 0x1800 + 52 + index * 4
        let start = word(bytes, descriptor), length = word(bytes, descriptor + 2)
        return String(decoding: bytes[start..<start + length], as: UTF8.self)
    }

    func testBootVariablesAndChecksum() throws {
        let device = "scsi-int/sd@3:9,\\\\:tbxi"
        let heathrow = Heathrow()
        heathrow.nvram[0x1400] = 0xAB
        try heathrow.configureFirmwareBoot(device: device, file: "-v rd=sd0")
        let bytes = heathrow.nvram
        XCTAssertEqual(word(bytes, 0x1800), 0x1275)
        XCTAssertEqual(bytes[0x1802], 5)
        XCTAssertEqual(bytes[0x1803], 8)
        XCTAssertEqual(bytes[0x180C], 0x20)
        XCTAssertEqual(string(bytes, 0), device)
        XCTAssertEqual(string(bytes, 1), "-v rd=sd0")
        XCTAssertEqual(string(bytes, 4), "kbd")
        XCTAssertEqual(string(bytes, 5), "screen")
        XCTAssertEqual(string(bytes, 9), "boot")
        XCTAssertEqual(bytes[0x1400], 0xAB)
        let sum = stride(from: 0x1800, to: 0x2000, by: 2).reduce(0) { $0 + word(bytes, $1) }
        XCTAssertEqual(sum % 0xFFFF, 0)
        XCTAssertEqual(word(bytes, 0x1806), 0x185C)
        XCTAssertGreaterThanOrEqual(word(bytes, 0x1808), 0x185C)
        heathrow.reset()
        XCTAssertEqual(heathrow.nvram, bytes)
    }

    func testInvalidSettingsDoNotChangeNVRAM() throws {
        let heathrow = Heathrow()
        let original = heathrow.nvram
        for device in ["", "bad\0path", "nonascii-é", String(repeating: "x", count: 1957)] {
            XCTAssertThrowsError(try heathrow.configureFirmwareBoot(device: device))
            XCTAssertEqual(heathrow.nvram, original)
        }
        XCTAssertThrowsError(try heathrow.configureFirmwareBoot(device: "scsi-int/sd@3:9", command: "bad\0command"))
        XCTAssertEqual(heathrow.nvram, original)
    }

    func testFirmwareDefaultsMatchROM() throws {
        guard let romPath = ProcessInfo.processInfo.environment["BEIGEBOX_BOOT_ROM"] else {
            throw XCTSkip("Requires local Beige G3 v3 ROM")
        }
        let machine = try Machine(rom: Array(Data(contentsOf: URL(fileURLWithPath: romPath))), ramSize: 256 << 20)
        machine.compilesBlocks = true
        try machine.run(200_000_000)
        let generated = Heathrow()
        try generated.configureFirmwareBoot(device: "/AAPL,ROM")
        XCTAssertEqual(Array(generated.nvram[0x1800..<0x1804]), Array(machine.heathrow.nvram[0x1800..<0x1804]))
        XCTAssertEqual(Array(generated.nvram[0x180C..<0x1834]), Array(machine.heathrow.nvram[0x180C..<0x1834]))
    }
}
