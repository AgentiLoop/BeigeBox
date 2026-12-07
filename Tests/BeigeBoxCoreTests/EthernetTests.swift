import XCTest
@testable import BeigeBoxCore

/// BMAC Ethernet: the station-address EEPROM the guest bit-bangs, and frames moving
/// in both directions through DBDMA channels 2 and 3. The EEPROM sequence is the one
/// the Mac OS ROM driver performs (Heathrow +0x11190, measured 2026-12-07: 180 writes
/// and 48 reads, i.e. three sixteen-bit words) and that Linux's bmac.c performs.
final class EthernetTests: XCTestCase {
    private func machine() throws -> Machine {
        let m = try Machine(rom: [UInt8](repeating: 0, count: MemoryBus.romSize), ramSize: 1 << 20)
        try m.heathrow.write(offset: 0x10, width: 4, value: UInt32(0xF300_0000).byteSwapped)
        try m.heathrow.write(offset: 0x04, width: 2, value: 0x0600) // memory space and bus master
        return m
    }
    /// A sixteen-bit little-endian BMAC register, addressed as the driver does.
    private func set(_ m: Machine, _ register: UInt32, _ value: UInt16) throws {
        try m.heathrow.memoryWrite(0xF300_0000 + 0x11000 + register, width: 2, value: UInt32(value.byteSwapped))
    }
    private func get(_ m: Machine, _ register: UInt32) throws -> UInt16 {
        UInt16(truncatingIfNeeded: try m.heathrow.memoryRead(0xF300_0000 + 0x11000 + register, width: 2)).byteSwapped
    }
    private func descriptor(_ m: Machine, _ at: UInt32, _ words: [UInt32]) throws {
        for (k, w) in words.enumerated() { try m.bus.write(at + UInt32(k * 4), value: w.byteSwapped) }
    }

    /// bmac.c `bmac_clock_in_bit` / `bmac_clock_out_bit`: chip select 0x1, clock 0x2,
    /// data in 0x8, data out 0x4.
    private func clockIn(_ m: Machine, _ bit: UInt16) throws {
        let data = bit << 3
        try set(m, BMAC.sromcsr, data | 1)
        try set(m, BMAC.sromcsr, data | 1 | 2)
        try set(m, BMAC.sromcsr, data | 1)
    }
    private func clockOut(_ m: Machine) throws -> UInt16 {
        try set(m, BMAC.sromcsr, 1 | 2)
        let value = (try get(m, BMAC.sromcsr) >> 2) & 1
        try set(m, BMAC.sromcsr, 1)
        return value
    }
    private func readEEPROM(_ m: Machine, word: UInt16) throws -> UInt16 {
        try set(m, BMAC.sromcsr, 0)
        for bit in [1, 1, 0] { try clockIn(m, UInt16(bit)) }    // read command 110
        for k in stride(from: 5, through: 0, by: -1) { try clockIn(m, (word >> UInt16(k)) & 1) }
        var data: UInt16 = 0
        for _ in 0..<16 { data = data << 1 | (try clockOut(m)) }
        try set(m, BMAC.sromcsr, 0)
        return data
    }

    func testStationAddressComesOutOfTheSerialEEPROM() throws {
        let m = try machine()
        m.heathrow.ethernet.macAddress = [0x02, 0xBE, 0x16, 0x12, 0x34, 0x56]
        var address = [UInt8]()
        for word in 0..<3 {
            let data = try readEEPROM(m, word: UInt16(10 + word)) // EnetAddressOffset/2
            address.append(BMAC.bitReverse(UInt8(data & 0xFF)))
            address.append(BMAC.bitReverse(UInt8(data >> 8)))
        }
        XCTAssertEqual(address, [0x02, 0xBE, 0x16, 0x12, 0x34, 0x56])
        XCTAssertEqual(try readEEPROM(m, word: 3), 0, "unprogrammed words read zero")
    }

    func testTransmitIsOneFramePerOutputLast() throws {
        let m = try machine()
        let link = LoopbackEthernetLink()
        m.heathrow.ethernet.link = link
        let frame: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02, 0xBE, 0x16, 0xB0, 0x00, 0x01,
                              0x08, 0x06] + [UInt8](repeating: 0xA5, count: 14)
        for (k, byte) in frame.enumerated() { try m.bus.write(0x2000 + UInt32(k), width: 1, value: UInt32(byte)) }
        // OUTPUT_MORE then OUTPUT_LAST: the two halves are one frame on the wire.
        try descriptor(m, 0x1000, [0x0000_0000 | 14, 0x2000, 0, 0])
        try descriptor(m, 0x1010, [0x1030_0000 | 14, 0x200E, 0, 0]) // interrupt always
        try descriptor(m, 0x1020, [0x7000_0000, 0, 0, 0])           // STOP
        try m.bus.write(0x100, value: 0x4800_0000)
        m.cpu.pc = 0x100
        try set(m, BMAC.txcfg, UInt16(BMAC.txMACEnable))
        try m.heathrow.memoryWrite(0xF300_0000 + 0x820C, width: 4, value: UInt32(0x1000).byteSwapped)
        try m.heathrow.memoryWrite(0xF300_0000 + 0x8200, width: 4, value: UInt32(0x8000_8000).byteSwapped)
        try m.run(4096)
        XCTAssertEqual(link.sent.count, 1)
        // The transmitter pads the 28-byte frame to the 60-byte minimum.
        XCTAssertEqual(link.sent.first?.count, 60)
        XCTAssertEqual(Array(link.sent.first?.prefix(28) ?? []), frame)
        XCTAssertEqual(m.heathrow.ethernet.framesSent, 1)
        XCTAssertEqual(m.heathrow.interruptEvents[1] & 1, 1, "transmit DMA interrupt 32")
        XCTAssertEqual(m.heathrow.interruptEvents[0] & (1 << 2), 0)
    }

    func testTransmitIsSilentWhileTheTransmitterIsDisabled() {
        let ethernet = BMAC()
        let link = LoopbackEthernetLink()
        ethernet.link = link
        ethernet.dmaOutput([UInt8](repeating: 0, count: 64), last: true)
        XCTAssertTrue(link.sent.isEmpty, "TXCFG TxMACEnable is clear")
        XCTAssertEqual(ethernet.framesSent, 0)
    }

    func testReceiveWritesFrameCheckSequenceAndStatusAndFilters() throws {
        let m = try machine()
        let ethernet = m.heathrow.ethernet, link = LoopbackEthernetLink()
        ethernet.link = link
        ethernet.macAddress = [0x02, 0xBE, 0x16, 0xB0, 0x00, 0x01]
        let payload = [UInt8](repeating: 0x5A, count: 46)
        let mine: [UInt8] = ethernet.macAddress + [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x08, 0x00] + payload
        let other: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x00, 0x09] + [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x08, 0x00] + payload
        link.incoming = [other, mine]
        try descriptor(m, 0x1000, [0x3030_0000 | 1520, 0x3000, 0, 0]) // INPUT_LAST, interrupt always
        try descriptor(m, 0x1010, [0x7000_0000, 0, 0, 0])
        try m.bus.write(0x100, value: 0x4800_0000)
        m.cpu.pc = 0x100
        try set(m, BMAC.rxcfg, UInt16(BMAC.rxMACEnable))
        try m.heathrow.memoryWrite(0xF300_0000 + 0x830C, width: 4, value: UInt32(0x1000).byteSwapped)
        try m.heathrow.memoryWrite(0xF300_0000 + 0x8300, width: 4, value: UInt32(0x8000_8000).byteSwapped)
        try m.run(4096)
        XCTAssertEqual(ethernet.framesFiltered, 1, "the frame addressed elsewhere is dropped")
        XCTAssertEqual(ethernet.framesReceived, 1)
        var written = [UInt8]()
        for k in 0..<(mine.count + 6) { written.append(UInt8(try m.bus.read(0x3000 + UInt32(k), width: 1))) }
        XCTAssertEqual(Array(written.prefix(mine.count)), mine)
        XCTAssertEqual(Array(written.dropFirst(mine.count).prefix(4)), BMAC.frameCheckSequence(mine))
        let receivedLength = try m.bus.read(0x3000 + UInt32(mine.count + 4), width: 2)
        XCTAssertEqual(receivedLength, UInt32(mine.count + 4),
                       "Receive trailer length includes the four FCS bytes")
        XCTAssertEqual(receivedLength - 4, UInt32(mine.count),
                       "Mac OS subtracts the FCS before delivering the frame")
        // The driver computes the frame length as requested - residual - 2 - 4.
        let residual = try m.bus.read(0x100C).byteSwapped & 0xFFFF
        XCTAssertEqual(1520 - Int(residual) - 2 - 4, mine.count)
        XCTAssertEqual(m.heathrow.interruptEvents[1] & 2, 2, "receive DMA interrupt 33")
        XCTAssertEqual(m.heathrow.interruptEvents[0] & (1 << 3), 0)
    }

    func testReceiveEndOfFrameBranchesAndCompletesEachDescriptor() throws {
        let m = try machine()
        let ethernet = m.heathrow.ethernet, link = LoopbackEthernetLink()
        ethernet.link = link
        let frames = [590, 60].map { count in
            ethernet.macAddress + [UInt8](repeating: 0x5A, count: count - 6)
        }
        try set(m, BMAC.rxcfg, UInt16(BMAC.rxMACEnable))
        let dma = m.heathrow.dbdma[3]
        dma.branchSelect = 0x0040_0040
        dma.interruptSelect = 0x0040_0040
        try descriptor(m, 0x1000, [0x2014_0600, 0x3000, 0x1020, 0])
        try descriptor(m, 0x1010, [0x7000_0000, 0, 0, 0])
        try descriptor(m, 0x1020, [0x6000_0000, 0, 0, 0])
        try descriptor(m, 0x1030, [0x2014_0600, 0x4000, 0x1050, 0])
        try descriptor(m, 0x1040, [0x7000_0000, 0, 0, 0])
        try descriptor(m, 0x1050, [0x7000_0000, 0, 0, 0])
        dma.commandPointer = 0x1000
        dma.writeControl(0x8000_8000)
        dma.run(bus: m.bus, budget: 8)
        XCTAssertEqual(dma.commandPointer, 0x1000, "No packet: do not complete or branch")
        XCTAssertFalse(dma.interruptRaised)
        link.incoming = frames
        dma.run(bus: m.bus, budget: 8)
        XCTAssertEqual(dma.commandPointer, 0x1050)
        XCTAssertTrue(dma.interruptRaised, "S6 signals receive completion")
        for (index, frame) in frames.enumerated() {
            let result = try m.bus.read(index == 0 ? 0x100C : 0x103C).byteSwapped
            XCTAssertEqual(result & 0xFFFF, UInt32(1536 - frame.count - 6))
            XCTAssertEqual((result >> 16) & 0x0140, 0x0140, "Current descriptor reports BT and S6")
            let address: UInt32 = index == 0 ? 0x3000 : 0x4000
            XCTAssertEqual(try m.bus.read(address + UInt32(frame.count + 4), width: 2), UInt32(frame.count + 4))
        }
        XCTAssertEqual((try m.bus.read(0x102C).byteSwapped >> 16) & 0x0100, 0,
                       "A non-branching command must not inherit the previous BT bit")
    }

    func testStatusEventsReadClearAndDriveTheInterrupt() {
        let ethernet = BMAC()
        var asserted = [Bool]()
        ethernet.onInterrupt = { asserted.append($0) }
        ethernet.write(offset: BMAC.rxcfg, width: 2, value: UInt32(UInt16(BMAC.rxMACEnable).byteSwapped))
        let link = LoopbackEthernetLink()
        link.incoming = [[UInt8](repeating: 0xFF, count: 60)]
        ethernet.link = link
        XCTAssertNotNil(ethernet.dmaInput(1520))
        XCTAssertEqual(asserted.last, false, "every event is masked off after reset")
        // INTDISABLE with the receive bit clear enables it (bmac.h EnableNormal).
        ethernet.write(offset: BMAC.intdisable, width: 4, value: UInt32(0xFFFF_FFFE).byteSwapped)
        XCTAssertEqual(asserted.last, true)
        let status = ethernet.read(offset: BMAC.status, width: 4).byteSwapped
        XCTAssertEqual(status, BMAC.frameReceived)
        XCTAssertEqual(ethernet.read(offset: BMAC.status, width: 4), 0, "reading STATUS clears it")
        XCTAssertEqual(asserted.last, false)
    }
}
