import XCTest
@testable import BeigeBoxCore

final class ForthConfigurationTests: XCTestCase {
    private final class Fixture {
        let forth = Forth()
        var bytes: [UInt8] = []
        var output: [UInt8] = []
        init() {
            forth.storeString = { [unowned self] bytes, persistent in
                XCTAssertFalse(persistent)
                self.bytes = bytes
                return 0x1000
            }
            forth.output = { [unowned self] in self.output += $0 }
        }
        func value(_ source: String) throws -> String {
            let result = try forth.clientInterpret(source, arguments: [], results: 2)
            XCTAssertEqual(result, [UInt32(bytes.count), 0x1000])
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    func testDefaultsAndSessionIsolation() throws {
        let a = Fixture(), b = Fixture()
        XCTAssertEqual(try a.value("boot-command"), "boot")
        XCTAssertEqual(try a.value("boot-file"), "")
        _ = try a.forth.interpret("setenv boot-command 0 bootr")
        XCTAssertEqual(try a.value("boot-command"), "0 bootr")
        XCTAssertEqual(try b.value("boot-command"), "boot")
        XCTAssertEqual(a.output, Array("0 bootr\r\n".utf8))
    }

    func testRemainderIsOpaqueAndTrimmed() throws {
        let f = Fixture()
        let value = "Kernel  -v\n( Not a comment ) \\ ' ; drop"
        _ = try f.forth.interpret("setenv\tBOOT-FILE \t" + value + " \r\n\t")
        XCTAssertEqual(try f.value("BOOT-FILE"), value)
        XCTAssertTrue(f.forth.stack.isEmpty)
    }

    func testCompiledAndTokenCallsParseRuntimeInput() throws {
        let f = Fixture()
        _ = try f.forth.interpret(": configure setenv ; : query boot-command ;")
        _ = try f.forth.interpret("configure boot-command First")
        XCTAssertEqual(try f.value("query"), "First")
        _ = try f.forth.interpret("' setenv execute boot-command Second")
        XCTAssertEqual(try f.value("' boot-command execute"), "Second")
    }

    func testEmptyValueReportsErrorWithoutChangingConfiguration() throws {
        let f = Fixture()
        _ = try f.forth.interpret("setenv boot-command \t\r\n")
        XCTAssertEqual(try f.value("boot-command"), "boot")
        XCTAssertEqual(f.output, Array("Empty configuration value\r\n".utf8))
    }

    func testInvalidNameAndBudgetFailurePreserveStateAndStacks() throws {
        let f = Fixture()
        _ = try f.forth.interpret("73 91 >r")
        for (source, budget, code): (String, Int, Int32) in [
            ("setenv", 100, -16),
            ("setenv unknown value", 100, -13),
            ("setenv boot-command changed", 5, -256),
            ("setenv boot-command " + String(repeating: "x", count: 65536), 100_000, -18)
        ] {
            XCTAssertThrowsError(try f.forth.interpret(source, budget: budget)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, code)
            }
            XCTAssertEqual(f.forth.stack, [73])
            XCTAssertEqual(try f.value("boot-command"), "boot")
        }
        XCTAssertEqual(try f.forth.interpret("r>", results: 1), [91])
        XCTAssertTrue(f.output.isEmpty)
    }

    func testStorageAndOutputFailuresPropagate() throws {
        let f = Fixture()
        f.forth.storeString = { _, _ in throw Forth.Fault(code: -9, description: "fixture") }
        XCTAssertThrowsError(try f.forth.interpret("boot-command"))
        XCTAssertTrue(f.forth.stack.isEmpty)
        f.forth.output = { _ in throw Forth.Fault(code: -57, description: "fixture") }
        XCTAssertThrowsError(try f.forth.interpret("setenv boot-command changed")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -57)
        }
        f.forth.storeString = { [unowned f] bytes, _ in f.bytes = bytes; return 0x1000 }
        XCTAssertEqual(try f.value("boot-command"), "boot")
    }

    func testBoundedInputAndRepeatedReads() throws {
        let f = Fixture()
        let prefix = " boot-file "
        let value = String(repeating: "x", count: 65536 - prefix.utf8.count)
        _ = try f.forth.interpret("setenv" + prefix + value, budget: 140_000)
        for _ in 0..<10 { XCTAssertEqual(try f.value("boot-file"), value) }
        XCTAssertEqual(f.output.count, value.utf8.count + 2)
    }
}