import XCTest
@testable import BeigeBoxCore

final class ForthLocalsTests: XCTestCase {
    func testInputOrderAndCaseInsensitiveLookup() throws {
        let forth = Forth()
        _ = try forth.interpret(": subtract { Left Right } LEFT right - ;")
        XCTAssertEqual(try forth.clientInterpret("subtract", arguments: [3, 10], results: 1), [7])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testTemporaryAssignmentAndFreshFrames() throws {
        let forth = Forth()
        _ = try forth.interpret(": work { input ; temporary } temporary input -> temporary temporary 9 to input input ;")
        XCTAssertEqual(try forth.interpret("12 work 27 work", results: 6), [9, 27, 0, 9, 12, 0])
        _ = try forth.interpret(": empty { } 17 ; : scratch { ; x } 23 -> x x ;")
        XCTAssertEqual(try forth.interpret("empty scratch", results: 2), [23, 17])
    }

    func testNestedCallsAndDictionaryShadowing() throws {
        let forth = Forth()
        _ = try forth.interpret("99 value x : inner { x } 1 to x x ; : outer { x } x inner x ;")
        XCTAssertEqual(try forth.interpret("42 outer x", results: 3), [99, 42, 1])
        _ = try forth.interpret(": set-global { y } y to x ; 71 set-global")
        XCTAssertEqual(try forth.interpret("x", results: 1), [71])
        XCTAssertThrowsError(try forth.interpret("y"))
    }

    func testRecursiveDeferredCallsRetainEachFrame() throws {
        let forth = Forth()
        _ = try forth.interpret("defer recur : walk { n } n if n 1- recur then n ; ' walk to recur")
        XCTAssertEqual(try forth.interpret("3 walk", results: 4), [3, 2, 1, 0])
        XCTAssertThrowsError(try forth.interpret("200 walk")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -5)
        }
        XCTAssertTrue(forth.stack.isEmpty)
        XCTAssertEqual(try forth.interpret("1 walk", results: 2), [1, 0])
    }

    func testReturnStackAndConditionalAssignments() throws {
        let forth = Forth()
        _ = try forth.interpret(": choose { n ; result } 99 >r n if 17 -> result else 29 to result then result r> ;")
        XCTAssertEqual(try forth.interpret("0 choose 1 choose", results: 4), [99, 17, 99, 29])
    }

    func testUnderflowAndThrowRestoreStacksAndDiscardFrames() throws {
        let forth = Forth()
        _ = try forth.interpret(": pair { a b } a b ; : fail { a } a >r -7 throw ; 73 99 >r")
        XCTAssertThrowsError(try forth.interpret("pair")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -4)
        }
        XCTAssertThrowsError(try forth.interpret("12 fail")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -7)
        }
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [99])
        XCTAssertEqual(try forth.clientInterpret("pair", arguments: [2, 1], results: 2), [2, 1])
        XCTAssertEqual(forth.stack, [73])
    }

    func testMalformedDeclarationsDoNotReplaceExistingDefinition() throws {
        let forth = Forth()
        _ = try forth.interpret(": old 73 ;")
        for source in [": old { a A } ;", ": old { a ; ; b } ;",
                       ": old 1 { a } ;", ": old { } { } ;",
                       ": old { a -- b } ;", ": old { a",
                       ": old { a } 1 -> missing ;"] {
            XCTAssertThrowsError(try forth.interpret(source))
            XCTAssertEqual(try forth.interpret("old", results: 1), [73])
            XCTAssertTrue(forth.stack.isEmpty)
        }
        for source in ["{ a }", "1 -> a"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -14)
            }
        }
    }

    func testLocalCountAndExecutionBudgetsAreBounded() throws {
        let forth = Forth()
        let names = (0..<64).map { "local\($0)" }.joined(separator: " ")
        _ = try forth.interpret(": maximum { ; \(names) } 17 -> local63 local63 ;")
        XCTAssertEqual(try forth.interpret("maximum", results: 1), [17])
        XCTAssertThrowsError(try forth.interpret(": excessive { ; \(names) extra } ;")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -21)
        }
        XCTAssertThrowsError(try forth.interpret(": budgeted { ; \(names) } ;", budget: 10)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        _ = try forth.interpret(": endless { n } begin n 1+ -> n again ;")
        XCTAssertThrowsError(try forth.interpret("0 endless", budget: 100)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testDR2DrawImageDefinitionWithIsolatedDrawingFixture() throws {
        let forth = Forth()
        _ = try forth.interpret("640 constant Dwidth 480 constant Dheight : ^drect ;")
        _ = try forth.interpret(": drawImage { image dy width height } image Dwidth width - 2/ Dheight height - 2/ dy + width height ^drect ;")
        XCTAssertEqual(try forth.clientInterpret("drawImage", arguments: [100, 200, 10, 4096], results: 5),
                       [100, 200, 200, 220, 4096])
        XCTAssertTrue(forth.stack.isEmpty)
    }
}
