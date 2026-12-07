/// mach64 drawing engine: the rectangle operations of the register block at 0x100–0x3FF.
///
/// Register layout, bit fields, mixes and sources follow Finn Thøgersen's VGADOC (ATI.TXT,
/// mach64 memory-mapped registers M+100h–M+338h). Implemented: rectangles started by
/// DST_HEIGHT_WIDTH or DST_WIDTH in 8, 15/16 and 32 bits per pixel; foreground/background
/// colours, host data and video memory (plain or tiled, with rotation) as colour sources;
/// the 8×8 monochrome pattern as selector between foreground and background; the sixteen
/// logical mixes; write mask and scissors. Everything else the engine can do (lines, polygons,
/// monochrome host or blit data, colour patterns, colour compare, the averaging mix, 1/4/24-bit
/// destinations) draws nothing and is counted in `unsupportedDraws`.
///
/// Not in VGADOC, and inferred from what Mac OS 8.5's ATI driver does:
/// - HOST_CNTL bit 1 (set for all its host data) means something different at each pixel size.
///   8 bits: four pixels, the first in the most significant byte. 16 bits: two pixels, the
///   first in the low half, each with its two bytes exchanged (grey 0x6F7B arrives as 0x7B6F).
///   32 bits: one pixel exactly as written. Each was settled against the screen: only these
///   put back what was under a closed menu unchanged.
/// - SRC_CNTL bit 6 (set for its solid fills only) has no effect on the result.
/// - The monochrome pattern is anchored at the destination origin, row 0 in the low byte of
///   PAT_REG0: the driver always sends QuickDraw's 50 % grey unrotated, low byte first.
/// - Host pixels form one continuous stream; the driver's widths are multiples of four
///   pixels, so padding at line ends is not exercised.
/// - A blit source moves in the destination's direction (the driver only draws left to
///   right, top to bottom).
/// Engine side effects happen on aligned 32-bit register writes; narrower writes only store.
extension ATIRage {
    struct Rectangle {
        var x = 0, y = 0, width = 0, height = 0, xStep = 1, yStep = 1
        var bytes = 1
        var destination = 0, destinationPitch = 0
        var left = 0, right = 0, top = 0, bottom = 0
        var writeMask: UInt32 = 0
        /// 8×8 pattern choosing foreground (1) or background (0); nil = always foreground.
        var monoPattern: UInt64? = nil
        var firstPixelAtLSB = false
        var foregroundSource: UInt32 = 0, backgroundSource: UInt32 = 0
        var foregroundMix: UInt32 = 0, backgroundMix: UInt32 = 0
        var foregroundColor: UInt32 = 0, backgroundColor: UInt32 = 0
        var usesHost = false, hostBigEndian = false
        var source = 0, sourcePitch = 0, sourceX = 0, sourceY = 0
        var tiled = false, rotated = false
        var width1 = 0, height1 = 0, startX = 0, startY = 0, width2 = 0, height2 = 0
        /// Pixels placed so far (host transfers arrive a word at a time).
        var placed = 0
    }

    private func register(_ offset: Int) -> UInt32 { registers[offset >> 2] }
    private func unsupported(_ what: String) { unsupportedDraws[what, default: 0] += 1 }

    /// Engine side effects of a completed 32-bit write to the register at `offset`.
    func engineWrite(_ offset: Int) {
        let v = register(offset)
        func set(_ o: Int, _ value: UInt32) { registers[o >> 2] = value }
        if (0x200...0x23C).contains(offset) { hostData(v); return }
        if hostTransfer != nil {
            // The real engine finishes such an operation with garbage; here the rest is left undrawn.
            hostTransfer = nil
            unsupported("host data transfer cut short")
        }
        switch offset {
        case 0x10C: set(0x108, v & 0x7FFF); set(0x104, (v >> 16) & 0x1FFF)
        case 0x110: if v & 0x8000_0000 == 0 { drawRectangle() }
        case 0x118: set(0x114, v & 0x7FFF); set(0x110, (v >> 16) & 0x1FFF); drawRectangle()
        case 0x11C: set(0x104, v & 0x1FFF); set(0x110, (v >> 16) & 0x1FFF)
        case 0x120: if v & 0x8000_0000 == 0 { unsupported("line") }
        case 0x18C: set(0x188, v & 0x7FFF); set(0x184, (v >> 16) & 0x1FFF)
        case 0x198: set(0x194, v & 0x7FFF); set(0x190, (v >> 16) & 0x1FFF)
        case 0x1A4: set(0x1A0, v & 0x7FFF); set(0x19C, (v >> 16) & 0x1FFF)
        case 0x1B0: set(0x1AC, v & 0x7FFF); set(0x1A8, (v >> 16) & 0x1FFF)
        case 0x2A8: set(0x2A0, v & 0x1FFF); set(0x2A4, (v >> 16) & 0x1FFF)
        case 0x2B4: set(0x2AC, v & 0x7FFF); set(0x2B0, (v >> 16) & 0x7FFF)
        case 0x330: // GUI_TRAJ_CNTL: DST_CNTL, SRC_CNTL, PAT_CNTL and HOST_CNTL in one write
            set(0x130, (register(0x130) & ~0xFFF) | v & 0xFFF)
            set(0x1B4, (register(0x1B4) & ~0x1F) | (v >> 16) & 0x1F)
            set(0x288, (register(0x288) & ~7) | (v >> 24) & 7)
            set(0x240, (register(0x240) & ~1) | (v >> 28) & 1)
        default: break
        }
    }

    private func drawRectangle() {
        let widths = register(0x2D0), sources = register(0x2D8), mixes = register(0x2D4)
        let direction = register(0x130), sourceControl = register(0x1B4)
        guard let bytes = [2: 1, 3: 2, 4: 2, 6: 4][widths & 7] else { unsupported("destination pixel width code \(widths & 7)"); return }
        guard register(0x308) & 7 == 0 else { unsupported("colour compare"); return }
        guard direction & 0xC0 == 0 else { unsupported("polygon fill or 24-bit rotation"); return }
        var op = Rectangle()
        op.bytes = bytes
        op.x = Int(register(0x104) & 0x1FFF); op.y = Int(register(0x108) & 0x7FFF)
        op.width = Int(register(0x110) & 0x1FFF); op.height = Int(register(0x114) & 0x7FFF)
        op.xStep = direction & 1 != 0 ? 1 : -1; op.yStep = direction & 2 != 0 ? 1 : -1
        op.destination = Int(register(0x100) & 0xF_FFFF) * 8; op.destinationPitch = Int(register(0x100) >> 22) * 8
        op.left = Int(register(0x2A0) & 0x1FFF); op.right = Int(register(0x2A4) & 0x1FFF)
        op.top = Int(register(0x2AC) & 0x7FFF); op.bottom = Int(register(0x2B0) & 0x7FFF)
        op.writeMask = register(0x2C8)
        op.firstPixelAtLSB = widths & 0x0100_0000 != 0
        op.backgroundSource = sources & 7; op.foregroundSource = (sources >> 8) & 7
        op.backgroundMix = mixes & 0x1F; op.foregroundMix = (mixes >> 16) & 0x1F
        op.backgroundColor = register(0x2C0); op.foregroundColor = register(0x2C4)
        var used = [(op.foregroundSource, op.foregroundMix)]
        switch (sources >> 16) & 3 {
        case 0: break
        case 1:
            guard register(0x288) & 1 != 0 else { unsupported("pattern as monochrome source without PAT_MONO_EN"); return }
            op.monoPattern = UInt64(register(0x284)) << 32 | UInt64(register(0x280))
            used.append((op.backgroundSource, op.backgroundMix))
        case 2: unsupported("monochrome host data"); return
        default: unsupported("monochrome blit source"); return
        }
        for (source, mix) in used {
            guard mix <= 0xF else { unsupported("mix \(mix)"); return }
            switch source {
            case 0, 1: break
            case 2:
                guard (widths >> 16) & 7 == widths & 7 else { unsupported("host data of another pixel width"); return }
                op.hostBigEndian = register(0x240) & 2 != 0
                op.usesHost = true
            case 3:
                guard (widths >> 8) & 7 == widths & 7 else { unsupported("blit source of another pixel width"); return }
                guard sourceControl & 4 == 0 else { unsupported("linear blit source"); return }
                op.source = Int(register(0x180) & 0xF_FFFF) * 8; op.sourcePitch = Int(register(0x180) >> 22) * 8
                op.sourceX = Int(register(0x184) & 0x1FFF); op.sourceY = Int(register(0x188) & 0x7FFF)
                op.tiled = sourceControl & 1 != 0; op.rotated = sourceControl & 3 == 3
                op.width1 = Int(register(0x190) & 0x1FFF); op.height1 = Int(register(0x194) & 0x7FFF)
                op.startX = Int(register(0x19C) & 0x1FFF); op.startY = Int(register(0x1A0) & 0x7FFF)
                op.width2 = Int(register(0x1A8) & 0x1FFF); op.height2 = Int(register(0x1AC) & 0x7FFF)
                guard !op.tiled || (op.width1 > 0 && op.height1 > 0) else { unsupported("empty source pattern"); return }
                guard !op.rotated || (op.width2 > 0 && op.height2 > 0) else { unsupported("empty source pattern"); return }
            default: unsupported("colour source \(source)"); return
            }
        }
        rectangleCount += 1
        guard op.width > 0, op.height > 0 else { return }
        if op.usesHost { hostTransfer = op; return }
        for row in 0..<op.height {
            for column in 0..<op.width { plot(op, column: column, row: row, host: 0) }
        }
        finish(op)
    }

    /// HOST_DATA: the next 32 bits of pixels for the rectangle in progress. Excess data is discarded
    /// (the Mac OS driver pads a transfer to a multiple of sixteen words).
    private func hostData(_ value: UInt32) {
        guard var op = hostTransfer else { return }
        var word = value
        let total = op.width * op.height, bits = UInt32(op.bytes * 8)
        for _ in 0..<(4 / op.bytes) where op.placed < total {
            let pixel: UInt32
            if op.bytes == 4 { pixel = word }
            else if op.hostBigEndian && op.bytes == 1 { pixel = word >> 24; word <<= 8 }
            else if op.hostBigEndian { pixel = (word >> 8) & 0xFF | (word & 0xFF) << 8; word >>= 16 }
            else { pixel = word & ((1 << bits) - 1); word >>= bits }
            plot(op, column: op.placed % op.width, row: op.placed / op.width, host: pixel)
            op.placed += 1
        }
        if op.placed == total { hostTransfer = nil; finish(op) } else { hostTransfer = op }
    }

    /// VGADOC, Dst_Cntl bits 3 and 4: with tiling enabled the destination moves on past the rectangle.
    private func finish(_ op: Rectangle) {
        let direction = register(0x130)
        if direction & 0x08 != 0 { registers[0x104 >> 2] = UInt32(op.x + op.width) & 0x1FFF }
        if direction & 0x10 != 0 { registers[0x108 >> 2] = UInt32(op.y + op.height) & 0x7FFF }
    }

    /// Position along one axis of a blit source, `n` pixels into the rectangle.
    @inline(__always)
    private func sourcePosition(_ n: Int, origin: Int, step: Int, first: Int, start: Int, period: Int, _ op: Rectangle) -> Int {
        if !op.tiled { return origin + n * step }
        if !op.rotated || n < first { return origin + (n % first) * step }
        return start + ((n - first) % period) * step
    }

    @inline(__always)
    private func pixel(_ address: Int, _ bytes: Int) -> UInt32 {
        guard address >= 0, address + bytes <= Self.vramSize else { return 0 }
        var value: UInt32 = 0
        for k in 0..<bytes { value |= UInt32(vram[address + k]) << UInt32(k * 8) }
        return value
    }

    private func plot(_ op: Rectangle, column: Int, row: Int, host: UInt32) {
        let x = op.x + column * op.xStep, y = op.y + row * op.yStep
        guard x >= op.left, x <= op.right, y >= op.top, y <= op.bottom else { return }
        let address = op.destination + (y * op.destinationPitch + x) * op.bytes
        guard address >= 0, address + op.bytes <= Self.vramSize else { return }
        var foreground = true
        if let pattern = op.monoPattern {
            let bits = UInt8(truncatingIfNeeded: pattern >> UInt64((y & 7) * 8))
            foreground = (bits >> UInt8(op.firstPixelAtLSB ? x & 7 : 7 - (x & 7))) & 1 != 0
        }
        let source: UInt32
        switch foreground ? op.foregroundSource : op.backgroundSource {
        case 0: source = op.backgroundColor
        case 1: source = op.foregroundColor
        case 2: source = host
        default:
            let sx = sourcePosition(column, origin: op.sourceX, step: op.xStep, first: op.width1, start: op.startX, period: op.width2, op)
            let sy = sourcePosition(row, origin: op.sourceY, step: op.yStep, first: op.height1, start: op.startY, period: op.height2, op)
            source = pixel(op.source + (sy * op.sourcePitch + sx) * op.bytes, op.bytes)
        }
        let old = pixel(address, op.bytes)
        let mixed = Self.mix(foreground ? op.foregroundMix : op.backgroundMix, destination: old, source: source)
        let value = (old & ~op.writeMask) | (mixed & op.writeMask)
        for k in 0..<op.bytes { vram[address + k] = UInt8(truncatingIfNeeded: value >> UInt32(k * 8)) }
    }

    /// VGADOC, Dp_Mix codes 00h–0Fh.
    static func mix(_ code: UInt32, destination d: UInt32, source s: UInt32) -> UInt32 {
        switch code {
        case 0x0: return ~d
        case 0x1: return 0
        case 0x2: return ~0
        case 0x3: return d
        case 0x4: return ~s
        case 0x5: return d ^ s
        case 0x6: return ~d ^ s
        case 0x7: return s
        case 0x8: return ~d | ~s
        case 0x9: return d | ~s
        case 0xA: return ~d | s
        case 0xB: return d | s
        case 0xC: return d & s
        case 0xD: return ~d & s
        case 0xE: return d & ~s
        default: return ~d & ~s
        }
    }
}
