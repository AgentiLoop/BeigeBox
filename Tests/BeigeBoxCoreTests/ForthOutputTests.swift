import XCTest
@testable import BeigeBoxCore

final class ForthOutputTests: XCTestCase {
    func testSignedUnsignedAndRadixOutput() throws {
        let forth = Forth()
        var bytes: [UInt8] = []
        forth.output = { bytes += $0 }
        _ = try forth.interpret("0 . -1 . -2147483648 . -1 u. hex -1 u. -1 . decimal 16 u.")
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self),
                       "0 -1 -2147483648 4294967295 ffffffff -1 16 ")
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testDR2BannerAndDeferredDotAcrossClientCalls() throws {
        let forth = Forth()
        var bytes: [UInt8] = []
        forth.output = { bytes += $0 }
        let banner = "' u. to . cr .\" Rhapsody Kernel Loader <16:33:44 980413> \" cr hex"
        XCTAssertEqual(try forth.clientInterpret(banner, arguments: [], results: 0), [])
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self),
                       "\r\nRhapsody Kernel Loader <16:33:44 980413> \r\n")
        bytes.removeAll()
        _ = try forth.clientInterpret("-1 .", arguments: [], results: 0)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "ffffffff ")
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testCompiledDotQuotePreservesEscapesAndNeedsNoGuestStorage() throws {
        let forth = Forth()
        var bytes: [UInt8] = []
        forth.output = { bytes += $0 }
        _ = try forth.interpret(": message .\"  Mixed (data)\"(00)\"nEnd\" ;")
        XCTAssertTrue(bytes.isEmpty)
        _ = try forth.interpret("message message")
        let expected = Array(" Mixed (data)".utf8) + [0, 10] + Array("End".utf8)
        XCTAssertEqual(bytes, expected + expected)
    }

    func testEmitTypeSpaceAndCRPreserveRawBytes() throws {
        let forth = Forth()
        var bytes: [UInt8] = []
        var reads: [UInt32] = []
        let memory: [UInt8] = [0, 128, 255]
        forth.output = { bytes += $0 }
        forth.read = { address, width in
            XCTAssertEqual(width, 1)
            reads.append(address)
            return UInt32(memory[Int(address - 4096)])
        }
        _ = try forth.interpret("321 emit space 4096 3 type cr")
        XCTAssertEqual(bytes, [65, 32, 0, 128, 255, 13, 10])
        XCTAssertEqual(reads, [4096, 4097, 4098])
        forth.read = nil
        forth.output = nil
        _ = try forth.interpret("h# ffffffff 0 type .\" \"")
    }

    func testDeferredAssignmentRetainsBindingsAndCanBeCompiled() throws {
        let forth = Forth()
        _ = try forth.interpret("defer action : first 17 ; : second 29 ; ' first to action")
        _ = try forth.interpret(": caller action ; : change ['] second to action ;")
        XCTAssertEqual(try forth.interpret("caller change caller", results: 2), [29, 17])
        _ = try forth.interpret(": second 31 ;")
        XCTAssertEqual(try forth.interpret("action second", results: 2), [31, 29])
        _ = try forth.interpret("' action constant old-action defer action")
        XCTAssertEqual(try forth.interpret("old-action execute", results: 1), [29])
        var bytes: [UInt8] = []
        forth.output = { bytes += $0 }
        _ = try forth.interpret("action")
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "Uninitialized defer word\r\n")
    }

    func testInvalidDeferredAssignmentPreservesOldBehavior() throws {
        let forth = Forth()
        _ = try forth.interpret("defer action ' dup to action 73")
        for source in ["0 to action", "h# ffffffff to action"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -9)
            }
            XCTAssertEqual(forth.stack, [73])
        }
        XCTAssertThrowsError(try forth.interpret("1 to dup")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -32)
        }
        XCTAssertEqual(try forth.interpret("action", results: 2), [73, 73])
    }

    func testOutputFaultsRestoreStacksAndDoNotRollBackEmittedBytes() throws {
        let forth = Forth()
        _ = try forth.interpret("73 99 >r")
        XCTAssertThrowsError(try forth.interpret("1 .")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -21)
        }
        XCTAssertEqual(forth.stack, [73])
        forth.output = { _ in throw Forth.Fault(code: -57, description: "output failed") }
        XCTAssertThrowsError(try forth.interpret("65 emit")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -57)
        }
        var bytes: [UInt8] = []
        forth.output = { bytes += $0 }
        XCTAssertThrowsError(try forth.interpret("65 emit -7 throw"))
        XCTAssertEqual(bytes, [65])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [99])
    }

    func testTypeBoundsAndMemoryFaultsEmitNoPartialBytes() throws {
        let forth = Forth()
        var bytes: [UInt8] = []
        forth.output = { bytes += $0 }
        _ = try forth.interpret("73")
        let failures: [(String, Int32)] = [
            ("4096 65537 type", -18), ("h# ffffffff d# 2 type", -9),
            ("4096 1 type", -9)
        ]
        for (source, code) in failures {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, code)
            }
            XCTAssertEqual(forth.stack, [73])
        }
        forth.read = { address, _ in
            if address == 4097 { throw Forth.Fault(code: -9, description: "bad address") }
            return 65
        }
        XCTAssertThrowsError(try forth.interpret("4096 2 type"))
        XCTAssertTrue(bytes.isEmpty)
        XCTAssertEqual(forth.stack, [73])
    }

    func testRepeatedOutputAndDeferredCyclesAreBounded() throws {
        let forth = Forth()
        var bytes: [UInt8] = []
        forth.output = { bytes += $0 }
        _ = try forth.interpret(": endless begin .\" abc\" again ; defer cycle ' cycle to cycle 73")
        XCTAssertThrowsError(try forth.interpret("endless", budget: 50)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertLessThanOrEqual(bytes.count, 50)
        XCTAssertFalse(bytes.isEmpty)
        XCTAssertEqual(forth.stack, [73])
        XCTAssertThrowsError(try forth.interpret("cycle")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -5)
        }
        XCTAssertEqual(forth.stack, [73])
        bytes.removeAll()
        XCTAssertThrowsError(try forth.interpret(".\" abcdef\"", budget: 4))
        XCTAssertTrue(bytes.isEmpty)
    }
}
