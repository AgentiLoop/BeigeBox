import XCTest
@testable import BeigeBoxCore

final class RadeonMemoryIOTests: XCTestCase {
    private let base: UInt32 = 0x9800_0000

    private func mapped() throws -> ATIRadeon7000 {
        let card = ATIRadeon7000()
        try card.write(offset: 0x18, width: 4, value: base.byteSwapped)
        try card.write(offset: 4, width: 4, value: UInt32(2).byteSwapped)
        return card
    }

    func testMemoryDriveStrengthAcceptsReportedBootWrite() throws {
        let card = try mapped()
        XCTAssertFalse(card.survey)
        try card.memoryWrite(base + 0x17C, width: 4, value: 0xFEBF_CFFE)
        XCTAssertEqual(try card.memoryRead(base + 0x17C, width: 4), 0xFEBF_CFFE)
        XCTAssertEqual(card.reg(0x17C), 0xFECF_BFFE)
        XCTAssertTrue(card.surveyLog.isEmpty)
    }

    /// Tiger's live session stopped here after ~30 minutes: the driver writes 0x188.
    func testMemoryControllerLatch0x188IsStored() throws {
        let card = try mapped()
        try card.memoryWrite(base + 0x188, width: 4, value: 0x007C_0000)
        XCTAssertEqual(try card.memoryRead(base + 0x188, width: 4), 0x007C_0000)
    }
    /// A live Tiger session stopped here: the driver writes MEM_INIT_LAT_TIMER = 0x77777777.
    func testMemoryInitLatencyTimer0x154IsStored() throws {
        let card = try mapped()
        try card.memoryWrite(base + 0x154, width: 4, value: 0x7777_7777)
        XCTAssertEqual(try card.memoryRead(base + 0x154, width: 4), 0x7777_7777)
    }
    /// A live Tiger session stopped here: the driver writes 0x66000000 to 0x18C.
    func testMemoryController0x18CIsStored() throws {
        let card = try mapped()
        try card.memoryWrite(base + 0x18C, width: 4, value: 0x6600_0000)
        XCTAssertEqual(try card.memoryRead(base + 0x18C, width: 4), 0x6600_0000)
    }
    func testMemoryDriveStrengthPreservesByteLanesAndIndirectAccess() throws {
        let card = try mapped()
        try card.memoryWrite(base + 0x17C, width: 4, value: 0x1234_5678)
        try card.memoryWrite(base + 0x17D, width: 1, value: 0xAB)
        try card.memoryWrite(base + 0x17E, width: 2, value: 0xCDEF)
        XCTAssertEqual(try card.memoryRead(base + 0x17C, width: 4), 0x12AB_CDEF)
        try card.memoryWrite(base, width: 4, value: UInt32(0x17C).byteSwapped)
        XCTAssertEqual(try card.memoryRead(base + 4, width: 4), 0x12AB_CDEF)
        try card.memoryWrite(base + 4, width: 4, value: 0xFEBF_CFFE)
        XCTAssertEqual(try card.memoryRead(base + 0x17C, width: 4), 0xFEBF_CFFE)
    }

    func testMemoryDriveStrengthResetsAndUnknownRegistersStillStop() throws {
        let card = try mapped()
        try card.memoryWrite(base + 0x17C, width: 4, value: 0xFEBF_CFFE)
        card.reset()
        try card.write(offset: 0x18, width: 4, value: base.byteSwapped)
        try card.write(offset: 4, width: 4, value: UInt32(2).byteSwapped)
        XCTAssertEqual(try card.memoryRead(base + 0x17C, width: 4), 0)
        XCTAssertThrowsError(try card.memoryWrite(base + 0x1800, width: 4, value: 0x1234))
        XCTAssertThrowsError(try card.memoryRead(base + 0x1800, width: 4))
    }
}
