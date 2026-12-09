import XCTest
import BeigeBoxCore

/// The "BeigeBox HD" display's modes are three of the driver's own mode records, re-aimed in
/// guest RAM. The records here are the bytes found in a `78F57389` boot (RAM 0x6212C,
/// 0x62204 and 0x6224C, 2026-12-09); the ROM is test scaffolding (every word is "branch to
/// self"), not a Mac ROM.
final class DisplayModePatchTests: XCTestCase {
    /// 1024×768 at 75 Hz, 1280×1024 at 75 Hz and 1600×1200 at 60 Hz: mode, Apple timing ID,
    /// refresh, flags, pixel clock, then the horizontal and vertical timings.
    private let records: [[UInt8]] = [
        [0x00, 0x00, 0x00, 0x46, 0x00, 0x00, 0x00, 0xCC, 0x00, 0x4B, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00,
         0x1E, 0xC3, 0x04, 0x00, 0x05, 0x20, 0x00, 0x10, 0x00, 0x60, 0x03, 0x00, 0x03, 0x20, 0x00, 0x01, 0x00, 0x03],
        [0x00, 0x00, 0x00, 0x55, 0x00, 0x00, 0x01, 0x06, 0x00, 0x4B, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00,
         0x34, 0xBC, 0x05, 0x00, 0x06, 0x98, 0x00, 0x10, 0x00, 0x90, 0x04, 0x00, 0x04, 0x2A, 0x00, 0x01, 0x00, 0x03],
        [0x00, 0x00, 0x00, 0x5A, 0x00, 0x00, 0x01, 0x18, 0x00, 0x3C, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
         0x3F, 0x48, 0x06, 0x40, 0x08, 0x70, 0x00, 0x40, 0x00, 0xC0, 0x04, 0xB0, 0x04, 0xE2, 0x00, 0x01, 0x00, 0x03],
    ]

    private func field(_ ram: UnsafeMutablePointer<UInt8>, _ at: Int) -> Int { Int(ram[at]) << 8 | Int(ram[at + 1]) }

    /// What the driver reports for a mode comes from its record: size from bytes 20 and 28,
    /// rate from byte 8. Each record keeps its mode number and timing ID and takes the HD
    /// size, a 60 Hz rate and timings that hold that size.
    func testRecordsTakeTheirHDSizeAndRateAndKeepTheirIdentity() {
        let size = 1 << 16
        let ram = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { ram.deallocate() }
        ram.initialize(repeating: 0xEE, count: size)
        for (k, record) in records.enumerated() { for (b, byte) in record.enumerated() { ram[0x1000 + k * 36 + b] = byte } }
        XCTAssertEqual(DisplayModePatch.patch(ram: ram, size: size).count, 3)
        let expected = [(960, 540, 4320), (1280, 720, 7425), (1920, 1080, 18000)]
        for (k, record) in records.enumerated() {
            let at = 0x1000 + k * 36
            XCTAssertEqual((0..<8).map { ram[at + $0] }, Array(record[0..<8]))     // mode and timing ID
            XCTAssertEqual(field(ram, at + 8), 60)                                  // refresh
            XCTAssertEqual((10..<16).map { ram[at + $0] }, Array(record[10..<16]))  // flags
            XCTAssertEqual(field(ram, at + 18), expected[k].2)                      // pixel clock, 10 kHz
            XCTAssertEqual(field(ram, at + 20), expected[k].0)
            XCTAssertEqual(field(ram, at + 28), expected[k].1)
            XCTAssertGreaterThan(field(ram, at + 22), expected[k].0)                // totals hold the picture
            XCTAssertGreaterThan(field(ram, at + 30), expected[k].1)
        }
        XCTAssertEqual(ram[0x1000 - 1], 0xEE)
        XCTAssertEqual(ram[0x1000 + 3 * 36], 0xEE)
        // A re-aimed record is not found again.
        XCTAssertEqual(DisplayModePatch.patch(ram: ram, size: size), [])
    }

    /// A record with the same timings under another timing ID is not the one it looks like.
    func testARecordWithAnotherTimingIDIsLeftAlone() {
        let size = 4096
        let ram = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { ram.deallocate() }
        ram.initialize(repeating: 0, count: size)
        var record = records[2]
        record[7] = 0x1A
        for (b, byte) in record.enumerated() { ram[256 + b] = byte }
        XCTAssertEqual(DisplayModePatch.patch(ram: ram, size: size), [])
        XCTAssertEqual((0..<36).map { ram[256 + $0] }, record)
    }

    /// The machine re-aims the records when the driver reads MEM_CNTL, the first thing it
    /// does, and only while the HD display is the attached one.
    func testMachinePatchesOnTheMemCntlReadOnlyForTheHDDisplay() throws {
        let rom = (0..<(MemoryBus.romSize / 4)).flatMap { _ in [UInt8]([0x48, 0, 0, 0]) }
        for hd in [false, true] {
            let machine = try Machine(rom: rom, ramSize: 1 << 20)
            machine.displayModes = hd ? DisplayModePatch.hd : []
            try machine.video.write(offset: 0x10, width: 4, value: UInt32(0x8100_0000).byteSwapped)
            try machine.video.write(offset: 0x04, width: 2, value: 0x0200) // memory space
            for (b, byte) in records[2].enumerated() { machine.bus.ramPointer[0x6224C + b] = byte }
            _ = try machine.video.memoryRead(0x817F_FCB0, width: 1)
            XCTAssertEqual(machine.displayModePatches.count, hd ? 1 : 0)
            XCTAssertEqual(try machine.bus.read(0x6224C + 20, width: 2), hd ? 1920 : 1600)
            XCTAssertEqual(try machine.bus.read(0x6224C + 28, width: 2), hd ? 1080 : 1200)
            XCTAssertEqual(machine.diagnostics().contains("DIAG HD mode: 1920x1080"), hd)
        }
    }

    /// A mode record as the driver holds it: mode, Apple timing ID, refresh, flags, pixel clock
    /// (10 kHz), then hActive, hTotal, hSyncOffset, hSyncWidth and the same four vertically.
    private func record(mode: Int, id: Int, refresh: Int, flag: UInt8, _ timing: [Int]) -> [UInt8] {
        [0, 0, 0, UInt8(mode), 0, 0, UInt8(id >> 8), UInt8(id & 0xFF), 0, UInt8(refresh), 0, 0, 0, flag, 0, 0, 0, 0]
            + timing.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }

    /// The XHD display keeps 1024×768, 1280×1024 and 1600×1200 and borrows four records whose
    /// size stays available at another rate. Records as found in a `78F57389` boot
    /// (RAM 0x6212C–0x622B8, 2026-12-09).
    func testXHDBorrowsOnlyRatesItsSizesCanSpare() {
        let kept = [record(mode: 70, id: 204, refresh: 75, flag: 3, [7875, 1024, 1312, 16, 96, 768, 800, 1, 3]),
                    record(mode: 85, id: 262, refresh: 75, flag: 3, [13500, 1280, 1688, 16, 144, 1024, 1066, 1, 3]),
                    record(mode: 90, id: 280, refresh: 60, flag: 0, [16200, 1600, 2160, 64, 192, 1200, 1250, 1, 3]),
                    record(mode: 105, id: 286, refresh: 75, flag: 0, [20250, 1600, 2160, 64, 192, 1200, 1250, 1, 3])]
        let borrowed = [record(mode: 155, id: 208, refresh: 85, flag: 3, [9450, 1024, 1376, 48, 96, 768, 808, 1, 3]),
                        record(mode: 80, id: 260, refresh: 60, flag: 3, [10800, 1280, 1688, 48, 112, 1024, 1066, 1, 3]),
                        record(mode: 95, id: 282, refresh: 65, flag: 0, [17550, 1600, 2160, 64, 192, 1200, 1250, 1, 3]),
                        record(mode: 100, id: 284, refresh: 70, flag: 0, [18900, 1600, 2160, 64, 192, 1200, 1250, 1, 3])]
        let size = 1 << 16
        let ram = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { ram.deallocate() }
        ram.initialize(repeating: 0xEE, count: size)
        for (k, bytes) in (kept + borrowed).enumerated() { for (b, byte) in bytes.enumerated() { ram[0x2000 + k * 36 + b] = byte } }
        // The HD display's records are none of the borrowed ones, and the reverse.
        XCTAssertEqual(DisplayModePatch.patch(ram: ram, size: size, modes: DisplayModePatch.xhd).count, 4)
        for (k, bytes) in kept.enumerated() { XCTAssertEqual((0..<36).map { ram[0x2000 + k * 36 + $0] }, bytes) }
        let expected = [(960, 540), (1280, 720), (1920, 1080), (1920, 1200)]
        for (k, bytes) in borrowed.enumerated() {
            let at = 0x2000 + (kept.count + k) * 36
            XCTAssertEqual((0..<8).map { ram[at + $0] }, Array(bytes[0..<8]))   // mode and timing ID
            XCTAssertEqual(field(ram, at + 8), 60)
            XCTAssertEqual([field(ram, at + 20), field(ram, at + 28)], [expected[k].0, expected[k].1])
            XCTAssertGreaterThan(field(ram, at + 22), expected[k].0)
            XCTAssertGreaterThan(field(ram, at + 30), expected[k].1)
            // The clock is what the timing makes it, to a part in a thousand: hTotal × vTotal × 60 Hz.
            let clock = Double(field(ram, at + 22) * field(ram, at + 30) * 60) / 10_000
            XCTAssertEqual(Double(field(ram, at + 18)), clock, accuracy: clock / 1000)
        }
        // 1920×1200 would need 8.8 MiB in millions, more than the processor can address, so
        // its clock is past the driver's limit for four bytes a pixel and within it for two;
        // 1920×1080 (7.9 MiB) is within the limit for four.
        let wide = 0x2000 + 7 * 36, full = 0x2000 + 6 * 36
        XCTAssertGreaterThan(1920 * 1200 * 4, 8 << 20)
        XCTAssertEqual(Int(VideoMemoryPatch.bandwidth) / field(ram, wide + 18), 3)
        XCTAssertGreaterThanOrEqual(Int(VideoMemoryPatch.bandwidth) / field(ram, full + 18), 4)
        XCTAssertEqual(DisplayModePatch.patch(ram: ram, size: size, modes: DisplayModePatch.xhd), [])
    }
}
