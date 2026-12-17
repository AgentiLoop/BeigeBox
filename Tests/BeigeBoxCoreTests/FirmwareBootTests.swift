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

    func testVerboseBootPreservesPumaScriptAndOtherSettings() throws {
        let heathrow = Heathrow()
        try heathrow.configureFirmwareBoot(device: "ide0/@0:9", file: "kernel", command: "0 bootr -s")
        // Install an nvramrc in the free string area, as the installer does.
        let script = Array(": bootr 0d word count ;".utf8)
        let start = word(heathrow.nvram, 0x1808) - script.count
        heathrow.nvram.replaceSubrange(start..<start + script.count, with: script)
        let descriptor = 0x1800 + 52 + 8 * 4
        heathrow.nvram[descriptor] = UInt8(start >> 8)
        heathrow.nvram[descriptor + 1] = UInt8(truncatingIfNeeded: start)
        heathrow.nvram[descriptor + 2] = 0
        heathrow.nvram[descriptor + 3] = UInt8(script.count)
        heathrow.nvram[0x1400] = 0xAB
        let original = heathrow.nvram
        for enabled in [true, true, false, false] {
            try heathrow.configureVerboseBoot(enabled)
            XCTAssertEqual(string(heathrow.nvram, 9), enabled ? "0 bootr -s -v" : "0 bootr -s")
            for index in 0..<9 { XCTAssertEqual(string(heathrow.nvram, index), string(original, index)) }
            XCTAssertEqual(Array(heathrow.nvram[..<0x1800]), Array(original[..<0x1800]))
            XCTAssertEqual(Array(heathrow.nvram[0x180C..<0x1834]), Array(original[0x180C..<0x1834]))
            let sum = stride(from: 0x1800, to: 0x2000, by: 2).reduce(0) { $0 + word(heathrow.nvram, $1) }
            XCTAssertEqual(sum % 0xFFFF, 0)
        }
    }

    func testVerboseBootFileArgumentsAndInvalidNVRAM() throws {
        let heathrow = Heathrow()
        XCTAssertThrowsError(try heathrow.configureVerboseBoot(true))
        let blank = heathrow.nvram
        try heathrow.configureVerboseBoot(false)
        XCTAssertEqual(heathrow.nvram, blank)
        try heathrow.configureFirmwareBoot(device: "ide1/@0:9", file: "kernel -v -s rd=sd0")
        try heathrow.configureVerboseBoot(false)
        XCTAssertEqual(string(heathrow.nvram, 1), "kernel -s rd=sd0")
        XCTAssertEqual(string(heathrow.nvram, 9), "boot")
        try heathrow.configureVerboseBoot(true)
        XCTAssertEqual(string(heathrow.nvram, 1), "kernel -s rd=sd0 -v")
        heathrow.nvram[0x1834] = 0xFF
        let malformed = heathrow.nvram
        XCTAssertThrowsError(try heathrow.configureVerboseBoot(true))
        XCTAssertEqual(heathrow.nvram, malformed)
    }

    func testVerboseBootRejectsFullNVRAMWithoutChanges() throws {
        let heathrow = Heathrow()
        try heathrow.configureFirmwareBoot(device: "d", file: String(repeating: "x", count: 1934))
        let original = heathrow.nvram
        XCTAssertThrowsError(try heathrow.configureVerboseBoot(true))
        XCTAssertEqual(heathrow.nvram, original)
    }

    func testLocalROMStartupRAMTestSwitch() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["BEIGEBOX_RAM_TEST_ROM"] else {
            throw XCTSkip("Requires local Beige G3 v3 ROM")
        }
        let rom = Array(try Data(contentsOf: URL(fileURLWithPath: path)))
        // The v3 ROM reads the big-endian test mask at NVRAM 0x1040, then
        // branches around the diagnostic suite when it is zero.
        guard rom.count == MemoryBus.romSize,
              Array(rom[0x305E54..<0x305E58]) == [0x38, 0x60, 0x10, 0x40] else {
            throw XCTSkip("Startup decision addresses require the Beige G3 v3 ROM")
        }
        let machine = try Machine(rom: rom, ramSize: 64 << 20)
        if let path = env["BEIGEBOX_RAM_TEST_NVRAM"] {
            machine.heathrow.restoreNVRAM(Array(try Data(contentsOf: URL(fileURLWithPath: path))))
        }
        var reachedDecision = false
        for _ in 0..<200_000_000 {
            if machine.cpu.pc == 0xFFF0_5E60 { reachedDecision = true; break }
            try machine.run(1)
        }
        XCTAssertTrue(reachedDecision, String(format: "Cold boot must reach the ROM's diagnostic decision; stopped at %08X", machine.cpu.pc))
        guard reachedDecision else { return }
        XCTAssertEqual(machine.cpu.gpr[3], 0, "This startup configuration already disables the RAM diagnostic suite")
        try machine.run(2)
        XCTAssertEqual(machine.cpu.pc, 0xFFF0_5E68, "Zero mask takes the skip path")
        for _ in 0..<100 {
            if machine.cpu.pc == 0xFFF0_5EB0 { break }
            try machine.run(1)
        }
        XCTAssertEqual(machine.cpu.pc, 0xFFF0_5EB0, "Skip path bypasses the diagnostic calls")
        XCTAssertEqual(Array(machine.heathrow.nvram[0x1118..<0x111C]), [0, 0, 0, 0])

        machine.heathrow.nvram[0x1043] = 9
        machine.cpu.pc = 0xFFF0_5E54
        for _ in 0..<100 {
            if machine.cpu.pc == 0xFFF0_5E60 { break }
            try machine.run(1)
        }
        XCTAssertEqual(machine.cpu.gpr[3], 9)
        try machine.run(2)
        XCTAssertEqual(machine.cpu.pc, 0xFFF0_5E78, "Nonzero mask selects diagnostics instead")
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
