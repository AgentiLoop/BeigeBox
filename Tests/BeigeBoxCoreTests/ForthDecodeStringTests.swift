import XCTest
@testable import BeigeBoxCore

final class ForthDecodeStringTests: XCTestCase {
    func testUnalignedStringStopsAtTerminatorAndLeavesRemainder() throws {
        let forth = Forth()
        let bytes: [UInt32] = [0x141, 0xFF, 0x100, 77]
        var reads: [UInt32] = []
        forth.read = { address, width in
            XCTAssertEqual(width, 1)
            reads.append(address)
            return bytes[Int(address - 4097)]
        }
        XCTAssertEqual(try forth.interpret("4097 4 decode-string", results: 4), [2, 4097, 1, 4100])
        XCTAssertEqual(reads, [4097, 4098, 4099])
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testEmptyStringAndHighestRepresentableRemainder() throws {
        let forth = Forth()
        forth.read = { _, _ in 0 }
        XCTAssertEqual(try forth.interpret("100 1 decode-string", results: 4), [0, 100, 0, 101])
        XCTAssertEqual(try forth.interpret("h# fffffffe 1 decode-string", results: 4), [0, .max - 1, 0, .max])
    }

    func testCompiledDecoderAndExecutionTokenChainStrings() throws {
        let forth = Forth()
        let bytes: [UInt32] = [65, 0, 66, 67, 0]
        forth.read = { address, _ in bytes[Int(address - 100)] }
        _ = try forth.interpret(": first decode-string 2drop ; : second ['] decode-string execute ;")
        XCTAssertEqual(try forth.interpret("100 5 first second", results: 4), [2, 102, 0, 105])
    }

    func testInvalidRangesFailBeforeReading() throws {
        let forth = Forth()
        var reads = 0
        forth.read = { _, _ in reads += 1; return 0 }
        _ = try forth.interpret("73 99 >r")
        for source in ["100 0 decode-string", "h# ffffffff 1 decode-string", "1 h# ffffffff decode-string"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -9)
            }
            XCTAssertEqual(forth.stack, [73])
        }
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(try forth.interpret("r>", results: 1), [99])
    }

    func testUnterminatedInputAndReadFaultRestoreStacks() throws {
        for fails in [false, true] {
            let forth = Forth()
            var reads: [UInt32] = []
            forth.read = { address, _ in
                reads.append(address)
                if fails && address == 101 { throw Forth.Fault(code: -57, description: "fixture") }
                return 65
            }
            _ = try forth.interpret("73 99 >r")
            XCTAssertThrowsError(try forth.clientInterpret("decode-string", arguments: [3, 100], results: 4)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, fails ? -57 : -9)
            }
            XCTAssertEqual(reads, fails ? [100, 101] : [100, 101, 102])
            XCTAssertEqual(forth.stack, [73])
            XCTAssertEqual(try forth.interpret("r>", results: 1), [99])
        }
    }

    func testMissingReaderAndUnderflow() throws {
        let forth = Forth()
        XCTAssertThrowsError(try forth.interpret("100 1 decode-string")) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -9)
        }
        for source in ["decode-string", "1 decode-string"] {
            XCTAssertThrowsError(try forth.interpret(source)) { error in
                XCTAssertEqual((error as? Forth.Fault)?.code, -4)
            }
            XCTAssertTrue(forth.stack.isEmpty)
        }
    }

    func testEveryByteConsumesBudgetAndLongScanIsBounded() throws {
        let forth = Forth()
        var reads = 0
        forth.read = { address, _ in reads += 1; return address == 103 ? 0 : 65 }
        XCTAssertThrowsError(try forth.interpret("decode-string", arguments: [4, 100], results: 4, budget: 5)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(try forth.interpret("decode-string", arguments: [4, 100], results: 4, budget: 6), [3, 100, 0, 104])
        XCTAssertEqual(reads, 7)
        reads = 0
        forth.read = { _, _ in reads += 1; return 65 }
        XCTAssertThrowsError(try forth.interpret("decode-string", arguments: [.max - 100, 100], budget: 20)) { error in
            XCTAssertEqual((error as? Forth.Fault)?.code, -256)
        }
        XCTAssertEqual(reads, 18)
        XCTAssertTrue(forth.stack.isEmpty)
    }

    func testClientTruncationAndDR2DiagnosticOutput() throws {
        let forth = Forth()
        let bytes = Array("fixture failure".utf8) + [0]
        forth.read = { address, _ in UInt32(bytes[Int(address - 100)]) }
        _ = try forth.interpret("73 99 >r")
        let result: [UInt32] = [15, 100, 0, 116]
        for count in 0...4 {
            XCTAssertEqual(try forth.clientInterpret("decode-string", arguments: [16, 100], results: count), Array(result.prefix(count)))
            XCTAssertEqual(forth.stack, [73])
        }
        var output: [UInt8] = []
        forth.output = { output += $0 }
        XCTAssertEqual(try forth.clientInterpret("9999 decode-string type cr 2drop", arguments: [100], results: 0), [])
        XCTAssertEqual(output, Array("fixture failure\r\n".utf8))
        XCTAssertEqual(forth.stack, [73])
        XCTAssertEqual(try forth.interpret("r>", results: 1), [99])
    }
}
