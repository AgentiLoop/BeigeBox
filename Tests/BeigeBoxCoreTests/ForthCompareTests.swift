import XCTest
@testable import BeigeBoxCore

final class ForthCompareTests: XCTestCase {
    func testUnsignedOrderingAndEmbeddedZero() throws {
        let forth = Forth()
        let bytes: [UInt32: UInt32] = [100: 0, 101: 128, 102: 255, 200: 0, 201: 127, 202: 255]
        forth.read = { address, width in
            XCTAssertEqual(width, 1)
            return try XCTUnwrap(bytes[address])
        }
        XCTAssertEqual(try forth.interpret("100 200 1 comp", results: 1), [0])
        XCTAssertEqual(try forth.interpret("100 200 3 comp", results: 1), [1])
        XCTAssertEqual(try forth.interpret("200 100 3 comp", results: 1), [.max])
        XCTAssertEqual(try forth.interpret("100 100 3 comp", results: 1), [0])
    }

    func testFirstDifferenceStopsReads() throws {
        let forth = Forth()
        var addresses: [UInt32] = []
        forth.read = { address, _ in
            addresses.append(address)
            return address == 100 ? 255 : 0
        }
        XCTAssertEqual(try forth.interpret("100 200 100 comp", results: 1), [1])
        XCTAssertEqual(addresses, [100, 200])
    }

    func testEmptyComparisonNeedsNoReader() throws {
        let forth = Forth()
        XCTAssertEqual(try forth.interpret("h# ffffffff h# ffffffff 0 comp", results: 1), [0])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testAddressBoundaryAndOverflow() throws {
        let forth = Forth()
        var addresses: [UInt32] = []
        forth.read = { address, _ in addresses.append(address); return 0x1FF }
        XCTAssertEqual(try forth.interpret("h# ffffffff 0 1 comp", results: 1), [0])
        XCTAssertEqual(addresses, [.max, 0])
        addresses.removeAll()
        for source in ["h# ffffffff 0 2 comp", "0 h# ffffffff 2 comp"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -9)
            }
        }
        XCTAssertTrue(addresses.isEmpty)
    }

    func testMissingReaderAndUnderflowRestoreStacks() throws {
        let forth = Forth()
        _ = try forth.interpret("77 88 >r")
        XCTAssertThrowsError(try forth.interpret("100 200 1 comp")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -9)
        }
        XCTAssertThrowsError(try forth.interpret("comp")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -4)
        }
        XCTAssertEqual(forth.stack, [77])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
    }

    func testProviderFaultPropagatesWithoutFurtherReads() throws {
        let forth = Forth()
        var reads = 0
        forth.read = { _, _ in
            reads += 1
            throw Forth.Fault(code: -123, description: "fixture read failure")
        }
        XCTAssertThrowsError(try forth.interpret("100 200 2 comp")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -123)
        }
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testLongEqualComparisonIsBudgeted() throws {
        let forth = Forth()
        var reads = 0
        forth.read = { _, _ in reads += 1; return 0 }
        XCTAssertThrowsError(try forth.interpret("0 0 h# ffffffff comp", budget: 20)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertGreaterThan(reads, 0)
        XCTAssertLessThanOrEqual(reads, 40)
        XCTAssertTrue(forth.stack.isEmpty)
        XCTAssertEqual(try forth.interpret("0 0 2 comp", results: 1), [0])
    }

    func testCompiledAndClientCallsUseSameComparison() throws {
        let forth = Forth()
        forth.read = { address, _ in address & 0xFF }
        _ = try forth.interpret(": compare comp ; 73")
        XCTAssertEqual(try forth.clientInterpret("compare", arguments: [1, 2, 1], results: 1), [.max])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("1 if 2 1 1 compare else 0 then", results: 1), [1])
        XCTAssertEqual(forth.stack, [73])
    }
}
