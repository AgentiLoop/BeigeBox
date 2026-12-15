import Foundation

/// Experimental PCI Rage 128 Pro (PF), separate from the onboard mach64.
/// Reference: ATI RRG-G04500-C Rev 1.01, chapters 2–3. See Docs/Rage128Pro.md.
/// Implements linear scanout and synchronous 2D/3D subsets; not yet a bootable Mac card.
/// Unsupported register accesses stop explicitly rather than acknowledge lost drawing.
public final class ATIRage128Pro: MemoryMappedDevice, PCIMemoryTarget, PCIIOTarget {
    public static let deviceID: UInt16 = 0x5046
    public static let vramSize = 32 * 1024 * 1024
    public static let apertureSize: UInt32 = 0x0400_0000
    public static let registerApertureSize: UInt32 = 0x4000
    public static let expansionROMSize: UInt32 = 0x20000
    private var expansionROM: [UInt8] = []
    private var romBAR: UInt32 = 0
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
    private var pm4Packet: [UInt32] = []
    private var pm4Length = 0
    private var offsetLocked = false
    private var offsetPending = false
    private var activeOffset: UInt32 = 0

    public init() {
        vram = UnsafeMutableRawPointer.allocate(byteCount: Self.vramSize, alignment: 16384)
            .bindMemory(to: UInt8.self, capacity: Self.vramSize)
        vram.initialize(repeating: 0, count: Self.vramSize)
        reset()
    }

    deinit { vram.deallocate() }

    /// Install caller-supplied ROM bytes before boot; empty removes the image.
    /// This maps bytes only: it neither validates nor executes Mac firmware.
    public func installExpansionROM(_ image: [UInt8]) throws {
        guard image.count <= Int(Self.expansionROMSize) else {
            throw EmulationError.configuration("Rage 128 Pro: expansion ROM exceeds 128 KiB")
        }
        expansionROM = image.isEmpty ? [] : image + [UInt8](repeating: 0xFF,
            count: Int(Self.expansionROMSize) - image.count)
        romBAR = 0
    }

    /// Keep VRAM and installed ROM, but disable decoding and scanout.
    /// MEMSIZE is preinitialized for this fixed 32 MiB model.
    public func reset() {
        memoryBase = 0; registerBase = 0; ioBase = 0; command = 0x80
        romBAR = 0
        config = [UInt8](repeating: 0, count: 256)
        registers = [UInt32](repeating: 0, count: 0x800)
        pll = [UInt32](repeating: 0, count: 16)
        cursorLocked = false
        activeCursor = [UInt32](repeating: 0, count: 3)
        offsetLocked = false; offsetPending = false; activeOffset = 0
        registers[0x50 / 4] = 0x0400_0000
        registers[0xF8 / 4] = UInt32(Self.vramSize)
        palette = [UInt8](repeating: 0, count: 768)
        paletteRead = 0; paletteWrite = 0; drawCount = 0
        pm4Packet.removeAll(keepingCapacity: true); pm4Length = 0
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
        case 0x30: return romBAR
        case 0x3C: return UInt32(config[0x3C])
        default: return 0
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
        case 0x30: romBAR = expansionROM.isEmpty ? 0 : word & 0xFFFE_0001
        case 0x3C: config[0x3C] = UInt8(truncatingIfNeeded: word)
        default: break
        }
    }

    private func contains(_ address: UInt32, base: UInt32, size: UInt32) -> Bool {
        base != 0 && address >= base && address - base < size
    }

    private func containsROM(_ address: UInt32) -> Bool {
        !expansionROM.isEmpty && romBAR & 1 != 0
            && contains(address, base: romBAR & ~1, size: Self.expansionROMSize)
    }

    public func decodes(_ address: UInt32) -> Bool {
        command & 2 != 0 && (contains(address, base: registerBase, size: Self.registerApertureSize)
            || containsROM(address) || contains(address, base: memoryBase, size: Self.apertureSize))
    }

    public func memoryRead(_ address: UInt32, width: Int) throws -> UInt32 {
        guard decodes(address) else { throw EmulationError.bus(address: address, width: width, write: false) }
        if contains(address, base: registerBase, size: Self.registerApertureSize) {
            let offset = address - registerBase
            try validate(offset, width: width, limit: Self.registerApertureSize, write: false)
            return try readRegister(Int(offset & 0x1FFF), width: width)
        }
        // Deterministic overlap policy: registers, then ROM, then framebuffer.
        if containsROM(address) {
            let offset = address - (romBAR & ~1)
            try validate(offset, width: width, limit: Self.expansionROMSize, write: false, register: false)
            var value: UInt32 = 0
            for lane in 0..<width { value = value << 8 | UInt32(expansionROM[Int(offset) + lane]) }
            return value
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
        if containsROM(address) {
            try validate(address - (romBAR & ~1), width: width, limit: Self.expansionROMSize,
                write: true, register: false)
            return // Read-only image; no flash programming or framebuffer fallthrough.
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
        .configuration("Rage 128 Pro: unsupported register/access at \(hex(UInt32(offset))); operation is outside the implemented linear 2D/3D subset.")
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
    // Synchronous linear 2D engine. Coordinates and pitch are independent of scanout.
    private static let engineRegisters: Set<Int> = [
        0x1404, 0x1408, 0x140C, 0x1410, 0x1414, 0x1418, 0x141C, 0x1420,
        0x1428, 0x142C, 0x1434, 0x1438, 0x143C, 0x146C, 0x1474, 0x1478, 0x147C, 0x1480, 0x1484,
        0x1590, 0x1594, 0x1598, 0x15AC, 0x15B0, 0x15C0, 0x15C4, 0x15C8,
        0x15CC, 0x15D8, 0x15DC, 0x1640, 0x1644, 0x1648, 0x164C, 0x1654,
        0x165C, 0x1660, 0x16C0, 0x16C4, 0x16C8, 0x16CC, 0x16D0,
        0x16E0, 0x16E4, 0x16E8, 0x16EC, 0x16F0, 0x16F4
    ]


    private var cursorLocked = false
    private var activeCursor = [UInt32](repeating: 0, count: 3)

    // CUR_LOCK is shared by the three geometry registers. Reads expose pending
    // values; scanout retains the last unlocked group. No raster timing is modeled.
    private func writeCursor(_ offset: Int, _ word: UInt32) {
        let mask: UInt32 = offset == 0x260 ? 0x01FF_FFF0
            : offset == 0x264 ? 0x07FF_07FF : 0x003F_003F
        put(offset, word & mask)
        cursorLocked = word & 0x8000_0000 != 0
        if !cursorLocked {
            activeCursor = [reg(0x260), reg(0x264), reg(0x268)]
        }
    }

    private func reg(_ offset: Int) -> UInt32 { registers[offset / 4] }
    private func put(_ offset: Int, _ value: UInt32) { registers[offset / 4] = value }
    private func signed14(_ value: UInt32) -> Int { Int(Int32(bitPattern: value << 18) >> 18) }

    private func engineValue(_ offset: Int) -> UInt32 {
        switch offset {
        case 0x1428: return reg(0x15AC) >> 5 | (reg(0x15B0) & 0x3FF) << 21 | (reg(0x15B0) & 0x10000) << 15
        case 0x142C: return reg(0x1404) >> 5 | (reg(0x1408) & 0x3FF) << 21 | (reg(0x1408) & 0x10000) << 15
        case 0x1434: return reg(0x1418) << 16 | reg(0x1414)
        case 0x1438: return reg(0x1420) << 16 | reg(0x141C)
        case 0x1590: return reg(0x1414) << 16 | reg(0x1418)
        case 0x1594: return reg(0x141C) << 16 | reg(0x1420)
        case 0x143C: return reg(0x1410) << 16 | reg(0x140C)
        case 0x1598: return reg(0x140C) << 16 | reg(0x1410)
        case 0x16EC: return reg(0x1648) << 16 | reg(0x1640)
        case 0x16F0: return reg(0x164C) << 16 | reg(0x1644)
        case 0x16F4: return reg(0x165C) << 16 | reg(0x1654)
        case 0x16D0: return (reg(0x16C0) & 1) << 31 | (reg(0x16C0) & 2) << 14 | (reg(0x16C0) & 4)
        default: return reg(offset)
        }
    }

    private func engineWrite(_ offset: Int, _ value: UInt32) throws {
        switch offset {
        case 0x1404, 0x15AC, 0x16E0: put(offset, value & 0x03FF_FFF0)
        case 0x1428, 0x142C:
            let dst = offset == 0x142C
            put(dst ? 0x1404 : 0x15AC, (value & 0x1FFFFF) << 5)
            put(dst ? 0x1408 : 0x15B0, (value >> 21 & 0x3FF) | (value >> 15 & 0x10000))
        case 0x1434, 0x1438, 0x1590, 0x1594:
            let dst = offset == 0x1438 || offset == 0x1594
            let xy = offset == 0x1590 || offset == 0x1594
            put(dst ? 0x141C : 0x1414, (xy ? value >> 16 : value) & 0x3FFF)
            put(dst ? 0x1420 : 0x1418, (xy ? value : value >> 16) & 0x3FFF)
        case 0x16EC, 0x16F0, 0x16F4:
            let x = offset == 0x16EC ? 0x1640 : offset == 0x16F0 ? 0x1644 : 0x1654
            put(x, value & 0x3FFF); put(x + 8, value >> 16 & 0x3FFF)
        case 0x16D0: put(0x16C0, (reg(0x16C0) & ~7) | value >> 31 | (value >> 14 & 2) | (value & 4))
        case 0x146C:
            put(offset, value)
            if value & 1 == 0 { put(0x15AC, reg(0x16E0)); put(0x15B0, reg(0x16E4)) }
            if value & 2 == 0 { put(0x1404, reg(0x16E0)); put(0x1408, reg(0x16E4)) }
            if value & 4 == 0 { try engineWrite(0x16F4, reg(0x16E8)) }
            if value & 8 == 0 { try engineWrite(0x16EC, 0); try engineWrite(0x16F0, reg(0x16E8)) }
            put(0x16C4, (value >> 8 & 15) | (value & 0xF0) << 4 | (value & 0x3000) << 4 | (value & 0x4000) << 16)
            put(0x16C8, (value & 0xFF0000) | (value >> 16 & 0x700))
            put(0x16C0, 3)
            if value & 0x08000000 == 0 { put(0x1A00, reg(0x1A00) & ~0xC0); put(0x1C9C, reg(0x1C9C) & ~9) }
            if value & 0x10000000 != 0 { put(0x15C0, 0) }
            if value & 0x20000000 != 0 { put(0x1660, 0) }
            if value & 0x40000000 != 0 { put(0x16CC, .max); put(0x15CC, .max) }
        case 0x140C, 0x143C, 0x1598:
            let oldWidth = reg(0x140C), oldHeight = reg(0x1410)
            put(0x140C, (offset == 0x1598 ? value >> 16 : value) & 0x3FFF)
            if offset != 0x140C { put(0x1410, (offset == 0x1598 ? value : value >> 16) & 0x3FFF) }
            do { try drawRectangle() } catch {
                put(0x140C, oldWidth); put(0x1410, oldHeight); throw error
            }
        default: put(offset, value)
        }
    }

    private func pixelBytes() throws -> Int {
        switch reg(0x16C4) & 15 {
        case 2: return 1
        case 3, 4: return 2
        case 6: return 4
        default: throw unsupported(0x16C4)
        }
    }

    private func pixel(_ address: Int, _ bytes: Int) -> UInt32 {
        var value: UInt32 = 0
        for lane in 0..<bytes { value |= UInt32(vram[address + lane]) << (lane * 8) }
        return value
    }

    private func pixel(_ address: Int, _ bytes: Int, _ value: UInt32) {
        for lane in 0..<bytes { vram[address + lane] = UInt8(truncatingIfNeeded: value >> (lane * 8)) }
    }

    private func surface(_ offset: Int, _ pitch: Int, bytes: Int, left: Int, top: Int, right: Int, bottom: Int) throws -> (Int, Int) {
        let base = Int(reg(offset)), stride = Int(reg(pitch) & 0x3FF) * 8 * bytes
        guard reg(pitch) & ~0x3FF == 0, stride > 0, left >= 0, top >= 0,
              base < Self.vramSize, base + bottom * stride + (right + 1) * bytes <= Self.vramSize else {
            throw EmulationError.configuration("Rage 128 Pro: unsupported tiled/AGP or out-of-bounds drawing surface")
        }
        return (base, stride)
    }

    private func drawRectangle() throws {
        let bytes = try pixelBytes(), datatype = reg(0x16C4), mix = reg(0x16C8)
        let rop = mix >> 16 & 255, brush = datatype >> 8 & 15
        let comparison = reg(0x15C0)
        guard comparison == 0 || comparison == 0x0100_0004 || comparison == 0x0100_0005 else {
            throw unsupported(0x15C0)
        }
        let usesSource = (rop ^ (rop >> 2)) & 0x33 != 0 || comparison != 0
        let usesBrush = (rop ^ (rop >> 4)) & 15 != 0
        let monoBrush = brush <= 1 && (usesBrush || brush == 1)
        guard reg(0x16C0) & ~3 == 0, reg(0x1A00) & 0xC0 == 0,
              reg(0x1660) == 0,
              !usesBrush || brush == 13 || monoBrush,
              !monoBrush || reg(0x1474) & ~0x0707 == 0,
              !usesSource || (datatype >> 16 & 3 == 3 && mix >> 8 & 7 == 2) else { throw unsupported(0x146C) }
        let width = Int(reg(0x140C)), height = Int(reg(0x1410))
        if width == 0 || height == 0 { return }
        let dx = reg(0x16C0) & 1 == 0 ? -1 : 1, dy = reg(0x16C0) & 2 == 0 ? -1 : 1
        let x = signed14(reg(0x141C)), y = signed14(reg(0x1420))
        let sx = signed14(reg(0x1414)), sy = signed14(reg(0x1418))
        let left = max(min(x, x + (width - 1) * dx), signed14(reg(0x1640)))
        let right = min(max(x, x + (width - 1) * dx), signed14(reg(0x1644)))
        let top = max(min(y, y + (height - 1) * dy), signed14(reg(0x1648)))
        let bottom = min(max(y, y + (height - 1) * dy), signed14(reg(0x164C)))
        guard left <= right, top <= bottom else { return }
        let (base, stride) = try surface(0x1404, 0x1408, bytes: bytes, left: left, top: top, right: right, bottom: bottom)
        var sourceBase = 0, sourceStride = 0
        if usesSource {
            guard sx + right - x <= signed14(reg(0x1654)), sy + bottom - y <= signed14(reg(0x165C)) else { throw unsupported(0x16F4) }
            (sourceBase, sourceStride) = try surface(0x15AC, 0x15B0, bytes: bytes, left: sx + left - x,
                top: sy + top - y, right: sx + right - x, bottom: sy + bottom - y)
        }
        let mask = reg(0x16CC), foreground = reg(0x147C), background = reg(0x1478)
        let brushX = Int(reg(0x1474) & 7), brushY = Int(reg(0x1474) >> 8 & 7)
        for row in 0...(bottom - top) {
            let py = dy > 0 ? top + row : bottom - row
            for column in 0...(right - left) {
                let px = dx > 0 ? left + column : right - column
                var pattern = foreground
                if monoBrush {
                    // Screen-relative phase does not restart after clipping or reverse traversal.
                    let bx = (px + brushX) & 7, by = (py + brushY) & 7
                    let bits = reg(by < 4 ? 0x1480 : 0x1484)
                    let shift = (by & 3) * 8 + (datatype & 0x4000_0000 != 0 ? bx : 7 - bx)
                    let foregroundPixel = bits & (1 << shift) != 0
                    if !foregroundPixel && brush == 1 { continue }
                    pattern = foregroundPixel ? foreground : background
                }
                let address = base + py * stride + px * bytes
                let d = pixel(address, bytes)
                let s = usesSource ? pixel(sourceBase + (sy + py - y) * sourceStride + (sx + px - x) * bytes, bytes) : 0
                if comparison != 0 {
                    // Compare packed source bits before the ROP and destination write mask.
                    let equal = (s & reg(0x15CC)) == (reg(0x15C4) & reg(0x15CC))
                    if equal != (comparison & 7 == 4) { continue }
                }
                var result: UInt32 = 0
                for bit in 0..<8 where rop & (1 << bit) != 0 {
                    result |= (bit & 4 != 0 ? pattern : ~pattern) & (bit & 2 != 0 ? s : ~s) & (bit & 1 != 0 ? d : ~d)
                }
                pixel(address, bytes, (d & ~mask) | (result & mask))
            }
        }
        drawCount &+= 1
    }

    // PM4 PIO packets use the hardware count-minus-one convention. Only inline
    // vertices are accepted; bus-master/indexed submissions need a memory bus.
    private static let renderRegisters: Set<Int> = [
        0x071C, 0x1A00, 0x1BC4, 0x1BCC, 0x1C80, 0x1C84, 0x1C88, 0x1C8C,
        0x1C90, 0x1C94, 0x1C98, 0x1C9C, 0x1CA0, 0x1CB0, 0x1CB4, 0x1CB8,
        0x1CBC, 0x1CC0, 0x1CC4, 0x1CC8, 0x1CCC, 0x1CD0, 0x1CD4, 0x1CD8,
        0x1CDC, 0x1CE0, 0x1CE4, 0x1D34, 0x1D44
    ]

    private func receivePM4(_ word: UInt32) throws {
        guard reg(0x0704) & ~0x0800_0000 == 0x1000_0000 else { throw unsupported(0x0704) }
        if pm4Packet.isEmpty {
            let type = word >> 30
            if type == 2 { return }
            let length = type == 1 ? 3 : Int(word >> 16 & 0x3FFF) + 2
            guard length <= 4096 else { throw unsupported(0x1000) }
            pm4Length = length
        }
        pm4Packet.append(word)
        guard pm4Packet.count == pm4Length else { return }
        let packet = pm4Packet
        pm4Packet.removeAll(keepingCapacity: true); pm4Length = 0
        let header = packet[0]
        if header >> 30 == 3 {
            switch header & 0xFFFF {
            case 0x1000: return // NOP, including its payload.
            case 0x2500: try drawPrimitive(packet)
            default: throw unsupported(0x1000)
            }
            return
        }
        var writes: [(Int, UInt32)] = []
        for index in 1..<packet.count {
            let offset: Int
            if header >> 30 == 1 {
                offset = Int(header >> (index == 1 ? 0 : 11) & 0x7FF) * 4
            } else {
                guard header & 0x7800 == 0 else { throw unsupported(0x1000) }
                offset = Int(header & 0x7FF) * 4 + (header & 0x8000 == 0 ? (index - 1) * 4 : 0)
            }
            // Never allow a packet to recursively submit FIFO data or change its mode.
            guard Self.engineRegisters.contains(offset) || Self.renderRegisters.contains(offset) else {
                throw unsupported(offset)
            }
            writes.append((offset, packet[index]))
        }
        for (offset, value) in writes { try writeRegister(offset, width: 4, value: value.byteSwapped) }
    }

    private struct Vertex {
        var x: Double, y: Double, z: Double
        var color: UInt32
        var rhw: Double, s: Double, t: Double
    }

    private struct Texture {
        var base: Int, width: Int, height: Int, bytes: Int
        var control: UInt32, combine: UInt32, constant: UInt32
        var end: Int { base + width * height * bytes }
    }

    private func textureState() throws -> Texture {
        let control = reg(0x1CB0), size = reg(0x1CB8), combine = reg(0x1CB4)
        let widthLog = Int(size & 15), heightLog = Int(size >> 8 & 15)
        let format = control >> 16 & 15, base = Int(reg(0x1CBC))
        // Single linear level; equal min/mag filters avoid inventing a hardware LOD rule.
        guard control & ~UInt32(0x000F_5BFE) == 0, control & 0x80 != 0,
              control >> 1 & 7 <= 1, control >> 1 & 7 == control >> 4 & 7,
              control >> 8 & 3 != 3, control >> 11 & 3 != 3,
              [UInt32(3), 4, 6, 15].contains(format),
              size >> 16 == 0, widthLog <= 10, heightLog <= 10,
              Int(size >> 4 & 15) == max(widthLog, heightLog),
              Int(size >> 12 & 15) <= max(widthLog, heightLog),
              base & 31 == 0, base < Self.vramSize else { throw unsupported(0x1CB0) }
        // Match the EXA single-level layout: every offset names the same image.
        // Other offset arrangements remain unsupported until level selection is verified.
        for offset in Swift.stride(from: 0x1CC0, through: 0x1CE4, by: 4) {
            guard reg(offset) == UInt32(base) else { throw unsupported(offset) }
        }
        // Mesa r128UpdateTextureEnv uses RGB bypass for GL_REPLACE and
        // complemented texture factors for modulation (Cf * (1 - Ct)).
        guard combine & ~UInt32(0x0E3F_FCFF) == 0,
              [UInt32(0), 1, 2, 3, 4, 5, 6, 9].contains(combine & 15),
              (combine >> 4 & 15 == 4 || (combine >> 4 & 15 == 5 && (3...5).contains(combine & 15))),
              combine >> 10 & 15 == 4,
              (0...6).contains(combine >> 14 & 15),
              (combine >> 18 & 15 == 6 || (combine >> 18 & 15 == 7 && (3...5).contains(combine >> 14 & 15))),
              [UInt32(1), 2].contains(combine >> 25 & 7) else {
            throw unsupported(0x1CB4)
        }
        let texture = Texture(base: base, width: 1 << widthLog, height: 1 << heightLog,
            bytes: format == 6 ? 4 : 2, control: control, combine: combine, constant: reg(0x1D34))
        guard texture.end <= Self.vramSize else { throw unsupported(0x1CBC) }
        return texture
    }

    private func sample(_ texture: Texture, s: Double, t: Double) -> UInt32 {
        func coordinate(_ n: Int, _ size: Int, _ mode: UInt32) -> Int {
            if mode == 2 { return max(0, min(size - 1, n)) }
            if mode == 1 {
                let wrapped = n & (size * 2 - 1)
                return wrapped < size ? wrapped : size * 2 - 1 - wrapped
            }
            return n & (size - 1)
        }
        func texel(_ x: Int, _ y: Int) -> UInt32 {
            let u = coordinate(x, texture.width, texture.control >> 8 & 3)
            let v = coordinate(y, texture.height, texture.control >> 11 & 3)
            let raw = pixel(texture.base + (v * texture.width + u) * texture.bytes, texture.bytes)
            switch texture.control >> 16 & 15 {
            case 3:
                return (raw & 0x8000 == 0 ? 0 : 0xFF00_0000) | ((raw >> 10 & 31) * 255 / 31) << 16
                    | ((raw >> 5 & 31) * 255 / 31) << 8 | (raw & 31) * 255 / 31
            case 4:
                return 0xFF00_0000 | ((raw >> 11 & 31) * 255 / 31) << 16
                    | ((raw >> 5 & 63) * 255 / 63) << 8 | (raw & 31) * 255 / 31
            case 15:
                return ((raw >> 12 & 15) * 17) << 24 | ((raw >> 8 & 15) * 17) << 16
                    | ((raw >> 4 & 15) * 17) << 8 | (raw & 15) * 17
            default: return raw
            }
        }
        let u = s * Double(texture.width), v = t * Double(texture.height)
        if texture.control & 2 == 0 { return texel(Int(floor(u)), Int(floor(v))) }
        let x = Int(floor(u - 0.5)), y = Int(floor(v - 0.5))
        let fx = u - 0.5 - Double(x), fy = v - 0.5 - Double(y)
        let a = texel(x, y), b = texel(x + 1, y), c = texel(x, y + 1), d = texel(x + 1, y + 1)
        var result: UInt32 = 0
        for shift in [0, 8, 16, 24] {
            let top = Double(a >> shift & 255) * (1 - fx) + Double(b >> shift & 255) * fx
            let bottom = Double(c >> shift & 255) * (1 - fx) + Double(d >> shift & 255) * fx
            result |= UInt32(max(0, min(255, (top * (1 - fy) + bottom * fy).rounded()))) << shift
        }
        return result
    }

    private func textureColor(_ texture: Texture, sample: UInt32, diffuse: UInt32) -> UInt32 {
        var result: UInt32 = 0
        for shift in [0, 8, 16, 24] {
            let raw = sample >> shift & 255
            let factor = texture.combine >> (shift == 24 ? 18 : 4) & 15
            let texel = factor == (shift == 24 ? 7 : 5) ? 255 - raw : raw
            let input = shift == 24 && texture.combine >> 25 & 7 == 1
                ? texture.constant >> 24 : diffuse >> shift & 255
            let operation = texture.combine >> (shift == 24 ? 14 : 0) & 15
            let channel: UInt32
            switch operation {
            case 0, 1: channel = texel
            case 2: channel = input
            case 3...5: channel = min(255, (texel * input * (1 << (operation - 3)) + 127) / 255)
            case 6: channel = min(255, texel + input)
            default: channel = (input * (255 - (sample >> 24)) + texel * (sample >> 24) + 127) / 255
            }
            result |= channel << shift
        }
        return result
    }

    private func edge(_ a: Vertex, _ b: Vertex, _ x: Double, _ y: Double) -> Double {
        (b.x - a.x) * (y - a.y) - (b.y - a.y) * (x - a.x)
    }

    private func compare(_ a: UInt32, _ b: UInt32, _ function: UInt32) -> Bool {
        switch function {
        case 0: return false
        case 1: return a < b
        case 2: return a <= b
        case 3: return a == b
        case 4: return a >= b
        case 5: return a > b
        case 6: return a != b
        default: return true
        }
    }

    private func blendFactor(_ mode: UInt32, _ source: UInt32, _ destination: UInt32, _ shift: Int) -> UInt32 {
        switch mode {
        case 0: return 0
        case 1: return 255
        case 2: return source >> shift & 255
        case 3: return 255 - (source >> shift & 255)
        case 4: return source >> 24
        case 5: return 255 - (source >> 24)
        case 6: return destination >> 24
        case 7: return 255 - (destination >> 24)
        case 8: return destination >> shift & 255
        case 9: return 255 - (destination >> shift & 255)
        default: return shift == 24 ? 255 : min(source >> 24, 255 - (destination >> 24))
        }
    }

    private func drawPrimitive(_ packet: [UInt32]) throws {
        guard packet.count >= 3 else { throw unsupported(0x1000) }
        let format = packet[1], control = packet[2], count = Int(control >> 16)
        let hasRHW = format & 1 != 0, hasST = format & 0x80 != 0
        let kind = control & 15, words = 4 + (hasRHW ? 1 : 0) + (hasST ? 2 : 0)
        guard format & ~UInt32(0x81) == 8, control & 0xFFF0 == 0x30,
              (4...6).contains(kind), count >= 3, kind != 4 || count % 3 == 0,
              packet.count == 3 + count * words else { throw unsupported(0x1000) }
        let fpu = reg(0x071C), tex = reg(0x1C9C), misc = reg(0x1CA0), master = reg(0x1C84)
        // Non-antialiased, solid-face flat/Gouraud rendering with at most one texture.
        guard fpu & ~UInt32(0xC3FF) == 0, fpu & 0x100 != 0,
              [UInt32(1), 2].contains(fpu >> 5 & 3),
              [UInt32(0), 3].contains(fpu >> 1 & 3), [UInt32(0), 3].contains(fpu >> 3 & 3),
              tex & ~UInt32(0x0080_0613) == 0, misc & ~UInt32(0x07FF_07FF) == 0,
              misc & 0x300 == 0x200, reg(0x1A00) & 0xC0 == 0x80,
              reg(0x1BC4) & 0x185 == 0, reg(0x1BCC) == 0,
              master & 0x0800_000A == 0x0800_000A, master >> 16 & 255 == 0xCC,
              master >> 4 & 15 == 13, reg(0x1660) == 0, reg(0x15C0) == 0 else {
            throw unsupported(0x1C84)
        }
        var texture: Texture?
        if tex & 0x10 != 0 {
            guard hasST, reg(0x1BC4) & 0x200 == 0 else { throw unsupported(0x1BC4) }
            texture = try textureState()
            guard hasRHW || texture!.control & 0x4000 != 0 else { throw unsupported(0x1000) }
        }
        if tex & 0x200 != 0 {
            guard misc >> 16 & 15 <= 10, misc >> 20 & 15 <= 10 else { throw unsupported(0x1CA0) }
        }
        let depth = master >> 8 & 15
        guard [UInt32(3), 4, 6].contains(depth) else { throw unsupported(0x1C84) }
        let bytes = depth == 6 ? 4 : 2
        let target = reg(0x1C80), base = Int(target & 0x1FFFFF) * 32
        let pitch = Int(target >> 21 & 0x3FF) * 8, stride = pitch * bytes
        guard target & 0x8000_0000 == 0, pitch > 0, base < Self.vramSize else { throw unsupported(0x1C80) }
        let zEnabled = tex & 1 != 0, zControl = reg(0x1C98)
        let zBytes = zControl & 6 == 0 ? 2 : 4
        let zMax: UInt32 = zBytes == 2 ? 0xFFFF : 0xFFFFFF
        let zBase = Int(reg(0x1C90)), zStride = Int(reg(0x1C94) & 0x3FF) * 8 * zBytes
        if zEnabled {
            guard zControl & 6 <= 2, reg(0x1C94) & ~0x3FF == 0,
                  zStride > 0, zBase < Self.vramSize else { throw unsupported(0x1C94) }
        }
        var vertices: [Vertex] = []
        for index in 0..<count {
            let start = 3 + index * words
            let x = Double(Float(bitPattern: packet[start])), y = Double(Float(bitPattern: packet[start + 1]))
            let z = Double(Float(bitPattern: packet[start + 2]))
            guard x.isFinite, y.isFinite, z.isFinite, abs(x) <= 8192, abs(y) <= 8192,
                  (0...1).contains(z) else { throw unsupported(0x1000) }
            let rhw = hasRHW ? Double(Float(bitPattern: packet[start + 3])) : 1
            let colorIndex = start + (hasRHW ? 4 : 3)
            let s = hasST ? Double(Float(bitPattern: packet[colorIndex + 1])) : 0
            let t = hasST ? Double(Float(bitPattern: packet[colorIndex + 2])) : 0
            guard rhw.isFinite, rhw > 0, s.isFinite, t.isFinite, abs(s) <= 8192, abs(t) <= 8192 else {
                throw unsupported(0x1000)
            }
            let subpixels = fpu & 0x80 == 0 ? 4.0 : 16.0
            let rounding: FloatingPointRoundingRule = fpu & 0x8000 == 0 ? .towardZero : .toNearestOrAwayFromZero
            vertices.append(Vertex(x: (x * subpixels).rounded(rounding) / subpixels,
                y: (y * subpixels).rounded(rounding) / subpixels, z: z, color: packet[colorIndex], rhw: rhw, s: s, t: t))
        }
        // Validate every primitive before touching VRAM, including later triangles.
        var triangles: [(Vertex, Vertex, Vertex, UInt32, Int, Int, Int, Int)] = []
        let clipLeft = max(0, signed14(reg(0x1C88))), clipTop = max(0, signed14(reg(0x1C88) >> 16))
        let clipRight = signed14(reg(0x1C8C)), clipBottom = signed14(reg(0x1C8C) >> 16)
        for index in Swift.stride(from: 2, to: count, by: kind == 4 ? 3 : 1) {
            let first = kind == 5 ? 0 : index - 2
            var a = vertices[first], b = vertices[index - 1]
            let c = vertices[index]
            if kind == 6 && index & 1 != 0 { swap(&a, &b) }
            let flat = fpu & 0x4000 == 0 ? a.color : c.color
            let area = edge(a, b, c.x, c.y)
            if area == 0 { continue }
            let front = (area < 0) == (fpu & 1 != 0)
            if fpu >> (front ? 3 : 1) & 3 == 0 { continue }
            if area < 0 { swap(&a, &b) }
            let left = max(clipLeft, Int(ceil(min(a.x, b.x, c.x) - 0.5)))
            let right = min(clipRight, Int(floor(max(a.x, b.x, c.x) - 0.5)))
            let top = max(clipTop, Int(ceil(min(a.y, b.y, c.y) - 0.5)))
            let bottom = min(clipBottom, Int(floor(max(a.y, b.y, c.y) - 0.5)))
            if left > right || top > bottom { continue }
            let colorEnd = base + bottom * stride + (right + 1) * bytes
            guard right < pitch, colorEnd <= Self.vramSize else { throw unsupported(0x1C80) }
            let depthEnd = zBase + bottom * zStride + (right + 1) * zBytes
            if zEnabled {
                guard (right + 1) * zBytes <= zStride, depthEnd <= Self.vramSize else { throw unsupported(0x1C90) }
            }
            if let texture {
                // Feedback through aliased render/texture storage has no defined model yet.
                let colorStart = base + top * stride + left * bytes
                let depthStart = zBase + top * zStride + left * zBytes
                guard texture.end <= colorStart || texture.base >= colorEnd,
                      !zEnabled || tex & 2 == 0 || texture.end <= depthStart || texture.base >= depthEnd else {
                    throw unsupported(0x1CBC)
                }
            }
            triangles.append((a, b, c, flat, left, right, top, bottom))
        }
        let mask = reg(0x1D44)
        for (a, b, c, flat, left, right, top, bottom) in triangles {
            let area = edge(a, b, c.x, c.y)
            func covered(_ value: Double, _ p: Vertex, _ q: Vertex) -> Bool {
                value > 0 || (value == 0 && (q.y < p.y || (q.y == p.y && q.x > p.x)))
            }
            for y in top...bottom { for x in left...right {
                let px = Double(x) + 0.5, py = Double(y) + 0.5
                let e0 = edge(b, c, px, py), e1 = edge(c, a, px, py), e2 = edge(a, b, px, py)
                guard covered(e0, b, c), covered(e1, c, a), covered(e2, a, b) else { continue }
                let w0 = e0 / area, w1 = e1 / area, w2 = e2 / area
                var color = flat
                if fpu >> 5 & 3 == 2 {
                    color = 0
                    for shift in [0, 8, 16, 24] {
                        let channel = Double(a.color >> shift & 255) * w0 + Double(b.color >> shift & 255) * w1
                            + Double(c.color >> shift & 255) * w2
                        color |= UInt32(max(0, min(255, channel.rounded()))) << shift
                    }
                }
                if let texture {
                    let perspective = texture.control & 0x4000 == 0
                    let q0 = w0 * (perspective ? a.rhw : 1), q1 = w1 * (perspective ? b.rhw : 1)
                    let q2 = w2 * (perspective ? c.rhw : 1), q = q0 + q1 + q2
                    let s = (a.s * q0 + b.s * q1 + c.s * q2) / q
                    let t = (a.t * q0 + b.t * q1 + c.t * q2) / q
                    color = textureColor(texture, sample: sample(texture, s: s, t: t), diffuse: color)
                }
                if tex & 0x400 != 0 && !compare(color >> 24, misc & 255, misc >> 24 & 7) { continue }
                let za = zBase + y * zStride + x * zBytes
                if zEnabled {
                    let z = UInt32(max(0, min(Double(zMax), ((a.z * w0 + b.z * w1 + c.z * w2) * Double(zMax)).rounded())))
                    let old = pixel(za, zBytes)
                    if !compare(z, old & zMax, zControl >> 4 & 7) { continue }
                    if tex & 2 != 0 { pixel(za, zBytes, (old & ~zMax) | z) }
                }
                let address = base + y * stride + x * bytes, old = pixel(address, bytes)
                if tex & 0x200 != 0 {
                    var destination = old
                    if bytes == 2 {
                        let greenBits = depth == 4 ? 6 : 5, greenMask: UInt32 = depth == 4 ? 63 : 31
                        destination = 0xFF00_0000 | ((old >> (greenBits + 5) & 31) * 255 / 31) << 16
                            | ((old >> 5 & greenMask) * 255 / greenMask) << 8 | (old & 31) * 255 / 31
                    }
                    var blended: UInt32 = 0
                    for shift in [0, 8, 16, 24] {
                        let s = (color >> shift & 255) * blendFactor(misc >> 16 & 15, color, destination, shift)
                        let d = (destination >> shift & 255) * blendFactor(misc >> 20 & 15, color, destination, shift)
                        blended |= min(255, (s + d + 127) / 255) << shift
                    }
                    color = blended
                }
                if depth == 3 { color = (color >> 9 & 0x7C00) | (color >> 6 & 0x3E0) | (color >> 3 & 31) }
                if depth == 4 { color = (color >> 8 & 0xF800) | (color >> 5 & 0x7E0) | (color >> 3 & 31) }
                pixel(address, bytes, (old & ~mask) | (color & mask))
            } }
        }
        if !triangles.isEmpty { drawCount &+= 1 }
    }

    private var pll = [UInt32](repeating: 0, count: 16)

    // Primary pixel-clock programming subset; encodings from X.Org r128_reg.h.
    // There is no oscillator, lock delay or raster clock in this register model.
    private func pllIndex() throws -> Int {
        let index = Int(reg(0x08) & 0x3F)
        guard (2...9).contains(index) || index == 15 else { throw unsupported(0x0C) }
        return index
    }

    private func writePLL(_ offset: Int, width: Int, value: UInt32) throws {
        let index = try pllIndex()
        guard reg(0x08) & 0x80 != 0 else { return }
        let word = merge(pll[index], offset: offset & 3, width: width, value: value)
        let mask: UInt32
        switch index {
        case 2: mask = 0x0003_0003 // Reset, sleep, atomic and VGA atomic enable.
        case 3: mask = 0x0000_83FF // Reference divider and atomic-update request.
        case 4...7: mask = 0x0007_07FF // Feedback and post divider.
        case 8: mask = 0x0000_0303 // VCLK source and ECP divider.
        case 15: mask = 0x0003_0000 // MCLK FORCE_GCP and FORCE_PIPE3D_CP; no clock timing.
        default: mask = 0 // Only disabled HTOTAL adjustment is implemented.
        }
        guard word & ~mask == 0 else { throw unsupported(0x0C) }
        if (4...7).contains(index), word >> 16 & 7 == 5 { throw unsupported(0x0C) }
        if index == 8, word & 3 != 0, word & 3 != 3 { throw unsupported(0x0C) }
        // Updates complete synchronously, following the model's register writes.
        // A cleared request is not a claim of physical PLL lock or timed scanout.
        pll[index] = index == 3 ? word & ~0x8000 : word
    }

    private func registerWord(_ offset: Int) throws -> UInt32 {
        if Self.renderRegisters.contains(offset) || offset == 0x0700 || offset == 0x0704
            || offset == 0x0710 || offset == 0x0714 { return reg(offset) }
        if offset == 0x07B8 { return 192 | (pm4Packet.isEmpty ? 0 : 1 << 16) }
        if Self.engineRegisters.contains(offset) { return engineValue(offset) }
        if offset == 0x1740 { return 64 } // All accepted commands complete synchronously.
        if (0xF00..<0x1000).contains(offset) { return configWord(UInt32(offset - 0xF00)) }
        switch offset {
        case 0x184, 0x1748: return 0 // No dirty pixel cache: accepted drawing writes VRAM synchronously.
        case 0x260, 0x264, 0x268:
            return reg(offset) | (cursorLocked ? 0x8000_0000 : 0)
        case 0x26C, 0x270: return reg(offset)
        case 0x224, 0x228:
            return reg(offset) | (offsetLocked ? 0x8000_0000 : 0)
                | (offsetPending ? 0x4000_0000 : 0)
        case 0x08, 0x30, 0x34, 0xF0, 0x128, 0x130: return reg(offset)
        case 0x0C: return pll[try pllIndex()]
        case 0x00, 0x10, 0x14, 0x18, 0x1C, 0x50, 0x54, 0x58, 0xE0, 0xF8,
             0x200, 0x204, 0x208, 0x20C, 0x22C:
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
        if base == 0x16A0 {
            guard width == 4 else { throw unsupported(offset) }
            return 0 // GUI_DEBUG0: only the default controls are supported.
        }
        if base == 0x1720 {
            guard width == 4 else { throw unsupported(offset) }
            return 0 // WAIT_UNTIL: no event triggers are enabled in this subset.
        }
        if base == 4 {
            guard !indirect else { throw unsupported(offset) }
            if registers[0] & 0x8000_0000 != 0 {
                let address = (registers[0] & 0x07FF_FFFC) + UInt32(offset & 3)
                try validate(address, width: width, limit: UInt32(Self.vramSize), write: false)
                var value: UInt32 = 0
                for lane in 0..<width {
                    value = value << 8 | UInt32(vram[try pixelAddress(address + UInt32(lane))])
                }
                return value
            }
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
        // Bounded reset policy: retain programmed state, but reject engine writes
        // and FIFO submissions until software explicitly releases GUI reset.
        if reg(0xF0) & 1 != 0,
           Self.engineRegisters.contains(base) || Self.renderRegisters.contains(base)
            || base == 0x1000 || base == 0x1004 || base == 0x0700 || base == 0x0704
            || base == 0x0710 || base == 0x0714 {
            throw unsupported(base)
        }
        if base == 0x0C {
            try writePLL(offset, width: width, value: value)
            return
        }
        if Self.engineRegisters.contains(base) {
            guard width == 4 else { throw unsupported(offset) }
            try engineWrite(base, value.byteSwapped)
            return
        }
        if base == 0x1000 || base == 0x1004 {
            guard width == 4 else { throw unsupported(offset) }
            try receivePM4(value.byteSwapped)
            return
        }
        if base == 0x0700 || base == 0x0710 {
            // Only the zero-offset, zero-read-pointer reset subset is modeled.
            // PIO submissions never advance a bus-master display-list pointer.
            guard width == 4, value == 0 else { throw unsupported(offset) }
            put(base, 0)
            return
        }
        if base == 0x0714 {
            // PM4_BUFFER_DL_WPTR: accept only an empty-list DL_DONE request.
            // No DMA pointer advance or partial-packet completion is fabricated.
            let word = value.byteSwapped
            guard width == 4, word & 0x7FFF_FFFF == 0,
                  word == 0 || pm4Packet.isEmpty else { throw unsupported(offset) }
            put(base, word)
            return
        }
        if base == 0x0704 {
            let word = value.byteSwapped, mode = word & ~0x0800_0000
            guard width == 4, mode == 0 || mode == 0x1000_0000 else { throw unsupported(offset) }
            // NOUPDATE controls read-pointer writeback, not PIO completion.
            // Retain partial packets when only that bit changes.
            if reg(base) & ~0x0800_0000 != mode || reg(base) == word {
                pm4Packet.removeAll(keepingCapacity: true); pm4Length = 0
            }
            put(base, word)
            return
        }
        if Self.renderRegisters.contains(base) {
            guard width == 4 else { throw unsupported(offset) }
            put(base, value.byteSwapped)
            return
        }
        if base == 0x1740 || base == 0x07B8 { throw unsupported(base) }
        if base == 4 {
            guard !indirect else { throw unsupported(offset) }
            if registers[0] & 0x8000_0000 != 0 {
                let address = (registers[0] & 0x07FF_FFFC) + UInt32(offset & 3)
                try validate(address, width: width, limit: UInt32(Self.vramSize), write: true)
                // Linear aperture 0 interpretation; reject out-of-allocation addresses, never wrap.
                let addresses = try (0..<width).map { try pixelAddress(address + UInt32($0)) }
                for (lane, destination) in addresses.enumerated() {
                    vram[destination] = UInt8(truncatingIfNeeded: value >> ((width - 1 - lane) * 8))
                }
                drawCount &+= 1
                return
            }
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
        if base == 0x16A0 {
            // GUI_DEBUG0, ATI RRG-G04500-C pp. 3-245–3-246: 32-bit RW,
            // all controls default to zero. Only the default mode is supported;
            // nonzero debug/workaround controls must not be silently ignored.
            guard width == 4, value == 0, pm4Packet.isEmpty, reg(0xF0) & 1 == 0 else {
                throw EmulationError.configuration(String(format:
                    "Rage 128 Pro: unsupported GUI_DEBUG0 write offset=0x%04X width=%d busValue=0x%08X decodedWord=0x%08X indirect=%d",
                    offset, width, value, value.byteSwapped, indirect ? 1 : 0))
            }
            return
        }
        if base == 0x1720 {
            // ATI RRG-G04500-C pp. 3-238–3-240: zero enables no wait triggers.
            // Do not consume pending PIO data or fabricate raster/DMA events.
            guard width == 4, value == 0, reg(0xF0) & 1 == 0 else {
                throw EmulationError.configuration(String(format:
                    "Rage 128 Pro: unsupported WAIT_UNTIL write offset=0x%04X width=%d busValue=0x%08X decodedWord=0x%08X indirect=%d",
                    offset, width, value, value.byteSwapped, indirect ? 1 : 0))
            }
            return
        }
        let word = merge(try registerWord(base), offset: offset & 3, width: width, value: value)
        switch base {
        case 0x30:
            // ATI RAGE 128 PRO register manual, section 3.18 (3-106–3-108).
            // Retain transaction policy (bits 0, 6, 8–11, 13–21, 23–31).
            // Bus timing is not simulated; DMA submissions remain unsupported.
            // Reject reset/flush, queue controls, ROM controls and suspend.
            guard word & ~0xFFBF_EF41 == 0 else {
                throw EmulationError.configuration(String(format:
                    "Rage 128 Pro: unsupported BUS_CNTL write offset=0x%04X width=%d busValue=0x%08X mergedWord=0x%08X previousWord=0x%08X indirect=%d",
                    offset, width, value, word, reg(base), indirect ? 1 : 0))
            }
            put(base, word)
        case 0x34:
            // ATI RRG-G04500-C, pp. 3-191–3-192: PMI disable controls
            // and the Triton locked-cycle workaround. Readback only in this
            // PCI model without PMI states, bus timing, interrupts or DMA.
            guard word & ~0x1F == 0 else {
                throw EmulationError.configuration(String(format:
                    "Rage 128 Pro: unsupported BUS_CNTL1 write offset=0x%04X width=%d busValue=0x%08X mergedWord=0x%08X previousWord=0x%08X indirect=%d",
                    offset, width, value, word, reg(base), indirect ? 1 : 0))
            }
            put(base, word)
        case 0xF0:
            guard word & ~1 == 0 else { throw unsupported(base) }
            if word & 1 != 0 {
                // Model policy: cancel pending work without erasing completed pixels
                // or programmed engine, display and PM4 mode registers.
                pm4Packet.removeAll(keepingCapacity: true); pm4Length = 0
            }
            put(base, word)
        case 0x128:
            // ATI RRG-G04500-C, pp. 3-134–3-136: bit 3 enables the
            // pixel-cache fill/stall/flush fix. Drawing is synchronous here;
            // retain that control without inventing cache stalls or completion.
            // Compatibility approximation: latch the observed Tiger bits 16, 19,
            // 21 and 22. The manual names these RW fields but gives no semantics;
            // their hardware effects are NOT implemented. Other bits still reject.
            guard word & ~0x0069_0008 == 0 else {
                throw EmulationError.configuration(String(format:
                    "Rage 128 Pro: unsupported HW_DEBUG write offset=0x%04X width=%d busValue=0x%08X mergedWord=0x%08X previousWord=0x%08X unsupportedBits=0x%08X indirect=%d",
                    offset, width, value, word, reg(base), word & ~0x0069_0008, indirect ? 1 : 0))
            }
            put(base, word)
        case 0x130:
            // ATI RRG-G04500-C, pp. 3-149–3-151: merged-register timing
            // and arbitration policy. Synchronous accesses have no contention;
            // retain configuration without simulating clocks or draining PIO.
            // Cache controls, test reset and reserved encodings remain unsupported.
            guard word & ~0x737F == 0, word & 0x300 != 0x300 else {
                throw EmulationError.configuration(String(format:
                    "Rage 128 Pro: unsupported HOST_PATH_CNTL write offset=0x%04X width=%d busValue=0x%08X mergedWord=0x%08X previousWord=0x%08X indirect=%d",
                    offset, width, value, word, reg(base), indirect ? 1 : 0))
            }
            put(base, word)
        case 0x184, 0x1748:
            // Flush requests complete immediately; do not drain an unfinished PM4 packet.
            // Other controls, including writes setting BUSY, are outside this subset.
            guard word & ~0xFF == 0 else { throw unsupported(base) }
        case 0x260, 0x264, 0x268: writeCursor(base, word)
        case 0x26C, 0x270: put(base, word & 0x00FF_FFFF)
        case 0x00: registers[0] = word & 0x87FF_FFFC
        case 0x08:
            guard word & ~0x3BF == 0 else { throw unsupported(base) }
            put(base, word)
        case 0xB0: paletteWrite = Int(word & 255); paletteRead = Int(word >> 16 & 255)
        case 0xE0:
            // Register byte swapping and VGA decode are not implemented yet.
            guard word & ~0xF == 0, word & 3 != 3, word >> 2 & 3 != 3 else { throw unsupported(base) }
            registers[base / 4] = word
        case 0xF8: registers[base / 4] = word & 0x03E0_0000
        case 0x224, 0x228:
            put(base, word & (base == 0x224 ? 0x01FF_FFF8 : 0x3FFF_FFFF))
            offsetLocked = word & 0x8000_0000 != 0
            if base == 0x224 { offsetPending = true }
            if !offsetLocked {
                // Synchronous model policy: no horizontal/vertical blank clock.
                activeOffset = reg(0x224)
                offsetPending = false
            }
        case 0x22C: registers[base / 4] = word & 0x3FF
        default: registers[base / 4] = word
        }
    }

    /// Host direct-boot setup, not a board ROM or PLL timing implementation.
    public func setFirmwareMode(width: Int, height: Int, depth: Int) throws {
        guard width > 0, width <= 2048, width % 8 == 0, height > 0, height <= 2048,
              [8, 15, 16, 24, 32].contains(depth) else {
            throw EmulationError.configuration("Rage 128 Pro: unsupported firmware display mode")
        }
        let code: UInt32 = depth == 8 ? 2 : depth == 15 ? 3 : depth == 16 ? 4 : depth == 24 ? 5 : 6
        let bytes = depth == 15 ? 2 : depth / 8
        guard width * height * bytes <= Self.vramSize else {
            throw EmulationError.configuration("Rage 128 Pro: firmware display exceeds VRAM")
        }
        put(0x50, 0x0300_0000 | code << 8)
        put(0x54, 0); put(0x58, 0x100)
        put(0x200, UInt32(width / 8 - 1) << 16)
        put(0x208, UInt32(height - 1) << 16)
        put(0x224, 0); put(0x228, 0); put(0x22C, UInt32(width / 8))
        offsetLocked = false; offsetPending = false; activeOffset = 0
        // The second aperture accepts CPU big-endian pixel words.
        put(0xE0, (reg(0xE0) & 3) | (bytes == 4 ? 2 : bytes == 2 ? 1 : 0) << 2)
        for index in 0..<256 {
            for component in 0..<3 { palette[index * 3 + component] = UInt8(index) }
        }
        drawCount &+= 1
    }

    public func setFirmwarePalette(start: Int, colors: [UInt8]) throws {
        guard (0...256).contains(start), colors.count % 3 == 0, colors.count / 3 <= 256 - start else {
            throw EmulationError.configuration("Rage 128 Pro: invalid firmware palette")
        }
        palette.replaceSubrange(start * 3..<start * 3 + colors.count, with: colors)
        drawCount &+= 1
    }

    /// Linear, noninterlaced scanout with a monochrome cursor. No tiling,
    /// raster timing, gamma correction, or VGA emulation is represented.
    public func displayState() -> DisplayState? {
        let control = registers[0x50 / 4]
        guard control & 0x0700_0000 == 0x0300_0000, control & 0x000E_0003 == 0,
              registers[0x54 / 4] & 0x400 == 0, registers[0x228 / 4] == 0 else { return nil }
        let depth = Int(control >> 8 & 7)
        guard (2...6).contains(depth) else { return nil }
        let bytes = [0, 0, 1, 2, 2, 3, 4][depth]
        var state = DisplayState()
        state.width = (Int(registers[0x200 / 4] >> 16 & 0xFF) + 1) * 8
        state.height = Int(registers[0x208 / 4] >> 16 & 0x7FF) + 1
        state.depth = depth
        state.start = Int(activeOffset)
        state.pitch = Int(registers[0x22C / 4] & 0x3FF) * 8 * bytes
        guard state.pitch >= state.width * bytes,
              state.start + (state.height - 1) * state.pitch + state.width * bytes <= Self.vramSize else { return nil }
        state.palette = palette // Stored as eight-bit values even during six-bit DAC access.
        state.cursorPlanar = true
        state.cursorVisible = control & 0x10000 != 0
        state.cursorBase = Int(activeCursor[0])
        state.cursorLeft = Int(activeCursor[1] >> 16)
        state.cursorTop = Int(activeCursor[1] & 0x7FF)
        state.cursorSkipX = Int(activeCursor[2] >> 16)
        state.cursorSkipY = Int(activeCursor[2] & 63)
        state.cursorColor0 = reg(0x26C) << 8
        state.cursorColor1 = reg(0x270) << 8
        // CUR_OFFSET already includes the guest's adjustment for clipped top rows.
        if state.cursorVisible,
           state.cursorBase + (64 - state.cursorSkipY) * 16 > Self.vramSize { return nil }
        return state
    }
}
