import XCTest
@testable import BeigeBoxCore

/// Drives the OHCI model the way a host controller driver does: registers, an HCCA, EDs
/// and TDs in guest RAM. The "driver" here is test scaffolding written from OpenHCI 1.0a.
final class OHCIControllerTests: XCTestCase {
    private final class Medium: USBStorageMedium {
        var bytes = [UInt8](repeating: 0, count: 64 * 512)
        var size: UInt64 { UInt64(bytes.count) }
        var readOnly = false
        var isPresent = true
        func read(offset: UInt64, count: Int) throws -> [UInt8] { Array(bytes[Int(offset)..<(Int(offset) + count)]) }
        func write(offset: UInt64, bytes: [UInt8]) throws {
            self.bytes.replaceSubrange(Int(offset)..<(Int(offset) + bytes.count), with: bytes)
        }
        func synchronize() throws {}
    }

    private let base: UInt32 = 0x8000_0000
    private let hcca: UInt32 = 0x10000, controlED: UInt32 = 0x11000
    private let inED: UInt32 = 0x11010, outED: UInt32 = 0x11020
    private var bus: MemoryBus?
    private var hc: OHCIController?
    private var medium = Medium()
    private var interrupts: [Bool] = []
    private var nextTD: UInt32 = 0x12000

    override func setUpWithError() throws {
        let bus = try MemoryBus(ramSize: 1 << 20, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let hc = OHCIController(bus: bus, cyclesPerSecond: 1_000_000)
        self.bus = bus
        self.hc = hc
        hc.onInterrupt = { [unowned self] in interrupts.append($0) }
        medium = Medium()
        hc.connect(USBStorageDevice(storage: try USBMassStorage(medium: medium)), port: 0)
        try hc.write(offset: 0x10, width: 4, value: base.byteSwapped)
        try hc.write(offset: 0x04, width: 4, value: UInt32(0x0006).byteSwapped)
    }

    private func reg(_ offset: UInt32) throws -> UInt32 { try XCTUnwrap(hc).memoryRead(base + offset, width: 4).byteSwapped }
    private func set(_ offset: UInt32, _ value: UInt32) throws { try XCTUnwrap(hc).memoryWrite(base + offset, width: 4, value: value.byteSwapped) }
    private func put(_ address: UInt32, _ value: UInt32) {
        guard let bus else { XCTFail("Missing memory bus"); return }
        bus.writeDMA(address, bytes: ArraySlice((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }))
    }
    private func get(_ address: UInt32) -> UInt32 {
        guard let bus else { XCTFail("Missing memory bus"); return 0 }
        return bus.readDMA(address, count: 4).enumerated().reduce(0) { $0 | UInt32($1.element) << ($1.offset * 8) }
    }
    private func frames(_ count: Int) {
        guard let hc else { XCTFail("Missing host controller"); return }
        hc.tick(1000 * count)
    }

    /// Reset, run the root hub port reset and go operational with both lists enabled.
    private func start() throws {
        try set(0x08, 1)                                // HCR
        XCTAssertEqual(try reg(0x04) & 0xC0, 0xC0)       // UsbSuspend
        try set(0x34, 0xA782_2EDF)
        try set(0x18, hcca)
        for k in 0..<32 { put(hcca + UInt32(4 * k), 0) }
        try set(0x10, 0x8000_0046)                       // MIE, RHSC, WDH, SF... (SF masked below)
        try set(0x14, 0x4)
        try set(0x04, 0xB0)                               // Operational, CLE, BLE
        XCTAssertEqual(try reg(0x54) & 0x0001_0101, 0x0001_0101, "connected, powered, connect change")
        try set(0x54, 0x0001_0000)
        try set(0x54, 0x10)                               // SetPortReset
        XCTAssertEqual(try reg(0x54) & 0x10, 0x10)
        frames(11)
        XCTAssertEqual(try reg(0x54) & 0x0010_0013, 0x0010_0003, "reset complete: enabled, PRSC")
        try set(0x54, 0x0010_0000)
        try set(0x0C, 0xFFFF_FFFF)
    }

    private struct TD { let address: UInt32; let bufferStart: UInt32; let length: Int }

    /// Append a TD before the ED's tail: `pid` 0 SETUP, 1 OUT, 2 IN, 3 = from the ED.
    private func td(_ pid: UInt32, toggle: UInt32?, buffer: UInt32, length: Int, end: UInt32? = nil,
                    rounding: Bool = false, delay: UInt32 = 0) -> TD {
        let address = nextTD; nextTD += 16
        let t = toggle.map { 0x2 | $0 } ?? 0
        put(address, 0xF000_0000 | t << 24 | delay << 21 | (pid & 3) << 19 | (rounding ? 0x4_0000 : 0))
        put(address + 4, length == 0 ? 0 : buffer)
        put(address + 8, nextTD)
        put(address + 12, length == 0 ? 0 : end ?? buffer + UInt32(length) - 1)
        return TD(address: address, bufferStart: buffer, length: length)
    }

    private func ed(_ ed: UInt32, address: UInt32, endpoint: UInt32, direction: UInt32, first: UInt32) {
        put(ed, 64 << 16 | direction << 11 | endpoint << 7 | address)
        put(ed + 4, nextTD)     // tail: the next TD to be written
        put(ed + 8, first | (get(ed + 8) & 2))
        put(ed + 12, 0)
    }

    /// Run frames until the controller writes the done queue back; return retired TDs in order.
    private func done(limit: Int = 50) throws -> [UInt32] {
        for _ in 0..<limit {
            frames(1)
            if try reg(0x0C) & 2 != 0 {
                var list: [UInt32] = [], td = get(hcca + 0x84) & ~0xF
                while td != 0 { list.insert(td, at: 0); td = get(td + 8) & ~0xF }
                try set(0x0C, 2)
                return list
            }
        }
        XCTFail("no done-queue write-back"); return []
    }

    private func code(_ td: UInt32) -> UInt32 { get(td) >> 28 }

    @discardableResult
    private func control(address: UInt32, _ setup: [UInt8], input: Int = 0) throws -> [UInt8] {
        let bus = try XCTUnwrap(bus)
        let first = nextTD
        bus.writeDMA(0x20000, bytes: setup[...])
        var tds = [td(0, toggle: 0, buffer: 0x20000, length: 8)]
        if input > 0 { tds.append(td(2, toggle: 1, buffer: 0x21000, length: input, rounding: true)) }
        tds.append(td(input > 0 ? 1 : 2, toggle: 1, buffer: 0, length: 0))
        ed(controlED, address: address, endpoint: 0, direction: 0, first: first)
        try set(0x20, controlED)
        try set(0x08, 2) // ControlListFilled
        let retired = try done()
        XCTAssertEqual(retired, tds.map(\.address))
        for td in tds { XCTAssertEqual(code(td.address), 0, "TD \(hex(td.address))") }
        guard input > 0 else { return [] }
        let left = get(tds[1].address + 4)
        let got = left == 0 ? input : Int(left - 0x21000)
        return bus.readDMA(0x21000, count: got)
    }

    private func cbw(_ cdb: [UInt8], length: UInt32, input: Bool) -> [UInt8] {
        func le(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) } }
        return le(0x4342_5355) + le(7) + le(length) + [input ? 0x80 : 0, 0, UInt8(cdb.count)] + cdb + [UInt8](repeating: 0, count: 16 - cdb.count)
    }

    /// One Bulk-Only command: CBW out, data, CSW in. Returns the data read and the CSW.
    private func command(_ cdb: [UInt8], input: Int = 0, output: [UInt8] = [], inBuffer: UInt32 = 0x23000,
                         inEnd: UInt32? = nil) throws -> (data: [UInt8], csw: [UInt8]) {
        let bus = try XCTUnwrap(bus)
        bus.writeDMA(0x22000, bytes: cbw(cdb, length: UInt32(max(input, output.count)), input: input > 0)[...])
        let outFirst = nextTD
        var outTDs = [td(3, toggle: nil, buffer: 0x22000, length: 31)]
        if !output.isEmpty {
            bus.writeDMA(0x24000, bytes: output[...])
            outTDs.append(td(3, toggle: nil, buffer: 0x24000, length: output.count))
        }
        ed(outED, address: 5, endpoint: 2, direction: 1, first: outFirst)
        let inFirst = nextTD
        var inTDs: [TD] = []
        if input > 0 { inTDs.append(td(3, toggle: nil, buffer: inBuffer, length: input, end: inEnd)) }
        inTDs.append(td(3, toggle: nil, buffer: 0x25000, length: 13))
        ed(inED, address: 5, endpoint: 1, direction: 2, first: inFirst)
        put(outED + 12, inED)
        try set(0x28, outED)
        try set(0x08, 4) // BulkListFilled
        var retired: [UInt32] = []
        for _ in 0..<20 where retired.count < outTDs.count + inTDs.count { retired += try done() }
        XCTAssertEqual(Set(retired), Set((outTDs + inTDs).map(\.address)))
        for td in outTDs + inTDs { XCTAssertEqual(code(td.address), 0, "TD \(hex(td.address))") }
        var data: [UInt8] = []
        if input > 0, let end = inEnd {
            let first = Int(0x1000 - (inBuffer & 0xFFF))
            data = bus.readDMA(inBuffer, count: first) + bus.readDMA(end & ~0xFFF, count: input - first)
        } else if input > 0 {
            data = bus.readDMA(inBuffer, count: input)
        }
        return (data, bus.readDMA(0x25000, count: 13))
    }

    private func enumerate() throws {
        try start()
        let device = try control(address: 0, [0x80, 6, 0, 1, 0, 0, 64, 0], input: 64)
        XCTAssertEqual(device.count, 18)
        XCTAssertEqual(Array(device.prefix(2)), [18, 1])
        try control(address: 0, [0x00, 5, 5, 0, 0, 0, 0, 0])
        let configuration = try control(address: 5, [0x80, 6, 0, 2, 0, 0, 0xFF, 0], input: 255)
        XCTAssertEqual(configuration.count, 32)
        XCTAssertEqual(Array(configuration[9 + 5...9 + 7]), [8, 6, 0x50], "mass storage, SCSI, bulk-only")
        try control(address: 5, [0x00, 9, 1, 0, 0, 0, 0, 0])
        XCTAssertEqual(try control(address: 5, [0xA1, 0xFE, 0, 0, 0, 0, 1, 0], input: 1), [0])
    }

    func testRootHubResetEnumerationAndInterrupt() throws {
        try enumerate()
        XCTAssertTrue(interrupts.contains(true), "INTA# asserted for the root hub / done queue")
        try set(0x0C, 0xFFFF_FFFF)
        frames(1)
        XCTAssertEqual(interrupts.last, false)
    }

    func testInquiryWriteAndReadBackThroughBulkPipes() throws {
        try enumerate()
        let inquiry = try command([0x12, 0, 0, 0, 36, 0], input: 36)
        XCTAssertEqual(Array(inquiry.data[8..<16]), Array("BeigeBox".utf8))
        XCTAssertEqual(inquiry.csw[12], 0)
        let pattern = (0..<512).map { UInt8(truncatingIfNeeded: $0 * 7) }
        let write = try command([0x2A, 0, 0, 0, 0, 3, 0, 0, 1, 0], output: pattern)
        XCTAssertEqual(write.csw[12], 0)
        XCTAssertEqual(Array(medium.bytes[1536..<2048]), pattern)
        // Read back into a buffer that crosses into a different page (OpenHCI 4.3.1.3.2).
        let read = try command([0x28, 0, 0, 0, 0, 3, 0, 0, 1, 0], input: 512, inBuffer: 0x26F00, inEnd: 0x300FF)
        XCTAssertEqual(read.data, pattern)
        XCTAssertEqual(read.csw[12], 0)
    }

    func testBulkInWithoutCommandWaitsWithoutRetiring() throws {
        try enumerate()
        let first = nextTD
        let pending = td(3, toggle: nil, buffer: 0x25000, length: 13)
        ed(inED, address: 5, endpoint: 1, direction: 2, first: first)
        try set(0x28, inED)
        try set(0x08, 4)
        frames(10)
        XCTAssertEqual(try reg(0x0C) & 2, 0, "a NAKed TD stays on its ED")
        XCTAssertEqual(code(pending.address), 0xF)
        XCTAssertEqual(get(inED + 8) & ~0xF, pending.address)
    }

    func testUnknownAddressIsDeviceNotRespondingAndHaltsED() throws {
        let bus = try XCTUnwrap(bus)
        try start()
        let first = nextTD
        bus.writeDMA(0x20000, bytes: [0x80, 6, 0, 1, 0, 0, 18, 0][...])
        let setup = td(0, toggle: 0, buffer: 0x20000, length: 8)
        ed(controlED, address: 9, endpoint: 0, direction: 0, first: first)
        try set(0x20, controlED); try set(0x08, 2)
        XCTAssertEqual(try done(), [setup.address])
        XCTAssertEqual(code(setup.address), 5)
        XCTAssertEqual(get(controlED + 8) & 1, 1, "halted")
    }

    func testBusMasterOutsideRAMIsUnrecoverable() throws {
        try start()
        let first = nextTD
        let setup = td(0, toggle: 0, buffer: 0x4000_0000, length: 8)
        _ = setup
        ed(controlED, address: 0, endpoint: 0, direction: 0, first: first)
        try set(0x20, controlED); try set(0x08, 2)
        frames(2)
        XCTAssertEqual(try reg(0x0C) & 0x10, 0x10)
        XCTAssertEqual(try reg(0x04) & 0xC0, 0xC0, "stopped in UsbSuspend")
    }

    func testConfigurationIdentityAndBARSizing() throws {
        let hc = try XCTUnwrap(hc)
        XCTAssertEqual(try hc.read(offset: 0, width: 4).byteSwapped, 0x0035_1033)
        XCTAssertEqual(try hc.read(offset: 8, width: 4).byteSwapped, 0x0C03_1043)
        try hc.write(offset: 0x10, width: 4, value: 0xFFFF_FFFF)
        XCTAssertEqual(try hc.read(offset: 0x10, width: 4).byteSwapped, 0xFFFF_F000)
        XCTAssertEqual(try hc.read(offset: 0x3D, width: 1), 1, "INTA#")
        try hc.write(offset: 0x04, width: 4, value: 0)
        XCTAssertFalse(hc.decodes(0xFFFF_F000))
    }
}
