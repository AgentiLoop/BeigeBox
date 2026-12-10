import XCTest
@testable import BeigeBoxCore

final class ForthTests: XCTestCase {
    func testCellsAndClientStackOrder() throws {
        let f = Forth()
        XCTAssertEqual(try f.interpret("-", arguments: [3, 10], results: 1), [7])
        XCTAssertEqual(try f.interpret("h# ffffffff 1 +", results: 1), [0])
        XCTAssertEqual(try f.interpret("-1 0 <", results: 1), [.max])
        XCTAssertEqual(try f.interpret("-1 0 u<", results: 1), [0])
        XCTAssertEqual(try f.interpret("1 2 3 rot", results: 3), [1, 3, 2])
        XCTAssertEqual(try f.interpret("hex 10 d# 10 + decimal", results: 1), [26])
    }

    func testPersistentValuesAndCompiledBindings() throws {
        let f = Forth()
        _ = try f.interpret("value gKeyMap", arguments: [0x5374C4])
        _ = try f.interpret(": key-map gKeyMap ; : set-map to gKeyMap ;")
        XCTAssertEqual(try f.interpret("key-map", results: 1), [0x5374C4])
        _ = try f.interpret("h# 1234 set-map")
        XCTAssertEqual(try f.interpret("key-map", results: 1), [0x1234])
        _ = try f.interpret(": old 1 ; : caller old ; : old 2 ;")
        XCTAssertEqual(try f.interpret("caller old", results: 2), [2, 1])
    }

    func testBranchesLoopsAndComments() throws {
        let f = Forth()
        _ = try f.interpret(": choose if ( true arm ) 11 else 22 then ;")
        XCTAssertEqual(try f.interpret("0 choose 1 choose", results: 2), [11, 22])
        _ = try f.interpret(": countdown begin 1- dup 0= until ;")
        XCTAssertEqual(try f.interpret("10 countdown", results: 1), [0])
        XCTAssertEqual(try f.interpret("5 \\ ignored text\n 7 +", results: 1), [12])
    }

    func testFailureRestoresStacksAndDoesNotPublishBrokenDefinition() throws {
        let f = Forth()
        _ = try f.interpret("42")
        XCTAssertThrowsError(try f.interpret("drop drop drop", arguments: [9]))
        XCTAssertEqual(f.stack, [42])
        XCTAssertThrowsError(try f.interpret(": bad if 7 ;"))
        XCTAssertThrowsError(try f.interpret("bad"))
        XCTAssertThrowsError(try f.interpret("99 >r -77 throw")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -77)
        }
        XCTAssertThrowsError(try f.interpret("r>"))
        XCTAssertEqual(try f.interpret("", results: 2), [42])
    }

    func testRunawayExecutionIsBounded() throws {
        let f = Forth()
        _ = try f.interpret(": forever begin again ;")
        XCTAssertThrowsError(try f.interpret("forever", budget: 100)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertEqual(try f.interpret("8", results: 1), [8])
    }

    func testGuestMemoryAccess() throws {
        let bus = try MemoryBus(ramSize: 1 << 20, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let f = Forth()
        f.read = { try bus.read($0, width: $1) }
        f.write = { try bus.write($0, width: $1, value: $2) }
        XCTAssertEqual(try f.interpret("h# 12345678 h# 100 ! h# 100 c@ h# 100 @", results: 2), [0x12345678, 0x12])
    }
}