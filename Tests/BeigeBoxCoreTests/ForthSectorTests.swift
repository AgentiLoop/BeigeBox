import XCTest
@testable import BeigeBoxCore

final class ForthSectorTests: XCTestCase {
    func testUnsignedProductLowThenHighCells() throws {
        let forth = Forth()
        for (a, b) in [(UInt32.max, UInt32.max), (0x80000000, 512), (0, UInt32.max), (7, 9)] {
            let product = UInt64(a) * UInt64(b)
            XCTAssertEqual(try forth.clientInterpret("um*", arguments: [a, b], results: 2),
                           [UInt32(product >> 32), UInt32(truncatingIfNeeded: product)])
        }
    }

    func testBoundsOrderAndCellWrapping() throws {
        let forth = Forth()
        XCTAssertEqual(try forth.interpret("100 20 bounds", results: 2), [100, 120])
        XCTAssertEqual(try forth.interpret("h# ffffffff 2 bounds", results: 2), [.max, 1])
        XCTAssertEqual(try forth.interpret("42 0 bounds", results: 2), [42, 42])
    }

    func testEraseOnlyRequestedBytesAndCompiledUse() throws {
        let forth = Forth()
        var bytes = [UInt32](repeating: 255, count: 6)
        forth.write = { address, width, value in
            XCTAssertEqual(width, 1)
            XCTAssertEqual(value, 0)
            bytes[Int(address)] = value
        }
        _ = try forth.interpret(": clear erase ; 1 4 clear")
        XCTAssertEqual(bytes, [255, 0, 0, 0, 0, 255])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testEmptyEraseNeedsNoWriter() throws {
        let forth = Forth()
        _ = try forth.interpret("h# ffffffff 0 erase")
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testEraseAddressBoundaryAndOverflow() throws {
        let forth = Forth()
        var addresses: [UInt32] = []
        forth.write = { address, _, _ in addresses.append(address) }
        _ = try forth.interpret("h# ffffffff 1 erase")
        XCTAssertEqual(addresses, [.max])
        addresses.removeAll()
        XCTAssertThrowsError(try forth.interpret("h# ffffffff 2 erase")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -9)
        }
        XCTAssertTrue(addresses.isEmpty)
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testMissingWriterAndUnderflowRestoreStacks() throws {
        let forth = Forth()
        _ = try forth.interpret("77 88 >r")
        XCTAssertThrowsError(try forth.interpret("100 1 erase")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -9)
        }
        for word in ["erase", "bounds", "um*"] {
            XCTAssertThrowsError(try forth.interpret(word)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -4)
            }
            XCTAssertEqual(forth.stack, [77])
        }
        XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
    }

    func testEraseProviderFaultStopsWritesAndRestoresStacks() throws {
        let forth = Forth()
        var addresses: [UInt32] = []
        forth.write = { address, _, _ in
            addresses.append(address)
            if address == 101 { throw Forth.Fault(code: -123, description: "fixture write failure") }
        }
        _ = try forth.interpret("77 88 >r")
        XCTAssertThrowsError(try forth.interpret("100 3 erase")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -123)
        }
        XCTAssertEqual(addresses, [100, 101])
        XCTAssertEqual(forth.stack, [77])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
    }

    func testEraseChargesBudgetBeforeEachWriteAndRecovers() throws {
        let forth = Forth()
        var writes = 0
        forth.write = { _, _, _ in writes += 1 }
        XCTAssertThrowsError(try forth.interpret("0 h# ffffffff erase", budget: 20)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertGreaterThan(writes, 0)
        XCTAssertLessThan(writes, 20)
        XCTAssertTrue(forth.stack.isEmpty)
        writes = 0
        _ = try forth.interpret("0 2 erase")
        XCTAssertEqual(writes, 2)
    }
}
