import XCTest
@testable import BeigeBoxCore

final class ATADiskTests: XCTestCase {
    private var url: URL!

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("beigebox-\(UUID().uuidString).img")
    }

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

    func testIdentifyReportsImageCapacity() throws {
        let c = try channel()
        c.write(register: 7, width: 1, value: 0xEC)
        XCTAssertEqual(c.read(register: 7, width: 1), 0x58)
        let words = (0..<256).map { _ in c.readDataWord() }
        XCTAssertEqual(UInt32(words[60]) | UInt32(words[61]) << 16, 16 << 11)
        XCTAssertEqual(c.read(register: 7, width: 1), 0x50)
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

    func testAccessBeyondEndFails() throws {
        let c = try channel()
        start(c, 0x20, lba: 16 << 11, sectors: 1)
        XCTAssertEqual(c.read(register: 7, width: 1) & 0x01, 0x01)
        XCTAssertEqual(c.read(register: 1, width: 1), 0x10)
    }
}
