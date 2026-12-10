import XCTest
@testable import BeigeBoxCore

final class ForthPackageTests: XCTestCase {
    func testLookupFlagsAndCasePreservation() throws {
        let forth = Forth()
        let bytes = Array("/Memory".utf8)
        forth.read = { address, width in
            XCTAssertEqual(width, 1)
            return UInt32(bytes[Int(address - 4096)])
        }
        forth.findPackage = { name in XCTAssertEqual(name, "/Memory"); return 37 }
        XCTAssertEqual(try forth.clientInterpret("find-package", arguments: [7, 4096], results: 2), [.max, 37])
        forth.findPackage = { _ in nil }
        XCTAssertEqual(try forth.clientInterpret("find-package", arguments: [7, 4096], results: 1), [0])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testCompiledPropertyAccessAndEmptyProperty() throws {
        let forth = Forth()
        forth.read = { _, _ in 120 }
        forth.packageProperty = { handle, name in
            XCTAssertEqual(handle, 37); XCTAssertEqual(name, "x")
            return (8192, 0)
        }
        _ = try forth.interpret(": property get-package-property ;")
        XCTAssertEqual(try forth.clientInterpret("property", arguments: [37, 1, 4096], results: 3), [0, 0, 8192])
        forth.packageProperty = { _, _ in nil }
        XCTAssertEqual(try forth.clientInterpret("property", arguments: [37, 1, 4096], results: 1), [.max])
    }

    func testInvalidNamesNeverReachProvider() throws {
        let forth = Forth()
        var calls = 0, reads = 0
        forth.findPackage = { _ in calls += 1; return 1 }
        forth.read = { _, _ in reads += 1; return 0 }
        for args: [UInt32] in [[65537, 4096], [2, .max], [1, 4096]] {
            XCTAssertThrowsError(try forth.interpret("find-package", arguments: args)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -9)
            }
        }
        XCTAssertEqual(reads, 1)
        forth.read = { _, _ in 255 }
        XCTAssertThrowsError(try forth.interpret("find-package", arguments: [1, 4096]))
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testMissingProvidersAndReadFaultsRestoreStacks() throws {
        let forth = Forth()
        _ = try forth.interpret("73 99 >r")
        for source in ["0 0 find-package", "0 0 1 get-package-property"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -21)
            }
        }
        forth.read = { _, _ in throw Forth.Fault(code: -57, description: "read failed") }
        XCTAssertThrowsError(try forth.interpret("4096 1 find-package")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -57)
        }
        forth.packageProperty = { _, _ in throw Forth.Fault(code: -8, description: "storage exhausted") }
        XCTAssertThrowsError(try forth.interpret("0 0 1 get-package-property")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -8)
        }
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [99])
    }

    func testNameReadsConsumeBudgetBeforeLookup() throws {
        let forth = Forth()
        var reads = 0, calls = 0
        forth.read = { _, _ in reads += 1; return 120 }
        forth.findPackage = { _ in calls += 1; return nil }
        XCTAssertThrowsError(try forth.interpret("find-package", arguments: [4, 4096], budget: 5)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(forth.stack.isEmpty)
        XCTAssertEqual(try forth.interpret("find-package", arguments: [4, 4096], results: 1, budget: 6), [0])
        XCTAssertEqual(calls, 1)
    }
}
