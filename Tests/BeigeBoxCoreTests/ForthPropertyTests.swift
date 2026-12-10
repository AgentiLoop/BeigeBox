import XCTest
@testable import BeigeBoxCore

final class ForthPropertyTests: XCTestCase {
    func testUnalignedBigEndianIntegerAndRemainder() throws {
        let forth = Forth()
        let bytes: [UInt32] = [0x89, 0xAB, 0xCD, 0xEF]
        var addresses: [UInt32] = []
        forth.read = { address, width in
            XCTAssertEqual(width, 1)
            addresses.append(address)
            return bytes[Int(address - 4097)]
        }
        XCTAssertEqual(try forth.interpret("4097 9 decode-int", results: 3),
                       [0x89ABCDEF, 5, 4101])
        XCTAssertEqual(addresses, [4097, 4098, 4099, 4100])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testCompiledDecoderChainsIntegersWithoutReadingRemainder() throws {
        let forth = Forth()
        let bytes: [UInt32] = [0, 0, 0, 17, 255, 255, 255, 255]
        forth.read = { address, width in
            XCTAssertEqual(width, 1)
            return bytes[Int(address - 4096)]
        }
        _ = try forth.interpret(": pair decode-int >r decode-int r> ;")
        XCTAssertEqual(try forth.clientInterpret("pair", arguments: [9, 4096], results: 4),
                       [17, .max, 1, 4104])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testZeroAndHighestNonWrappingRemainderAddress() throws {
        let forth = Forth()
        forth.read = { _, width in XCTAssertEqual(width, 1); return 0 }
        XCTAssertEqual(try forth.interpret("h# fffffffb d# 4 decode-int", results: 3),
                       [0, 0, .max])
    }

    func testShortAndWrappingArraysFailBeforeReading() throws {
        let forth = Forth()
        var reads = 0
        forth.read = { _, _ in reads += 1; return 0 }
        _ = try forth.interpret("73 99 >r")
        for source in ["4096 0 decode-int", "4096 3 decode-int",
                       "h# fffffffc d# 4 decode-int", "1 h# ffffffff decode-int"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -9)
            }
            XCTAssertEqual(forth.stack, [73])
        }
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(try forth.interpret("r>", results: 1), [99])
    }

    func testMissingMemoryAndStackUnderflowAreCaught() throws {
        let forth = Forth()
        XCTAssertThrowsError(try forth.interpret("4096 4 decode-int")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -9)
        }
        for source in ["decode-int", "4 decode-int"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -4)
            }
            XCTAssertTrue(forth.stack.isEmpty)
        }
    }

    func testReadFaultRestoresBothStacks() throws {
        let forth = Forth()
        var reads: [UInt32] = []
        forth.read = { address, _ in
            reads.append(address)
            if address == 4098 { throw Forth.Fault(code: -57, description: "read failed") }
            return 255
        }
        _ = try forth.interpret("73 99 >r")
        XCTAssertThrowsError(try forth.clientInterpret("decode-int", arguments: [4, 4096], results: 3)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -57)
        }
        XCTAssertEqual(reads, [4096, 4097, 4098])
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [99])
    }

    func testEachByteReadConsumesBudget() throws {
        let forth = Forth()
        var reads = 0
        forth.read = { _, _ in reads += 1; return 0 }
        XCTAssertThrowsError(try forth.interpret("decode-int", arguments: [4, 4096], results: 3, budget: 5)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertEqual(reads, 3)
        XCTAssertTrue(forth.stack.isEmpty)
        XCTAssertEqual(try forth.interpret("decode-int", arguments: [4, 4096], results: 3, budget: 6),
                       [0, 0, 4100])
        XCTAssertEqual(reads, 7)
    }

    func testClientResultTruncationLeavesNoStackCells() throws {
        let forth = Forth()
        forth.read = { _, _ in 255 }
        for count in 0...3 {
            XCTAssertEqual(try forth.clientInterpret("decode-int", arguments: [4, 4096], results: count),
                           Array([UInt32.max, 0, 4100].prefix(count)))
            XCTAssertTrue(forth.stack.isEmpty)
        }
    }
}
