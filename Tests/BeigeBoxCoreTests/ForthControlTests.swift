import XCTest
@testable import BeigeBoxCore

final class ForthControlTests: XCTestCase {
    func testTopLevelBranchesResumeInterpretation() throws {
        let forth = Forth()
        XCTAssertEqual(try forth.interpret("0 if 11 else 22 then 3 +", results: 1), [25])
        XCTAssertEqual(try forth.interpret("-1 IF 11 ELSE 22 THEN 3 +", results: 1), [14])
        XCTAssertEqual(try forth.interpret("0 if 11 then 17", results: 1), [17])
        XCTAssertEqual(try forth.interpret("2 if 11 then 17", results: 2), [17, 11])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testNestedConditionalsAndSequentialBlocks() throws {
        let forth = Forth()
        let nested = "if if 11 else 12 then else if 21 else 22 then then"
        for (outer, inner, expected): (UInt32, UInt32, UInt32) in
            [(1, 1, 11), (1, 0, 12), (0, 1, 21), (0, 0, 22)] {
            XCTAssertEqual(try forth.clientInterpret(nested, arguments: [outer, inner], results: 1), [expected])
        }
        XCTAssertEqual(try forth.interpret("1 if 4 then 0 if 8 else 5 then +", results: 1), [9])
    }

    func testAssignmentsAndDefinitionsAfterThenPersist() throws {
        let forth = Forth()
        _ = try forth.interpret("0 value chosen 1 if 23 to chosen else 99 to chosen then chosen constant saved")
        XCTAssertEqual(try forth.interpret("saved chosen", results: 2), [23, 23])
        _ = try forth.interpret(": local { n } n if n 1+ else 42 then ;")
        XCTAssertEqual(try forth.interpret("1 if 0 local else 8 then 3 local", results: 2), [4, 42])
    }

    func testStringsAndCommentsDoNotTerminateControlStructure() throws {
        let forth = Forth()
        var output: [UInt8] = []
        forth.output = { output += $0 }
        _ = try forth.interpret("1 if ( else then ) .\" then else if\" \\ then\n else .\" wrong\" then")
        XCTAssertEqual(String(decoding: output, as: UTF8.self), "then else if")
        var stored: [[UInt8]] = []
        forth.storeString = { bytes, _ in stored.append(bytes); return 4096 }
        XCTAssertEqual(try forth.interpret("1 if s\" then\" else s\" ignored\" then", results: 2), [4, 4096])
        XCTAssertEqual(stored, [Array("then".utf8)])
    }

    func testCompilationChecksBothBranchesBeforeSideEffects() throws {
        let forth = Forth()
        var output: [UInt8] = []
        forth.output = { output += $0 }
        _ = try forth.interpret("73 99 >r")
        XCTAssertThrowsError(try forth.interpret("1 if 65 emit else unknown-word then")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -13)
        }
        XCTAssertTrue(output.isEmpty)
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [99])
    }

    func testMalformedAndFailedBlocksDoNotLeaveCompilerState() throws {
        let forth = Forth()
        for source in ["1 if 7", "1 if 7 ;", "else", "then", "1 if 2 else 3 else 4 then"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -22)
            }
            XCTAssertTrue(forth.stack.isEmpty)
            XCTAssertEqual(try forth.interpret("1 if 17 then", results: 1), [17])
        }
        XCTAssertThrowsError(try forth.interpret("if 7 then")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -4)
        }
        XCTAssertThrowsError(try forth.interpret("1 if -7 throw then")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -7)
        }
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testTemporaryCodeDoesNotAddDictionaryWordsAndTickUsesRemainingInput() throws {
        let forth = Forth()
        _ = try forth.interpret(": first 1 ;")
        let first = try forth.interpret("' first", results: 1)[0]
        for _ in 0..<100 {
            XCTAssertEqual(try forth.clientInterpret("1 if 7 then", arguments: [], results: 1), [7])
        }
        _ = try forth.interpret(": second 2 ;")
        XCTAssertEqual(try forth.interpret("' second", results: 1), [first + 1])
        XCTAssertEqual(try forth.interpret("1 if ' then second execute", results: 1), [2])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testCompilationAndExecutionAreBudgeted() throws {
        let forth = Forth()
        XCTAssertThrowsError(try forth.interpret("1 if " + String(repeating: "1 drop ", count: 100) + "then", budget: 20)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertThrowsError(try forth.interpret("1 if begin 1 drop again then", budget: 100)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertTrue(forth.stack.isEmpty)
        XCTAssertEqual(try forth.interpret("1 if 3 begin 1- dup 0= until then", results: 1), [0])
    }
}
