import Darwin
import Foundation

/// mach64 drawing engine: the rectangle, line and colour-expansion operations of the register
/// block at 0x100–0x3FF.
///
/// Register layout, bit fields, mixes and sources follow Finn Thøgersen's VGADOC (ATI.TXT,
/// mach64 memory-mapped registers M+100h–M+338h). Implemented: rectangles started by
/// DST_HEIGHT_WIDTH, DST_WIDTH_HEIGHT or DST_WIDTH and Bresenham lines started by
/// DST_BRES_LNTH, in 8, 15/16 and 32 bits per pixel; foreground/background
/// colours, host data and video memory (plain or tiled, with rotation) as colour sources;
/// the 8×8 monochrome pattern, monochrome host data and a monochrome area of video memory as
/// selector between foreground and background; the sixteen logical mixes; write mask, scissors
/// and colour compare. Everything else the engine can do (polygons, colour patterns, the
/// averaging mix, 1/4/24-bit destinations, a blit or host source for a line) draws nothing and
/// is counted in `unsupportedDraws`.
///
/// Not in VGADOC, and inferred from what Mac OS 8.5's ATI driver does:
/// - HOST_CNTL bit 1 (set for all its host data): the bytes of HOST_DATA, in the order the
///   processor stored them, are a stream of big-endian pixels (clear: little-endian pixels).
///   The driver stores the same pixels through the big-endian aperture's register block
///   (0x81FFFE00, seen before a change of colour depth) and through the little-endian one
///   (0x817FFE00, seen after a change in Monitors & Sound) with identical engine settings, so
///   HOST_DATA keeps bus byte order in both apertures. When the big-endian aperture reversed
///   it like the other registers, a depth change left the menu bar yellow in millions of
///   colours and mirrored four pixels at a time in 256.
/// - SRC_CNTL bit 6 (set for its solid fills only) has no effect on the result.
/// - The monochrome pattern is anchored at the destination origin, row 0 in the low byte of
///   PAT_REG0: the driver always sends QuickDraw's 50 % grey unrotated, low byte first.
/// - Host pixels form one continuous stream; the driver's widths are multiples of four
///   pixels, so padding at line ends is not exercised.
/// - A blit source moves in the destination's direction (the driver only draws left to
///   right, top to bottom).
/// Model choices where no document was found: a line leaves DST_X/DST_Y at the pixel after its
/// end, so that chained segments continue from there; CLR_CMP_MSK selects the bits that take
/// part in the comparison; a monochrome blit source is addressed as a bitmap whose pitch is
/// SRC_OFF_PITCH in pixels, 8 to the byte, with DP_BYTE_PIX_ORDER choosing the first pixel's bit.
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
        /// Host data is one bit per pixel choosing foreground (1) or background (0).
        var monoHost = false, hostByteAlign = false
        /// The blit source is one bit per pixel choosing foreground (1) or background (0).
        var monoBlit = false
        var source = 0, sourcePitch = 0, sourceX = 0, sourceY = 0
        var tiled = false, rotated = false
        var width1 = 0, height1 = 0, startX = 0, startY = 0, width2 = 0, height2 = 0
        /// CLR_CMP_CNTL: 0 = always draw, 1 = never, 4 = skip pixels that differ from
        /// CLR_CMP_CLR, 5 = skip pixels equal to it; `compareSource` tests the source
        /// data instead of the destination.
        var compareFunction: UInt32 = 0, compareSource = false
        var compareColor: UInt32 = 0, compareMask: UInt32 = 0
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
        if let cut = hostTransfer {
            // The real engine finishes such an operation with garbage; here the rest is left undrawn.
            hostTransfer = nil
            unsupported("host data transfer cut short (\(cut.width)x\(cut.height) \(cut.bytes)B mono \(cut.monoHost) placed \(cut.placed) at \(String(offset, radix: 16)))")
        }

        switch offset {
        case 0x10C: set(0x108, v & 0x7FFF); set(0x104, (v >> 16) & 0x1FFF)
        case 0x110: if v & 0x8000_0000 == 0 { drawRectangle() }
        case 0x118: set(0x114, v & 0x7FFF); set(0x110, (v >> 16) & 0x1FFF); drawRectangle()
        case 0x11C: set(0x104, v & 0x1FFF); set(0x110, (v >> 16) & 0x1FFF)
        case 0x120: if v & 0x8000_0000 == 0 { drawLine() }
        case 0x18C: set(0x188, v & 0x7FFF); set(0x184, (v >> 16) & 0x1FFF)
        case 0x198: set(0x194, v & 0x7FFF); set(0x190, (v >> 16) & 0x1FFF)
        case 0x1A4: set(0x1A0, v & 0x7FFF); set(0x19C, (v >> 16) & 0x1FFF)
        case 0x1B0: set(0x1AC, v & 0x7FFF); set(0x1A8, (v >> 16) & 0x1FFF)
        case 0x2A8: set(0x2A0, v & 0x3FFF); set(0x2A4, (v >> 16) & 0x3FFF)
        case 0x2B4: set(0x2AC, v & 0x7FFF); set(0x2B0, (v >> 16) & 0x7FFF)
        // Mac OS 8.5 scroll copies use these reversed-halfword aliases, not 0x10C/0x118.
        case 0x2E8: set(0x104, v & 0x1FFF); set(0x108, (v >> 16) & 0x7FFF) // DST_X_Y
        case 0x2EC: set(0x110, v & 0x1FFF); set(0x114, (v >> 16) & 0x7FFF); drawRectangle() // DST_WIDTH_HEIGHT
        case 0x2F8: setGUIEngine2(v)
        case 0x2FC: unsupported("DP_SET_GUI_ENGINE write")
        case 0x330: // GUI_TRAJ_CNTL: DST_CNTL, SRC_CNTL, PAT_CNTL and HOST_CNTL in one write
            set(0x130, (register(0x130) & ~0xFFF) | v & 0xFFF)
            set(0x1B4, (register(0x1B4) & ~0x1F) | (v >> 16) & 0x1F)
            set(0x288, (register(0x288) & ~7) | (v >> 24) & 7)
            set(0x240, (register(0x240) & ~1) | (v >> 28) & 1)
        default: break
        }
    }

    /// DP_SET_GUI_ENGINE2 (0x2F8, Rage Pro and later): mixes, sources, directions, pixel widths
    /// and destination pitch in one write, which the Mac OS Rage Pro driver sends before every
    /// operation. Fields and the registers it clears: ATI, 3D RAGE LT PRO Register Reference
    /// (1998), page 5-56. Bit positions are the fields in that order at their DP_MIX/DP_SRC
    /// sizes, which decodes the driver's solid fill 0xA5430877 as mixes 7/7, foreground colour,
    /// left to right, top to bottom, write mask all ones, 8 bits per pixel, pitch 640, source =
    /// destination. The driver's tiled desktop blit sets only SRC_PATT_ROT_EN, so that bit is
    /// taken to enable the source pattern too.
    private func setGUIEngine2(_ v: UInt32) {
        func set(_ o: Int, _ value: UInt32) { registers[o >> 2] = value }
        set(0x2D4, (v >> 4 & 0xF) << 16 | v & 0xF)
        set(0x2D8, (v >> 14 & 3) << 16 | (v >> 11 & 7) << 8 | v >> 8 & 7)
        set(0x130, register(0x130) & ~3 | v >> 16 & 3)
        set(0x288, register(0x288) & ~1 | v >> 18 & 1)
        set(0x1B4, register(0x1B4) & ~3 | (v >> 19 & 1) * 3)
        if v >> 22 & 1 != 0 { set(0x2C8, 0xFFFF_FFFF) }
        let width = v >> 23 & 7
        set(0x2D0, width | (v >> 26 & 1 != 0 ? width << 8 : 0)) // host width and pixel order cleared
        let pitches: [UInt32] = [0, 320, 352, 384, 640, 800, 896, 512, 1024, 1152, 1280, 400, 832, 1600, 448, 2048]
        let code = Int(v >> 27 & 0xF)
        let pitch = code == 0 ? register(0x2F0) & 0x3FF : pitches[code] / 8 // 0: USR_DST_PITCH
        set(0x100, register(0x100) & Self.offsetMask | pitch << 22)
        set(0x180, v >> 31 != 0 ? register(0x100) : 0)
        for cleared in [0x104, 0x108, 0x10C, 0x110, 0x114, 0x118, 0x184, 0x188, 0x18C, 0x308] { set(cleared, 0) }
    }

    /// The engine state a rectangle and a line have in common: destination, trajectory
    /// directions, scissors, write mask, colours, mixes, sources and the monochrome selector.
    /// Returns nil for an operation that is not implemented, after counting it.
    private func operation() -> Rectangle? {
        let widths = register(0x2D0), sources = register(0x2D8), mixes = register(0x2D4)
        let direction = register(0x130), compare = register(0x308)
        guard let bytes = [2: 1, 3: 2, 4: 2, 6: 4][widths & 7] else { unsupported("destination pixel width code \(widths & 7)"); return nil }
        guard [0, 1, 4, 5].contains(compare & 7) else { unsupported("colour compare function \(compare & 7)"); return nil }
        guard direction & 0xC0 == 0 else { unsupported("polygon fill or 24-bit rotation"); return nil }
        var op = Rectangle()
        op.bytes = bytes
        op.x = Int(register(0x104) & 0x1FFF); op.y = Int(register(0x108) & 0x7FFF)
        op.width = Int(register(0x110) & 0x1FFF); op.height = Int(register(0x114) & 0x7FFF)
        op.xStep = direction & 1 != 0 ? 1 : -1; op.yStep = direction & 2 != 0 ? 1 : -1
        op.destination = Int(register(0x100) & engineOffsetMask) * 8; op.destinationPitch = Int(register(0x100) >> 22) * 8
        // RAGE LT PRO Register Reference: signed 14-bit horizontal and 15-bit vertical scissors.
        op.left = Int(Int32(bitPattern: register(0x2A0) << 18) >> 18)
        op.right = Int(Int32(bitPattern: register(0x2A4) << 18) >> 18)
        op.top = Int(Int32(bitPattern: register(0x2AC) << 17) >> 17)
        op.bottom = Int(Int32(bitPattern: register(0x2B0) << 17) >> 17)
        op.writeMask = register(0x2C8)
        op.firstPixelAtLSB = widths & 0x0100_0000 != 0
        op.backgroundSource = sources & 7; op.foregroundSource = (sources >> 8) & 7
        op.backgroundMix = mixes & 0x1F; op.foregroundMix = (mixes >> 16) & 0x1F
        op.backgroundColor = register(0x2C0); op.foregroundColor = register(0x2C4)
        op.compareFunction = compare & 7
        op.compareSource = compare & 0x0100_0000 != 0
        op.compareColor = register(0x300); op.compareMask = register(0x304)
        var used = [(op.foregroundSource, op.foregroundMix)]
        switch (sources >> 16) & 3 {
        case 0: break
        case 1:
            guard register(0x288) & 1 != 0 else { unsupported("pattern as monochrome source without PAT_MONO_EN"); return nil }
            op.monoPattern = UInt64(register(0x284)) << 32 | UInt64(register(0x280))
            used.append((op.backgroundSource, op.backgroundMix))
        case 2:
            guard (widths >> 16) & 7 == 0 else { unsupported("monochrome host data with a colour host width"); return nil }
            guard op.foregroundSource != 2, op.backgroundSource != 2 else { unsupported("host data as colour and monochrome source"); return nil }
            op.monoHost = true; op.usesHost = true
            op.hostByteAlign = register(0x240) & 1 != 0
            used.append((op.backgroundSource, op.backgroundMix))
        default:
            // A monochrome area of video memory expanded to the two colours: the source pixel
            // width must say "mono" (DP_PIX_WIDTH note), and the blit source cannot be a colour
            // source at the same time.
            guard (widths >> 8) & 7 == 0 else { unsupported("monochrome blit source with a colour source width"); return nil }
            guard op.foregroundSource != 3, op.backgroundSource != 3 else { unsupported("blit source as colour and monochrome source"); return nil }
            guard blitSource(&op) else { return nil }
            op.monoBlit = true
            used.append((op.backgroundSource, op.backgroundMix))
        }
        for (source, mix) in used {
            guard mix <= 0xF else { unsupported("mix \(mix)"); return nil }
            switch source {
            case 0, 1: break
            case 2:
                guard (widths >> 16) & 7 == widths & 7 else { unsupported("host data of another pixel width"); return nil }
                op.hostBigEndian = register(0x240) & 2 != 0
                op.usesHost = true
            case 3:
                guard (widths >> 8) & 7 == widths & 7 else { unsupported("blit source of another pixel width"); return nil }
                guard blitSource(&op) else { return nil }
            default: unsupported("colour source \(source)"); return nil
            }
        }
        return op
    }

    /// The blit source trajectory: SRC_OFF_PITCH, SRC_X/SRC_Y and, when SRC_CNTL enables
    /// patterns, the tile sizes it repeats over.
    private func blitSource(_ op: inout Rectangle) -> Bool {
        let sourceControl = register(0x1B4)
        guard sourceControl & 4 == 0 else { unsupported("linear blit source"); return false }
        op.source = Int(register(0x180) & engineOffsetMask) * 8; op.sourcePitch = Int(register(0x180) >> 22) * 8
        op.sourceX = Int(register(0x184) & 0x1FFF); op.sourceY = Int(register(0x188) & 0x7FFF)
        op.tiled = sourceControl & 1 != 0; op.rotated = sourceControl & 3 == 3
        op.width1 = Int(register(0x190) & 0x1FFF); op.height1 = Int(register(0x194) & 0x7FFF)
        op.startX = Int(register(0x19C) & 0x1FFF); op.startY = Int(register(0x1A0) & 0x7FFF)
        op.width2 = Int(register(0x1A8) & 0x1FFF); op.height2 = Int(register(0x1AC) & 0x7FFF)
        guard !op.tiled || (op.width1 > 0 && op.height1 > 0) else { unsupported("empty source pattern"); return false }
        guard !op.rotated || (op.width2 > 0 && op.height2 > 0) else { unsupported("empty source pattern"); return false }
        return true
    }

    private func drawRectangle() {
        guard let op = operation() else { return }
        rectangleCount += 1
        guard op.width > 0, op.height > 0 else { return }
        if op.usesHost { hostTransfer = op; return }
        if fastRectangle(op) { finish(op); return }
        if metalRectangles?.draw(op) == true { finish(op); return }
        for row in 0..<op.height {
            for column in 0..<op.width { plot(op, column: column, row: row, host: 0) }
        }
        finish(op)
    }

    /// Full-mask fills and copies; unusual clipping/bounds/overlap cases keep pixel ordering.
    /// BEIGEBOX_NO_FAST_RECT=1 turns it off, to compare it against the per-pixel path.
    static let fastRectanglesEnabled = ProcessInfo.processInfo.environment["BEIGEBOX_NO_FAST_RECT"] == nil

    private func fastRectangle(_ op: Rectangle) -> Bool {
        guard Self.fastRectanglesEnabled else { return false }
        let mask = UInt32.max >> (32 - op.bytes * 8)
        guard op.monoPattern == nil, !op.monoBlit, op.compareFunction == 0,
              op.foregroundMix == 7, op.writeMask & mask == mask,
              op.foregroundSource <= 1 || (op.foregroundSource == 3 && !op.tiled) else { return false }
        let firstColumn = max(0, op.xStep > 0 ? op.left - op.x : op.x - op.right)
        let lastColumn = min(op.width - 1, op.xStep > 0 ? op.right - op.x : op.x - op.left)
        let firstRow = max(0, op.yStep > 0 ? op.top - op.y : op.y - op.bottom)
        let lastRow = min(op.height - 1, op.yStep > 0 ? op.bottom - op.y : op.y - op.top)
        guard firstColumn <= lastColumn, firstRow <= lastRow else { return true }
        let leftColumn = op.xStep > 0 ? firstColumn : lastColumn
        let x = op.x + leftColumn * op.xStep
        let count = (lastColumn - firstColumn + 1) * op.bytes
        let copying = op.foregroundSource == 3
        // Validate every row before writing, so fallback never repeats a partially completed copy.
        for row in firstRow...lastRow {
            let y = op.y + row * op.yStep
            let destination = op.destination + (y * op.destinationPitch + x) * op.bytes
            guard destination >= 0, destination + count <= Self.vramSize else { return false }
            if copying {
                let source = op.source + ((op.sourceY + row * op.yStep) * op.sourcePitch
                    + op.sourceX + leftColumn * op.xStep) * op.bytes
                guard source >= 0, source + count <= Self.vramSize else { return false }
                // A copy in the unsafe direction intentionally propagates overwritten pixels.
                if destination < source + count && source < destination + count && destination != source {
                    guard op.xStep > 0 ? destination < source : destination > source else { return false }
                }
            }
        }
        let color = op.foregroundSource == 0 ? op.backgroundColor : op.foregroundColor
        let rows = lastRow - firstRow + 1
        if !copying, count * rows >= 65536, let metalRectangles {
            let y = op.y + firstRow * op.yStep
            let destination = op.destination + (y * op.destinationPitch + x) * op.bytes
            let source = copying ? op.source + ((op.sourceY + firstRow * op.yStep) * op.sourcePitch
                + op.sourceX + leftColumn * op.xStep) * op.bytes : nil
            if metalRectangles.draw(destination: destination, destinationStride: op.yStep * op.destinationPitch * op.bytes,
                                    source: source, sourceStride: op.yStep * op.sourcePitch * op.bytes,
                                    rowBytes: count, rows: rows, color: color, pixelBytes: op.bytes) { return true }
        }
        for row in firstRow...lastRow {
            let y = op.y + row * op.yStep
            let destination = op.destination + (y * op.destinationPitch + x) * op.bytes
            let pointer = vram + destination
            if copying {
                let source = op.source + ((op.sourceY + row * op.yStep) * op.sourcePitch
                    + op.sourceX + leftColumn * op.xStep) * op.bytes
                memmove(pointer, vram + source, count)
            } else if op.bytes == 1 {
                pointer.update(repeating: UInt8(truncatingIfNeeded: color), count: count)
            } else {
                for offset in stride(from: 0, to: count, by: op.bytes) {
                    if op.bytes == 2 {
                        UnsafeMutableRawPointer(pointer + offset).storeBytes(of: UInt16(truncatingIfNeeded: color).littleEndian, as: UInt16.self)
                    } else {
                        UnsafeMutableRawPointer(pointer + offset).storeBytes(of: color.littleEndian, as: UInt32.self)
                    }
                }
            }
        }
        return true
    }

    /// Bresenham line draw, started by DST_BRES_LNTH (0x120) unless its bit 31 is set. DST_X/
    /// DST_Y is the first pixel; DST_CNTL bit 2 picks Y as the major axis and bits 0 and 1 the
    /// two directions; the error term (DST_BRES_ERR, 18 bits signed, its sign when zero in
    /// DST_CNTL bit 11) gains DST_BRES_INC on a step along the major axis alone and DST_BRES_DEC
    /// when the minor axis steps with it; DST_LAST_PEL (bit 5) keeps the last pixel of the line.
    private func drawLine() {
        guard let op = operation() else { return }
        guard !op.usesHost else { unsupported("host data for a line"); return }
        guard !op.monoBlit, op.foregroundSource != 3, op.backgroundSource != 3 else { unsupported("blit source for a line"); return }
        let direction = register(0x130)
        let yMajor = direction & 0x04 != 0, lastPixel = direction & 0x20 != 0
        func signed(_ value: UInt32) -> Int { Int(Int32(bitPattern: value << 14) >> 14) } // 18-bit field
        var error = signed(register(0x124))
        let increment = signed(register(0x128)), decrement = signed(register(0x12C))
        var negative = error < 0 || (error == 0 && direction & 0x800 != 0)
        rectangleCount += 1
        let length = Int(register(0x120) & 0x7FFF)
        var x = op.x, y = op.y
        for pixel in 0..<length {
            if lastPixel || pixel < length - 1 { plot(op, x: x, y: y, column: 0, row: 0, host: 0) }
            if negative { error += increment } else {
                error += decrement
                if yMajor { x += op.xStep } else { y += op.yStep }
            }
            if yMajor { y += op.yStep } else { x += op.xStep }
            negative = error < 0
        }
        registers[0x104 >> 2] = UInt32(truncatingIfNeeded: x) & 0x1FFF
        registers[0x108 >> 2] = UInt32(truncatingIfNeeded: y) & 0x7FFF
    }

    /// HOST_DATA: the next 32 bits of pixels for the rectangle in progress. Excess data is discarded
    /// (the Mac OS driver pads a transfer to a multiple of sixteen words).
    private func hostData(_ value: UInt32) {
        guard var op = hostTransfer else { return }
        drawCount &+= 1
        var word = value // the first byte stored is the low byte
        let total = op.width * op.height, bits = UInt32(op.bytes * 8)
        if op.monoHost {
            // One bit per pixel, bytes in the order stored. HOST_BYTE_ALIGN skips the rest
            // of a byte at a row boundary; otherwise pixels remain packed across rows.
            scan: for byte in 0..<4 {
                let data = UInt8(truncatingIfNeeded: word >> UInt32(byte * 8))
                for bit in 0..<8 {
                    guard op.placed < total else { break scan }
                    let column = op.placed % op.width
                    let on = data >> UInt8(op.firstPixelAtLSB ? bit : 7 - bit) & 1 != 0
                    plot(op, column: column, row: op.placed / op.width, host: 0, select: on)
                    op.placed += 1
                    if column == op.width - 1 && op.hostByteAlign { break }
                }
            }
            if op.placed == total { hostTransfer = nil; finish(op) } else { hostTransfer = op }
            return
        }
        for _ in 0..<(4 / op.bytes) where op.placed < total {
            var pixel = word
            if op.bytes < 4 { pixel &= (1 << bits) - 1; word >>= bits }
            if op.hostBigEndian { pixel = pixel.byteSwapped >> (32 - bits) }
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

    /// One bit of a monochrome blit source, `column`/`row` pixels into the rectangle: the source
    /// is a bitmap of SRC_OFF_PITCH pixels per row, eight to the byte, DP_BYTE_PIX_ORDER
    /// choosing which end of a byte the first pixel sits at.
    private func sourceBit(_ op: Rectangle, column: Int, row: Int) -> Bool {
        let sx = sourcePosition(column, origin: op.sourceX, step: op.xStep, first: op.width1, start: op.startX, period: op.width2, op)
        let sy = sourcePosition(row, origin: op.sourceY, step: op.yStep, first: op.height1, start: op.startY, period: op.height2, op)
        let bit = sy * op.sourcePitch + sx
        let address = op.source + bit / 8
        guard bit >= 0, address >= 0, address < Self.vramSize else { return false }
        return vram[address] >> UInt8(op.firstPixelAtLSB ? bit & 7 : 7 - (bit & 7)) & 1 != 0
    }

    /// `select`: the monochrome host bit for this pixel (1 = foreground), when host data is the selector.
    private func plot(_ op: Rectangle, column: Int, row: Int, host: UInt32, select: Bool? = nil) {
        plot(op, x: op.x + column * op.xStep, y: op.y + row * op.yStep, column: column, row: row, host: host, select: select)
    }

    private func plot(_ op: Rectangle, x: Int, y: Int, column: Int, row: Int, host: UInt32, select: Bool? = nil) {
        guard op.compareFunction != 1 else { return }
        guard x >= op.left, x <= op.right, y >= op.top, y <= op.bottom else { return }
        let address = op.destination + (y * op.destinationPitch + x) * op.bytes
        guard address >= 0, address + op.bytes <= Self.vramSize else { return }
        var foreground = select ?? true
        if op.monoBlit { foreground = sourceBit(op, column: column, row: row) }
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
        if op.compareFunction == 4 || op.compareFunction == 5 {
            let equal = (op.compareSource ? source : old) & op.compareMask == op.compareColor & op.compareMask
            if op.compareFunction == 5 ? equal : !equal { return }
        }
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
