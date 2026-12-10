import XCTest
@testable import BeigeBoxCore

final class ForthLoopTests: XCTestCase {
    func testCountedLoopOrderAndContinuation() throws {
        let forth = Forth()
        XCTAssertEqual(try forth.interpret(": count 4 1 do i loop 99 ; count", results: 4), [99, 3, 2, 1])
        XCTAssertEqual(try forth.interpret(": total 0 5 0 do i + loop ; total", results: 1), [10])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testEqualBoundsDistinguishDoAndQuestionDo() throws {
        let forth = Forth()
        XCTAssertEqual(try forth.interpret(": skipped 7 7 ?do 999 loop 42 ; skipped", results: 1), [42])
        XCTAssertEqual(try forth.interpret(": entered 7 7 do i leave loop ; entered", results: 1), [7])
        _ = try forth.interpret(": fullCycle 7 7 do loop ;")
        XCTAssertThrowsError(try forth.interpret("fullCycle", budget: 100)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testUnsignedWraparoundAndSignedBoundary() throws {
        let forth = Forth()
        XCTAssertEqual(try forth.interpret(": wrap 1 -2 do i loop ; wrap", results: 3), [0, .max, .max - 1])
        XCTAssertEqual(try forth.interpret(": boundary h# 80000001 h# 7fffffff do i loop ; boundary", results: 2),
                       [0x80000000, 0x7FFFFFFF])
    }

    func testNestedIndicesThroughHelperAndLeave() throws {
        let forth = Forth()
        _ = try forth.interpret(": indices j 10 * i + ; : nested 3 1 do 4 2 do indices i 2 = if leave then loop i loop ;")
        XCTAssertEqual(try forth.interpret("nested", results: 4), [2, 22, 1, 12])
        XCTAssertEqual(try forth.interpret(": exits 4 0 do i 1 = if leave else i then loop 88 ; exits", results: 2), [88, 0])
        XCTAssertThrowsError(try forth.interpret("i")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -26)
        }
        XCTAssertThrowsError(try forth.interpret("j"))
    }

    func testLocalsAndTemporaryConditionalPreserveLoops() throws {
        let forth = Forth()
        _ = try forth.interpret(": sum { n ; total } n 0 ?do total i + to total loop total ;")
        XCTAssertEqual(try forth.interpret("5 sum 0 sum", results: 2), [0, 10])
        XCTAssertEqual(try forth.interpret("1 if 3 0 do i loop else 99 then 7", results: 4), [7, 2, 1, 0])
        XCTAssertEqual(try forth.interpret("0 if 3 0 do i loop else 99 then", results: 1), [99])
    }

    func testMalformedControlStructuresDoNotPublishWords() throws {
        let forth = Forth()
        for source in [": broken do ;", ": broken loop ;", ": broken leave ;",
                       ": broken 3 0 do if loop then ;", ": broken 3 0 do begin loop again ;",
                       ": broken 3 0 ?do", ": broken 1 if 3 0 do then loop ;"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -22)
            }
            XCTAssertThrowsError(try forth.interpret("' broken")) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -13)
            }
        }
        for source in ["loop", "leave"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -14)
            }
        }
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testTemporaryCountedLoopsAndContinuation() throws {
        let forth = Forth()
        XCTAssertEqual(try forth.interpret("4 1 do i loop 99", results: 4), [99, 3, 2, 1])
        XCTAssertEqual(try forth.interpret("7 7 ?do 999 loop 42", results: 1), [42])
        XCTAssertEqual(try forth.interpret("7 7 do i leave loop", results: 1), [7])
        XCTAssertEqual(try forth.interpret("1 -2 do i loop", results: 3), [0, .max, .max - 1])
        XCTAssertEqual(try forth.interpret("2 0 do i loop 4 2 ?do i loop", results: 4), [3, 2, 1, 0])
    }

    func testTemporaryNestedLoopsAndConditionalLeave() throws {
        let forth = Forth()
        XCTAssertEqual(try forth.interpret("3 1 do 4 2 do j 10 * i + i 2 = if leave then loop i loop 99",
                                           results: 5), [99, 2, 22, 1, 12])
        XCTAssertEqual(try forth.interpret("3 0 do i 1 = if 77 else i then loop", results: 3), [2, 77, 0])
        XCTAssertThrowsError(try forth.interpret("i"))
    }

    func testTemporaryMalformedLoopsRestoreStacksWithoutExecutingBody() throws {
        let forth = Forth()
        var writes = 0
        forth.write = { _, _, _ in writes += 1 }
        _ = try forth.interpret("73 74 >r")
        for source in ["do", "?do", "3 0 do 1 100 !", "3 0 do if loop then", "3 0 do ;"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -22)
            }
            XCTAssertEqual(forth.stack, [73])
        }
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(try forth.interpret("r>", results: 1), [74])
    }

    func testTemporaryLoopFaultBudgetAndClientIsolation() throws {
        let forth = Forth()
        _ = try forth.interpret("73 74 >r")
        XCTAssertThrowsError(try forth.clientInterpret("3 0 do 99 >r -7 throw loop", arguments: [], results: 0)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -7)
        }
        XCTAssertThrowsError(try forth.interpret("0 0 do loop", budget: 50)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertEqual(try forth.clientInterpret("0 do i loop", arguments: [3], results: 3), [2, 1, 0])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [74])
        XCTAssertThrowsError(try forth.interpret("i"))
    }

    func testDR2TemporaryDiagnosticStopsAtZeroAndConvertsNewline() throws {
        let forth = Forth()
        let bytes: [UInt32] = [65, 10, 66, 0, 67]
        var addresses: [UInt32] = []
        var output: [UInt8] = []
        forth.read = { address, width in
            XCTAssertEqual(width, 1)
            addresses.append(address)
            return bytes[Int(address - 0x1000)]
        }
        forth.output = { output += $0 }
        let source = "hex 200 bounds do i c@ ?dup 0= if leave then dup 0A = if drop cr else emit then loop"
        XCTAssertEqual(try forth.clientInterpret(source, arguments: [0x1000], results: 1), [])
        XCTAssertEqual(output, [65, 13, 10, 66])
        XCTAssertEqual(addresses, [0x1000, 0x1001, 0x1002, 0x1003])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testFaultUnwindsLoopFramesAndRestoresBothStacks() throws {
        let forth = Forth()
        _ = try forth.interpret(": inner 3 0 do 99 >r -7 throw loop ; : outer 4 0 do inner loop ; 73 74 >r")
        XCTAssertThrowsError(try forth.interpret("outer")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -7)
        }
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [74])
        XCTAssertThrowsError(try forth.interpret("i"))
        XCTAssertEqual(try forth.interpret(": good 2 0 do i loop ; good", results: 2), [1, 0])
        XCTAssertEqual(forth.stack, [73])
    }

    func testLoopDepthBudgetAndUnderflowAreBounded() throws {
        let forth = Forth()
        let source = ": deep " + String(repeating: "1 0 do ", count: 129)
            + String(repeating: "loop ", count: 129) + ";"
        _ = try forth.interpret(source)
        XCTAssertThrowsError(try forth.interpret("deep")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -5)
        }
        _ = try forth.interpret(": long 0 1 do loop ; : missing do loop ;")
        XCTAssertThrowsError(try forth.interpret("long", budget: 50)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertThrowsError(try forth.interpret("missing")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -4)
        }
        XCTAssertThrowsError(try forth.interpret("i"))
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testClientIsolationAndReturnStackWithinLoop() throws {
        let forth = Forth()
        _ = try forth.interpret(": caller 0 do i >r r@ r> + loop ; 73")
        XCTAssertEqual(try forth.clientInterpret("caller", arguments: [3], results: 3), [4, 2, 0])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertThrowsError(try forth.interpret("i"))
        XCTAssertEqual(forth.stack, [73])
    }
}
