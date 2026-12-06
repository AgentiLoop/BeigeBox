import Foundation

public enum EmulationError: Error, CustomStringConvertible {
    case configuration(String)
    case bus(address: UInt32, width: Int, write: Bool)
    case readOnly(UInt32)
    case unsupported(pc: UInt32, instruction: UInt32, reason: String)

    public var description: String {
        switch self {
        case .configuration(let message): return message
        case .bus(let address, let width, let write):
            return "Unmapped/invalid \(write ? "write" : "read")\(width * 8) at \(hex(address))"
        case .readOnly(let address): return "Write to ROM at \(hex(address))"
        case .unsupported(let pc, let instruction, let reason):
            return "Stopped at PC=\(hex(pc)), instruction=\(hex(instruction)): \(reason)"
        }
    }
}

public func hex(_ value: UInt32) -> String { String(format: "0x%08X", value) }

/// Values on this interface are in CPU (big-endian) byte order.
public protocol MemoryMappedDevice: AnyObject {
    func read(offset: UInt32, width: Int) throws -> UInt32
    func write(offset: UInt32, width: Int, value: UInt32) throws
}

public final class MemoryBus {
    public static let romBase: UInt32 = 0xFFC0_0000
    public static let romSize = 4 * 1024 * 1024
    public private(set) var ram: [UInt8]
    public let rom: [UInt8]
    public private(set) var writeGeneration: UInt64 = 0
    /// Count of (ignored) processor writes into ROM space.
    public private(set) var romWrites: UInt64 = 0
    /// Opt-in bring-up survey: when non-nil, unmapped accesses are counted here
    /// instead of stopping. Reads return all ones (an open-bus survey assumption,
    /// not modeled hardware); writes are discarded. Default nil = strict.
    public var surveyLog: [String: Int]? = nil

    private struct Mapping {
        let base: UInt32
        let size: UInt32
        let device: any MemoryMappedDevice
    }
    private var devices: [Mapping] = []

    public init(ramSize: Int = 64 * 1024 * 1024, rom: [UInt8]) throws {
        guard ramSize > 0, ramSize <= 768 * 1024 * 1024 else {
            throw EmulationError.configuration("RAM must be between 1 byte and 768 MiB")
        }
        guard rom.count == Self.romSize else {
            throw EmulationError.configuration("Expected a 4 MiB Beige G3 ROM; got \(rom.count) bytes")
        }
        self.ram = [UInt8](repeating: 0, count: ramSize)
        self.rom = rom
    }

    public func map(base: UInt32, size: UInt32, device: any MemoryMappedDevice) throws {
        let start = UInt64(base), end = start + UInt64(size)
        guard size > 0, start >= UInt64(ram.count), end <= UInt64(Self.romBase),
              !devices.contains(where: {
                  start < UInt64($0.base) + UInt64($0.size) && UInt64($0.base) < end
              }) else {
            throw EmulationError.configuration("Overlapping or invalid MMIO mapping at \(hex(base))")
        }
        devices.append(Mapping(base: base, size: size, device: device))
    }

    private func endAddress(_ address: UInt32, _ width: Int, write: Bool) throws -> UInt64 {
        guard [1, 2, 4].contains(width), UInt64(address) + UInt64(width) <= 0x1_0000_0000 else {
            throw EmulationError.bus(address: address, width: width, write: write)
        }
        return UInt64(address) + UInt64(width)
    }

    public func read(_ address: UInt32, width: Int = 4) throws -> UInt32 {
        let end = try endAddress(address, width, write: false)
        if end <= UInt64(ram.count) {
            return bytes(ram, at: Int(address), width: width)
        }
        if address >= Self.romBase {
            return bytes(rom, at: Int(address - Self.romBase), width: width)
        }
        if let mapping = devices.first(where: {
            address >= $0.base && end <= UInt64($0.base) + UInt64($0.size)
        }) {
            if width > 1 && address & UInt32(width - 1) != 0 {
                // Misaligned device access: the processor bus splits it; model as bytes.
                var value: UInt32 = 0
                for k in 0..<width {
                    value = value << 8 | (try mapping.device.read(offset: address - mapping.base + UInt32(k), width: 1))
                }
                return value
            }
            return try mapping.device.read(offset: address - mapping.base, width: width)
        }
        if surveyLog != nil {
            surveyLog![EmulationError.bus(address: address, width: width, write: false).description, default: 0] += 1
            return width == 4 ? 0xFFFF_FFFF : (1 << (width * 8)) - 1
        }
        throw EmulationError.bus(address: address, width: width, write: false)
    }

    public func write(_ address: UInt32, width: Int = 4, value: UInt32) throws {
        let end = try endAddress(address, width, write: true)
        if end <= UInt64(ram.count) {
            for i in 0..<width {
                ram[Int(address) + i] = UInt8(truncatingIfNeeded: value >> ((width - 1 - i) * 8))
            }
            writeGeneration &+= 1
            return
        }
        if address >= Self.romBase { romWrites &+= 1; return } // ROM ignores writes
        if let mapping = devices.first(where: {
            address >= $0.base && end <= UInt64($0.base) + UInt64($0.size)
        }) {
            if width > 1 && address & UInt32(width - 1) != 0 {
                for k in 0..<width {
                    try mapping.device.write(offset: address - mapping.base + UInt32(k), width: 1,
                                             value: (value >> UInt32((width - 1 - k) * 8)) & 0xFF)
                }
            } else {
                try mapping.device.write(offset: address - mapping.base, width: width, value: value)
            }
            writeGeneration &+= 1
            return
        }
        if surveyLog != nil {
            surveyLog![EmulationError.bus(address: address, width: width, write: true).description, default: 0] += 1
            return
        }
        throw EmulationError.bus(address: address, width: width, write: true)
    }

    private func bytes(_ array: [UInt8], at index: Int, width: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<width { value = (value << 8) | UInt32(array[index + i]) }
        return value
    }
}
