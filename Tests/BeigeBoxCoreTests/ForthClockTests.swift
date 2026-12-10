import XCTest
@testable import BeigeBoxCore

final class ForthClockTests: XCTestCase {
    func testClockValuesAndStackPreservation() throws {
        let forth = Forth()
        _ = try forth.interpret("77 88 >r")
        for value: UInt32 in [0, 1, 0x80000000, .max] {
            forth.milliseconds = { value }
            XCTAssertEqual(try forth.interpret("get-msecs", results: 1), [value])
            XCTAssertEqual(forth.stack, [77])
        }
        XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
    }

    func testCompiledAndExecutionTokenCallsReadFreshValues() throws {
        let forth = Forth()
        var value: UInt32 = 10
        forth.milliseconds = { value &+= 1; return value }
        _ = try forth.interpret(": clock get-msecs ;")
        XCTAssertEqual(value, 10)
        XCTAssertEqual(try forth.interpret("clock ' get-msecs execute clock", results: 3), [13, 12, 11])
    }

    func testUnsignedWraparoundInterval() throws {
        let forth = Forth()
        var value = UInt32.max - 1
        forth.milliseconds = { value }
        _ = try forth.interpret("get-msecs value start")
        value = 3
        XCTAssertEqual(try forth.interpret("get-msecs start -", results: 1), [5])
    }

    func testMissingAndFailingProvidersRestoreStacks() throws {
        let forth = Forth()
        _ = try forth.interpret("77 88 >r")
        XCTAssertThrowsError(try forth.interpret("get-msecs")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -21)
        }
        forth.milliseconds = { throw Forth.Fault(code: -123, description: "fixture") }
        XCTAssertThrowsError(try forth.interpret("get-msecs")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -123)
        }
        XCTAssertEqual(forth.stack, [77])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
    }

    func testClientIsolationAndBudgetedPolling() throws {
        let forth = Forth()
        var reads = 0
        forth.milliseconds = { reads += 1; return 42 }
        _ = try forth.interpret("73 : poll begin get-msecs drop again ;")
        XCTAssertEqual(try forth.clientInterpret("get-msecs", arguments: [], results: 1), [42])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertThrowsError(try forth.interpret("poll", budget: 30)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertGreaterThan(reads, 1)
        XCTAssertLessThanOrEqual(reads, 31)
        XCTAssertEqual(forth.stack, [73])
    }
}
