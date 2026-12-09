import XCTest
import BeigeBoxCore

/// The Mac OS ROM's Rage Pro driver sizes video memory from its own tables, which end at
/// 8 MiB. `VideoMemoryPatch` gives the last entry of those tables, in guest RAM, the card's
/// real size. The tables here are the bytes found in a `78F57389` boot (RAM 0x62938,
/// 2026-12-09); the ROM is test scaffolding (every word is "branch to self"), not a Mac ROM.
final class VideoMemoryPatchTests: XCTestCase {
    /// Sizes 512 KiB, 1, 2, 4, 6 and 8 MiB and two empty slots, then their MEM_SIZE codes.
    private let tables: [UInt8] = [
        0x00, 0x08, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00,
        0x00, 0x60, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x01, 0x03, 0x07, 0x09, 0x0B, 0xFF, 0xFF,
    ]

    private func plant(_ ram: UnsafeMutablePointer<UInt8>, at address: Int) {
        for (k, byte) in tables.enumerated() { ram[address + k] = byte }
    }

    func testLastEntryOfEveryCopyBecomesTheCardsSize() {
        let size = 1 << 16
        let ram = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { ram.deallocate() }
        ram.initialize(repeating: 0xEE, count: size)
        plant(ram, at: 0x1238)
        plant(ram, at: size - tables.count)
        let found = VideoMemoryPatch.patch(ram: ram, size: size, videoMemory: 16 << 20, code: 15)
        XCTAssertEqual(found, [0x1238, size - tables.count])
        for at in found {
            var expected = tables
            expected[20..<24] = [0x01, 0x00, 0x00, 0x00]  // 8 MiB entry -> 16 MiB
            expected[37] = 15                              // its MEM_SIZE code
            XCTAssertEqual((0..<tables.count).map { ram[at + $0] }, expected)
        }
        XCTAssertEqual(ram[0x1238 - 1], 0xEE)
        XCTAssertEqual(ram[0x1238 + tables.count], 0xEE)
        // A changed copy is not changed again.
        XCTAssertEqual(VideoMemoryPatch.patch(ram: ram, size: size, videoMemory: 16 << 20, code: 15), [])
    }

    func testACardOfEightMebibytesOrLessNeedsNothingChanged() {
        let size = 4096
        let ram = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { ram.deallocate() }
        ram.initialize(repeating: 0, count: size)
        plant(ram, at: 64)
        XCTAssertEqual(VideoMemoryPatch.patch(ram: ram, size: size, videoMemory: 8 << 20, code: 11), [])
        XCTAssertEqual((0..<tables.count).map { ram[64 + $0] }, tables)
    }

    /// The driver reads MEM_CNTL before it looks at its tables, so that read is when the
    /// machine changes them; other registers leave guest memory alone.
    func testReadingTheSizeByteOfMemCntlPatchesGuestMemory() throws {
        let rom = (0..<(MemoryBus.romSize / 4)).flatMap { _ in [UInt8]([0x48, 0, 0, 0]) }
        let machine = try Machine(rom: rom, ramSize: 1 << 20)
        try machine.video.write(offset: 0x10, width: 4, value: UInt32(0x8100_0000).byteSwapped)
        try machine.video.write(offset: 0x04, width: 2, value: 0x0200) // memory space
        plant(machine.bus.ramPointer, at: 0x62938)
        _ = try machine.video.memoryRead(0x817F_FCB1, width: 1)
        _ = try machine.video.memoryRead(0x817F_FCE0, width: 4)
        XCTAssertEqual(machine.videoMemoryPatches, [])
        XCTAssertEqual(try machine.video.memoryRead(0x817F_FCB0, width: 1), 15)
        XCTAssertEqual(machine.videoMemoryPatches, [0x62938])
        XCTAssertEqual(try machine.bus.read(0x62938 + 20), UInt32(ATIRage.vramSize))
        XCTAssertEqual(machine.bus.ramPointer[0x62938 + 37], 15)
        XCTAssertTrue(machine.diagnostics().contains("driver size tables patched at 0x00062938"))
    }

    /// The driver's depth limit by memory type, as found at RAM 0x62764 in a `78F57389` boot:
    /// pixel clock (10 kHz) × bytes per pixel. SGRAM's 75600 allows millions of colours up to
    /// 189 MHz, which leaves 1600×1200 at 75 Hz (202.50 MHz) at thousands.
    private let limits: [UInt8] = [
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x5A, 0xA0, 0x00, 0x00, 0x5A, 0xA0, 0x00, 0x00, 0x5A, 0xA0,
        0x00, 0x01, 0x27, 0x50, 0x00, 0x01, 0x27, 0x50, 0x00, 0x01, 0x27, 0x50, 0x00, 0x00, 0xA8, 0xC0,
    ]

    func testDepthLimitOfTheCardsMemoryTypeAllowsMillionsAtEveryPixelClock() throws {
        let rom = (0..<(MemoryBus.romSize / 4)).flatMap { _ in [UInt8]([0x48, 0, 0, 0]) }
        let machine = try Machine(rom: rom, ramSize: 1 << 20)
        try machine.video.write(offset: 0x10, width: 4, value: UInt32(0x8100_0000).byteSwapped)
        try machine.video.write(offset: 0x04, width: 2, value: 0x0200) // memory space
        for (k, byte) in limits.enumerated() { machine.bus.ramPointer[0x62764 + k] = byte }
        XCTAssertEqual(try machine.video.memoryRead(0x817F_FCE4, width: 1) & 7, 5) // CONFIG_STAT0: SGRAM
        _ = try machine.video.memoryRead(0x817F_FCB0, width: 1)
        XCTAssertEqual(machine.videoBandwidthPatches, [0x62764])
        // Only type 5's entry changes, and 1600×1200 at 75 Hz now gets four bytes a pixel.
        for type in 0..<8 where type != 5 {
            XCTAssertEqual((0..<4).map { machine.bus.ramPointer[0x62764 + type * 4 + $0] }, Array(limits[(type * 4)..<(type * 4 + 4)]))
        }
        let limit = try machine.bus.read(0x62764 + 5 * 4)
        XCTAssertEqual(limit, 86400)
        XCTAssertEqual(75600 / 20250, 3)
        XCTAssertGreaterThanOrEqual(limit / 20250, 4)
        _ = try machine.video.memoryRead(0x817F_FCB0, width: 1)
        XCTAssertEqual(machine.videoBandwidthPatches, [0x62764])
        XCTAssertTrue(machine.diagnostics().contains("depth limit table at 0x00062764"))
    }
}
