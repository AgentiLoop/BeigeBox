import XCTest
@testable import BeigeBoxCore

final class ForthCellStackTests: XCTestCase {
    func testTwoDropConsumesExactlyTwoCells() throws {
        let forth = Forth()
        _ = try forth.interpret("0 h# ffffffff 2drop")
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testTwoDropPreservesLowerCellsAndReturnStack() throws {
        let forth = Forth()
        _ = try forth.interpret("88 >r 11 22 33 44 2drop")
        XCTAssertEqual(forth.stack, [11, 22])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
        XCTAssertEqual(forth.stack, [11, 22])
    }

    func testTwoDropUnderflowRestoresShortStacks() throws {
        for source in ["", "11"] {
            let forth = Forth()
            _ = try forth.interpret("88 >r " + source)
            let before = forth.stack
            XCTAssertThrowsError(try forth.interpret("2drop")) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -4)
            }
            XCTAssertEqual(forth.stack, before)
            XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
        }
    }

    func testTwoDropCompiledAndClientCalls() throws {
        let forth = Forth()
        _ = try forth.interpret(": discard-pair 2drop ; 73")
        XCTAssertEqual(try forth.clientInterpret("discard-pair depth", arguments: [1, 2], results: 1), [1])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("1 if 10 20 discard-pair 40 else 0 then", results: 1), [40])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertThrowsError(try forth.clientInterpret("discard-pair", arguments: [], results: 0)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -4)
        }
        XCTAssertEqual(forth.stack, [73])
    }

    func testTwoDropExecutionToken() throws {
        let forth = Forth()
        XCTAssertEqual(try forth.interpret("77 11 22 ' 2drop execute", results: 1), [77])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testFourPlusWrapsAtCellBoundary() throws {
        let forth = Forth()
        for (input, expected): (UInt32, UInt32) in [(0, 4), (100, 104), (0x7FFFFFFF, 0x80000003), (0xFFFFFFFC, 0), (.max, 3)] {
            XCTAssertEqual(try forth.interpret("\(input) 4+", results: 1), [expected])
        }
    }

    func testFourPlusUnderflowRestoresReturnStack() throws {
        let forth = Forth()
        _ = try forth.interpret("88 >r")
        XCTAssertThrowsError(try forth.interpret("4+")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -4)
        }
        XCTAssertTrue(forth.stack.isEmpty)
        XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
    }

    func testThreeDropPreservesLowerCellsAndReturnStack() throws {
        let forth = Forth()
        _ = try forth.interpret("88 >r 11 22 33 44 55 3drop")
        XCTAssertEqual(forth.stack, [11, 22])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [88])
        XCTAssertEqual(forth.stack, [11, 22])
    }

    func testThreeDropConsumesExactlyThreeCells() throws {
        let forth = Forth()
        _ = try forth.interpret("1 2 3 3drop")
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testThreeDropUnderflowRestoresEveryShortStack() throws {
        for source in ["", "11", "11 22"] {
            let forth = Forth()
            _ = try forth.interpret(source)
            let before = forth.stack
            XCTAssertThrowsError(try forth.interpret("3drop")) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -4)
            }
            XCTAssertEqual(forth.stack, before)
        }
    }

    func testCompiledClientAndLoopUses() throws {
        let forth = Forth()
        _ = try forth.interpret(": advance 4+ ; : discard 3drop ; : walk 3 0 do 4+ loop ; 73")
        XCTAssertEqual(try forth.clientInterpret("advance", arguments: [.max], results: 1), [3])
        XCTAssertEqual(try forth.clientInterpret("discard depth", arguments: [1, 2, 3], results: 1), [1])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("100 walk", results: 1), [112])
        XCTAssertEqual(try forth.interpret("1 if 10 20 30 discard 40 advance else 0 then", results: 1), [44])
        XCTAssertEqual(forth.stack, [73])
    }
}
