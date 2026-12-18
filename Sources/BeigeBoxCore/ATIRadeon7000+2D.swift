import Foundation

/// RV100 2D engine, synchronous: rectangles with ROP3, solid / 8x8 mono brushes,
/// screen-to-screen copies and host-data blits (color and mono expansion), write mask
/// and scissors. Register names and fields: Linux drivers/gpu/drm/radeon/radeon_reg.h
/// (DP_GUI_MASTER_CNTL bits 0–31, pitch/offset words: pitch/64 in bits 29:22,
/// offset/1024 in 21:0, macro/micro tiling in 31:30).
/// Anything outside this subset stops with its register values.
extension ATIRadeon7000 {
    struct HostBlit {
        var x = 0, y = 0, width = 0, height = 0
        var column = 0, row = 0
        var bits: [UInt32] = []      // mono: queued dwords for the current row
    }

    static let engineRegisters: Set<Int> = Set<Int>([
        0x140C, 0x1410, 0x1414, 0x1418, 0x141C, 0x1420, 0x1428, 0x142C,
        0x146C, 0x1474, 0x1478, 0x147C, 0x15C0, 0x15C4, 0x15CC, 0x15D0, 0x15D4, 0x15D8, 0x15DC,
        0x16C0, 0x16C4, 0x16C8, 0x16CC, 0x16E0, 0x16E4, 0x16E8, 0x16EC, 0x16F0,
        0x1C40, 0x1C48,
    ]).union(Set(stride(from: 0x1480, through: 0x14FC, by: 4)))

    /// Registers that alias packed coordinate pairs (read and write).
    func engineAlias(_ offset: Int) -> UInt32? {
        switch offset {
        case 0x1434: return reg(0x1418) << 16 | reg(0x1414)      // SRC_Y_X
        case 0x1438: return reg(0x1420) << 16 | reg(0x141C)      // DST_Y_X
        case 0x1590: return reg(0x1414) << 16 | reg(0x1418)      // SRC_X_Y
        case 0x1594: return reg(0x141C) << 16 | reg(0x1420)      // DST_X_Y
        case 0x143C: return reg(0x1410) << 16 | reg(0x140C)      // DST_HEIGHT_WIDTH
        case 0x1598: return reg(0x140C) << 16 | reg(0x1410)      // DST_WIDTH_HEIGHT
        case 0x342C, 0x325C: return 0                            // DSTCACHE_CTLSTAT: never busy
        // DST_OFFSET/DST_PITCH and SRC_OFFSET/SRC_PITCH are the two halves of the
        // DST/SRC_PITCH_OFFSET words (offset / 1024 in bits 21:0, pitch / 64 in 29:22).
        // Model choice: a separate PITCH write leaves the surface untiled (Tiger writes
        // them for linear AGP sources after a tiled pitch/offset word).
        case 0x1404, 0x1408, 0x15AC, 0x15B0: return reg(offset)
        default: return nil
        }
    }

    /// Returns true when the write was an engine register.
    func engineWrite(_ offset: Int, _ word: UInt32) throws -> Bool {
        func split(_ hi: Int, _ lo: Int) { put(hi, word >> 16 & 0x3FFF); put(lo, word & 0x3FFF) }
        switch offset {
        case 0x1434: split(0x1418, 0x1414)
        case 0x1438: split(0x1420, 0x141C)
        case 0x1590: split(0x1414, 0x1418)
        case 0x1594: split(0x141C, 0x1420)
        case 0x143C: split(0x1410, 0x140C); try drawRectangle()
        case 0x1598: split(0x140C, 0x1410); try drawRectangle()
        case 0x342C, 0x325C:
            // Flush/free requests: drawing writes VRAM synchronously, nothing is cached.
            guard word & ~0xF == 0 else { throw unsupported(offset, width: 4, value: word.byteSwapped, write: true) }
        case 0x1404, 0x15AC:
            let packed = offset == 0x1404 ? 0x142C : 0x1428
            let pitch = reg(offset + 4)
            put(packed, reg(packed) & ~0x3F_FFFF | word >> 10 & 0x3F_FFFF)
            put(offset, word); put(offset + 4, pitch)
        case 0x1408, 0x15B0:
            let packed = offset == 0x1408 ? 0x142C : 0x1428
            let base = reg(offset - 4)
            put(packed, reg(packed) & 0x3F_FFFF | (word / 64 & 0xFF) << 22)
            put(offset, word); put(offset - 4, base)
        case 0x17C0...0x17E0 where offset & 3 == 0:
            try hostData(word)
        default:
            guard Self.engineRegisters.contains(offset) else { return false }
            put(offset, word)
        }
        return true
    }

    private var master: UInt32 { reg(0x146C) }

    private func bytesPerPixel(_ datatype: UInt32) throws -> Int {
        switch datatype {
        case 2, 7, 8, 9: return 1
        case 3, 4, 15: return 2
        case 6: return 4
        default: throw engineFault("destination datatype \(datatype)")
        }
    }

    /// (offset, pitch, macro-tiled) from a pitch/offset word; micro tiling is not modelled.
    private func surface(_ word: UInt32) throws -> (Int, Int, Bool) {
        guard word >> 31 == 0 else { throw engineFault(String(format: "micro-tiled surface 0x%08X", word)) }
        return (Int(word & 0x3F_FFFF) << 10, Int(word >> 22 & 0xFF) * 64, word >> 30 & 1 != 0)
    }

    private func selectedSurface(_ packed: Int, enabled: Bool) throws -> (Int, Int, Bool) {
        guard enabled else { return try surface(reg(0x16E0)) }
        let (_, _, tiled) = try surface(reg(packed))
        let base = packed == 0x1428 ? 0x15AC : 0x1404
        return (Int(reg(base)), Int(reg(base + 4)), tiled)
    }

    private func address(_ base: Int, _ pitch: Int, _ tiled: Bool, x: Int, y: Int, bpp: Int) -> Int {
        let relative = y * pitch + x * bpp
        return base + (tiled ? Self.macroTiled(relative, pitch: pitch) : relative)
    }

    private func engineFault(_ what: String) -> EmulationError {
        .configuration(String(format: "Radeon 7000 2D: unsupported %@ (GUI_MASTER_CNTL 0x%08X, DST %d,%d %dx%d)",
                              what, master, reg(0x141C), reg(0x1420), reg(0x140C), reg(0x1410)))
    }

    private func readPixel(_ address: Int, _ bpp: Int) -> UInt32 {
        guard address >= 0, address + bpp <= Self.vramSize else { return 0 }
        let p = UnsafeRawPointer(vram + address)
        switch bpp {
        case 4: return UInt32(littleEndian: p.loadUnaligned(as: UInt32.self))
        case 2: return UInt32(UInt16(littleEndian: p.loadUnaligned(as: UInt16.self)))
        default: return UInt32(vram[address])
        }
    }

    private func writePixel(_ address: Int, _ bpp: Int, _ value: UInt32) {
        guard address >= 0, address + bpp <= Self.vramSize else { return }
        let p = UnsafeMutableRawPointer(vram + address)
        switch bpp {
        case 4: p.storeBytes(of: value.littleEndian, as: UInt32.self)
        case 2: p.storeBytes(of: UInt16(truncatingIfNeeded: value).littleEndian, as: UInt16.self)
        default: vram[address] = UInt8(truncatingIfNeeded: value)
        }
    }

    /// Bitwise ROP3: bit (P<<2 | S<<1 | D) of `rop` gives the result.
    static func rop3(_ rop: UInt32, _ p: UInt32, _ s: UInt32, _ d: UInt32) -> UInt32 {
        switch rop {
        case 0x00: return 0
        case 0xFF: return .max
        case 0xCC: return s
        case 0xF0: return p
        case 0xAA: return d
        case 0x66: return s ^ d
        default: break
        }
        var r: UInt32 = 0
        for i in 0..<8 where rop >> i & 1 != 0 {
            r |= (i & 4 != 0 ? p : ~p) & (i & 2 != 0 ? s : ~s) & (i & 1 != 0 ? d : ~d)
        }
        return r
    }

    private struct Setup {
        var dst = 0, pitch = 0, bpp = 0, rop: UInt32 = 0, tiled = false
        var clip = (left: 0, top: 0, right: 0, bottom: 0)
        var mask: UInt32 = 0xFFFF_FFFF
        var needsS = false, needsP = false, needsD = true
    }

    private func setup() throws -> Setup {
        let m = master
        var s = Setup()
        (s.dst, s.pitch, s.tiled) = try selectedSurface(0x142C, enabled: m & 2 != 0)
        s.bpp = try bytesPerPixel(m >> 8 & 0xF)
        s.rop = m >> 16 & 0xFF
        s.needsS = (s.rop >> 2 ^ s.rop) & 0x33 != 0
        s.needsP = (s.rop >> 4 ^ s.rop) & 0x0F != 0
        let def = reg(0x16E8)
        s.clip = (0, 0, Int(def & 0x3FFF) + 1, Int(def >> 16 & 0x3FFF) + 1)
        if m & 8 != 0 {
            let tl = reg(0x16EC), br = reg(0x16F0)
            s.clip = (max(s.clip.left, Int(tl & 0x3FFF)), max(s.clip.top, Int(tl >> 16 & 0x3FFF)),
                      min(s.clip.right, Int(br & 0x3FFF)), min(s.clip.bottom, Int(br >> 16 & 0x3FFF)))
        }
        if m & 0x4000_0000 == 0 { s.mask = reg(0x16CC) }
        s.needsD = (s.rop >> 1 ^ s.rop) & 0x55 != 0 || s.mask != .max
        if m & 0x1000_0000 == 0, reg(0x15C0) & 7 != 0 { throw engineFault("colour compare") }
        if m & 0x0800_0000 != 0 { throw engineFault("3D function") }
        return s
    }

    private func brush(_ s: Setup, x: Int, y: Int) throws -> UInt32 {
        guard s.needsP else { return 0 }
        switch master >> 4 & 0xF {
        case 13: return reg(0x147C)                                 // solid
        case 0:                                                     // 8x8 mono FG/BG
            let row = reg(0x1480 + ((y & 7) >> 2) * 4) >> ((y & 3) * 8)
            return row >> (x & 7) & 1 != 0 ? reg(0x147C) : reg(0x1478)
        default: throw engineFault("brush type \(master >> 4 & 0xF)")
        }
    }

    private func store(_ s: Setup, x: Int, y: Int, p: UInt32, src: UInt32) {
        guard x >= s.clip.left, x < s.clip.right, y >= s.clip.top, y < s.clip.bottom else { return }
        let address = self.address(s.dst, s.pitch, s.tiled, x: x, y: y, bpp: s.bpp)
        let d = s.needsD ? readPixel(address, s.bpp) : 0
        let r = Self.rop3(s.rop, p, src, d)
        writePixel(address, s.bpp, (r & s.mask) | (d & ~s.mask))
    }

    func drawRectangle() throws {
        defer { if metalBatchDepth == 0 { flushMetal3D("2D outside batch") } }
        let m = master
        if m >> 4 & 0xF == 1 { throw engineFault("8x8 mono brush with transparency") }
        let s = try setup()
        let x0 = Int(reg(0x141C)), y0 = Int(reg(0x1420)), w = Int(reg(0x140C)), h = Int(reg(0x1410))
        drawCount &+= 1; rectangles &+= 1
        if s.needsS && m >> 24 & 7 == 3 {
            host = HostBlit(x: x0, y: y0, width: w, height: h)
            if w == 0 || h == 0 { host = nil }
            return
        }
        guard w > 0, h > 0 else { return }
        if let gpu = metal3D, let rect = metalRectangle(s, x0: x0, y0: y0, w: w, h: h),
           gpu.hasPendingWork || Int(rect.cols) * Int(rect.rows)
               >= (s.needsS || s.needsD ? metal2DMinimumPixels : metal2DMinimumFillPixels) {
            touch(rect, source: rect.needsS != 0)
            gpu.rectangle(rect)
            return
        }
        if let gpu = metal3D, s.needsS, let rect = metalRectangle(s, x0: x0, y0: y0, w: w, h: h, systemSource: true),
           gpu.hasPendingWork || Int(rect.cols) * Int(rect.rows) >= metal2DMinimumPixels {
            if let (raw, upload) = try systemSourceBytes(s, rect) {
                touch(rect, source: false)
                gpu.rectangle(rect, raw: raw, upload: upload)
                return
            }
            if let source = try systemSource(s, rect, w: w, h: h) {
                touch(rect, source: false)
                gpu.rectangle(rect, source: source)
                return
            }
        }
        syncMetal("2D on CPU")   // the CPU paths below read and write VRAM
        if !s.needsS && !s.needsD && (!s.needsP || m >> 4 & 0xF == 13) {
            let left = max(x0, s.clip.left), right = min(x0 + w, s.clip.right)
            let top = max(y0, s.clip.top), bottom = min(y0 + h, s.clip.bottom)
            guard left < right, top < bottom else { return }
            let color = Self.rop3(s.rop, s.needsP ? reg(0x147C) : 0, 0, 0)
            if !s.tiled {
                let rowBytes = (right - left) * s.bpp
                let start = s.dst + top * s.pitch + left * s.bpp
                let end = start + (bottom - top - 1) * s.pitch + rowBytes
                if s.pitch >= rowBytes && start >= 0 && end <= Self.vramSize {
                    for x in 0..<(right - left) {
                        writePixel(start + x * s.bpp, s.bpp, color)
                    }
                    for row in 1..<(bottom - top) {
                        (vram + start + row * s.pitch).update(from: vram + start, count: rowBytes)
                    }
                    return
                }
            }
            for y in top..<bottom {
                for x in left..<right {
                    writePixel(address(s.dst, s.pitch, s.tiled, x: x, y: y, bpp: s.bpp), s.bpp, color)
                }
            }
            return
        }
        if s.needsS {
            guard m >> 24 & 7 == 2 else { throw engineFault("source \(m >> 24 & 7)") }
            guard m >> 12 & 3 == 3 else { throw engineFault("mono memory source") }
            let (src, pitch, tiled) = try selectedSurface(0x1428, enabled: m & 1 != 0)
            let sx = Int(reg(0x1414)), sy = Int(reg(0x1418))
            var columns = 0..<w, rows = 0..<h
            if src < Self.vramSize && !s.needsP {
                let left = max(x0, s.clip.left), right = min(x0 + w, s.clip.right)
                let top = max(y0, s.clip.top), bottom = min(y0 + h, s.clip.bottom)
                guard left < right, top < bottom else { return }
                columns = (left - x0)..<(right - x0)
                rows = (top - y0)..<(bottom - y0)
            }
            // DP_SRC_ENDIAN swaps data arriving over the bus (AGP / GART system memory);
            // engine copies within VRAM are not swapped. Tiger leaves the register stale
            // (0 after an 8 bpp icon upload) before back-buffer-to-screen copies.
            let endian = src < Self.vramSize ? 0 : [0, 1, 3, 2][Int(reg(0x15D4) & 3)]
            if s.rop == 0xCC && s.mask == .max && endian == 0 && !tiled && !s.tiled {
                let rowBytes = columns.count * s.bpp
                let sourceStart = src + (sy + rows.lowerBound) * pitch + (sx + columns.lowerBound) * s.bpp
                let targetStart = s.dst + (y0 + rows.lowerBound) * s.pitch + (x0 + columns.lowerBound) * s.bpp
                let sourceEnd = sourceStart + (rows.count - 1) * pitch + rowBytes
                let targetEnd = targetStart + (rows.count - 1) * s.pitch + rowBytes
                if sourceStart >= 0 && sourceEnd <= Self.vramSize && targetStart >= 0 && targetEnd <= Self.vramSize {
                    if sourceEnd <= targetStart || targetEnd <= sourceStart {
                        for row in 0..<rows.count {
                            (vram + targetStart + row * s.pitch).update(from: vram + sourceStart + row * pitch, count: rowBytes)
                        }
                        return
                    }
                    var bytes = [UInt8](repeating: 0, count: rowBytes * rows.count)
                    bytes.withUnsafeMutableBufferPointer { buffer in
                        for row in 0..<rows.count {
                            (buffer.baseAddress! + row * rowBytes).update(from: vram + sourceStart + row * pitch, count: rowBytes)
                        }
                        for row in 0..<rows.count {
                            (vram + targetStart + row * s.pitch).update(from: buffer.baseAddress! + row * rowBytes, count: rowBytes)
                        }
                    }
                    return
                }
            }
            // Snapshot every participating source pixel before writing overlapping
            // destinations. System-memory sources retain their full read behavior.
            var source = [UInt32](repeating: 0, count: columns.count * rows.count)
            if src < Self.vramSize {
                for row in rows {
                    for col in columns {
                        let a = address(src, pitch, tiled, x: sx + col, y: sy + row, bpp: s.bpp)
                        var v: UInt32 = 0
                        if endian == 0 && a >= 0 && a + s.bpp <= Self.vramSize {
                            v = readPixel(a, s.bpp)
                        } else if a >= 0 && Int(a & 3) + s.bpp <= 4 && (a & ~3) + 4 <= Self.vramSize {
                            // Lane swaps stay inside the dword holding the whole pixel.
                            let word = UInt32(littleEndian: UnsafeRawPointer(vram + (a & ~3)).loadUnaligned(as: UInt32.self))
                            for k in 0..<s.bpp { v |= (word >> (8 * ((a + k) & 3 ^ endian)) & 255) << (8 * k) }
                        } else {
                            for k in 0..<s.bpp {
                                let lane = (a + k) ^ endian
                                if lane >= 0 && lane < Self.vramSize { v |= UInt32(vram[lane]) << (8 * k) }
                            }
                        }
                        source[(row - rows.lowerBound) * columns.count + col - columns.lowerBound] = v
                    }
                }
            } else {
                // Source outside the frame buffer: system memory through the AGP aperture
                // or PCI GART (Quartz Extreme uploads window backing stores this way).
                guard !tiled else { throw engineFault("tiled source outside the frame buffer") }
                var cache: [UInt32: Int] = [:]
                let fb = reg(0x148), fbStart = (fb & 0xFFFF) << 16, fbTop = (fb >> 16) << 16 | 0xFFFF
                for row in rows {
                    for col in columns {
                        let a = UInt32(truncatingIfNeeded: src + (sy + row) * pitch + (sx + col) * s.bpp)
                        var v: UInt32 = 0
                        // A pixel inside one system dword is read once; the 2-bit lane swap
                        // keeps every byte in that dword. The frame-buffer range is 64 KB aligned.
                        if Int(a & 3) + s.bpp <= 4 && (a < fbStart || a > fbTop) {
                            let word = try systemWord(a, cache: &cache)
                            if s.bpp == 4 && endian == 0 {
                                v = word.byteSwapped
                            } else {
                                for k in 0..<s.bpp {
                                    let lane = (Int(a & 3) + k) ^ endian
                                    v |= (word >> ((3 - lane) * 8) & 255) << (8 * k)
                                }
                            }
                        } else {
                            for k in 0..<s.bpp { v |= UInt32(try cardByte((a &+ UInt32(k)) ^ UInt32(endian), cache: &cache)) << (8 * k) }
                        }
                        source[(row - rows.lowerBound) * columns.count + col - columns.lowerBound] = v
                    }
                }
            }
            for row in rows {
                for col in columns {
                    store(s, x: x0 + col, y: y0 + row, p: try brush(s, x: x0 + col, y: y0 + row),
                          src: source[(row - rows.lowerBound) * columns.count + col - columns.lowerBound])
                }
            }
        } else {
            for row in 0..<h {
                for col in 0..<w {
                    store(s, x: x0 + col, y: y0 + row, p: try brush(s, x: x0 + col, y: y0 + row), src: 0)
                }
            }
        }
    }

    /// GPU form of a VRAM-to-VRAM copy or brush/fill rectangle, or nil when the CPU must
    /// draw it: system-memory or host sources, unsupported brushes/sources (the CPU path
    /// reports them), an empty clip, or destination pixels that alias (pitch narrower
    /// than the clipped row), which only an ordered CPU loop reproduces.
    private func metalRectangle(_ s: Setup, x0: Int, y0: Int, w: Int, h: Int, systemSource: Bool = false) -> MetalRadeon3D.Rect2D? {
        let m = master
        var r = MetalRadeon3D.Rect2D()
        if s.needsP {
            r.brushType = m >> 4 & 0xF
            guard r.brushType == 13 || r.brushType == 0 else { return nil }
            r.fg = reg(0x147C); r.bg = reg(0x1478); r.pat0 = reg(0x1480); r.pat1 = reg(0x1484)
        }
        if s.needsS {
            guard m >> 24 & 7 == 2, m >> 12 & 3 == 3,
                  let (src, pitch, tiled) = try? selectedSurface(0x1428, enabled: m & 1 != 0),
                  (src < Self.vramSize) != systemSource, !tiled || pitch > 0 else { return nil }
            r.src = Int64(src); r.srcPitch = Int32(pitch); r.srcTiled = tiled ? 1 : 0
            r.srcEndian = systemSource ? Int32([0, 1, 3, 2][Int(reg(0x15D4) & 3)]) : 0
            r.sx = Int32(reg(0x1414)); r.sy = Int32(reg(0x1418))
        }
        let left = max(x0, s.clip.left), right = min(x0 + w, s.clip.right)
        let top = max(y0, s.clip.top), bottom = min(y0 + h, s.clip.bottom)
        guard left < right, top < bottom else { return nil }
        let cols = right - left, rows = bottom - top
        if s.tiled && s.pitch % 256 == 0 {
            guard s.pitch > 0, right * s.bpp <= s.pitch else { return nil }
        } else {
            guard rows == 1 || s.pitch >= cols * s.bpp else { return nil }
        }
        guard !s.needsS || cols * rows <= MetalRadeon3D.scratchPixels, s.dst <= Int(Int32.max) * 64 else { return nil }
        r.dst = Int64(s.dst); r.pitch = Int32(s.pitch); r.bpp = Int32(s.bpp); r.tiled = s.tiled ? 1 : 0
        r.vramSize = Int64(Self.vramSize)
        r.x0 = Int32(x0); r.y0 = Int32(y0)
        r.col0 = Int32(left - x0); r.row0 = Int32(top - y0); r.cols = Int32(cols); r.rows = Int32(rows)
        r.rop = s.rop; r.mask = s.mask
        r.needsS = s.needsS ? 1 : 0; r.needsP = s.needsP ? 1 : 0; r.needsD = s.needsD ? 1 : 0
        return r
    }
    /// Source pixels of a system-memory copy, read exactly as the CPU path reads them
    /// (every pixel of the unclipped rectangle, same order, same faults), then cut to the
    /// clipped range. Nil when any read could reach VRAM (the span touches the frame
    /// buffer range, or a pixel straddles a dword), since queued GPU work may change it.
    /// The clipped source rows of a system-memory 2D copy as raw bus bytes, a page run at a
    /// time, for the GPU to assemble into pixels (`MetalRadeon3D.rectangle(_:raw:upload:)`);
    /// nil where `systemSource` is needed (3-byte pixels, no bulk connection) or applies.
    private func systemSourceBytes(_ s: Setup, _ rect: MetalRadeon3D.Rect2D) throws -> ([UInt8], MetalRadeon3D.Upload)? {
        guard let copy = systemCopy, s.bpp != 3, rect.cols > 0, rect.rows > 0 else { return nil }
        let (src, pitch, tiled) = try selectedSurface(0x1428, enabled: master & 1 != 0)
        let sx = Int(reg(0x1414)), sy = Int(reg(0x1418)), endian = [0, 1, 3, 2][Int(reg(0x15D4) & 3)]
        let fb = reg(0x148), fbStart = Int((fb & 0xFFFF) << 16), fbTop = Int((fb >> 16) << 16 | 0xFFFF)
        let cols = Int(rect.cols), rows = Int(rect.rows)
        let first = src + (sy + Int(rect.row0)) * pitch + (sx + Int(rect.col0)) * s.bpp
        let last = first + (rows - 1) * pitch + cols * s.bpp - 1
        guard !tiled, src % s.bpp == 0, pitch % s.bpp == 0, first >= 0, last + 4 <= Int(UInt32.max),
              last < fbStart || first > fbTop else { return nil }
        let stride = (cols * s.bpp + 8) & ~3
        var raw = [UInt8](repeating: 0, count: stride * rows)
        var cache: [UInt32: Int] = [:]
        try raw.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            for row in 0..<rows {
                let start = first + row * pitch
                var address = start & ~3
                let end = (start + cols * s.bpp + 3) & ~3
                var out = base + row * stride
                while address < end {
                    let page = address & ~0xFFF
                    let count = min(end, page + 0x1000) - address
                    let physical = try systemPage(UInt32(page), cache: &cache)
                    try copy(UInt32(physical + (address & 0xFFF)), out, count)
                    address += count; out += count
                }
            }
        }
        return (raw, MetalRadeon3D.Upload(rowStart: Int64(first), pitch: Int32(pitch), bpp: Int32(s.bpp),
                                          endian: Int32(endian), stride: Int32(stride), cols: rect.cols, rows: rect.rows))
    }
    private func systemSource(_ s: Setup, _ rect: MetalRadeon3D.Rect2D, w: Int, h: Int) throws -> [UInt32]? {
        let (src, pitch, tiled) = try selectedSurface(0x1428, enabled: master & 1 != 0)
        let sx = Int(reg(0x1414)), sy = Int(reg(0x1418)), endian = [0, 1, 3, 2][Int(reg(0x15D4) & 3)]
        let fb = reg(0x148), fbStart = Int((fb & 0xFFFF) << 16), fbTop = Int((fb >> 16) << 16 | 0xFFFF)
        let first = src + sy * pitch + sx * s.bpp, last = src + (sy + h - 1) * pitch + (sx + w) * s.bpp - 1
        guard !tiled, src % s.bpp == 0, pitch % s.bpp == 0, first >= 0, last <= Int(UInt32.max),
              last < fbStart || first > fbTop else { return nil }
        var cache: [UInt32: Int] = [:]
        var source = [UInt32](repeating: 0, count: Int(rect.cols) * Int(rect.rows))
        for row in 0..<h {
            for col in 0..<w {
                let a = UInt32(src + (sy + row) * pitch + (sx + col) * s.bpp)
                let word = try systemWord(a, cache: &cache)
                var v: UInt32 = 0
                if s.bpp == 4 && endian == 0 {
                    v = word.byteSwapped
                } else {
                    for k in 0..<s.bpp {
                        let lane = (Int(a & 3) + k) ^ endian
                        v |= (word >> ((3 - lane) * 8) & 255) << (8 * k)
                    }
                }
                let r = row - Int(rect.row0), c = col - Int(rect.col0)
                if r >= 0, r < Int(rect.rows), c >= 0, c < Int(rect.cols) { source[r * Int(rect.cols) + c] = v }
            }
        }
        return source
    }
    /// HOST_DATA0–7 and HOST_DATA_LAST (0x17C0–0x17E0): source pixels for the pending
    /// host blit, rows padded to whole dwords.
    /// Records the VRAM rows a GPU rectangle reads and writes (whole 8-row blocks when tiled).
    private func touch(_ r: MetalRadeon3D.Rect2D, source: Bool) {
        func span(_ base: Int64, _ pitch: Int32, _ tiled: Int32, _ y: Int32, _ x: Int32) {
            let p = Int(pitch), top = Int(y + r.row0), bottom = top + Int(r.rows)
            let first = tiled != 0 ? top / 8 * 8 : top, last = tiled != 0 ? (bottom / 8 + 1) * 8 : bottom + 1
            metal3D?.touch(max(0, Int(base) + first * p), Int(base) + last * p + Int(x + r.col0 + r.cols) * Int(r.bpp))
        }
        span(r.dst, r.pitch, r.tiled, r.y0, r.x0)
        if source { span(r.src, r.srcPitch, r.srcTiled, r.sy, r.sx) }
    }
    func hostData(_ word: UInt32) throws {
        syncMetal("host data")
        guard var h = host else { throw engineFault(String(format: "host data 0x%08X with no host blit", word)) }
        let s = try setup()
        let mono = master >> 12 & 3 != 3
        if mono {
            let transparent = master >> 12 & 3 == 1
            let lsbFirst = master & 0x4000 != 0
            for bit in 0..<32 {
                guard h.row < h.height else { break }
                let byte = (word >> ((bit / 8) * 8)) & 0xFF
                let on = lsbFirst ? byte >> (bit % 8) & 1 != 0 : byte >> (7 - bit % 8) & 1 != 0
                if h.column < h.width, on || !transparent {
                    store(s, x: h.x + h.column, y: h.y + h.row, p: try brush(s, x: h.x + h.column, y: h.y + h.row),
                          src: on ? reg(0x15D8) : reg(0x15DC))
                }
                h.column += 1
                if h.column >= (h.width + 31) / 32 * 32 { h.column = 0; h.row += 1 }
            }
        } else {
            let perWord = 4 / s.bpp
            for i in 0..<perWord {
                guard h.row < h.height else { break }
                let value = s.bpp == 4 ? word : word >> (i * s.bpp * 8) & (s.bpp == 2 ? 0xFFFF : 0xFF)
                if h.column < h.width {
                    store(s, x: h.x + h.column, y: h.y + h.row, p: try brush(s, x: h.x + h.column, y: h.y + h.row), src: value)
                }
                h.column += 1
                if h.column >= (h.width + perWord - 1) / perWord * perWord { h.column = 0; h.row += 1 }
            }
        }
        host = h.row >= h.height ? nil : h
    }
}
