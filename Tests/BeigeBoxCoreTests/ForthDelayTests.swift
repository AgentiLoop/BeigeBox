import XCTest
@testable import BeigeBoxCore

final class ForthDelayTests: XCTestCase {
    func testZeroNeedsNoProviderAndPreservesStacks() throws {
        let forth = Forth()
        _ = try forth.interpret("73 91 >r 0 ms")
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [91])
    }

    func testChunkingAndExactDuration() throws {
        let forth = Forth()
        var chunks: [UInt32] = []
        forth.delayMilliseconds = { chunks.append($0) }
        for duration: UInt32 in [0, 1, 99, 100, 101, 500, 501] {
            chunks.removeAll()
            _ = try forth.interpret("ms", arguments: [duration])
            XCTAssertEqual(chunks.reduce(0, +), duration)
            XCTAssertTrue(chunks.allSatisfy { $0 > 0 && $0 <= 100 })
            XCTAssertEqual(chunks.count, Int((duration + 99) / 100))
            XCTAssertTrue(forth.stack.isEmpty)
        }
    }

    func testCompiledAndTokenDelaysReadRuntimeArguments() throws {
        let forth = Forth()
        var total: UInt32 = 0
        forth.delayMilliseconds = { total += $0 }
        _ = try forth.interpret(": wait ms ; : token-wait ['] ms execute ;")
        XCTAssertEqual(total, 0)
        _ = try forth.interpret("73 91 >r 101 wait 202 token-wait 3 ' ms execute")
        XCTAssertEqual(total, 306)
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [91])
    }

    func testMissingProviderAndUnderflowRestoreStacks() throws {
        let forth = Forth()
        XCTAssertThrowsError(try forth.interpret("ms")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -4)
        }
        _ = try forth.interpret("73 91 >r")
        XCTAssertThrowsError(try forth.interpret("1 ms")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -21)
        }
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [91])
    }

    func testProviderFailureRestoresStacksButNotElapsedTime() throws {
        let forth = Forth()
        var calls = 0
        var elapsed: UInt32 = 0
        forth.delayMilliseconds = { duration in
            calls += 1
            if calls == 2 { throw Forth.Fault(code: -57, description: "fixture") }
            elapsed += duration
        }
        _ = try forth.interpret("73 91 >r")
        XCTAssertThrowsError(try forth.clientInterpret("ms", arguments: [250], results: 0)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -57)
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(elapsed, 100)
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [91])
    }

    func testUnsignedLongDelayAndRepeatedCallsConsumeBudget() throws {
        let forth = Forth()
        var chunks: [UInt32] = []
        forth.delayMilliseconds = { chunks.append($0) }
        XCTAssertThrowsError(try forth.interpret("ms", arguments: [.max], budget: 5)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertEqual(chunks, [100, 100, 100])
        XCTAssertTrue(forth.stack.isEmpty)
        chunks.removeAll()
        _ = try forth.interpret(": repeat-wait begin 1 ms again ;")
        XCTAssertThrowsError(try forth.interpret("repeat-wait", budget: 30)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertFalse(chunks.isEmpty)
        XCTAssertLessThan(chunks.count, 30)
        XCTAssertTrue(chunks.allSatisfy { $0 == 1 })
    }

    func testClientDelayAndClockAgreeWithoutLeakingStack() throws {
        let forth = Forth()
        var now = UInt32.max - 50
        forth.milliseconds = { now }
        forth.delayMilliseconds = { now &+= $0 }
        _ = try forth.interpret("73 91 >r")
        XCTAssertEqual(try forth.clientInterpret("get-msecs 500 ms get-msecs swap -", arguments: [], results: 1), [500])
        XCTAssertEqual(now, 449)
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [91])
    }
}
