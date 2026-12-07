import XCTest
@testable import BeigeBoxCore

final class DMABulkTests: XCTestCase {
    private final class Device: MemoryMappedDevice {
        var accesses: [String] = []
        func read(offset: UInt32, width: Int) throws -> UInt32 {
            accesses.append("r\(offset):\(width)")
            return offset & 255
        }
        func write(offset: UInt32, width: Int, value: UInt32) throws {
            accesses.append("w\(offset):\(width):\(value)")
        }
    }

    private func bus(_ size: Int = 1 << 20) throws -> MemoryBus {
        try MemoryBus(ramSize: size, rom: [UInt8](repeating: 0xA5, count: MemoryBus.romSize))
    }

    func testRAMMatchesByteWritesIncludingPageWrapAndSlices() throws {
        let fast = try bus(), reference = try bus()
        let storage = (0..<270000).map { UInt8(truncatingIfNeeded: $0) }
        let bytes = storage[13..<269999]
        let address: UInt32 = 4093
        fast.writeDMA(address, bytes: bytes)
        for (k, byte) in bytes.enumerated() {
            try reference.write(address + UInt32(k), width: 1, value: UInt32(byte))
        }
        XCTAssertEqual(fast.ram, reference.ram)
        XCTAssertEqual(fast.writeGeneration, reference.writeGeneration)
        XCTAssertEqual(fast.writtenPages, reference.writtenPages)
        XCTAssertEqual(fast.readDMA(address, count: bytes.count), Array(bytes))
        fast.forgetWrittenPages()
        fast.writeDMA(8191, bytes: storage[1..<4])
        XCTAssertEqual(fast.writtenPages, 6)
        let generation = fast.writeGeneration
        fast.writeDMA(0, bytes: storage[0..<0])
        XCTAssertEqual(fast.writeGeneration, generation)
        XCTAssertEqual(fast.readDMA(0, count: 0), [])
    }

    func testBoundaryMMIOROMAndWrappingKeepByteSemantics() throws {
        let fast = try bus(4096), reference = try bus(4096)
        let a = Device(), b = Device()
        try fast.map(base: 4096, size: 4096, device: a)
        try reference.map(base: 4096, size: 4096, device: b)
        var hooksA: [String] = [], hooksB: [String] = []
        fast.accessHook = { hooksA.append("\($0):\($1):\($2):\($3)") }
        reference.accessHook = { hooksB.append("\($0):\($1):\($2):\($3)") }
        let bytes: [UInt8] = [1, 2, 3, 4, 5, 6]
        for address: UInt32 in [4094, 8190, MemoryBus.romBase, UInt32.max - 2] {
            fast.writeDMA(address, bytes: bytes[...])
            for (k, byte) in bytes.enumerated() {
                try? reference.write(address &+ UInt32(k), width: 1, value: UInt32(byte))
            }
            let expected = (0..<bytes.count).map { UInt8((try? reference.read(address &+ UInt32($0), width: 1)) ?? 0) }
            XCTAssertEqual(fast.readDMA(address, count: bytes.count), expected)
        }
        XCTAssertEqual(fast.ram, reference.ram)
        XCTAssertEqual(fast.writeGeneration, reference.writeGeneration)
        XCTAssertEqual(fast.writtenPages, reference.writtenPages)
        XCTAssertEqual(fast.romWrites, reference.romWrites)
        XCTAssertEqual(a.accesses, b.accesses)
        XCTAssertEqual(hooksA, hooksB)
    }

    func testBulkTransferCost() throws {
        let fast = try bus(), reference = try bus()
        let bytes = [UInt8](repeating: 0x5A, count: 65535)
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<200 {
            for (k, byte) in bytes.enumerated() { try reference.write(UInt32(k), width: 1, value: UInt32(byte)) }
        }
        let middle = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<200 { fast.writeDMA(0, bytes: bytes[...]) }
        let end = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(fast.ram, reference.ram)
        XCTAssertEqual(fast.writeGeneration, reference.writeGeneration)
        XCTAssertEqual(fast.writtenPages, reference.writtenPages)
        print("DMA 200 x 65535-byte writes: scalar \(Double(middle - start) / 1e6) ms; bulk \(Double(end - middle) / 1e6) ms")
    }
}
