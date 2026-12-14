import XCTest
@testable import BeigeBoxCore

/// mach64 drawing engine. Register values are those Mac OS 8.5's ATI driver writes at
/// 640×480, 8 bits per pixel (trace of 2026-12-06): without the engine, window backgrounds
/// were never painted and text piled up on the Setup Assistant screen.
final class ATIEngineTests: XCTestCase {
    private var video = ATIRage()
    private let screen = 0x480 // DST_OFF_PITCH 0x14000090: offset 0x90 × 8 bytes, pitch 80 × 8 pixels

    override func setUpWithError() throws {
        video = ATIRage()
        try video.write(offset: 0x10, width: 4, value: UInt32(0x8100_0000).byteSwapped)
        try video.write(offset: 0x04, width: 2, value: 0x0200) // memory space
        try set(0x100, 0x1400_0090); try set(0x180, 0x1400_0090)
        try set(0x2A8, 0x027F_0000); try set(0x2B4, 0x1996_0000) // scissors 0...639, 0...6550
        try set(0x2C8, 0xFFFF_FFFF); try set(0x2D0, 0x0002_0202); try set(0x308, 0)
    }

    /// A 32-bit register write through the little-endian aperture.
    private func set(_ register: UInt32, _ value: UInt32) throws {
        try video.memoryWrite(0x817F_FC00 + register, width: 4, value: value.byteSwapped)
    }
    private func pixel(_ x: Int, _ y: Int) -> UInt8 { video.vram[screen + y * 640 + x] }
    private func put(_ x: Int, _ y: Int, _ value: UInt8) { video.vram[screen + y * 640 + x] = value }

    private func solidFill(x: UInt32, y: UInt32, width: UInt32, height: UInt32, color: UInt32) throws {
        try set(0x2C0, 0); try set(0x2C4, color)
        try set(0x1B4, 0x40); try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x100); try set(0x330, 3)
        try set(0x10C, x << 16 | y); try set(0x118, width << 16 | height)
    }

    func testCardSwitchDisablesEngineButPreservesFramebufferAndCanReenable() throws {
        XCTAssertTrue(video.mach64Enabled)
        video.mach64Enabled = false
        try solidFill(x: 0, y: 0, width: 4, height: 1, color: 0x77)
        XCTAssertEqual(video.rectangleCount, 0)
        XCTAssertEqual(pixel(0, 0), 0)
        try video.memoryWrite(0x8100_0000 + UInt32(screen), width: 1, value: 0x55)
        XCTAssertEqual(pixel(0, 0), 0x55)
        video.mach64Enabled = true
        try solidFill(x: 0, y: 0, width: 4, height: 1, color: 0x77)
        XCTAssertEqual(pixel(0, 0), 0x77)
        XCTAssertEqual(video.rectangleCount, 1)
        video.mach64Enabled = false
        video.reset()
        XCTAssertFalse(video.mach64Enabled)
    }

    func testCardSwitchCancelsPendingHostUploadsAcrossApertures() throws {
        try video.write(offset: 0x18, width: 4, value: UInt32(0x8080_0000).byteSwapped)
        try set(0x1B4, 0); try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x200)
        try set(0x330, 3); try set(0x240, 2)
        try set(0x10C, 0); try set(0x118, 8 << 16 | 1)
        XCTAssertNotNil(video.hostTransfer)
        video.mach64Enabled = false
        XCTAssertNil(video.hostTransfer)
        let before = video.drawCount
        for aperture: UInt32 in [0x817F_FE00, 0x81FF_FE00, 0x8080_0E00] {
            try video.memoryWrite(aperture, width: 4, value: 0xFFFF_FFFF)
        }
        video.mach64Enabled = true
        try host(0xFFFF_FFFF)
        XCTAssertEqual(video.drawCount, before)
        XCTAssertEqual((0..<8).map { pixel($0, 0) }, Array(repeating: 0, count: 8))
    }

    func testSolidFillStaysInsideRectangleAndScissors() throws {
        try solidFill(x: 240, y: 338, width: 160, height: 2, color: 0xFFFF_FFFF)
        for (x, y, expected) in [(240, 338, 0xFF), (399, 339, 0xFF), (239, 338, 0), (400, 338, 0), (240, 337, 0), (240, 340, 0)] {
            XCTAssertEqual(pixel(x, y), UInt8(expected), "pixel \(x),\(y)")
        }
        try set(0x2A8, 0x0012_0011) // scissors: columns 17...18 only
        try solidFill(x: 16, y: 10, width: 8, height: 1, color: 0x2B2B_2B2B)
        XCTAssertEqual((16..<24).map { pixel($0, 10) }, [0, 0x2B, 0x2B, 0, 0, 0, 0, 0])
        XCTAssertEqual(video.rectangleCount, 2)
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }

    func testWidthAloneStartsARectangleWithTheStoredHeight() throws {
        try solidFill(x: 0, y: 476, width: 1, height: 1, color: 0xFF)
        try set(0x10C, 639 << 16 | 477); try set(0x110, 2) // DST_WIDTH: Mac OS draws the rounded screen corners this way
        XCTAssertEqual([638, 639].map { pixel($0, 477) }, [0, 0xFF]) // 639 and the clipped 640
        try set(0x10C, 100 << 16 | 100); try set(0x110, 0x8000_0003) // bit 31: do not draw
        XCTAssertEqual(pixel(100, 100), 0)
        XCTAssertEqual(video.rectangleCount, 2)
    }

    func testBackgroundColourAsForegroundSourceAndWriteMask() throws {
        try set(0x2C0, 0x2B2B_2B2B); try set(0x2C4, 0xFFFF_FFFF)
        try set(0x2D4, 0x0007_0007); try set(0x2D8, 1); try set(0x330, 3)
        try set(0x10C, 5 << 16 | 5); try set(0x118, 1 << 16 | 1)
        XCTAssertEqual(pixel(5, 5), 0x2B)
        try set(0x2C8, 0x0F); try set(0x2D4, 0x0005_0005) // XOR, low four bits only
        try set(0x10C, 5 << 16 | 5); try set(0x118, 1 << 16 | 1)
        XCTAssertEqual(pixel(5, 5), 0x20)
    }

    /// QuickDraw's 50 % grey as the monochrome selector: foreground mix "leave", background mix "invert".
    func testMonochromePatternSelectsBetweenTheTwoMixes() throws {
        try set(0x280, 0x55AA_55AA); try set(0x284, 0x55AA_55AA)
        try set(0x2D4, 0x0003_0000); try set(0x2D8, 0x0001_0100); try set(0x330, 0x0100_0003)
        try set(0x10C, 8 << 16 | 8); try set(0x118, 4 << 16 | 2)
        XCTAssertEqual((8..<12).map { pixel($0, 8) }, [0, 0xFF, 0, 0xFF]) // row 0 of the pattern is 0xAA, leftmost pixel in bit 7
        XCTAssertEqual((8..<12).map { pixel($0, 9) }, [0xFF, 0, 0xFF, 0])
    }

    /// HOST_DATA word 0 as the processor stores it: the same bytes through either aperture.
    private func host(_ word: UInt32, bigEndianAperture: Bool = false) throws {
        try video.memoryWrite(bigEndianAperture ? 0x81FF_FE00 : 0x817F_FE00, width: 4, value: word)
    }

    func testDcbzBeforeHostUploadDoesNotInjectPixels() throws {
        let bus = try MemoryBus(ramSize: 0x20000, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let pci = PCIMemorySpace()
        pci.attach(video)
        try bus.map(base: PCIMemorySpace.base, size: PCIMemorySpace.size, device: pci)
        let cpu = PowerPC750(bus: bus)
        cpu.pc = 0
        cpu.hid0 = 0x4000
        cpu.gpr[4] = 0x817F_FE00
        try bus.write(0, value: 0x7C00_27EC) // dcbz 0,r4, observed at guest PC 0x004DE8D8
        try set(0x1B4, 0); try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x200)
        try set(0x330, 3); try set(0x240, 2)
        try set(0x10C, 32 << 16 | 20); try set(0x118, 8 << 16 | 16)
        var writes = 0
        bus.accessHook = { _, _, write, _ in if write { writes += 1 } }
        try cpu.step()
        XCTAssertEqual(writes, 0)
        for row in 0..<16 {
            let word = UInt32(row + 1) * 0x0101_0101
            try bus.write(0x817F_FE00, value: word)
            try bus.write(0x817F_FE04, value: word)
        }
        for row in 0..<16 {
            XCTAssertEqual((32..<40).map { pixel($0, row + 20) }, [UInt8](repeating: UInt8(row + 1), count: 8))
        }
        // The same instruction must still clear exactly one aligned RAM line.
        for offset in stride(from: UInt32(0x100), to: 0x140, by: 4) { try bus.write(offset, value: .max) }
        cpu.pc = 0; cpu.gpr[4] = 0x10F
        try cpu.step()
        for offset in stride(from: UInt32(0x100), to: 0x120, by: 4) { XCTAssertEqual(try bus.read(offset), 0) }
        XCTAssertEqual(try bus.read(0x120), .max)
    }

    func testHostUploadsRemainDrawingActivityUntilTheLastWord() throws {
        try video.write(offset: 0x18, width: 4, value: UInt32(0x8080_0000).byteSwapped)
        for code: UInt32 in [2, 3, 4, 6] {
            for aperture: UInt32 in [0x817F_FE00, 0x81FF_FE00, 0x8080_0E00] {
                try set(0x2D0, code | code << 8 | code << 16)
                try set(0x1B4, 0); try set(0x2D4, 0x0007_0007)
                try set(0x2D8, 0x200); try set(0x330, 3); try set(0x240, 2)
                try set(0x10C, 0); try set(0x118, 8 << 16 | 2)
                let rectangles = video.rectangleCount
                var words = 0
                while video.hostTransfer != nil && words < 16 {
                    let before = video.drawCount
                    try video.memoryWrite(aperture, width: 4, value: 0x1234_5678)
                    XCTAssertEqual(video.drawCount, before + 1, "depth \(code), aperture \(aperture), word \(words)")
                    XCTAssertEqual(video.rectangleCount, rectangles)
                    words += 1
                }
                XCTAssertNil(video.hostTransfer)
                let finished = video.drawCount
                try video.memoryWrite(aperture, width: 4, value: 0)
                XCTAssertEqual(video.drawCount, finished, "padding must not keep the display active")
            }
        }
        try set(0x2D0, 2); try set(0x2D8, 0x0002_0100)
        try set(0x10C, 0); try set(0x118, 32 << 16 | 2)
        for _ in 0..<2 {
            let before = video.drawCount
            try host(0xAA55_AA55)
            XCTAssertEqual(video.drawCount, before + 1)
        }
        XCTAssertNil(video.hostTransfer)
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }

    func testBigEndianHostDataIsClippedAndExcessIsDiscarded() throws {
        try set(0x1B4, 0); try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x200); try set(0x330, 3)
        try set(0x240, 2); try set(0x2A8, 0x0025_0022) // scissors: columns 34...37
        try set(0x10C, 32 << 16 | 20); try set(0x118, 8 << 16 | 2)
        for word: UInt32 in [0x0102_0304, 0x0506_0708, 0x1112_1314, 0x1516_1718, 0x7777_7777] { try host(word) }
        XCTAssertEqual((32..<40).map { pixel($0, 20) }, [0, 0, 3, 4, 5, 6, 0, 0])
        XCTAssertEqual((32..<40).map { pixel($0, 21) }, [0, 0, 0x13, 0x14, 0x15, 0x16, 0, 0])
        XCTAssertEqual(pixel(34, 22), 0)
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }

    /// Mac OS draws the menu bar as host data through the big-endian aperture's register block
    /// (0x81FFFE00) until the colour depth is changed in Monitors & Sound and through the
    /// little-endian one (0x817FFE00) afterwards, storing the same bytes (trace of 2026-12-07).
    /// When the two apertures gave opposite orders, the menu bar's text was mirrored four pixels
    /// at a time in 256 colours and its grey was yellow in millions after a depth change.
    func testHostDataIsTheSameThroughEitherAperture() throws {
        try set(0x1B4, 0); try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x200); try set(0x330, 3); try set(0x240, 2)
        try set(0x10C, 0); try set(0x118, 8 << 16 | 1)
        try host(0xFFFB_F8F6, bigEndianAperture: true); try host(0xFFFB_F8F6)
        XCTAssertEqual((0..<8).map { pixel($0, 0) }, [0xFF, 0xFB, 0xF8, 0xF6, 0xFF, 0xFB, 0xF8, 0xF6])
        try set(0x100, 0x1400_0180); try set(0x2D0, 0x0006_0606) // screen at 0xC00, 32 bits per pixel
        try set(0x10C, 0); try set(0x118, 2 << 16 | 1)
        try host(0x00DD_DDDD, bigEndianAperture: true); try host(0x00DD_DDDD)
        XCTAssertEqual((0..<8).map { video.vram[0xC00 + $0] }, [0xDD, 0xDD, 0xDD, 0, 0xDD, 0xDD, 0xDD, 0]) // blue, green, red, unused
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }

    func testMenuRestoreHostDataThroughAuxiliaryUploadAlias() throws {
        try video.write(offset: 0x18, width: 4, value: UInt32(0x8080_0000).byteSwapped)
        for (code, bytes): (UInt32, Int) in [(2, 1), (3, 2), (4, 2), (6, 4)] {
            for k in 0..<(640 * bytes * 2) { video.vram[screen + k] = 0 }
            try set(0x2D0, code | code << 8 | code << 16)
            try set(0x1B4, 0); try set(0x2D4, 0x0007_0007)
            try set(0x2D8, 0x200); try set(0x330, 3); try set(0x240, 2)
            let words: [UInt32] = (0..<32).map { UInt32($0) &* 0x0713_2941 ^ 0x00DD_DDDD }
            let width = 64 / bytes
            try set(0x10C, 0); try set(0x118, UInt32(width) << 16 | 2)
            for word in words { try host(word) }
            let expected = Array(UnsafeBufferPointer(start: video.vram + screen, count: 640 * bytes * 2))
            for k in expected.indices { video.vram[screen + k] = 0 }
            try set(0x10C, 0); try set(0x118, UInt32(width) << 16 | 2)
            for (index, word) in words.enumerated() {
                // Mac OS 8.5's upload loop writes HOST_DATA0...15 at BAR2 + 0xE00.
                try video.memoryWrite(0x8080_0E00 + UInt32(index % 16 * 4), width: 4, value: word)
            }
            XCTAssertNil(video.hostTransfer, "depth code \(code)")
            XCTAssertEqual(Array(UnsafeBufferPointer(start: video.vram + screen, count: expected.count)), expected,
                           "depth code \(code)")
        }
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }


    /// Thousands and millions of colours: Mac OS puts back the pixels under a closed menu as
    /// big-endian host data (32-bit values from the trace of 2026-12-06; refused before, so
    /// menus and menu-title highlights stayed on screen).
    func testBigEndianHostDataAtSixteenAndThirtyTwoBits() throws {
        try set(0x100, 0x1400_0180); try set(0x2D0, 0x0006_0606) // screen at 0xC00, 32 bits per pixel
        try set(0x1B4, 0); try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x200); try set(0x330, 3); try set(0x240, 2)
        try set(0x10C, 9 << 16 | 19); try set(0x118, 2 << 16 | 1)
        for word: UInt32 in [0x0033_3399, 0x00DD_DDDD, 0x7777_7777] { try host(word) }
        func bytes(_ x: Int, _ y: Int, _ count: Int) -> [UInt8] { (0..<count).map { video.vram[0xC00 + (y * 640 + x) * (count == 2 ? 2 : 4) + $0] } }
        XCTAssertEqual(bytes(9, 19, 4), [0x99, 0x33, 0x33, 0x00]) // blue, green, red
        XCTAssertEqual(bytes(10, 19, 4), [0xDD, 0xDD, 0xDD, 0x00])
        XCTAssertEqual(bytes(11, 19, 4), [0, 0, 0, 0])
        try set(0x2D0, 0x0003_0303) // 16 bits per pixel (555)
        try set(0x10C, 4 << 16 | 2); try set(0x118, 2 << 16 | 1)
        try host(0x2108_6F7B)
        XCTAssertEqual(bytes(4, 2, 2), [0x08, 0x21]) // 0x2108, in the chip's little-endian video memory
        XCTAssertEqual(bytes(5, 2, 2), [0x7B, 0x6F]) // grey 0x6F7B
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }

    /// The desktop pattern: a tile kept below the visible screen, entered part-way down ("rotated").
    func testTiledBlitWithRotation() throws {
        let tile = 0x480 + 640 * 480 // SRC_OFF_PITCH 0x06009690: offset 0x9690 × 8, pitch 24 × 8 = 192 pixels
        for y in 0..<4 { for x in 0..<4 { video.vram[tile + y * 192 + x] = UInt8(0x10 * (y + 1) + x) } }
        try set(0x180, 0x0600_9690)
        try set(0x1B4, 0); try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x300); try set(0x330, 0x0003_0003)
        try set(0x18C, 1 << 16 | 2)   // start at tile column 1, row 2
        try set(0x198, 3 << 16 | 2)   // 3 columns and 2 rows remain before the tile repeats
        try set(0x1A4, 0); try set(0x1B0, 4 << 16 | 4)
        try set(0x10C, 50 << 16 | 60); try set(0x118, 6 << 16 | 4)
        XCTAssertEqual((50..<56).map { pixel($0, 60) }, [0x31, 0x32, 0x33, 0x30, 0x31, 0x32])
        XCTAssertEqual((50..<56).map { pixel($0, 61) }, [0x41, 0x42, 0x43, 0x40, 0x41, 0x42])
        XCTAssertEqual((50..<56).map { pixel($0, 62) }, [0x11, 0x12, 0x13, 0x10, 0x11, 0x12])
        XCTAssertEqual((50..<56).map { pixel($0, 63) }, [0x21, 0x22, 0x23, 0x20, 0x21, 0x22])
    }

    func testOverlappingCopyFollowsTheDirectionBits() throws {
        for x in 0..<6 { put(200 + x, 300, UInt8(x + 1)) }
        try set(0x180, 0x1400_0090); try set(0x1B4, 0); try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x300)
        try set(0x330, 2) // right to left, top to bottom: copy 200...205 to 202...207
        try set(0x18C, 205 << 16 | 300); try set(0x10C, 207 << 16 | 300); try set(0x118, 6 << 16 | 1)
        XCTAssertEqual((200..<208).map { pixel($0, 300) }, [1, 2, 1, 2, 3, 4, 5, 6])
    }

    /// Alternate packed registers used by Mac OS 8.5's scrolling copy (0x2E8/0x2EC).
    func testScrollAliasesCopyOverlappingRectanglesThroughBothApertures() throws {
        for bigEndian in [false, true] {
            for (code, bytes): (UInt32, Int) in [(2, 1), (3, 2), (4, 2), (6, 4)] {
                for (dx, dy) in [(0, -1), (0, 1), (-1, 0), (1, 0)] {
                    func write(_ offset: UInt32, _ value: UInt32) throws {
                        try video.memoryWrite((bigEndian ? 0x81FF_FC00 : 0x817F_FC00) + offset,
                                              width: 4, value: bigEndian ? value : value.byteSwapped)
                    }
                    for y in 0..<10 { for x in 0..<12 { for b in 0..<bytes {
                        video.vram[screen + (y * 640 + x) * bytes + b] = UInt8((y * 17 + x * 3 + b) & 255)
                    } } }
                    let before = Array(UnsafeBufferPointer(start: video.vram + screen, count: 640 * 10 * bytes))
                    let x = dx > 0 ? 7 : 2, y = dy > 0 ? 6 : 2
                    let count = video.rectangleCount
                    try write(0x2F8, 0xA440_1877 | code << 23 | (dx > 0 ? 0 : 1) << 16 | (dy > 0 ? 0 : 1) << 17)
                    try write(0x2E8, UInt32(y + dy) << 16 | UInt32(x + dx))
                    try write(0x18C, UInt32(x) << 16 | UInt32(y))
                    try write(0x190, 6)
                    try write(0x2C8, 0xFFFF_FFFF)
                    XCTAssertEqual(video.rectangleCount, count, "Coordinates must not trigger a copy")
                    try write(0x2EC, 5 << 16 | 6)
                    XCTAssertEqual(video.rectangleCount, count + 1)
                    var expected = before
                    for row in 0..<5 { for column in 0..<6 {
                        let sx = x + column * (dx > 0 ? -1 : 1)
                        let sy = y + row * (dy > 0 ? -1 : 1)
                        for b in 0..<bytes {
                            expected[((sy + dy) * 640 + sx + dx) * bytes + b] = before[(sy * 640 + sx) * bytes + b]
                        }
                    } }
                    XCTAssertEqual(Array(UnsafeBufferPointer(start: video.vram + screen, count: expected.count)), expected,
                                   "aperture BE=\(bigEndian), pixel code=\(code), scroll=\(dx),\(dy)")
                    XCTAssertTrue(video.unsupportedDraws.isEmpty)
                }
            }
        }
    }

    func testMonochromeHostRowsArePackedUnlessByteAlignmentIsEnabled() throws {
        for aligned in [false, true] {
            for lsbFirst in [false, true] {
                for width in [5, 8, 16, 33] {
                    let height = 11
                    try set(0x2D0, 2 | (lsbFirst ? 0x0100_0000 : 0))
                    try set(0x2C0, 0x11); try set(0x2C4, 0xAA)
                    try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x0002_0100)
                    try set(0x330, 3); try set(0x240, aligned ? 1 : 0)
                    try set(0x10C, 0); try set(0x118, UInt32(width) << 16 | UInt32(height))
                    let rowBits = aligned ? (width + 7) / 8 * 8 : width
                    var data = [UInt8](repeating: 0, count: (rowBits * height + 31) / 32 * 4)
                    for y in 0..<height { for x in 0..<width {
                        if (x + y * 3) % 7 < 3 {
                            let bit = y * rowBits + x
                            data[bit / 8] |= 1 << UInt8(lsbFirst ? bit % 8 : 7 - bit % 8)
                        }
                    } }
                    for i in stride(from: 0, to: data.count, by: 4) {
                        let word = data[i..<(i + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                        try host(word)
                    }
                    XCTAssertNil(video.hostTransfer, "width \(width), aligned \(aligned), LSB \(lsbFirst)")
                    for y in 0..<height {
                        XCTAssertEqual((0..<width).map { pixel($0, y) },
                                       (0..<width).map { UInt8(($0 + y * 3) % 7 < 3 ? 0xAA : 0x11) },
                                       "row \(y), width \(width), aligned \(aligned), LSB \(lsbFirst)")
                    }
                }
            }
        }
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }

    func testOperationsNotImplementedDrawNothingAndAreCounted() throws {
        try set(0x2C4, 0xFF); try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x100); try set(0x330, 3)
        try set(0x10C, 0)
        try set(0x2D8, 0x400); try set(0x118, 8 << 16 | 1)       // colour pattern registers as source
        try set(0x2D8, 0x0002_0100); try set(0x118, 8 << 16 | 1) // monochrome host data, colour host width
        try set(0x2D8, 0x100); try set(0x2D4, 0x0017_0007); try set(0x118, 8 << 16 | 1) // averaging mix
        try set(0x2D4, 0x0007_0007); try set(0x308, 2); try set(0x118, 8 << 16 | 1)     // reserved compare function
        XCTAssertEqual(video.unsupportedDraws, ["colour source 4": 1, "monochrome host data with a colour host width": 1,
                                                "mix 23": 1, "colour compare function 2": 1])
        XCTAssertEqual((0..<8).map { pixel($0, 0) }, [UInt8](repeating: 0, count: 8))
        XCTAssertEqual(video.rectangleCount, 0)
    }

    /// DST_BRES_LNTH (0x120) with the Bresenham terms VGADOC prescribes for a line of
    /// dX = 6, dY = 3: error 2·min − max, increment 2·min, decrement 2·(min − max).
    private func line(x: UInt32, y: UInt32, length: UInt32, control: UInt32,
                      error: UInt32 = 0, increment: UInt32 = 6, decrement: UInt32 = 0x3FFFA) throws {
        try set(0x2C0, 0); try set(0x2C4, 0xFF)
        try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x100); try set(0x1B4, 0); try set(0x330, control)
        try set(0x124, error); try set(0x128, increment); try set(0x12C, decrement)
        try set(0x10C, x << 16 | y)
        try set(0x120, length)
    }

    /// The pixels of the X-major line, its Y-major mirror and the last-pel bit.
    func testBresenhamLineSteppingAndLastPixel() throws {
        try line(x: 0, y: 0, length: 7, control: 0x23) // left to right, top to bottom, last pel
        let drawn = [(0, 0), (1, 1), (2, 1), (3, 2), (4, 2), (5, 3), (6, 3)]
        for (x, y) in drawn { XCTAssertEqual(pixel(x, y), 0xFF, "pixel \(x),\(y)") }
        XCTAssertEqual([pixel(0, 1), pixel(1, 0), pixel(2, 2), pixel(7, 3)], [0, 0, 0, 0])
        XCTAssertEqual(video.registers[0x104 / 4], 7) // the trajectory ends after the last pixel
        XCTAssertEqual(video.registers[0x108 / 4], 4)
        XCTAssertEqual(video.rectangleCount, 1)

        try line(x: 100, y: 100, length: 7, control: 0x27) // Y is the major axis
        for (x, y) in drawn { XCTAssertEqual(pixel(100 + y, 100 + x), 0xFF, "pixel \(100 + y),\(100 + x)") }

        try line(x: 200, y: 200, length: 7, control: 0x03) // last pel disabled
        XCTAssertEqual(pixel(205, 203), 0xFF)
        XCTAssertEqual(pixel(206, 203), 0)
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }

    /// A horizontal line right to left, and the error term's sign when DST_BRES_ERR is zero
    /// (DST_CNTL bit 11), which makes the minor axis wait a step.
    func testBresenhamLineDirectionAndErrorSign() throws {
        // Right to left with the error term always negative: the minor axis never steps.
        try line(x: 300, y: 300, length: 4, control: 0x22, error: 0x3FFFF, increment: 0, decrement: 0)
        XCTAssertEqual((297...300).map { pixel($0, 300) }, [0xFF, 0xFF, 0xFF, 0xFF])
        XCTAssertEqual(pixel(301, 300), 0)
        try line(x: 10, y: 400, length: 3, control: 0x0823) // zero error counts as negative
        XCTAssertEqual([pixel(10, 400), pixel(11, 400), pixel(11, 401), pixel(12, 401)], [0xFF, 0xFF, 0, 0xFF])
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }

    /// DP_MONO_SRC = 3: a bitmap in video memory expanded to the foreground and background
    /// colours, as an accelerated driver draws glyphs from an off-screen cache.
    func testMonochromeBlitSourceExpandsToTwoColours() throws {
        video.vram[0x1000] = 0xB2 // 1011 0010, first pixel in the most significant bit
        try set(0x180, 0x0200_0200) // bitmap at 0x1000, 64 pixels (8 bytes) per row
        try set(0x2D0, 0x0002_0002) // 8-bit destination, monochrome source
        try set(0x2C0, 0x11); try set(0x2C4, 0xAA)
        try set(0x2D4, 0x0007_0007); try set(0x2D8, 0x0003_0100); try set(0x1B4, 0); try set(0x330, 3)
        try set(0x18C, 0); try set(0x10C, 16 << 16 | 8); try set(0x118, 8 << 16 | 1)
        XCTAssertEqual((16..<24).map { pixel($0, 8) }, [0xAA, 0x11, 0xAA, 0xAA, 0x11, 0x11, 0xAA, 0x11])
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }

    /// CLR_CMP_CNTL: function 5 leaves the pixels equal to CLR_CMP_CLR alone, function 4 the
    /// ones that differ, and function 1 draws nothing at all.
    func testColourCompareSkipsMatchingDestinationPixels() throws {
        for x in 0..<4 { put(x, 30, x & 1 == 0 ? 0x2B : 0x7F) }
        try set(0x300, 0x2B); try set(0x304, 0xFF); try set(0x308, 5)
        try solidFill(x: 0, y: 30, width: 4, height: 1, color: 0xFFFF_FFFF)
        XCTAssertEqual((0..<4).map { pixel($0, 30) }, [0x2B, 0xFF, 0x2B, 0xFF])
        try set(0x308, 4)
        try solidFill(x: 0, y: 30, width: 4, height: 1, color: 0x1111_1111)
        XCTAssertEqual((0..<4).map { pixel($0, 30) }, [0x11, 0xFF, 0x11, 0xFF])
        try set(0x308, 1)
        try solidFill(x: 0, y: 30, width: 4, height: 1, color: 0x9999_9999)
        XCTAssertEqual((0..<4).map { pixel($0, 30) }, [0x11, 0xFF, 0x11, 0xFF])
        try set(0x308, 0)
        XCTAssertEqual(video.rectangleCount, 3)
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }

    /// BAR2, the 4 KiB auxiliary register aperture: block 1 at offset 0, the register block at
    /// 0x400 in little-endian order, and the upper 2 KiB reserved. A driver that maps registers
    /// without the frame buffer drives the engine entirely through it.
    func testAuxiliaryRegisterApertureDrivesTheEngine() throws {
        try video.write(offset: 0x18, width: 4, value: UInt32(0x8200_0000).byteSwapped)
        XCTAssertEqual(try video.read(offset: 0x18, width: 4).byteSwapped, 0x8200_0000)
        XCTAssertTrue(video.decodes(0x8200_0400))
        func aux(_ offset: UInt32, _ value: UInt32) throws {
            try video.memoryWrite(0x8200_0400 + offset, width: 4, value: value.byteSwapped)
        }
        try aux(0x2C0, 0); try aux(0x2C4, 0x5A5A_5A5A)
        XCTAssertEqual(try video.memoryRead(0x8200_06C4, width: 4).byteSwapped, 0x5A5A_5A5A)
        try aux(0x1B4, 0x40); try aux(0x2D4, 0x0007_0007); try aux(0x2D8, 0x100); try aux(0x330, 3)
        try aux(0x10C, 40 << 16 | 50); try aux(0x118, 3 << 16 | 1)
        XCTAssertEqual((40..<43).map { pixel($0, 50) }, [0x5A, 0x5A, 0x5A])
        try video.memoryWrite(0x8200_0004, width: 4, value: 0x1234_5678) // block 1 stores only
        XCTAssertEqual(try video.memoryRead(0x8200_0004, width: 4), 0x1234_5678)
        XCTAssertEqual(try video.memoryRead(0x8200_0800, width: 4), 0) // reserved
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }


    func testTrajectoryRegisterCombinesFourControlRegisters() throws {
        try set(0x1B4, 0x40); try set(0x240, 2)
        try set(0x330, 0x1103_0023)
        XCTAssertEqual(video.registers[0x130 / 4], 0x23)
        XCTAssertEqual(video.registers[0x1B4 / 4], 0x43)
        XCTAssertEqual(video.registers[0x288 / 4], 1)
        XCTAssertEqual(video.registers[0x240 / 4], 3)
        XCTAssertEqual(try video.memoryRead(0x817F_FF30, width: 4).byteSwapped, 0x1103_0023)
    }

    /// Mac OS X Server's driver moves a window by copying it, and gives the engine its frame
    /// buffer's place in the aperture: the big-endian half, so bit 20 of the offset is set
    /// (trace of 2026-12-11, 1280×1024 in 256 colours, a window dragged two pixels right).
    /// The picture is in the first 8 MiB and the copy must land there, as on the chip, whose
    /// offset field ends at bit 19; taken as 8 MiB further up, the window never moved on screen.
    func testOffsetBitTwentyIsIgnoredForAPictureInTheFirstEightMebibytes() throws {
        let line = 0x700 + 215 * 1280
        try set(0x100, 0x2810_00E0); try set(0x180, 0x2810_00E0)
        try set(0x2A0, 0); try set(0x2AC, 0); try set(0x2B0, 0x3FFF); try set(0x2A4, 0xFFF)
        for x in 262...856 { video.vram[line + x] = UInt8(truncatingIfNeeded: x) }
        try set(0x1B4, 0); try set(0x2D8, 0x300); try set(0x2D4, 0x0007_0003); try set(0x190, 0x253); try set(0x130, 2)
        try set(0x18C, 0x0358_00D7); try set(0x10C, 0x035A_00D7); try set(0x118, 0x0253_0002)
        XCTAssertEqual((264...858).map { video.vram[line + $0] }, (262...856).map { UInt8(truncatingIfNeeded: $0) })
        XCTAssertEqual(video.vram[0x80_0000 + line + 858], 0)
        XCTAssertTrue(video.unsupportedDraws.isEmpty)
    }
}
