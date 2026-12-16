import XCTest
@testable import BeigeBoxCore

final class ATADiskTests: XCTestCase {
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("beigebox-\(UUID().uuidString).img")

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: url) }

    private func channel(mebibytes: Int = 16) throws -> ATAChannel {
        try BlockImage.createBlank(url: url, mebibytes: mebibytes)
        let channel = ATAChannel()
        channel.devices[0] = ATADevice(kind: .disk, image: try BlockImage(url: url, readOnly: false))
        channel.reset()
        return channel
    }

    /// Issue a command on LBA `lba` for `sectors` sectors.
    private func start(_ c: ATAChannel, _ op: UInt32, lba: UInt32, sectors: UInt32) {
        c.write(register: 6, width: 1, value: 0xE0 | (lba >> 24) & 0x0F)
        c.write(register: 2, width: 1, value: sectors)
        c.write(register: 3, width: 1, value: lba & 0xFF)
        c.write(register: 4, width: 1, value: (lba >> 8) & 0xFF)
        c.write(register: 5, width: 1, value: (lba >> 16) & 0xFF)
        c.write(register: 7, width: 1, value: op)
    }

    func testBlankImageSizeAndNoOverwrite() throws {
        try BlockImage.createBlank(url: url, mebibytes: 16)
        let image = try BlockImage(url: url, readOnly: false)
        XCTAssertEqual(image.size, 16 << 20)
        XCTAssertEqual(image.read(0, 512), [UInt8](repeating: 0, count: 512))
        image.write(0, [0x45, 0x52])
        XCTAssertThrowsError(try BlockImage.createBlank(url: url, mebibytes: 16))
        XCTAssertEqual(try BlockImage(url: url, readOnly: true).read(0, 2), [0x45, 0x52])
    }

    /// SSD mode: IDENTIFY reports a non-rotating disk with multiword DMA 0-2, and READ/WRITE
    /// DMA move their bytes through the DBDMA side (dmaInput/dmaOutput) with one interrupt.
    func testSolidStateDMAReadAndWrite() throws {
        let c = try channel()
        var interrupts = 0
        c.onInterrupt = { if $0 { interrupts += 1 } }
        c.write(register: 7, width: 1, value: 0xEC)
        var words = (0..<256).map { _ in c.readDataWord() }
        XCTAssertEqual(words[217], 1)
        XCTAssertEqual(words[63] & 7, 7)
        XCTAssertEqual(words[53] & 2, 2)
        c.write(register: 1, width: 1, value: 0x03)
        start(c, 0xEF, lba: 0, sectors: 0x22) // SET FEATURES: multiword DMA mode 2
        c.tick(c.completionDelay + 1)
        c.write(register: 7, width: 1, value: 0xEC)
        words = (0..<256).map { _ in c.readDataWord() }
        XCTAssertEqual(words[63], 0x0407)

        XCTAssertFalse(c.dmaOutputReady)
        XCTAssertNil(c.dmaInput(512))
        interrupts = 0
        start(c, 0xCA, lba: 3, sectors: 2)
        XCTAssertTrue(c.dmaOutputReady)
        c.dmaOutput([UInt8](repeating: 0xA5, count: 600))
        XCTAssertEqual(interrupts, 0)
        c.dmaOutput([UInt8](repeating: 0x5A, count: 424))
        XCTAssertFalse(c.dmaOutputReady)
        XCTAssertEqual(interrupts, 1)
        XCTAssertEqual(c.read(register: 7, width: 1), 0x50)

        interrupts = 0
        start(c, 0xC8, lba: 3, sectors: 2)
        let first = try XCTUnwrap(c.dmaInput(1000)), rest = try XCTUnwrap(c.dmaInput(4096))
        XCTAssertEqual(first + rest, [UInt8](repeating: 0xA5, count: 600) + [UInt8](repeating: 0x5A, count: 424))
        XCTAssertNil(c.dmaInput(512))
        XCTAssertEqual(interrupts, 1)
        XCTAssertEqual(c.read(register: 7, width: 1), 0x50)

        // HDD mode keeps the PIO-only disk: READ DMA is answered as PIO, no DMA modes.
        c.devices[0]?.solidState = false
        c.write(register: 7, width: 1, value: 0xEC)
        words = (0..<256).map { _ in c.readDataWord() }
        XCTAssertEqual([words[63], words[217]], [0, 0])
    }

    func testIdentifyReportsImageCapacity() throws {
        let c = try channel()
        c.write(register: 7, width: 1, value: 0xEC)
        XCTAssertEqual(c.read(register: 7, width: 1), 0x58)
        let words = (0..<256).map { _ in c.readDataWord() }
        XCTAssertEqual(UInt32(words[60]) | UInt32(words[61]) << 16, 16 << 11)
        XCTAssertEqual(c.read(register: 7, width: 1), 0x50)
    }

    /// Rhapsody's IDE driver sizes the disk by its geometry and Mac OS by the LBA count, so
    /// the two have to agree: a 1 GiB image is 4,096 cylinders of 16 heads and 32 sectors,
    /// not 2,080 of 63, which left the last 512 sectors out and made Rhapsody's newfs fail.
    func testGeometryCoversTheWholeImage() throws {
        func identify(mebibytes: Int) throws -> [UInt16] {
            try? FileManager.default.removeItem(at: url)
            let c = try channel(mebibytes: mebibytes)
            c.write(register: 7, width: 1, value: 0xEC)
            return (0..<256).map { _ in c.readDataWord() }
        }
        var words = try identify(mebibytes: 1024)
        XCTAssertEqual([words[1], words[3], words[6]], [4096, 16, 32])
        XCTAssertEqual([words[54], words[55], words[56]], [4096, 16, 32])
        XCTAssertEqual(UInt32(words[57]) | UInt32(words[58]) << 16, 2_097_152)
        XCTAssertEqual(UInt32(words[60]) | UInt32(words[61]) << 16, 2_097_152)
        words = try identify(mebibytes: 63) // 129,024 sectors: 128 cylinders of 16 × 63
        XCTAssertEqual([words[1], words[3], words[6]], [128, 16, 63])
        XCTAssertEqual(UInt32(words[57]) | UInt32(words[58]) << 16, 129_024)
    }

    /// CHS addresses go by the reported geometry, and by the host's own translation once it
    /// has set one with INITIALIZE DEVICE PARAMETERS.
    func testCHSAddressesFollowTheGeometryAndTheHostsTranslation() throws {
        let c = try channel() // 16 MiB: 64 cylinders of 16 heads and 32 sectors
        let image = try BlockImage(url: url, readOnly: false)
        func mark(_ lba: Int, _ value: UInt8) { image.write(UInt64(lba) * 512, [value]) }
        func readCHS(_ cylinder: UInt32, _ head: UInt32, _ sector: UInt32) -> UInt8 {
            c.write(register: 6, width: 1, value: 0xA0 | head)
            c.write(register: 2, width: 1, value: 1)
            c.write(register: 3, width: 1, value: sector)
            c.write(register: 4, width: 1, value: cylinder & 0xFF)
            c.write(register: 5, width: 1, value: cylinder >> 8)
            c.write(register: 7, width: 1, value: 0x20)
            let first = c.readDataWord()
            for _ in 1..<256 { _ = c.readDataWord() }
            return UInt8(first & 0xFF)
        }
        mark((3 * 16 + 5) * 32 + 6, 0x11)
        mark((3 * 8 + 5) * 17 + 6, 0x22)
        XCTAssertEqual(readCHS(3, 5, 7), 0x11)
        c.write(register: 6, width: 1, value: 0xA7) // 8 heads
        c.write(register: 2, width: 1, value: 17)   // 17 sectors to a track
        c.write(register: 7, width: 1, value: 0x91)
        XCTAssertEqual(c.read(register: 7, width: 1), 0x50)
        XCTAssertEqual(readCHS(3, 5, 7), 0x22)
        c.write(register: 7, width: 1, value: 0xEC)
        let words = (0..<256).map { _ in c.readDataWord() }
        XCTAssertEqual([words[1], words[3], words[6]], [64, 16, 32], "the drive's own geometry stays")
        XCTAssertEqual([words[54], words[55], words[56]], [240, 8, 17])
        c.hardReset()
        XCTAssertEqual(readCHS(3, 5, 7), 0x11)
    }

    func testReadDropsDataRequestAfterLastSector() throws {
        let c = try channel()
        start(c, 0x20, lba: 0, sectors: 2)
        for _ in 0..<256 { _ = c.readDataWord() }
        XCTAssertEqual(c.read(register: 22, width: 1), 0x58) // second sector ready
        for _ in 0..<256 { _ = c.readDataWord() }
        XCTAssertEqual(c.read(register: 22, width: 1), 0x50) // transfer over: DRQ clear
    }

    func testWriteThenReadBackPersistsInFile() throws {
        let c = try channel()
        start(c, 0x30, lba: 5, sectors: 2)
        for k in 0..<512 { c.writeDataWord(UInt16(truncatingIfNeeded: k &* 257)) }
        XCTAssertEqual(c.read(register: 7, width: 1), 0x50)
        start(c, 0x20, lba: 5, sectors: 2)
        XCTAssertEqual((0..<512).map { _ in c.readDataWord() }, (0..<512).map { UInt16(truncatingIfNeeded: $0 &* 257) })
        let stored = try BlockImage(url: url, readOnly: true).read(5 * 512 + 2, 2)
        XCTAssertEqual(stored, [0x01, 0x01])
    }

    func testWideWritesPreserveSectorBoundariesAndBusyDelay() throws {
        let c = try channel()
        c.completionDelay = 200
        let bytes = (0..<1024).map { UInt8(truncatingIfNeeded: $0 * 37) }
        start(c, 0x30, lba: 5, sectors: 2)
        for sector in 0..<2 {
            // Mix word and doubleword accesses, including a final single word.
            let base = sector * 512
            c.write(register: 0, width: 2, value: UInt32(bytes[base]) << 8 | UInt32(bytes[base + 1]))
            for offset in stride(from: base + 2, to: base + 510, by: 4) {
                let value = UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
                    | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
                c.write(register: 0, width: 4, value: value)
            }
            c.write(register: 0, width: 2, value: UInt32(bytes[base + 510]) << 8 | UInt32(bytes[base + 511]))
            XCTAssertEqual(c.read(register: 22, width: 1), 0x80)
            XCTAssertEqual(c.devices[0]?.image?.read(UInt64(5 + sector) * 512, 512), Array(bytes[base..<(base + 512)]))
            c.write(register: 0, width: 4, value: 0xFFFFFFFF) // ignored while busy
            c.tick(200)
        }
        XCTAssertEqual(c.read(register: 22, width: 1), 0x50)
        XCTAssertEqual(try BlockImage(url: url, readOnly: true).read(5 * 512, 1024), bytes)

        start(c, 0xC5, lba: 8, sectors: 3)
        for _ in 0..<(3 * 128) { c.write(register: 0, width: 4, value: 0x12345678) }
        XCTAssertEqual(c.read(register: 22, width: 1), 0x80)
        c.tick(200)
        XCTAssertEqual(c.read(register: 22, width: 1), 0x50)
        XCTAssertEqual(try BlockImage(url: url, readOnly: true).read(8 * 512, 3 * 512),
                       (0..<(3 * 128)).flatMap { _ in [UInt8](arrayLiteral: 0x12, 0x34, 0x56, 0x78) })
    }

    func testWriteMultipleInterruptsOncePerBlock() throws {
        let c = try channel()
        var interrupts = 0
        c.onInterrupt = { if $0 { interrupts += 1 } }
        c.write(register: 2, width: 1, value: 4)
        c.write(register: 7, width: 1, value: 0xC6) // SET MULTIPLE MODE: 4 sectors per block
        _ = c.read(register: 7, width: 1)
        interrupts = 0
        start(c, 0xC5, lba: 0, sectors: 6)
        for _ in 0..<(6 * 256) { c.writeDataWord(0xA55A) }
        XCTAssertEqual(interrupts, 2) // one after the 4-sector block, one after the last 2
        XCTAssertEqual(c.read(register: 7, width: 1), 0x50)
    }

    /// A drive that answers in the very instruction that issued the command interrupts the
    /// Mac OS ATA manager inside its own request-start code. With virtual memory on, that
    /// left the VM system locked and the first page fault ended in a "bus error" system
    /// error at "Welcome to Mac OS" (2026-12-06).
    func testCompletionIsReportedAfterTheBusyDelay() throws {
        let c = try channel()
        c.completionDelay = 200
        var interrupts = 0
        c.onInterrupt = { if $0 { interrupts += 1 } }
        start(c, 0x20, lba: 0, sectors: 2)
        for _ in 0..<3 { c.tick(64) }
        XCTAssertEqual(c.read(register: 22, width: 1), 0x80) // BSY
        XCTAssertEqual(interrupts, 0)
        c.tick(64)
        XCTAssertEqual(interrupts, 1)
        XCTAssertEqual(c.read(register: 7, width: 1), 0x58)
        for _ in 0..<256 { _ = c.readDataWord() }
        XCTAssertEqual(c.read(register: 22, width: 1), 0x80) // busy with the second sector
        c.tick(200)
        XCTAssertEqual(interrupts, 2)
        XCTAssertEqual(c.read(register: 7, width: 1), 0x58)
        for _ in 0..<256 { _ = c.readDataWord() }
        XCTAssertEqual(c.read(register: 22, width: 1), 0x50)
        XCTAssertEqual(interrupts, 2)
    }

    /// The machine's drives must not interrupt within the instructions that follow the
    /// command: 64 instructions reproduced the system error, 668 did not.
    func testMachineDriveInterruptsAfterTheRequestHasBeenIssued() throws {
        try BlockImage.createBlank(url: url, mebibytes: 16)
        let rom = (0..<(MemoryBus.romSize / 4)).flatMap { _ in [UInt8]([0x48, 0, 0, 0]) } // scaffolding: branch to self
        let machine = try Machine(rom: rom, ramSize: 1 << 20)
        try machine.attach(.disk, image: url, channel: 0)
        start(machine.heathrow.ide[0], 0x20, lba: 0, sectors: 1)
        try machine.run(1024)
        XCTAssertEqual(machine.heathrow.interruptLevels[0] & (1 << 13), 0, "IDE interrupt raised inside the request-start window")
        try machine.run(100_000)
        XCTAssertNotEqual(machine.heathrow.interruptLevels[0] & (1 << 13), 0)
    }

    func testWideReadsMatchWordReadsAcrossBlockBoundaries() throws {
        let c = try channel()
        let bytes = (0..<(3 * 512)).map { UInt8(truncatingIfNeeded: $0 &* 37) }
        c.devices[0]?.image?.write(0, bytes)
        c.completionDelay = 200
        start(c, 0x20, lba: 0, sectors: 3)
        for sector in 0..<3 {
            XCTAssertEqual(c.read(register: 22, width: 1), 0x80)
            c.tick(200)
            for offset in stride(from: sector * 512, to: (sector + 1) * 512, by: 4) {
                let expected = UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
                    | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
                XCTAssertEqual(c.read(register: 0, width: 4), expected)
            }
        }
        XCTAssertEqual(c.read(register: 22, width: 1), 0x50)
        XCTAssertEqual(c.read(register: 0, width: 4), 0)
        start(c, 0x20, lba: 0, sectors: 1)
        c.tick(200)
        for _ in 0..<255 { _ = c.read(register: 0, width: 2) }
        XCTAssertEqual(c.read(register: 0, width: 4), UInt32(bytes[510]) << 24 | UInt32(bytes[511]) << 16)
    }

    func testWideReadIOCost() throws {
        let c = try channel()
        c.devices[0]?.image?.write(0, [UInt8](repeating: 0x5A, count: 256 * 512))
        var checksum: UInt64 = 0
        let startTime = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<100 {
            start(c, 0x20, lba: 0, sectors: 0) // 256 sectors
            for _ in 0..<(256 * 128) { checksum &+= UInt64(c.read(register: 0, width: 4)) }
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startTime) / 1e6
        XCTAssertEqual(checksum, UInt64(0x5A5A5A5A) * 256 * 128 * 100)
        print("ATA 12.5 MiB 32-bit PIO reads: \(elapsed) ms")
    }

    func testAccessBeyondEndFails() throws {
        let c = try channel()
        start(c, 0x20, lba: 16 << 11, sectors: 1)
        XCTAssertEqual(c.read(register: 7, width: 1) & 0x01, 0x01)
        XCTAssertEqual(c.read(register: 1, width: 1), 0x10)
    }
}
