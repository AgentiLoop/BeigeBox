import XCTest
@testable import BeigeBoxCore

final class ForthExecutionTokenTests: XCTestCase {
    func testPrimitiveTokensAreCaseInsensitiveAndExecutable() throws {
        let forth = Forth()
        let token = try forth.clientInterpret("' DUP", arguments: [], results: 1)
        XCTAssertEqual(token, try forth.clientInterpret("' dup", arguments: [], results: 1))
        XCTAssertNotEqual(token.first, 0)
        XCTAssertEqual(try forth.clientInterpret("execute", arguments: token + [37], results: 2), [37, 37])
        XCTAssertTrue(forth.stack.isEmpty)
        XCTAssertEqual(try forth.interpret("19 23 ' + execute", results: 1), [42])
    }

    func testBracketTickCapturesDefinitionBeforeRedefinition() throws {
        let forth = Forth()
        _ = try forth.interpret(": original 17 ; : saved ['] original ;")
        let original = try forth.interpret("' original", results: 1)
        XCTAssertEqual(try forth.interpret("saved", results: 1), original)
        _ = try forth.interpret(": original 29 ;")
        XCTAssertNotEqual(try forth.interpret("' original", results: 1), original)
        XCTAssertEqual(try forth.interpret("saved execute original", results: 2), [29, 17])
        XCTAssertEqual(try forth.clientInterpret("execute", arguments: original, results: 1), [17])
    }

    func testCompiledTickParsesCallerInputAtRuntime() throws {
        let forth = Forth()
        _ = try forth.interpret(": get-token ' ; : nested get-token ; : run-next nested execute ;")
        XCTAssertEqual(try forth.interpret("11 run-next dup", results: 2), [11, 11])
        XCTAssertEqual(try forth.interpret("' ' execute dup 31 swap execute", results: 2), [31, 31])
        _ = try forth.interpret(": duplicate-token ' dup ;")
        let swap = try forth.interpret("' swap", results: 1)[0]
        XCTAssertEqual(try forth.interpret("duplicate-token swap", results: 2), [swap, swap])
    }

    func testTokensRoundTripThroughClientCellsAndGuestMemory() throws {
        let forth = Forth()
        var memory: [UInt32: UInt32] = [:]
        forth.write = { address, width, value in
            XCTAssertEqual(width, 4)
            memory[address] = value
        }
        forth.read = { address, width in
            XCTAssertEqual(width, 4)
            return memory[address, default: 0]
        }
        _ = try forth.clientInterpret(": answer 42 ; ' answer 4096 !", arguments: [], results: 0)
        let token = try forth.clientInterpret("4096 @", arguments: [], results: 1)
        XCTAssertEqual(token, try forth.clientInterpret("' answer", arguments: [], results: 1))
        XCTAssertEqual(try forth.clientInterpret("execute", arguments: token, results: 1), [42])
        XCTAssertEqual(try forth.clientInterpret("4096 @ execute", arguments: [], results: 1), [42])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testValueTokenObservesAssignmentAndStringTokenUsesPersistentStorage() throws {
        let forth = Forth()
        _ = try forth.interpret("3 value amount : token ['] amount ; 8 to amount")
        XCTAssertEqual(try forth.interpret("token execute", results: 1), [8])
        var allocations = 0
        forth.storeString = { bytes, persistent in
            XCTAssertEqual(bytes, Array("DR2".utf8))
            XCTAssertTrue(persistent)
            allocations += 1
            return 4096
        }
        _ = try forth.interpret(": name s\" DR2\" ; : name-token ['] name ;")
        for _ in 0..<2 {
            XCTAssertEqual(try forth.interpret("name-token execute", results: 2), [3, 4096])
        }
        XCTAssertEqual(allocations, 1)
    }

    func testInterpretedBracketTickMatchesTickAndExecutes() throws {
        // 97d680e added Apple's interpreted ['] extension for the boot loader.
        let forth = Forth()
        let token = try forth.clientInterpret("' dup", arguments: [], results: 1)
        XCTAssertEqual(try forth.clientInterpret("['] dup", arguments: [], results: 1), token)
        XCTAssertEqual(try forth.interpret("73 ['] dup execute", results: 2), [73, 73])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testInvalidTokensAndNamesRestoreStacksAndAllowRecovery() throws {
        let forth = Forth()
        _ = try forth.interpret("73 99 >r")
        let failures: [(String, Int32)] = [
            ("0 execute", -9), ("h# ffffffff execute", -9),
            ("' missing", -13), ("' 123", -13), ("'", -16),
            ("' ( ignored ) dup", -13), ("' \\ ignored\ndup", -13),
            ("['] missing", -13), ("[']", -16), ("' throw -7 swap execute", -7)
        ]
        for (source, code) in failures {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, code, source)
            }
            XCTAssertEqual(forth.stack, [73], source)
            XCTAssertEqual(try forth.interpret("r@", results: 1), [99], source)
        }
        XCTAssertEqual(try forth.interpret("' dup execute", results: 2), [73, 73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [99])
        XCTAssertThrowsError(try forth.interpret("execute")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -4)
        }
    }

    func testFailedBracketTickDoesNotPublishDefinition() throws {
        let forth = Forth()
        for source in [": broken ['] unknown ;", ": broken [']", ": broken ['] 123 ;"] {
            XCTAssertThrowsError(try forth.interpret(source))
            XCTAssertThrowsError(try forth.interpret("' broken")) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -13)
            }
        }
        _ = try forth.interpret(": broken ['] dup ;")
        XCTAssertEqual(try forth.interpret("5 broken execute", results: 2), [5, 5])
    }

    func testIndirectExecutionRespectsBudgetAndCallDepth() throws {
        let forth = Forth()
        _ = try forth.interpret(": endless begin again ; : indirect dup execute ; 73")
        XCTAssertThrowsError(try forth.interpret("' endless execute", budget: 40)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertEqual(forth.stack, [73])
        XCTAssertThrowsError(try forth.interpret("' indirect dup execute")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -5)
        }
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("' dup execute", results: 2), [73, 73])
    }
}
