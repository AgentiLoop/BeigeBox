import XCTest
@testable import BeigeBoxCore

final class FirmwareMemoryTests: XCTestCase {
    func testFixedClaimsRejectOverlapAndAllowAdjacentRanges() {
        let memory = FirmwareMemory(limit: 4096)
        XCTAssertEqual(memory.claim(address: 100, size: 100, alignment: 0), 100)
        for (address, size): (UInt32, UInt32) in [(100, 100), (99, 2), (199, 2), (0, 300)] {
            XCTAssertNil(memory.claim(address: address, size: size, alignment: 0))
        }
        XCTAssertEqual(memory.claim(address: 0, size: 100, alignment: 0), 0)
        XCTAssertEqual(memory.claim(address: 200, size: 100, alignment: 0), 200)
    }

    func testAlignmentRoundsUpAndIgnoresRequestedAddress() {
        for (alignment, expected): (UInt32, UInt32) in [(1, 999), (2, 998), (3, 996), (7, 992), (256, 768)] {
            let memory = FirmwareMemory(limit: 1000)
            XCTAssertEqual(memory.claim(address: .max, size: 1, alignment: alignment), expected)
        }
        let memory = FirmwareMemory(limit: .max)
        XCTAssertEqual(memory.claim(address: 1, size: 1, alignment: .max), 0)
        XCTAssertNil(memory.claim(address: 1, size: 1, alignment: .max))
    }

    func testReservationsAndFragmentedGaps() {
        let memory = FirmwareMemory(limit: 1000)
        memory.reserve(address: 200, size: 200)
        memory.reserve(address: 300, size: 200)
        memory.reserve(address: 800, size: 200)
        XCTAssertEqual(memory.claim(address: 0, size: 300, alignment: 1), 500)
        XCTAssertEqual(memory.claim(address: 0, size: 200, alignment: 1), 0)
        XCTAssertNil(memory.claim(address: 0, size: 1, alignment: 1))
        XCTAssertFalse(memory.release(address: 200, size: 1))
        XCTAssertNil(memory.claim(address: 200, size: 1, alignment: 0))
    }

    func testPartialReleaseSplitsAndReusesMemory() {
        let memory = FirmwareMemory(limit: 1000)
        XCTAssertEqual(memory.claim(address: 100, size: 600, alignment: 0), 100)
        XCTAssertTrue(memory.release(address: 300, size: 200))
        XCTAssertNil(memory.claim(address: 299, size: 2, alignment: 0))
        XCTAssertNil(memory.claim(address: 499, size: 2, alignment: 0))
        XCTAssertEqual(memory.claim(address: 300, size: 200, alignment: 0), 300)
        XCTAssertTrue(memory.release(address: 100, size: 200))
        XCTAssertTrue(memory.release(address: 500, size: 200))
        XCTAssertTrue(memory.release(address: 300, size: 200))
        XCTAssertEqual(memory.claim(address: 0, size: 1000, alignment: 1), 0)
    }

    func testInvalidRangesNeverChangeOwnership() {
        let memory = FirmwareMemory(limit: 1000)
        for (address, size): (UInt32, UInt32) in [(0, 0), (1000, 1), (.max, 2), (1, .max)] {
            XCTAssertNil(memory.claim(address: address, size: size, alignment: 0))
            XCTAssertFalse(memory.release(address: address, size: size))
        }
        XCTAssertEqual(memory.claim(address: 0, size: 100, alignment: 0), 0)
        XCTAssertEqual(memory.claim(address: 100, size: 100, alignment: 0), 100)
        XCTAssertFalse(memory.release(address: 50, size: 100))
        XCTAssertFalse(memory.release(address: 0, size: 101))
        XCTAssertNil(memory.claim(address: 0, size: 200, alignment: 0))
    }

    func testCapacityAndSplitFailureAreAtomic() {
        let memory = FirmwareMemory(limit: 8192)
        for index: UInt32 in 0..<1024 {
            XCTAssertEqual(memory.claim(address: index * 4, size: 3, alignment: 0), index * 4)
        }
        XCTAssertNil(memory.claim(address: 5000, size: 1, alignment: 0))
        XCTAssertFalse(memory.release(address: 1, size: 1))
        XCTAssertTrue(memory.release(address: 4, size: 3))
        XCTAssertTrue(memory.release(address: 1, size: 1))
        XCTAssertNil(memory.claim(address: 1, size: 1, alignment: 0))
        XCTAssertTrue(memory.release(address: 0, size: 1))
        XCTAssertEqual(memory.claim(address: 1, size: 1, alignment: 0), 1)
    }

    func testIndependentAllocatorsAndEmptyRAM() {
        let a = FirmwareMemory(limit: 100), b = FirmwareMemory(limit: 100)
        XCTAssertEqual(a.claim(address: 0, size: 100, alignment: 1), 0)
        XCTAssertEqual(b.claim(address: 0, size: 100, alignment: 1), 0)
        XCTAssertTrue(a.release(address: 0, size: 100))
        XCTAssertNil(b.claim(address: 0, size: 1, alignment: 1))
        XCTAssertNil(FirmwareMemory(limit: 0).claim(address: 0, size: 1, alignment: 1))
    }
}