import XCTest
@testable import BeigeBoxCore

final class PCIConfigurationTests: XCTestCase {
    // Transport fixture only: not a Heathrow model or a real PCI register bank.
    private final class Configuration: MemoryMappedDevice {
        var bytes = [UInt8](repeating: 0, count: 256)
        var reads = 0
        var writes = 0
        var reject = false

        func read(offset: UInt32, width: Int) throws -> UInt32 {
            if reject { throw EmulationError.configuration("fixture rejected read") }
            reads += 1
            return bytes[Int(offset)..<(Int(offset) + width)].reduce(0) { ($0 << 8) | UInt32($1) }
        }

        func write(offset: UInt32, width: Int, value: UInt32) throws {
            if reject { throw EmulationError.configuration("fixture rejected write") }
            writes += 1
            for lane in 0..<width {
                bytes[Int(offset) + lane] = UInt8(truncatingIfNeeded: value >> ((width - lane - 1) * 8))
            }
        }
    }

    private func select(_ bridge: Grackle, _ address: UInt32) throws {
        try bridge.write(offset: 0, width: 4, value: address.byteSwapped)
    }

    func testAllExternalDevicesAndFunctionsRemainIsolated() throws {
        let bridge = Grackle()
        for device in 10...30 {
            for function in 0...7 {
                let configuration = Configuration()
                configuration.bytes[0] = UInt8(device)
                configuration.bytes[1] = UInt8(function)
                try bridge.attachPCIConfiguration(device: device, function: function, configuration: configuration)
            }
        }
        for device in 10...30 {
            for function in 0...7 {
                try select(bridge, 0x80000000 | UInt32(device << 11 | function << 8))
                XCTAssertEqual(try bridge.read(offset: 0x200000, width: 2), UInt32(device << 8 | function))
            }
        }
        try select(bridge, 0x80000000)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x57100200)
    }

    func testEveryRegisterByteLaneAndAlias() throws {
        let bridge = Grackle()
        let configuration = Configuration()
        try bridge.attachPCIConfiguration(device: 16, configuration: configuration)
        for register in stride(from: 0, to: 256, by: 4) {
            try select(bridge, 0x80008000 | UInt32(register))
            try bridge.write(offset: 0x2FFFFC, width: 4, value: 0x12345678)
            XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), 0x12345678)
            for lane in 0..<4 {
                XCTAssertEqual(try bridge.read(offset: 0x200000 + UInt32(lane), width: 1),
                               [UInt32(0x12), 0x34, 0x56, 0x78][lane])
                try bridge.write(offset: 0x200000 + UInt32(lane), width: 1, value: UInt32(lane))
            }
            XCTAssertEqual(try bridge.read(offset: 0x2FFFFC, width: 4), 0x00010203)
            try bridge.write(offset: 0x200000, width: 2, value: 0xAABB)
            try bridge.write(offset: 0x200002, width: 2, value: 0xCCDD)
            XCTAssertEqual(try bridge.read(offset: 0x200000, width: 2), 0xAABB)
            XCTAssertEqual(try bridge.read(offset: 0x200002, width: 2), 0xCCDD)
        }
        XCTAssertEqual(configuration.bytes.suffix(4), [0xAA, 0xBB, 0xCC, 0xDD])
    }

    func testInvalidAndDuplicateAttachmentsPreserveExistingFunction() throws {
        let bridge = Grackle()
        let configuration = Configuration()
        configuration.bytes[0] = 0xA5
        try bridge.attachPCIConfiguration(device: 16, configuration: configuration)
        XCTAssertThrowsError(try bridge.attachPCIConfiguration(device: 16, configuration: Configuration()))
        for device in [Int.min, -1, 0, 9, 31, 32, Int.max] {
            XCTAssertThrowsError(try bridge.attachPCIConfiguration(device: device, configuration: Configuration()))
        }
        for function in [Int.min, -1, 8, Int.max] {
            XCTAssertThrowsError(try bridge.attachPCIConfiguration(device: 16, function: function, configuration: Configuration()))
        }
        try select(bridge, 0x80008000)
        XCTAssertEqual(try bridge.read(offset: 0x200000, width: 1), 0xA5)
    }

    func testDisabledMissingAndNonlocalCyclesDoNotReachEndpoint() throws {
        let bridge = Grackle()
        let configuration = Configuration()
        try bridge.attachPCIConfiguration(device: 16, configuration: configuration)
        // Disabled cycles still stop diagnostically.
        try select(bridge, 0x00008010)
        XCTAssertThrowsError(try bridge.read(offset: 0x200000, width: 4))
        XCTAssertThrowsError(try bridge.write(offset: 0x200000, width: 4, value: 0x12345678))
        // Absent functions, devices and other buses master-abort: reads all ones, writes discarded.
        for address: UInt32 in [0x80008110, 0x80008810, 0x80018010,
                                0x80FF8010, 0x8000F810, 0x80000100, 0x80000800] {
            try select(bridge, address)
            XCTAssertEqual(try bridge.read(offset: 0x200000, width: 4), .max)
            try bridge.write(offset: 0x200000, width: 4, value: 0x12345678)
        }
        XCTAssertEqual(configuration.reads, 0)
        XCTAssertEqual(configuration.writes, 0)
    }

    func testInvalidTransportAccessesNeverReachEndpoint() throws {
        let bridge = Grackle()
        let configuration = Configuration()
        try bridge.attachPCIConfiguration(device: 16, configuration: configuration)
        try select(bridge, 0x800080FC)
        for (offset, width) in [(UInt32(0x200001), 2), (0x200002, 4), (0x200000, 3),
                                (0x200000, 0), (0x300000, 1), (0, 1)] {
            XCTAssertThrowsError(try bridge.read(offset: offset, width: width))
            XCTAssertThrowsError(try bridge.write(offset: offset, width: width, value: 0))
        }
        XCTAssertEqual(configuration.reads, 0)
        XCTAssertEqual(configuration.writes, 0)
    }

    func testEndpointFailuresPropagateWithoutHostMutation() throws {
        let bridge = Grackle()
        let configuration = Configuration()
        configuration.reject = true
        try bridge.attachPCIConfiguration(device: 16, configuration: configuration)
        try select(bridge, 0x800080A8)
        XCTAssertThrowsError(try bridge.read(offset: 0x200000, width: 4)) { error in
            XCTAssertTrue(String(describing: error).contains("fixture rejected read"))
        }
        XCTAssertThrowsError(try bridge.write(offset: 0x200000, width: 4, value: 0)) { error in
            XCTAssertTrue(String(describing: error).contains("fixture rejected write"))
        }
        XCTAssertEqual(bridge.processorInterfaceConfiguration1, 0xFF100010)
        XCTAssertEqual(configuration.writes, 0)
    }

    func testROMStyleConfigurationWriteThroughCPUAndBus() throws {
        let bus = try MemoryBus(ramSize: 4096, rom: [UInt8](repeating: 0, count: MemoryBus.romSize))
        let bridge = Grackle()
        let configuration = Configuration()
        try bridge.attachPCIConfiguration(device: 16, configuration: configuration)
        try bus.map(base: Grackle.base, size: Grackle.size, device: bridge)
        let cpu = PowerPC750(bus: bus)
        cpu.pc = 0
        cpu.gpr[3] = 0xF3000000; cpu.gpr[4] = 0x80008010
        cpu.gpr[16] = 0xFEC00000; cpu.gpr[17] = 0xFEE00000
        // stwbrx r4,0,r16; stwbrx r3,0,r17; lwbrx r3,0,r17
        for (index, word) in [UInt32(0x7C80852C), 0x7C608D2C, 0x7C608C2C].enumerated() {
            try bus.write(UInt32(index * 4), value: word)
        }
        for _ in 0..<3 { try cpu.step() }
        XCTAssertEqual(Array(configuration.bytes[0x10..<0x14]), [0, 0, 0, 0xF3])
        XCTAssertEqual(cpu.gpr[3], 0xF3000000)
        XCTAssertEqual(cpu.retired, 3)
        XCTAssertEqual(configuration.writes, 1)
    }
}
