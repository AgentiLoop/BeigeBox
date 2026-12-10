import XCTest
@testable import BeigeBoxCore

final class ForthSignedComparisonTests: XCTestCase {
    func testSignedBoundariesAndCanonicalFlags() throws {
        let forth = Forth()
        let values: [Int32] = [.min, .min + 1, -111, -1, 0, 1, 111, .max - 1, .max]
        for left in values {
            for right in values {
                XCTAssertEqual(try forth.interpret(">=", arguments: [UInt32(bitPattern: right), UInt32(bitPattern: left)], results: 1),
                               [left >= right ? UInt32.max : 0], "\(left) >= \(right)")
                XCTAssertTrue(forth.stack.isEmpty)
            }
        }
    }

    func testCompiledAndTokenComparisonsPreserveSurroundingStacks() throws {
        let forth = Forth()
        _ = try forth.interpret("77 88 >r : ge >= ; : token-ge ['] >= execute ;")
        for source in ["-1 0 ge", "-1 0 ' >= execute", "-1 0 token-ge"] {
            XCTAssertEqual(try forth.interpret(source, results: 1), [0])
            XCTAssertEqual(forth.stack, [77])
        }
        XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
    }

    func testUnderflowRestoresBothStacks() throws {
        for source in [">=", ": ge >= ; ge", "' >= execute"] {
            for initial in ["88 >r", "88 >r 42"] {
                let forth = Forth()
                _ = try forth.interpret(initial)
                let saved = forth.stack
                XCTAssertThrowsError(try forth.interpret(source)) { error in
                    XCTAssertEqual((error as? Forth.Fault)?.code, -4)
                }
                XCTAssertEqual(forth.stack, saved)
                XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
            }
        }
    }

    func testClientArgumentOrderAndIsolation() throws {
        let forth = Forth()
        _ = try forth.interpret("73 91 >r")
        XCTAssertEqual(try forth.clientInterpret(">=", arguments: [111, 110], results: 1), [0])
        XCTAssertEqual(try forth.clientInterpret(">=", arguments: [111, 111], results: 1), [.max])
        XCTAssertEqual(try forth.clientInterpret(">=", arguments: [111, 112], results: 1), [.max])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [91])
    }

    func testSpinnerThresholdAndStageWrapWithFixtureDrawing() throws {
        let forth = Forth()
        var now: UInt32 = 0
        forth.milliseconds = { now }
        _ = try forth.interpret("0 value last-spin 0 value spin-stage 123 value spin-icon 0 value draws "
            + ": stage>R ; : ^drect 2drop draws 1+ to draws ; "
            + ": 2ldr-spin get-msecs dup last-spin - d# 111 >= if to last-spin "
            + "spin-stage 1+ dup 3 = if drop 0 then to spin-stage "
            + "spin-icon spin-stage stage>R ^drect else drop then ;")
        for (time, stage, draws, last): (UInt32, UInt32, UInt32, UInt32) in [
            (110, 0, 0, 0), (111, 1, 1, 111), (221, 1, 1, 111),
            (222, 2, 2, 222), (333, 0, 3, 333)
        ] {
            now = time
            XCTAssertEqual(try forth.interpret("2ldr-spin last-spin draws spin-stage", results: 3), [stage, draws, last])
            XCTAssertTrue(forth.stack.isEmpty)
        }
        _ = try forth.interpret("h# fffffff0 to last-spin")
        now = 95
        XCTAssertEqual(try forth.interpret("2ldr-spin last-spin draws spin-stage", results: 3), [1, 4, 95])
    }
}
