import XCTest
@testable import BeigeBoxCore

final class UniNorthAGPTests: XCTestCase {
    private func machine() throws -> Machine {
        let m = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 22)
        try m.selectDisplay(.radeon7000AGP)
        return m
    }
    /// AppleMacRiscPCI's access: stwbrx address, lwbrx/stwbrx data at offset & 4.
    private func config(_ m: Machine, device: Int, _ offset: UInt32) throws -> UInt32 {
        try m.bus.write(UniNorthAGP.configAddress, value: (UInt32(1) << device | offset).byteSwapped)
        return try m.bus.read(UniNorthAGP.configData + (offset & 4)).byteSwapped
    }
    private func configure(_ m: Machine, device: Int, _ offset: UInt32, _ value: UInt32) throws {
        try m.bus.write(UniNorthAGP.configAddress, value: (UInt32(1) << device | offset).byteSwapped)
        try m.bus.write(UniNorthAGP.configData + (offset & 4), value: value.byteSwapped)
    }

    func testBridgeAndCardIdentityWithAGPCapabilities() throws {
        let m = try machine()
        XCTAssertEqual(try config(m, device: 11, 0), 0x0020_106B)
        XCTAssertEqual(try config(m, device: 11, 0x34), 0x80)
        XCTAssertEqual(try config(m, device: 11, 0x80) & 0xFF, 2)
        XCTAssertEqual(try config(m, device: 11, 0x48), 1 << 27) // window 0xB0000000
        XCTAssertEqual(try config(m, device: 16, 0), 0x5159_1002)
        XCTAssertNotEqual(try config(m, device: 16, 4) & 0x10_0000, 0)
        XCTAssertEqual(try config(m, device: 16, 0x34), 0x58)
        XCTAssertEqual(try config(m, device: 16, 0x58) & 0xFF, 2)
        XCTAssertEqual(try config(m, device: 12, 0), 0xFFFF_FFFF)
        XCTAssertNil(m.rage128Pro)
    }

    func testAGPCommandLatchesInBothFunctions() throws {
        let m = try machine()
        try configure(m, device: 11, 0x88, 0x1F00_0304)
        try configure(m, device: 16, 0x60, 0x1F00_0304)
        XCTAssertEqual(try config(m, device: 11, 0x88), 0x1F00_0304)
        XCTAssertEqual(try config(m, device: 16, 0x60), 0x1F00_0304)
    }

    func testGARTTranslatesApertureThroughLittleEndianEntries() throws {
        let m = try machine()
        let bridge = try XCTUnwrap(m.uniNorth)
        let table: UInt32 = 0x10_0000
        // Entry 2 -> physical page 0x00203000, written as AppleMacRiscAGP does (little-endian | 1).
        try m.bus.write(table + 8, value: (UInt32(0x0020_3000) | 1).byteSwapped)
        try configure(m, device: 11, 0x90, 0)
        try configure(m, device: 11, 0x8C, table | 8)          // 32 MiB aperture
        XCTAssertThrowsError(try bridge.translate(0x2010))      // GART not enabled
        try configure(m, device: 11, 0x94, 0x100)
        XCTAssertEqual(try bridge.translate(0x2010), 0x0020_3010)
        XCTAssertThrowsError(try bridge.translate(0x1000))      // invalid entry
        XCTAssertThrowsError(try bridge.translate(0x0200_0000)) // past aperture
    }
}
