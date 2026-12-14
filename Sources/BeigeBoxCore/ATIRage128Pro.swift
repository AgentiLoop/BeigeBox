import Foundation

/// Experimental PCI Rage 128 Pro (PF), separate from the onboard mach64.
/// Reference: ATI RRG-G04500-C Rev 1.01, chapters 2–3. See Docs/Rage128Pro.md.
/// Implements CPU-written linear scanout, not a bootable Mac card or an accelerator.
/// Unsupported register accesses stop explicitly rather than acknowledge lost drawing.
public final class ATIRage128Pro: MemoryMappedDevice, PCIMemoryTarget, PCIIOTarget {
    public static let deviceID: UInt16 = 0x5046
    public static let vramSize = 32 * 1024 * 1024
    public static let apertureSize: UInt32 = 0x0400_0000
    public static let registerApertureSize: UInt32 = 0x4000
    public let vram: UnsafeMutablePointer<UInt8>
    public private(set) var memoryBase: UInt32 = 0
    public private(set) var registerBase: UInt32 = 0
    public private(set) var ioBase: UInt32 = 0
    public private(set) var command: UInt16 = 0x80
    public private(set) var drawCount: UInt64 = 0
    private var config = [UInt8](repeating: 0, count: 256)
    private var registers = [UInt32](repeating: 0, count: 0x800)
    private var palette = [UInt8](repeating: 0, count: 768)
    private var paletteRead = 0, paletteWrite = 0

    public init() {
        vram = UnsafeMutableRawPointer.allocate(byteCount: Self.vramSize, alignment: 16384)
            .bindMemory(to: UInt8.self, capacity: Self.vramSize)
        vram.initialize(repeating: 0, count: Self.vramSize)
        reset()
    }

    deinit { vram.deallocate() }

    /// Keep VRAM, but disable decoding and scanout. MEMSIZE is preinitialized for
    /// this fixed 32 MiB model; there is not yet a board ROM to discover it.
    public func reset() {
        memoryBase = 0; registerBase = 0; ioBase = 0; command = 0x80
        config = [UInt8](repeating: 0, count: 256)
        registers = [UInt32](repeating: 0, count: 0x800)
        registers[0x50 / 4] = 0x0400_0000
        registers[0xF8 / 4] = UInt32(Self.vramSize)
        palette = [UInt8](repeating: 0, count: 768)
        paletteRead = 0; paletteWrite = 0; drawCount = 0
    }

    private func validate(_ address: UInt32, width: Int, limit: UInt32, write: Bool, register: Bool = true) throws {
        guard [1, 2, 4].contains(width), UInt64(address) + UInt64(width) <= UInt64(limit),
              !register || Int(address & 3) + width <= 4 else {
            throw EmulationError.bus(address: address, width: width, write: write)
        }
    }

    private func configWord(_ offset: UInt32) -> UInt32 {
        switch offset {
        case 0: return UInt32(Self.deviceID) << 16 | 0x1002
        // PCI-only model: no AGP/PM capability list or bus-master implementation.
        case 4: return 0x0280_0000 | UInt32(command)
        case 8: return 0x0380_0000 // Other display controller; no legacy VGA decoding.
        case 0x0C: return UInt32(config[12]) | UInt32(config[13]) << 8
        case 0x10: return memoryBase | 8
        case 0x14: return ioBase | 1
        case 0x18: return registerBase
        case 0x3C: return UInt32(config[0x3C])
        default: return 0 // No expansion ROM or interrupt source in this increment.
        }
    }

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        try validate(offset, width: width, limit: 256, write: false)
        return busValue(configWord(offset & ~3), offset: Int(offset & 3), width: width)
    }

    public func write(offset: UInt32, width: Int, value: UInt32) throws {
        try validate(offset, width: width, limit: 256, write: true)
        let base = offset & ~3
        let word = merge(configWord(base), offset: Int(offset & 3), width: width, value: value)
        switch base {
        case 4: command = UInt16(word & 0x227) | 0x80
        case 0x0C: config[12] = UInt8(truncatingIfNeeded: word); config[13] = UInt8(truncatingIfNeeded: word >> 8)
        case 0x10: memoryBase = word & ~(Self.apertureSize - 1)
        case 0x14: ioBase = word & ~0xFF
        case 0x18: registerBase = word & ~(Self.registerApertureSize - 1)
        case 0x3C: config[0x3C] = UInt8(truncatingIfNeeded: word)
        default: break
        }
    }

    private func contains(_ address: UInt32, base: UInt32, size: UInt32) -> Bool {
        base != 0 && address >= base && address - base < size
    }

    public func decodes(_ address: UInt32) -> Bool {
        command & 2 != 0 && (contains(address, base: registerBase, size: Self.registerApertureSize)
            || contains(address, base: memoryBase, size: Self.apertureSize))
    }

    public func memoryRead(_ address: UInt32, width: Int) throws -> UInt32 {
        guard decodes(address) else { throw EmulationError.bus(address: address, width: width, write: false) }
        if contains(address, base: registerBase, size: Self.registerApertureSize) {
            let offset = address - registerBase
            try validate(offset, width: width, limit: Self.registerApertureSize, write: false)
            return try readRegister(Int(offset & 0x1FFF), width: width)
        }
        let offset = address - memoryBase
        try validate(offset, width: width, limit: Self.apertureSize, write: false, register: false)
        var value: UInt32 = 0
        for lane in 0..<width { value = value << 8 | UInt32(vram[try pixelAddress(offset + UInt32(lane))]) }
        return value
    }

    public func memoryWrite(_ address: UInt32, width: Int, value: UInt32) throws {
        guard decodes(address) else { throw EmulationError.bus(address: address, width: width, write: true) }
        if contains(address, base: registerBase, size: Self.registerApertureSize) {
            let offset = address - registerBase
            try validate(offset, width: width, limit: Self.registerApertureSize, write: true)
            try writeRegister(Int(offset & 0x1FFF), width: width, value: value)
            return
        }
        let offset = address - memoryBase
        try validate(offset, width: width, limit: Self.apertureSize, write: true, register: false)
        // Validate all lanes first, including a transfer crossing the two endian views.
        let addresses = try (0..<width).map { try pixelAddress(offset + UInt32($0)) }
        for (lane, destination) in addresses.enumerated() {
            vram[destination] = UInt8(truncatingIfNeeded: value >> ((width - 1 - lane) * 8))
        }
        drawCount &+= 1
    }

    private func pixelAddress(_ offset: UInt32) throws -> Int {
        let view = offset / UInt32(Self.vramSize)
        let endian = registers[0xE0 / 4] >> (view * 2) & 3
        guard endian != 3 else { throw unsupported(0xE0) }
        return Int(offset % UInt32(Self.vramSize)) ^ (endian == 1 ? 1 : endian == 2 ? 3 : 0)
    }

    public func decodesIO(_ port: UInt32) -> Bool {
        command & 1 != 0 && contains(port, base: ioBase, size: 256)
    }

    public func ioRead(_ port: UInt32, width: Int) throws -> UInt32 {
        guard decodesIO(port) else { throw EmulationError.bus(address: port, width: width, write: false) }
        let offset = port - ioBase
        try validate(offset, width: width, limit: 256, write: false)
        return try readRegister(Int(offset), width: width)
    }

    public func ioWrite(_ port: UInt32, width: Int, value: UInt32) throws {
        guard decodesIO(port) else { throw EmulationError.bus(address: port, width: width, write: true) }
        let offset = port - ioBase
        try validate(offset, width: width, limit: 256, write: true)
        try writeRegister(Int(offset), width: width, value: value)
    }

    private func unsupported(_ offset: Int) -> EmulationError {
        .configuration("Rage 128 Pro: unsupported register/access at \(hex(UInt32(offset))); device bring-up only, no 2D/3D engine yet.")
    }

    private func busValue(_ word: UInt32, offset: Int, width: Int) -> UInt32 {
        var result: UInt32 = 0
        for lane in 0..<width { result = result << 8 | (word >> ((offset + lane) * 8) & 0xFF) }
        return result
    }

    private func merge(_ word: UInt32, offset: Int, width: Int, value: UInt32) -> UInt32 {
        var result = word
        for lane in 0..<width {
            let shift = (offset + lane) * 8
            let byte = value >> ((width - 1 - lane) * 8) & 0xFF
            result = (result & ~(0xFF << shift)) | byte << shift
        }
        return result
    }

    private func registerWord(_ offset: Int) throws -> UInt32 {
        if (0xF00..<0x1000).contains(offset) { return configWord(UInt32(offset - 0xF00)) }
        switch offset {
        case 0x00, 0x10, 0x14, 0x18, 0x1C, 0x50, 0x54, 0x58, 0xE0, 0xF8,
             0x200, 0x204, 0x208, 0x20C, 0x224, 0x228, 0x22C:
            return registers[offset / 4]
        case 0xB0: return UInt32(paletteWrite) | UInt32(paletteRead) << 16
        case 0x100: return memoryBase
        case 0x104: return memoryBase | 0x0200_0000
        case 0x108: return 0x0200_0000
        case 0x10C: return registerBase | 0x2000
        case 0x110: return 0x2000
        case 0x114: return 0
        default: throw unsupported(offset)
        }
    }

    private func readRegister(_ offset: Int, width: Int, indirect: Bool = false) throws -> UInt32 {
        let base = offset & ~3
        if base == 4 {
            guard !indirect, registers[0] & 0x8000_0000 == 0 else { throw unsupported(offset) }
            return try readRegister(Int(registers[0] & 0x1FFC) + (offset & 3), width: width, indirect: true)
        }
        if base == 0xB4 {
            guard width == 4 else { throw unsupported(offset) }
            let index = paletteRead * 3
            let shift = registers[0x58 / 4] & 0x100 == 0 ? 2 : 0
            let word = UInt32(palette[index] >> shift) << 16 | UInt32(palette[index + 1] >> shift) << 8 | UInt32(palette[index + 2] >> shift)
            paletteRead = (paletteRead + 1) & 255
            return word.byteSwapped
        }
        return busValue(try registerWord(base), offset: offset & 3, width: width)
    }

    private func writeRegister(_ offset: Int, width: Int, value: UInt32, indirect: Bool = false) throws {
        let base = offset & ~3
        if base == 4 {
            guard !indirect, registers[0] & 0x8000_0000 == 0 else { throw unsupported(offset) }
            try writeRegister(Int(registers[0] & 0x1FFC) + (offset & 3), width: width, value: value, indirect: true)
            return
        }
        if (0xF00..<0x1000).contains(base) || (0x100...0x114).contains(base) { return }
        if base == 0xB4 {
            guard width == 4 else { throw unsupported(offset) }
            let word = value.byteSwapped, index = paletteWrite * 3
            let shift = registers[0x58 / 4] & 0x100 == 0 ? 2 : 0
            for component in 0..<3 { palette[index + component] = UInt8(truncatingIfNeeded: (word >> ((2 - component) * 8)) << shift) }
            paletteWrite = (paletteWrite + 1) & 255
            return
        }
        let word = merge(try registerWord(base), offset: offset & 3, width: width, value: value)
        switch base {
        case 0x00: registers[0] = word & 0x87FF_FFFC
        case 0xB0: paletteWrite = Int(word & 255); paletteRead = Int(word >> 16 & 255)
        case 0xE0:
            // Register byte swapping and VGA decode are not implemented yet.
            guard word & ~0xF == 0, word & 3 != 3, word >> 2 & 3 != 3 else { throw unsupported(base) }
            registers[base / 4] = word
        case 0xF8: registers[base / 4] = word & 0x03E0_0000
        case 0x224: registers[base / 4] = word & 0x81FF_FFF8
        case 0x22C: registers[base / 4] = word & 0x3FF
        default: registers[base / 4] = word
        }
    }

    /// Linear, noninterlaced scanout only. No cursor, tiling, offset-lock timing,
    /// gamma correction, or VGA emulation is represented by this initial state.
    public func displayState() -> DisplayState? {
        let control = registers[0x50 / 4]
        guard control & 0x0700_0000 == 0x0300_0000, control & 0x000F_0003 == 0,
              registers[0x54 / 4] & 0x400 == 0, registers[0x228 / 4] == 0,
              registers[0x224 / 4] & 0x8000_0000 == 0 else { return nil }
        let depth = Int(control >> 8 & 7)
        guard (2...6).contains(depth) else { return nil }
        let bytes = [0, 0, 1, 2, 2, 3, 4][depth]
        var state = DisplayState()
        state.width = (Int(registers[0x200 / 4] >> 16 & 0xFF) + 1) * 8
        state.height = Int(registers[0x208 / 4] >> 16 & 0x7FF) + 1
        state.depth = depth
        state.start = Int(registers[0x224 / 4] & 0x01FF_FFF8)
        state.pitch = Int(registers[0x22C / 4] & 0x3FF) * 8 * bytes
        guard state.pitch >= state.width * bytes,
              state.start + (state.height - 1) * state.pitch + state.width * bytes <= Self.vramSize else { return nil }
        state.palette = palette // Stored as eight-bit values even during six-bit DAC access.
        return state
    }
}
