import XCTest
@testable import BeigeBoxCore

final class ForthStringTests: XCTestCase {
    func testQuotedBytesPreserveWhitespaceCaseAndCommentCharacters() throws {
        let forth = Forth()
        var stored: [[UInt8]] = []
        forth.storeString = { bytes, persistent in
            XCTAssertFalse(persistent)
            stored.append(bytes)
            return UInt32(stored.count * 4096)
        }
        XCTAssertEqual(try forth.interpret("\"  MiXeD (not a comment) \\ text\n\" 7", results: 3),
                       [7, 30, 4096])
        XCTAssertEqual(stored.last, Array(" MiXeD (not a comment) \\ text\n".utf8))
        XCTAssertEqual(try forth.interpret("\" \"", results: 2), [0, 8192])
        XCTAssertEqual(try forth.interpret("\" /chosen\" \" memory\"", results: 4),
                       [6, 16384, 7, 12288])
    }

    func testDR2HexStringsAndInputExhaustion() throws {
        let forth = Forth()
        var bytes: [UInt8] = []
        forth.storeString = { value, _ in bytes = value; return 4096 }
        let model = "Open Firmware, 1.0.5"
        XCTAssertEqual(try forth.interpret("\" " + model + "\"(00)\"", results: 2),
                       [UInt32(model.utf8.count + 1), 4096])
        XCTAssertEqual(bytes, Array(model.utf8) + [0])
        _ = try forth.interpret("\" hello\"(0102 ff 80,81)there\"", results: 2)
        XCTAssertEqual(bytes, Array("hello".utf8) + [1, 2, 255, 128, 129] + Array("there".utf8))
        _ = try forth.interpret("\" end of input", results: 2)
        XCTAssertEqual(bytes, Array("end of input".utf8))
        XCTAssertEqual(try forth.interpret("S\" abc\"17", results: 3), [17, 3, 4096])
    }

    func testQuoteEscapesInInterpretedAndCompiledStrings() throws {
        let forth = Forth()
        var stored: [([UInt8], Bool)] = []
        forth.storeString = { bytes, persistent in
            stored.append((bytes, persistent))
            return UInt32(stored.count * 4096)
        }
        let source = "\" A\"n\"r\"t\"f\"l\"b\"!\"^C\"\"Z\""
        let expected: [UInt8] = [65, 10, 13, 9, 12, 10, 8, 7, 3, 34, 90]
        XCTAssertEqual(try forth.clientInterpret(source, arguments: [], results: 2), [11, 4096])
        XCTAssertEqual(stored[0].0, expected)
        XCTAssertFalse(stored[0].1)
        _ = try forth.clientInterpret(": escaped " + source + " ;", arguments: [], results: 0)
        XCTAssertEqual(try forth.clientInterpret("escaped", arguments: [], results: 2), [11, 8192])
        XCTAssertEqual(stored[1].0, expected)
        XCTAssertTrue(stored[1].1)
        XCTAssertThrowsError(try forth.clientInterpret("\" bad\"^", arguments: [], results: 0)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -16)
        }
        XCTAssertEqual(stored.count, 2)
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testCompiledStringsAreStoredOnceAndSurviveOtherCalls() throws {
        let forth = Forth()
        var stored: [([UInt8], Bool)] = []
        forth.storeString = { bytes, persistent in
            stored.append((bytes, persistent))
            return UInt32(stored.count * 4096)
        }
        _ = try forth.clientInterpret(": name \" kbd\" ;", arguments: [], results: 0)
        XCTAssertTrue(stored.isEmpty)
        XCTAssertEqual(try forth.clientInterpret("name", arguments: [], results: 2), [3, 4096])
        _ = try forth.clientInterpret("\" temporary\"", arguments: [], results: 0)
        XCTAssertEqual(try forth.clientInterpret("name", arguments: [], results: 2), [3, 4096])
        XCTAssertEqual(stored.count, 2)
        XCTAssertEqual(stored[0].0, Array("kbd".utf8))
        XCTAssertTrue(stored[0].1)
        XCTAssertFalse(stored[1].1)
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testMalformedHexAndOversizeStringsRestoreStack() throws {
        let forth = Forth()
        var allocations = 0
        forth.storeString = { _, _ in allocations += 1; return 4096 }
        _ = try forth.interpret("42")
        for source in ["\" x\"(0)", "\" x\"(01", "\" x\"(0z)"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -16)
            }
            XCTAssertEqual(forth.stack, [42])
        }
        XCTAssertThrowsError(try forth.interpret("\" " + String(repeating: "a", count: 65537) + "\"")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -18)
        }
        XCTAssertThrowsError(try forth.interpret(": broken \" x\"(0) ;"))
        XCTAssertThrowsError(try forth.interpret("broken"))
        XCTAssertEqual(allocations, 0)
        XCTAssertEqual(forth.stack, [42])
    }

    func testMissingAndFailingGuestStorageReturnFaults() throws {
        let forth = Forth()
        XCTAssertThrowsError(try forth.interpret("\" kbd\"")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -9)
        }
        forth.storeString = { _, _ in throw Forth.Fault(code: -8, description: "full") }
        _ = try forth.interpret(": name \" kbd\" ;")
        XCTAssertThrowsError(try forth.interpret("name")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -8)
        }
        forth.storeString = { _, _ in 4096 }
        XCTAssertEqual(try forth.interpret("name", results: 2), [3, 4096])
    }
}