import XCTest
@testable import BeigeBoxCore

/// The attached display: the EDID block the card's FCode publishes, and the CRTC at the
/// resolutions that block adds to the guest's list (measured 2026-12-07 in Monitors &
/// Sound: with the EDID the Mac OS ROM's Rage Pro driver offers up to 1600×1200 at 75 Hz,
/// without it only what the monitor sense code describes).
final class ATIDisplayTests: XCTestCase {
    private var video: ATIRage!

    override func setUpWithError() throws {
        video = ATIRage()
        try video.write(offset: 0x10, width: 4, value: UInt32(0x8100_0000).byteSwapped)
        try video.write(offset: 0x04, width: 2, value: 0x0200) // memory space
    }

    private func set(_ register: UInt32, _ value: UInt32) throws {
        try video.memoryWrite(0x817F_FC00 + register, width: 4, value: value.byteSwapped)
    }

    /// CRTC_H_TOTAL_DISP, CRTC_V_TOTAL_DISP, CRTC_OFF_PITCH and CRTC_GEN_CNTL for a
    /// screen that starts at the beginning of video memory, as the Mac OS driver sets them.
    private func programCRTC(width: Int, height: Int, depthCode: UInt32) throws {
        try set(0x00, UInt32(width / 8 - 1) << 16)
        try set(0x08, UInt32(height - 1) << 16)
        try set(0x14, UInt32(width / 8) << 22)
        try set(0x1C, 0x0200_0000 | depthCode << 8)
    }

    func testEDIDBlockDescribesAMultipleScanDisplay() {
        let edid = ATIRage.displayEDID
        XCTAssertEqual(edid.count, 128)
        XCTAssertEqual(Array(edid[0..<8]), [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])
        XCTAssertEqual(Array(edid[18..<20]), [1, 3])                       // EDID 1.3
        XCTAssertEqual(edid.reduce(0) { ($0 + Int($1)) & 0xFF }, 0)        // checksum
        // Established timings: 640×480 at 60/67/72/75 and 800×600 at 56/60; 800×600 at
        // 72/75, 832×624 at 75, 1024×768 at 60/70/75 and 1280×1024 at 75; 1152×870 at 75.
        XCTAssertEqual(Array(edid[35..<38]), [0x3F, 0xEF, 0x80])
        // Standard timings: 1600×1200 at 60 and 75 Hz are the pair the driver accepts
        // (horizontal pixels / 8 - 31 = 169, aspect 4:3, refresh - 60).
        XCTAssertTrue(stride(from: 38, to: 54, by: 2).contains { Array(edid[$0..<$0 + 2]) == [0xA9, 0x40] })
        XCTAssertTrue(stride(from: 38, to: 54, by: 2).contains { Array(edid[$0..<$0 + 2]) == [0xA9, 0x4F] })
        // First detailed timing: VESA 1600×1200 at 60 Hz, 162.00 MHz, 2160 × 1250 total.
        let detailed = Array(edid[54..<72])
        XCTAssertEqual(Int(detailed[0]) | Int(detailed[1]) << 8, 16200)
        XCTAssertEqual(Int(detailed[2]) | Int(detailed[4] >> 4) << 8, 1600)
        XCTAssertEqual(Int(detailed[5]) | Int(detailed[7] >> 4) << 8, 1200)
        // Fourth descriptor names the display, which Monitors & Sound shows as its title.
        XCTAssertEqual(Array(edid[108..<113]), [0, 0, 0, 0xFC, 0])
        XCTAssertTrue(String(decoding: edid[113..<124], as: UTF8.self).hasPrefix("BeigeBox 21"))
    }

    /// The HD display is a display of its own, and attaching it does not change the 21-inch
    /// one: two separate blocks, two names, two product codes, two shapes.
    func testHDDisplayIsASeparateBlockFromThe21InchOne() {
        let hd = ATIRage.hdDisplayEDID, inch21 = ATIRage.displayEDID
        XCTAssertEqual(hd.count, 128)
        XCTAssertEqual(Array(hd[0..<8]), [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])
        XCTAssertEqual(Array(hd[18..<20]), [1, 3])                        // EDID 1.3
        XCTAssertEqual(hd.reduce(0) { ($0 + Int($1)) & 0xFF }, 0)         // checksum
        XCTAssertNotEqual(hd, inch21)
        XCTAssertEqual(Array(hd[10..<12]), [0x02, 0x00])                  // product 2, not 1
        XCTAssertEqual(Array(inch21[10..<12]), [0x01, 0x00])
        XCTAssertEqual(Array(hd[21..<23]), [48, 27])                      // 16:9, not 48 × 30 cm
        XCTAssertEqual(Array(inch21[21..<23]), [48, 30])
        // Standard timings: 1920×1080, 1280×720 and 960×540 at 60 Hz, all aspect 16:9, and
        // the three 4:3/5:4 timings whose mode records carry them (DisplayModePatch).
        for timing: [UInt8] in [[0xD1, 0xC0], [0x81, 0xC0], [0x59, 0xC0], [0xA9, 0x40], [0x81, 0x8F], [0x61, 0x4F]] {
            XCTAssertTrue(stride(from: 38, to: 54, by: 2).contains { Array(hd[$0..<$0 + 2]) == timing },
                          "standard timing \(timing) missing")
        }
        // First detailed timing: CTA-861 1920×1080 at 60 Hz, 148.50 MHz.
        let detailed = Array(hd[54..<72])
        XCTAssertEqual(Int(detailed[0]) | Int(detailed[1]) << 8, 14850)
        XCTAssertEqual(Int(detailed[2]) | Int(detailed[4] >> 4) << 8, 1920)
        XCTAssertEqual(Int(detailed[5]) | Int(detailed[7] >> 4) << 8, 1080)
        // Each block names its own display; the 21-inch one still names itself.
        XCTAssertTrue(String(decoding: hd[113..<124], as: UTF8.self).hasPrefix("BeigeBox HD"))
        XCTAssertTrue(String(decoding: inch21[113..<124], as: UTF8.self).hasPrefix("BeigeBox 21"))
        // The default display is the 21-inch one.
        XCTAssertEqual(video.edid, inch21)
    }

    /// The XHD display is a third block: its own name, product code and 16:10 shape, with the
    /// 4:3 and 5:4 timings it means literally and the four whose records carry its wide sizes.
    func testXHDDisplayIsAThirdBlock() {
        let xhd = ATIRage.xhdDisplayEDID
        XCTAssertEqual(xhd.count, 128)
        XCTAssertEqual(Array(xhd[0..<8]), [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])
        XCTAssertEqual(Array(xhd[18..<20]), [1, 3])                       // EDID 1.3
        XCTAssertEqual(xhd.reduce(0) { ($0 + Int($1)) & 0xFF }, 0)        // checksum
        XCTAssertNotEqual(xhd, ATIRage.hdDisplayEDID)
        XCTAssertNotEqual(xhd, ATIRage.displayEDID)
        XCTAssertEqual(Array(xhd[10..<12]), [0x03, 0x00])                 // product 3
        XCTAssertEqual(Array(xhd[21..<23]), [52, 32])                     // 16:10
        // Established timings include 1024×768 at 60/70/75, 1280×1024 at 75 and 1152×870 at 75.
        XCTAssertEqual(Array(xhd[35..<38]), [0x3F, 0xEF, 0x80])
        // Standard timings: 1600×1200 at 60 and 75 Hz and 1280×960 at 75 Hz as themselves; then
        // 1600×1200 at 65 and 70 Hz, 1280×1024 at 60 Hz and 1024×768 at 85 Hz, whose records
        // run 1920×1080, 1920×1200, 1280×720 and 960×540 (DisplayModePatch.xhd).
        for timing: [UInt8] in [[0xA9, 0x40], [0xA9, 0x4F], [0x81, 0x4F], [0xA9, 0x45], [0xA9, 0x4A], [0x81, 0x80], [0x61, 0x59]] {
            XCTAssertTrue(stride(from: 38, to: 54, by: 2).contains { Array(xhd[$0..<$0 + 2]) == timing },
                          "standard timing \(timing) missing")
        }
        // First detailed timing: 1920×1200 at 60 Hz, reduced blanking, 154.00 MHz.
        let detailed = Array(xhd[54..<72])
        XCTAssertEqual(Int(detailed[0]) | Int(detailed[1]) << 8, 15400)
        XCTAssertEqual(Int(detailed[2]) | Int(detailed[4] >> 4) << 8, 1920)
        XCTAssertEqual(Int(detailed[5]) | Int(detailed[7] >> 4) << 8, 1200)
        XCTAssertTrue(String(decoding: xhd[113..<126], as: UTF8.self).hasPrefix("BeigeBox XHD"))
    }

    func testFCodePublishesTheEDIDPropertyAndDropsItWhenThereIsNone() {
        func contains(_ rom: [UInt8], _ pattern: [UInt8]) -> Bool {
            pattern.count <= rom.count && (0...(rom.count - pattern.count)).contains { Array(rom[$0..<$0 + pattern.count]) == pattern }
        }
        // b(") of the block, encode-bytes, b(") "EDID", property.
        let name: [UInt8] = [0x12, 4, 0x45, 0x44, 0x49, 0x44, 0x01, 0x10]
        XCTAssertTrue(contains(video.expansionROM, [0x12, 128] + ATIRage.displayEDID + [0x01, 0x15] + name))
        let other = [UInt8](repeating: 0x5A, count: 128)
        video.edid = other
        XCTAssertTrue(contains(video.expansionROM, [0x12, 128] + other + [0x01, 0x15] + name))
        video.edid = []
        XCTAssertFalse(contains(video.expansionROM, name))
        // The FCode stays valid: its header length and checksum cover what follows.
        let rom = video.expansionROM
        let start = 0x40, length = Int(rom[start + 4]) << 24 | Int(rom[start + 5]) << 16 | Int(rom[start + 6]) << 8 | Int(rom[start + 7])
        let sum = rom[(start + 8)..<(start + length)].reduce(0) { ($0 + Int($1)) & 0xFFFF }
        XCTAssertEqual(sum, Int(rom[start + 2]) << 8 | Int(rom[start + 3]))
    }

    func testCRTCRendersSixteenHundredByTwelveHundred() throws {
        try programCRTC(width: 1600, height: 1200, depthCode: 2) // 8 bits per pixel
        video.palette[3 * 7] = 0x10; video.palette[3 * 7 + 1] = 0x20; video.palette[3 * 7 + 2] = 0x30
        video.vram[0] = 7
        video.vram[1199 * 1600 + 1599] = 7
        let frame = try XCTUnwrap(video.snapshot())
        XCTAssertEqual(frame.width, 1600)
        XCTAssertEqual(frame.height, 1200)
        XCTAssertEqual(Array(frame.pixels[0..<3]), [0x30, 0x20, 0x10])
        let last = (1199 * 1600 + 1599) * 4
        XCTAssertEqual(Array(frame.pixels[last..<(last + 3)]), [0x30, 0x20, 0x10])
    }

    /// The card has 16 MiB and says so at reset (MEM_CNTL's MEM_SIZE code 15). A picture that
    /// starts in the first 8 MiB and runs past it — 1920×1200 in millions of colours, 8.8 MiB —
    /// is drawn by the engine and shown by the CRTC down to its last row.
    func testSixteenMebibytesHoldAPictureLongerThanEight() throws {
        XCTAssertEqual(ATIRage.vramSize, 16 * 1024 * 1024)
        XCTAssertEqual(try video.memoryRead(0x817F_FCB0, width: 1) & 0xF, 15)
        try programCRTC(width: 1920, height: 1200, depthCode: 6) // 32 bits per pixel
        try set(0x100, 240 << 22)          // DST_OFF_PITCH: offset 0, 1920 pixels a row
        try set(0x2D0, 6 << 8 | 6)         // DP_PIX_WIDTH: 32 bits per pixel
        try set(0x130, 3)                  // DST_CNTL: left to right, top to bottom
        try set(0x2D8, 1 << 8)             // DP_SRC: foreground colour
        try set(0x2D4, 7 << 16 | 7)        // DP_MIX: source
        try set(0x2C8, .max)               // DP_WRITE_MASK
        try set(0x2C4, 0x0066_5544)        // DP_FRGD_CLR
        try set(0x2A0, 0); try set(0x2A4, 1919); try set(0x2AC, 0); try set(0x2B0, 1199) // scissors
        try set(0x104, 0); try set(0x108, 1199)                                         // DST_X, DST_Y
        try set(0x114, 1); try set(0x110, 1920)                                         // DST_HEIGHT, DST_WIDTH (draws)
        let last = 1199 * 1920 * 4 + 1919 * 4
        XCTAssertGreaterThan(last, 8 * 1024 * 1024)
        XCTAssertEqual((0..<3).map { video.vram[last + $0] }, [0x44, 0x55, 0x66])
        let frame = try XCTUnwrap(video.snapshot())
        XCTAssertEqual([frame.width, frame.height], [1920, 1200])
        XCTAssertEqual(Array(frame.pixels[last..<(last + 3)]), [0x44, 0x55, 0x66])
    }

    /// 1600×1200 in millions of colours needs 7.3 MiB and 1920×1080 needs 7.9 MiB: both fit
    /// in the first 8 MiB, the part of the card's 16 MiB that an aperture half addresses.
    func testDeepestModesFitInVideoMemory() throws {
        for (width, height) in [(1600, 1200), (1920, 1080)] {
            XCTAssertLessThanOrEqual(width * height * 4, ATIRage.vramSize)
            try programCRTC(width: width, height: height, depthCode: 6) // 32 bits per pixel
            let last = (height - 1) * width * 4 + (width - 1) * 4
            video.vram[last] = 0x44; video.vram[last + 1] = 0x55; video.vram[last + 2] = 0x66
            let frame = try XCTUnwrap(video.snapshot())
            XCTAssertEqual([frame.width, frame.height], [width, height])
            XCTAssertEqual(Array(frame.pixels[last..<(last + 3)]), [0x44, 0x55, 0x66])
        }
    }
}
