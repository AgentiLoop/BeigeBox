import Foundation

/// RV100 3D setup engine and pixel pipeline, rasterized on the host CPU, synchronously.
///
/// Scope is what Tiger's Quartz Extreme compositor (WindowServer through ATIRadeon.kext,
/// AGP accelerator caps 1) sends: PACKET3 0x25 immediate primitives whose body is
/// SE_VTX_FMT, SE_VF_CNTL, then vertex data (same layout as 3D_DRAW_IMMD in Linux
/// radeon_state.c; captured from the guest, e.g. fmt 0x80004087, VF 0x00040135 = a
/// 4-vertex fan of X Y Z W R G B A S T Q floats), up to three texture stages with the
/// R100 combiner, alpha test, alpha blending and plane mask into an untiled or
/// macro-tiled colour buffer. Field names and encodings: Mesa
/// src/mesa/drivers/dri/radeon/server/radeon_reg.h (11.0).
///
/// Not modelled, and stopping explicitly: Z/stencil/ROP, fog, specular, TCL, lines and
/// points, cube/compressed/YUV textures, mipmapping beyond level 0, micro tiling.
/// Coverage follows the usual top-left rule with pixel centres at +0.5 (OGL centre,
/// SE_CNTL bit 27) or at the integer (D3D); interpolation is affine in screen space
/// with s/q, t/q divided per pixel when TXFORMAT_PERSPECTIVE_ENABLE is set.
extension ATIRadeon7000 {
    struct Vertex {
        var x: Float = 0, y: Float = 0, z: Float = 0, w: Float = 1
        var color = SIMD4<Float>(1, 1, 1, 1)          // r g b a
        var tex = [SIMD3<Float>](repeating: SIMD3(0, 0, 1), count: 3)  // s t q per unit
    }

    private func fault3D(_ what: String) -> EmulationError {
        .configuration("Radeon 7000 3D: unsupported \(what)")
    }

    // MARK: Packets

    /// PACKET3 0x25 / 0x29: vertex format, VF_CNTL, vertex dwords.
    func drawImmediate(_ body: [UInt32]) throws {
        defer { if metalBatchDepth == 0 { flushMetal3D("3D outside batch") } }
        guard body.count >= 2 else { throw fault3D("short immediate packet") }
        let format = body[0], vf = body[1]
        guard vf >> 4 & 3 == 3 else { throw fault3D(String(format: "VF_CNTL walk mode 0x%08X", vf)) }
        let count = Int(vf >> 16)
        let size = try vertexSize(format)
        guard body.count - 2 == count * size else {
            throw fault3D(String(format: "immediate packet with %d dwords for %d vertices of %d (fmt 0x%08X)", body.count - 2, count, size, format))
        }
        var vertices: [Vertex] = []
        vertices.reserveCapacity(count)
        for i in 0..<count {
            vertices.append(try decodeVertex(format, body, 2 + i * size, colorOrderRGBA: vf & 0x40 != 0))
        }
        try drawPrimitive(Int(vf & 0xF), vertices)
        primitives3D &+= 1
    }

    private func vertexSize(_ f: UInt32) throws -> Int {
        guard f & 0x0803_8000 == 0, f & 0x7000_0000 == 0 else {
            throw fault3D(String(format: "vertex format 0x%08X (blend weights, second position or normal)", f))
        }
        var n = 2
        if f & 0x8000_0000 != 0 { n += 1 }       // Z
        if f & 0x1 != 0 { n += 1 }               // W0
        if f & 0x2 != 0 { n += 3 }               // FPCOLOR
        if f & 0x4 != 0 { n += 1 }               // FPALPHA
        if f & 0x8 != 0 { n += 1 }               // PKCOLOR
        if f & 0x10 != 0 { n += 3 }              // FPSPEC
        if f & 0x20 != 0 { n += 1 }              // FPFOG
        if f & 0x40 != 0 { n += 1 }              // PKSPEC
        if f & 0x80 != 0 { n += 2 }              // ST0
        if f & 0x4000 != 0 { n += 1 }            // Q0
        if f & 0x100 != 0 { n += 2 }             // ST1
        if f & 0x200 != 0 { n += 1 }             // Q1
        if f & 0x400 != 0 { n += 2 }             // ST2
        if f & 0x800 != 0 { n += 1 }             // Q2
        if f & 0x3000 != 0 { throw fault3D(String(format: "texture unit 3 in vertex format 0x%08X", f)) }
        if f & 0x4_0000 != 0 { n += 3 }          // N0
        return n
    }

    private func decodeVertex(_ f: UInt32, _ d: [UInt32], _ start: Int, colorOrderRGBA: Bool) throws -> Vertex {
        var i = start
        func float() -> Float { defer { i += 1 }; return Float(bitPattern: d[i]) }
        var v = Vertex()
        v.x = float(); v.y = float()
        if f & 0x8000_0000 != 0 { v.z = float() }
        if f & 0x1 != 0 { v.w = float() }
        if f & 0x2 != 0 { v.color.x = float(); v.color.y = float(); v.color.z = float() }
        if f & 0x4 != 0 { v.color.w = float() }
        if f & 0x8 != 0 {
            let p = d[i]; i += 1
            // Packed colour: ARGB in the dword (RGBA order when VF_CNTL bit 6 is set).
            let c = colorOrderRGBA
                ? SIMD4<Float>(Float(p >> 24 & 255), Float(p >> 16 & 255), Float(p >> 8 & 255), Float(p & 255))
                : SIMD4<Float>(Float(p >> 16 & 255), Float(p >> 8 & 255), Float(p & 255), Float(p >> 24 & 255))
            v.color = c / 255
        }
        if f & 0x10 != 0 { i += 3 }
        if f & 0x20 != 0 { i += 1 }
        if f & 0x40 != 0 { i += 1 }
        if f & 0x80 != 0 { v.tex[0].x = float(); v.tex[0].y = float() }
        if f & 0x4000 != 0 { v.tex[0].z = float() }
        if f & 0x100 != 0 { v.tex[1].x = float(); v.tex[1].y = float() }
        if f & 0x200 != 0 { v.tex[1].z = float() }
        if f & 0x400 != 0 { v.tex[2].x = float(); v.tex[2].y = float() }
        if f & 0x800 != 0 { v.tex[2].z = float() }
        // Positions arrive already in window coordinates unless the viewport transform
        // is enabled (SE_CNTL VPORT_XY_XFORM_ENABLE).
        if reg(0x1C4C) & 0x0100_0000 != 0 {
            v.x = v.x * Float(bitPattern: reg(0x1D98)) + Float(bitPattern: reg(0x1D9C))
            v.y = v.y * Float(bitPattern: reg(0x1DA0)) + Float(bitPattern: reg(0x1DA4))
        }
        return v
    }

    private func drawPrimitive(_ type: Int, _ v: [Vertex]) throws {
        switch type {
        case 4: // triangle list
            for k in stride(from: 0, to: v.count - 2, by: 3) { try triangle(v[k], v[k + 1], v[k + 2]) }
        case 5: // fan
            if v.count >= 3 { for k in 1..<(v.count - 1) { try triangle(v[0], v[k], v[k + 1]) } }
        case 6: // strip
            if v.count >= 3 { for k in 0..<(v.count - 2) { try k & 1 == 0 ? triangle(v[k], v[k + 1], v[k + 2]) : triangle(v[k + 1], v[k], v[k + 2]) } }
        case 8: // rectangle list: three corners, the fourth implied
            for k in stride(from: 0, to: v.count - 2, by: 3) {
                var d = v[k + 2]
                d.x = v[k].x + v[k + 2].x - v[k + 1].x; d.y = v[k].y + v[k + 2].y - v[k + 1].y
                for u in 0..<3 { d.tex[u] = v[k].tex[u] + v[k + 2].tex[u] - v[k + 1].tex[u] }
                try triangle(v[k], v[k + 1], v[k + 2]); try triangle(v[k], v[k + 2], d)
            }
        case 13: // quad list
            for k in stride(from: 0, to: v.count - 3, by: 4) { try triangle(v[k], v[k + 1], v[k + 2]); try triangle(v[k], v[k + 2], v[k + 3]) }
        default:
            throw fault3D("primitive type \(type)")
        }
    }

    // MARK: Textures

    struct Texture {
        var width = 1, height = 1, pitch = 0, format: UInt32 = 0, bytes = 4
        var base: UInt32 = 0, tiled = false, endian: UInt32 = 0
        var fbStart: UInt32 = 0, fbTop: UInt32 = 0
        var formatEndian = 0
        var clampS: UInt32 = 0, clampT: UInt32 = 0, linear = false
        var nonParametric = false, perspective = false, alphaInMap = false
        var border: UInt32 = 0
    }

    private func texture(_ unit: Int) throws -> Texture {
        let fmt = reg(0x1C58 + unit * 0x18), filter = reg(0x1C54 + unit * 0x18), offset = reg(0x1C5C + unit * 0x18)
        var t = Texture()
        t.format = fmt & 0x1F
        t.alphaInMap = fmt & 0x40 != 0
        switch t.format {
        case 0, 2, 8: t.bytes = 1                  // I8, RGB332, Y8
        case 1, 3, 4, 5: t.bytes = 2               // AI88, ARGB1555, RGB565, ARGB4444
        case 6, 7: t.bytes = 4                     // ARGB8888, RGBA8888
        default: throw fault3D(String(format: "texture format %d (TXFORMAT 0x%08X)", t.format, fmt))
        }
        guard fmt & 0x6000_0000 == 0 else { throw fault3D(String(format: "chroma key/cubic TXFORMAT 0x%08X", fmt)) }
        guard offset & 0x18 == 0 else { throw fault3D(String(format: "micro-tiled texture TXOFFSET 0x%08X", offset)) }
        if fmt & 0x80 != 0 {                       // NON_POWER2: size and pitch registers
            let size = reg(0x1D04 + unit * 8)
            t.width = Int(size & 0x7FF) + 1; t.height = Int(size >> 16 & 0x7FF) + 1
            t.pitch = Int(reg(0x1D08 + unit * 8) & 0x3FE0) + 32
        } else {
            t.width = 1 << Int(fmt >> 8 & 0xF); t.height = 1 << Int(fmt >> 12 & 0xF)
            t.pitch = max(32, t.width * t.bytes)
        }
        t.base = offset & ~0x1F
        t.tiled = offset & 4 != 0
        t.endian = offset & 3
        t.formatEndian = [0, 1, 3, 2][Int(fmt >> 26 & 3)]
        t.clampS = filter >> 23 & 7; t.clampT = filter >> 27 & 7
        t.linear = filter & 1 != 0 || filter >> 1 & 0xF == 1
        t.nonParametric = reg(0x1C50) >> (8 + unit) & 1 != 0
        t.perspective = fmt & 0x8000_0000 != 0
        t.border = reg(0x1D40 + unit * 4)
        let fb = reg(0x148)
        t.fbStart = (fb & 0xFFFF) << 16; t.fbTop = (fb >> 16) << 16 | 0xFFFF
        return t
    }

    /// One byte of texture memory at a card address (frame buffer, AGP or PCI GART).
    func cardByte(_ address: UInt32, cache: inout [UInt32: Int]) throws -> UInt8 {
        let fb = reg(0x148), fbStart = (fb & 0xFFFF) << 16, fbTop = (fb >> 16) << 16 | 0xFFFF
        if address >= fbStart && address <= fbTop {
            let o = Int(address - fbStart)
            return o < Self.vramSize ? vram[o] : 0
        }
        let word = try systemWord(address, cache: &cache)
        return UInt8(truncatingIfNeeded: word >> ((3 - Int(address & 3)) * 8))
    }

    func systemWord(_ address: UInt32, cache: inout [UInt32: Int]) throws -> UInt32 {
        let physical = try systemPage(address & ~0xFFF, cache: &cache)
        guard let read = systemMemory else { throw cpFault("no system memory connection") }
        return try read(UInt32(physical) | (address & 0xFFC))
    }

    /// The physical page behind the bus page `page`, through the AGP aperture or the GART.
    func systemPage(_ page: UInt32, cache: inout [UInt32: Int]) throws -> Int {
        if let p = cache[page] { return p }
        let agpLoc = reg(0x14C), agpStart = (agpLoc & 0xFFFF) << 16, agpTop = (agpLoc >> 16) << 16 | 0xFFFF
        let base: UInt32
        if let agpTranslate, agpLoc != 0, page >= agpStart, page <= agpTop {
            base = try agpTranslate(reg(0x170) &+ (page - agpStart))
        } else {
            base = try gartPhysical(page)
        }
        let physical = Int(base & ~0xFFF)
        cache[page] = physical
        return physical
    }

    private func wrap(_ c: Int, _ size: Int, _ mode: UInt32) -> Int? {
        if c >= 0 && c < size { return c }
        switch mode {
        case 0: let remainder = c % size                              // wrap
            return remainder < 0 ? remainder + size : remainder
        case 1: let period = 2 * size, remainder = c % period          // mirror
            let p = remainder < 0 ? remainder + period : remainder
            return p < size ? p : 2 * size - 1 - p
        case 4, 5: return c < 0 || c >= size ? nil : c                   // border
        default: return min(max(c, 0), size - 1)                         // clamp
        }
    }

    private func texel(_ t: Texture, _ x: Int, _ y: Int, cache: inout [UInt32: Int]) throws -> SIMD4<Float> {
        guard let tx = wrap(x, t.width, t.clampS), let ty = wrap(y, t.height, t.clampT) else {
            return unpackARGB(t.border)
        }
        var linear = ty * t.pitch + tx * t.bytes
        if t.tiled { linear = Self.macroTiled(linear & ~3, pitch: t.pitch) | linear & 3 }
        var raw: UInt32 = 0
        // TXFORMAT swaps byte lanes within memory dwords, including adjacent
        // texels for 8/16-bit formats; TXOFFSET's swap is applied separately below.
        let wordAddress = t.base &+ UInt32(linear & ~3)
        // Aligned 1/2/4-byte texels and lane swaps stay inside this dword.
        if wordAddress >= t.fbStart, wordAddress <= t.fbTop - 3,
           Int(wordAddress - t.fbStart) <= Self.vramSize - 4 {
            let offset = Int(wordAddress - t.fbStart)
            if t.bytes == 4 && t.formatEndian == 0 {
                raw = UInt32(littleEndian: UnsafeRawPointer(vram + offset).loadUnaligned(as: UInt32.self))
            } else {
                for k in 0..<t.bytes {
                    raw |= UInt32(vram[offset + (((linear + k) & 3) ^ t.formatEndian)]) << (8 * k)
                }
            }
        } else if wordAddress < t.fbStart || wordAddress > t.fbTop {
            let word = try systemWord(wordAddress, cache: &cache)
            if t.bytes == 4 && t.formatEndian == 0 {
                raw = word.byteSwapped
            } else {
                for k in 0..<t.bytes {
                    let lane = ((linear + k) & 3) ^ t.formatEndian
                    raw |= (word >> ((3 - lane) * 8) & 255) << (8 * k)
                }
            }
        } else {
            for k in 0..<t.bytes {
                let address = t.base &+ UInt32((linear + k) ^ t.formatEndian)
                raw |= UInt32(try cardByte(address, cache: &cache)) << (8 * k)
            }
        }
        switch t.endian {               // TXO_ENDIAN: undo a byte (1), word (2) or half-dword (3) swap
        case 1: raw = t.bytes == 4 ? raw.byteSwapped : t.bytes == 2 ? UInt32(UInt16(truncatingIfNeeded: raw).byteSwapped) : raw
        case 2, 3: raw = t.bytes == 4 ? (raw << 16 | raw >> 16) : raw
        default: break
        }
        func f(_ v: UInt32, _ bits: UInt32) -> Float { Float(v) / Float((1 << bits) - 1) }
        var color: SIMD4<Float>
        switch t.format {
        case 0, 8: let i = f(raw & 255, 8); color = SIMD4(i, i, i, t.format == 8 ? 1 : i)
        case 1: let i = f(raw & 255, 8); color = SIMD4(i, i, i, f(raw >> 8 & 255, 8))
        case 2: color = SIMD4(f(raw >> 5 & 7, 3), f(raw >> 2 & 7, 3), f(raw & 3, 2), 1)
        case 3: color = SIMD4(f(raw >> 10 & 31, 5), f(raw >> 5 & 31, 5), f(raw & 31, 5), raw & 0x8000 != 0 ? 1 : 0)
        case 4: color = SIMD4(f(raw >> 11 & 31, 5), f(raw >> 5 & 63, 6), f(raw & 31, 5), 1)
        case 5: color = SIMD4(f(raw >> 8 & 15, 4), f(raw >> 4 & 15, 4), f(raw & 15, 4), f(raw >> 12 & 15, 4))
        case 7: color = SIMD4(f(raw >> 24 & 255, 8), f(raw >> 16 & 255, 8), f(raw >> 8 & 255, 8), f(raw & 255, 8))
        default: color = unpackARGB(raw)
        }
        // R100 I8 retains intensity alpha even without ALPHA_IN_MAP (Mesa radeon_texstate.c).
        if !t.alphaInMap && t.format != 0 { color.w = 1 }
        return color
    }

    private func unpackARGB(_ p: UInt32) -> SIMD4<Float> {
        SIMD4(Float(p >> 16 & 255), Float(p >> 8 & 255), Float(p & 255), Float(p >> 24 & 255)) / 255
    }

    private func sample(_ t: Texture, _ c: SIMD3<Float>, cache: inout [UInt32: Int]) throws -> SIMD4<Float> {
        var s = c.x, u = c.y
        if t.perspective && c.z != 0 { s /= c.z; u /= c.z }
        if !t.nonParametric { s *= Float(t.width); u *= Float(t.height) }
        if t.linear {
            let fx = s - 0.5, fy = u - 0.5
            let x0 = Int(fx.rounded(.down)), y0 = Int(fy.rounded(.down))
            let ax = fx - Float(x0), ay = fy - Float(y0)
            let a = try texel(t, x0, y0, cache: &cache), b = try texel(t, x0 + 1, y0, cache: &cache)
            let cc = try texel(t, x0, y0 + 1, cache: &cache), d = try texel(t, x0 + 1, y0 + 1, cache: &cache)
            return (a * (1 - ax) + b * ax) * (1 - ay) + (cc * (1 - ax) + d * ax) * ay
        }
        return try texel(t, Int(s.rounded(.down)), Int(u.rounded(.down)), cache: &cache)
    }

    // MARK: Combiner

    private func combine(stage: (UInt32, UInt32, SIMD4<Float>), current: SIMD4<Float>, diffuse: SIMD4<Float>, textures: [SIMD4<Float>]) throws -> SIMD4<Float> {
        let (cb, ab, factor) = stage
        func colorArg(_ sel: UInt32) throws -> SIMD3<Float> {
            switch sel {
            case 0: return .zero
            case 2: return SIMD3(current.x, current.y, current.z)
            case 3: return SIMD3(repeating: current.w)
            case 4: return SIMD3(diffuse.x, diffuse.y, diffuse.z)
            case 5: return SIMD3(repeating: diffuse.w)
            case 8: return SIMD3(factor.x, factor.y, factor.z)
            case 9: return SIMD3(repeating: factor.w)
            case 10, 12, 14: let t = textures[Int(sel - 10) / 2]; return SIMD3(t.x, t.y, t.z)
            case 11, 13, 15: return SIMD3(repeating: textures[Int(sel - 11) / 2].w)
            default: throw fault3D(String(format: "colour combiner argument %d (TXCBLEND 0x%08X)", sel, cb))
            }
        }
        func alphaArg(_ sel: UInt32) throws -> Float {
            switch sel {
            case 0: return 0
            case 1: return current.w
            case 2: return diffuse.w
            case 4: return factor.w
            case 5, 6, 7: return textures[Int(sel - 5)].w
            default: throw fault3D(String(format: "alpha combiner argument %d (TXABLEND 0x%08X)", sel, ab))
            }
        }
        func op<T: SIMD>(_ a: T, _ b: T, _ c: T, _ word: UInt32) throws -> T where T.Scalar == Float {
            var r: T
            switch word >> 18 & 7 {
            case 0: r = a * b + c
            case 1: r = a * b - c
            case 2: r = a * b + c - T(repeating: 0.5)
            case 3: r = a * c + b * (T(repeating: 1) - c)
            default: throw fault3D(String(format: "combiner operation %d (0x%08X)", word >> 18 & 7, word))
            }
            r *= Float(1 << Int(word >> 21 & 3))
            return r.clamped(lowerBound: T(repeating: 0), upperBound: T(repeating: 1))
        }
        func comp<T: SIMD>(_ v: T, _ bit: Int, _ word: UInt32) -> T where T.Scalar == Float {
            word >> bit & 1 != 0 ? T(repeating: 1) - v : v
        }
        let ca = comp(try colorArg(cb & 31), 15, cb), cbb = comp(try colorArg(cb >> 5 & 31), 16, cb), cc = comp(try colorArg(cb >> 10 & 31), 17, cb)
        let aa = comp(SIMD2(repeating: try alphaArg(ab & 15)), 15, ab), abb = comp(SIMD2(repeating: try alphaArg(ab >> 4 & 15)), 16, ab)
        let ac = comp(SIMD2(repeating: try alphaArg(ab >> 8 & 15)), 17, ab)
        let rgb = try op(ca, cbb, cc, cb), alpha = try op(aa, abb, ac, ab).x
        return SIMD4(rgb.x, rgb.y, rgb.z, alpha)
    }

    // MARK: Raster

    private struct Target {
        var base = 0, pitch = 0, bytes = 4, format: UInt32 = 6, tiled = false
        var endian = 0
        var clip = (left: 0, top: 0, right: 0, bottom: 0)
    }

    private func target() throws -> Target {
        let cntl = reg(0x1C3C)
        guard cntl & 0x1C0 == 0 else { throw fault3D(String(format: "Z, stencil or ROP (RB3D_CNTL 0x%08X)", cntl)) }
        var t = Target()
        t.format = cntl >> 10 & 0xF
        switch t.format { case 3, 4, 15: t.bytes = 2; case 6: t.bytes = 4
        default: throw fault3D(String(format: "colour buffer format %d", t.format)) }
        let fb = reg(0x148), fbStart = (fb & 0xFFFF) << 16
        t.base = Int(reg(0x1C40) &- fbStart)
        let pitch = reg(0x1C48)
        t.pitch = Int(pitch & 0x1FF8) * t.bytes
        t.tiled = pitch & 0x1_0000 != 0
        // COLORENDIAN swaps byte lanes on both destination reads and writes.
        // COLORENDIAN is not applied to the 3D engine's own VRAM writes: Tiger renders with
        // a 32-bit swap and reads the result back by VRAM copy and texture with no swap.
        t.endian = 0
        let tl = reg(0x26C0), wh = reg(0x1C44)
        t.clip = (Int(tl & 0x7FF), Int(tl >> 16 & 0x7FF), Int(wh & 0x7FF), Int(wh >> 16 & 0x7FF))
        return t
    }

    private func triangle(_ a: Vertex, _ b: Vertex, _ c: Vertex) throws {
        let t = try target()
        let pp = reg(0x1C38)
        guard pp & 0x0000_8080 == 0 else { throw fault3D(String(format: "texture unit/stage 3 (PP_CNTL 0x%08X)", pp)) }
        let units = try (0..<3).filter { pp >> (4 + $0) & 1 != 0 }.map { u in
            (slot: u, texture: try texture(u), a: a.tex[u], b: b.tex[u], c: c.tex[u])
        }
        let area = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
        guard area != 0, area.isFinite else { return }
        let center: Float = reg(0x1C4C) & 0x0800_0000 != 0 ? 0.5 : 0
        let minX = max(t.clip.left, Int((min(a.x, b.x, c.x) - center).rounded(.down)))
        let maxX = min(t.clip.right, Int((max(a.x, b.x, c.x) - center).rounded(.up)))
        let minY = max(t.clip.top, Int((min(a.y, b.y, c.y) - center).rounded(.down)))
        let maxY = min(t.clip.bottom, Int((max(a.y, b.y, c.y) - center).rounded(.up)))
        guard minX <= maxX, minY <= maxY else { return }
        let sign: Float = area > 0 ? 1 : -1
        // Edge function and top-left tie-break for edge p->q (opposite vertex r).
        func edge(_ p: Vertex, _ delta: SIMD2<Float>, _ x: Float, _ row: Float) -> Float {
            (row - delta.y * (x - p.x)) * sign
        }
        func owns(_ p: Vertex, _ q: Vertex) -> Bool {
            let dy = (q.y - p.y) * sign, dx = (q.x - p.x) * sign
            return dy < 0 || (dy == 0 && dx > 0)
        }
        let ownA = owns(b, c), ownB = owns(c, a), ownC = owns(a, b)
        let deltaA = SIMD2(c.x - b.x, c.y - b.y)
        let deltaB = SIMD2(a.x - c.x, a.y - c.y)
        let deltaC = SIMD2(b.x - a.x, b.y - a.y)
        var cache: [UInt32: Int] = [:]
        let blend = reg(0x1C3C) & 1 != 0, blendCntl = reg(0x1C20)
        let mask: UInt32 = reg(0x1C3C) & 2 != 0 ? reg(0x1D84) : 0xFFFF_FFFF
        let alphaTest = pp & 0x80_0000 != 0, misc = reg(0x1C14)
        let ref = Float(misc & 255) / 255
        let enabledStages: [Int] = (0..<3).filter { (stage: Int) -> Bool in (pp >> (12 + stage)) & 1 != 0 }
        let stages = enabledStages.map { (stage: Int) -> (UInt32, UInt32, SIMD4<Float>) in
            let base = 0x1C60 + stage * 0x18
            return (reg(base), reg(base + 4), unpackARGB(reg(base + 8)))
        }
        let inverse = 1 / (area * sign)
        if let gpu = metal3D, t.format == 6,
           gpu.hasPendingWork   // joining queued work avoids a flush, so size no longer matters
               || (maxX - minX + 1) * (maxY - minY + 1) >= (units.isEmpty ? metal3DMinimumPixels : metal3DMinimumTexturedPixels),
           !blend || [blendCntl >> 16 & 63, blendCntl >> 24 & 63].allSatisfy({ (32...42).contains($0) }),
           let texturing = metalTexturing(units.map { ($0.slot, $0.texture, $0.a, $0.b, $0.c) }, stages, t, minY, maxY) {
            var e = MetalRadeon3D.Edges()
            e.ax = a.x; e.ay = a.y; e.bx = b.x; e.by = b.y; e.cx = c.x; e.cy = c.y
            e.center = center; e.sign = sign; e.inverse = inverse
            e.dAx = deltaA.x; e.dAy = deltaA.y; e.dBx = deltaB.x; e.dBy = deltaB.y; e.dCx = deltaC.x; e.dCy = deltaC.y
            e.ref = ref; e.ca = a.color; e.cb = b.color; e.cc = c.color
            var s = MetalRadeon3D.Setup()
            s.minX = Int32(minX); s.minY = Int32(minY)
            s.width = Int32(maxX - minX + 1); s.height = Int32(maxY - minY + 1)
            s.pitch = Int32(t.pitch); s.tiled = t.tiled ? 1 : 0; s.endian = Int32(t.endian)
            s.blend = blend ? 1 : 0; s.blendCntl = blendCntl; s.mask = mask
            s.alphaTest = alphaTest ? 1 : 0; s.alphaOp = Int32(misc >> 8 & 7)
            s.ownA = ownA ? 1 : 0; s.ownB = ownB ? 1 : 0; s.ownC = ownC ? 1 : 0
            s.base = Int64(t.base); s.vramSize = Int64(Self.vramSize)
            gpu.draw(e, s, texturing)
            drawCount &+= 1
            return
        }
        syncMetal("triangle on CPU")   // the CPU raster reads and writes VRAM
        var texels = [SIMD4<Float>](repeating: SIMD4(0, 0, 0, 1), count: 3)
        for y in minY...maxY {
            let py = Float(y) + center
            let rowA = deltaA.x * (py - b.y), rowB = deltaB.x * (py - c.y), rowC = deltaC.x * (py - a.y)
            for x in minX...maxX {
                let px = Float(x) + center
                let w0 = edge(b, deltaA, px, rowA), w1 = edge(c, deltaB, px, rowB), w2 = edge(a, deltaC, px, rowC)
                guard w0 > 0 || (w0 == 0 && ownA), w1 > 0 || (w1 == 0 && ownB), w2 > 0 || (w2 == 0 && ownC) else { continue }
                let l0 = w0 * inverse, l1 = w1 * inverse, l2 = 1 - l0 - l1
                let diffuse = a.color * l0 + b.color * l1 + c.color * l2
                for unit in units {
                    texels[unit.slot] = try sample(unit.texture, unit.a * l0 + unit.b * l1 + unit.c * l2, cache: &cache)
                }
                var color = diffuse
                for s in stages { color = try combine(stage: s, current: color, diffuse: diffuse, textures: texels) }
                if alphaTest && !passes(color.w, ref, misc >> 8 & 7) { continue }
                try writePixel(t, x, y, color, blend: blend, blendCntl: blendCntl, mask: mask)
            }
        }
        drawCount &+= 1
    }

    /// GPU setup for the enabled texture units and combiner stages, or nil when the CPU
    /// must draw: a texture not wholly in VRAM (AGP/GART), a texture overlapping the
    /// target rows being drawn (parallel reads would see partial writes), or a combiner
    /// argument/operation the CPU path reports as a fault.
    private func metalTexturing(_ units: [(Int, Texture, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)],
                                _ stages: [(UInt32, UInt32, SIMD4<Float>)], _ t: Target,
                                _ minY: Int, _ maxY: Int) -> MetalRadeon3D.Texturing? {
        var g = MetalRadeon3D.Texturing()
        let rows = t.tiled ? (minY / 8 * 8, (maxY / 8 + 1) * 8) : (minY, maxY + 1)
        let targetStart = t.base + rows.0 * t.pitch, targetEnd = t.base + rows.1 * t.pitch
        var tex = [g.tex.0, g.tex.1, g.tex.2]
        var ta = [g.ta.0, g.ta.1, g.ta.2], tb = ta, tc = ta
        for (slot, x, a, b, c) in units {
            guard x.base >= x.fbStart, x.pitch > 0 else { return nil }
            let offset = Int(x.base - x.fbStart)
            let last = (x.height - 1) * x.pitch + x.width * x.bytes
            let bound = x.tiled && x.pitch % 256 == 0 ? ((last - 1) / x.pitch / 8 + 1) * 8 * x.pitch : last
            guard offset + bound <= Self.vramSize, Int(x.base) + bound - 1 <= Int(x.fbTop),
                  offset >= targetEnd || offset + bound <= targetStart else { return nil }
            var d = MetalRadeon3D.Tex()
            d.offset = Int64(offset)
            d.width = Int32(x.width); d.height = Int32(x.height); d.pitch = Int32(x.pitch)
            d.format = Int32(x.format); d.bytes = Int32(x.bytes); d.tiled = x.tiled ? 1 : 0
            d.endian = Int32(x.endian); d.formatEndian = Int32(x.formatEndian)
            d.clampS = Int32(x.clampS); d.clampT = Int32(x.clampT); d.linear = x.linear ? 1 : 0
            d.nonParametric = x.nonParametric ? 1 : 0; d.perspective = x.perspective ? 1 : 0
            d.alphaInMap = x.alphaInMap ? 1 : 0; d.border = x.border
            tex[slot] = d
            ta[slot] = SIMD4(a, 0); tb[slot] = SIMD4(b, 0); tc[slot] = SIMD4(c, 0)
            g.enabled |= 1 << slot
        }
        let colorArgs: Set<UInt32> = [0, 2, 3, 4, 5, 8, 9, 10, 11, 12, 13, 14, 15], alphaArgs: Set<UInt32> = [0, 1, 2, 4, 5, 6, 7]
        var list = [g.stages.0, g.stages.1, g.stages.2]
        for (k, (cb, ab, factor)) in stages.enumerated() {
            guard cb >> 18 & 7 <= 3, ab >> 18 & 7 <= 3,
                  [cb & 31, cb >> 5 & 31, cb >> 10 & 31].allSatisfy(colorArgs.contains),
                  [ab & 15, ab >> 4 & 15, ab >> 8 & 15].allSatisfy(alphaArgs.contains) else { return nil }
            list[k] = MetalRadeon3D.Stage(factor: factor, cb: cb, ab: ab)
        }
        g.stageCount = Int32(stages.count)
        g.tex = (tex[0], tex[1], tex[2]); g.stages = (list[0], list[1], list[2])
        g.ta = (ta[0], ta[1], ta[2]); g.tb = (tb[0], tb[1], tb[2]); g.tc = (tc[0], tc[1], tc[2])
        // A non-nil result is always drawn: record what the GPU will read and write.
        metal3D?.touch(max(0, targetStart), targetEnd + t.pitch)
        for (_, x, _, _, _) in units {
            let offset = Int(x.base - x.fbStart)
            metal3D?.touch(offset, offset + x.height * x.pitch + 8 * x.pitch + x.width * x.bytes)
        }
        return g
    }

    private func passes(_ a: Float, _ ref: Float, _ op: UInt32) -> Bool {
        switch op {
        case 0: return false
        case 1: return a < ref
        case 2: return a <= ref
        case 3: return a == ref
        case 4: return a >= ref
        case 5: return a > ref
        case 6: return a != ref
        default: return true
        }
    }

    private func writePixel(_ t: Target, _ x: Int, _ y: Int, _ src: SIMD4<Float>, blend: Bool, blendCntl: UInt32, mask: UInt32) throws {
        var relative = y * t.pitch + x * t.bytes
        if t.tiled { relative = Self.macroTiled(relative & ~3, pitch: t.pitch) | relative & 3 }
        let linear = t.base + relative
        guard linear >= 0, linear + t.bytes <= Self.vramSize else { return }
        var old: UInt32 = 0
        let pixelMask: UInt32 = t.bytes == 4 ? .max : 0xFFFF
        if blend || mask & pixelMask != pixelMask {
            if t.bytes == 4 && t.endian == 0 && linear & 3 == 0 {
                old = UInt32(littleEndian: UnsafeRawPointer(vram + linear).loadUnaligned(as: UInt32.self))
            } else {
                for k in 0..<t.bytes { old |= UInt32(vram[(linear + k) ^ t.endian]) << (8 * k) }
            }
        }
        var out = src
        if blend {
            func f(_ v: UInt32, _ bits: UInt32) -> Float { Float(v) / Float((1 << bits) - 1) }
            let dst: SIMD4<Float>
            switch t.format {
            case 3: dst = SIMD4(f(old >> 10 & 31, 5), f(old >> 5 & 31, 5), f(old & 31, 5), old & 0x8000 != 0 ? 1 : 0)
            case 4: dst = SIMD4(f(old >> 11 & 31, 5), f(old >> 5 & 63, 6), f(old & 31, 5), 1)
            case 15: dst = SIMD4(f(old >> 8 & 15, 4), f(old >> 4 & 15, 4), f(old & 15, 4), f(old >> 12 & 15, 4))
            default: dst = unpackARGB(old)
            }
            func factor(_ code: UInt32) throws -> SIMD4<Float> {
                switch code {
                case 32: return .zero
                case 33: return SIMD4(repeating: 1)
                case 34: return src
                case 35: return SIMD4(repeating: 1) - src
                case 36: return dst
                case 37: return SIMD4(repeating: 1) - dst
                case 38: return SIMD4(repeating: src.w)
                case 39: return SIMD4(repeating: 1 - src.w)
                case 40: return SIMD4(repeating: dst.w)
                case 41: return SIMD4(repeating: 1 - dst.w)
                case 42: let s = min(src.w, 1 - dst.w); return SIMD4(s, s, s, 1)
                default: throw fault3D(String(format: "blend factor %d (RB3D_BLENDCNTL 0x%08X)", code, blendCntl))
                }
            }
            let s = src * (try factor(blendCntl >> 16 & 63)), d = dst * (try factor(blendCntl >> 24 & 63))
            out = blendCntl >> 12 & 2 != 0 ? s - d : s + d
        }
        out = out.clamped(lowerBound: .zero, upperBound: SIMD4(repeating: 1))
        func q(_ v: Float, _ bits: UInt32) -> UInt32 { UInt32((v * Float((1 << bits) - 1)).rounded()) }
        var value: UInt32
        switch t.format {
        case 3: value = (out.w >= 0.5 ? 0x8000 : 0) | q(out.x, 5) << 10 | q(out.y, 5) << 5 | q(out.z, 5)
        case 4: value = q(out.x, 5) << 11 | q(out.y, 6) << 5 | q(out.z, 5)
        case 15: value = q(out.w, 4) << 12 | q(out.x, 4) << 8 | q(out.y, 4) << 4 | q(out.z, 4)
        default: value = q(out.w, 8) << 24 | q(out.x, 8) << 16 | q(out.y, 8) << 8 | q(out.z, 8)
        }
        value = (value & mask) | (old & ~mask)
        if t.bytes == 4 && t.endian == 0 && linear & 3 == 0 {
            UnsafeMutableRawPointer(vram + linear).storeBytes(of: value.littleEndian, as: UInt32.self)
        } else {
            for k in 0..<t.bytes { vram[(linear + k) ^ t.endian] = UInt8(truncatingIfNeeded: value >> (8 * k)) }
        }
    }
}
