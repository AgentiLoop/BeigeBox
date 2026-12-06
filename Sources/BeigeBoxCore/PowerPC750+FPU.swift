import Foundation

/// PowerPC floating-point unit (MPCFPE32B chapters 3 and 4; MPC750UM 2.3.4).
/// FPRs hold IEEE double bit patterns. Arithmetic uses host IEEE-754 with
/// round-to-nearest; FPSCR records FPRF, FPCC, FX and the common exception
/// flags (ZX, VX* for invalid operations, OX/UX/XX/FI/FR approximately).
/// Enabled FP exceptions (FE0/FE1) are not delivered.
extension PowerPC750 {
    @inline(__always) func f(_ r: Int) -> Double { Double(bitPattern: fpr[r]) }
    @inline(__always) func setF(_ r: Int, _ value: Double) { fpr[r] = value.bitPattern }

    func requireFP() throws { if msr & Self.msrFP == 0 { throw PPCInterrupt.fpUnavailable } }

    func floatingLoadStore(_ i: UInt32, op: UInt32, d: Int, a: Int, ea: UInt32) throws {
        try requireFP()
        let update = op & 1 != 0
        if update && a == 0 { throw PPCInterrupt.program(0x80000) }
        if ea & 3 != 0 { throw PPCInterrupt.alignment(dar: ea, dsisr: alignmentDSISR(i)) }
        switch op {
        case 48, 49: fpr[d] = Self.singleToDouble(try load(ea, 4))
        case 50, 51: fpr[d] = UInt64(try load(ea, 4)) << 32 | UInt64(try load(ea &+ 4, 4))
        case 52, 53: try store(ea, 4, Self.doubleToSingle(fpr[d]))
        default:
            try store(ea, 4, UInt32(fpr[d] >> 32))
            try store(ea &+ 4, 4, UInt32(truncatingIfNeeded: fpr[d]))
        }
        if update { gpr[a] = ea }
    }

    func floatingIndexed(_ i: UInt32, xo: Int, d: Int, a: Int, ea: UInt32) throws {
        try requireFP()
        let update = [567, 631, 695, 759].contains(xo)
        if update && a == 0 { throw PPCInterrupt.program(0x80000) }
        if ea & 3 != 0 { throw PPCInterrupt.alignment(dar: ea, dsisr: alignmentDSISR(i)) }
        switch xo {
        case 535, 567: fpr[d] = Self.singleToDouble(try load(ea, 4))
        case 599, 631: fpr[d] = UInt64(try load(ea, 4)) << 32 | UInt64(try load(ea &+ 4, 4))
        case 663, 695: try store(ea, 4, Self.doubleToSingle(fpr[d]))
        case 983: try store(ea, 4, UInt32(truncatingIfNeeded: fpr[d])) // stfiwx
        default:
            try store(ea, 4, UInt32(fpr[d] >> 32))
            try store(ea &+ 4, 4, UInt32(truncatingIfNeeded: fpr[d]))
        }
        if update { gpr[a] = ea }
    }

    /// MPCFPE32B D.6: exact single → double conversion including denormals/NaNs.
    static func singleToDouble(_ word: UInt32) -> UInt64 {
        let sign = UInt64(word >> 31) << 63
        let exponent = (word >> 23) & 0xFF
        var fraction = UInt64(word & 0x7F_FFFF)
        if exponent == 0xFF { return sign | 0x7FF0_0000_0000_0000 | fraction << 29 }
        if exponent == 0 {
            if fraction == 0 { return sign }
            var e: Int64 = 1 - 127
            while fraction & 0x80_0000 == 0 { fraction <<= 1; e -= 1 }
            fraction &= 0x7F_FFFF
            return sign | UInt64(e + 1023) << 52 | fraction << 29
        }
        return sign | UInt64(Int64(exponent) - 127 + 1023) << 52 | fraction << 29
    }

    /// stfs conversion; NaN payloads are truncated, others rounded to single.
    static func doubleToSingle(_ bits: UInt64) -> UInt32 {
        let value = Double(bitPattern: bits)
        if value.isNaN {
            return UInt32(bits >> 32) & 0x8000_0000 | 0x7F80_0000 | UInt32((bits >> 29) & 0x7F_FFFF) | 0x40_0000 & UInt32((bits >> 29) & 0x40_0000)
        }
        return Float(value).bitPattern
    }

    private func roundSingle(_ value: Double) -> Double { Double(Float(value)) }

    /// FPRF classification (MPCFPE32B Table 2-4) and FPCC.
    private func setFPRF(_ value: Double) {
        let fprf: UInt32
        if value.isNaN { fprf = 0x11 }
        else if value.isInfinite { fprf = value < 0 ? 0x09 : 0x05 }
        else if value == 0 { fprf = value.sign == .minus ? 0x12 : 0x02 }
        else if value.isSubnormal { fprf = value < 0 ? 0x18 : 0x14 }
        else { fprf = value < 0 ? 0x08 : 0x04 }
        fpscr = (fpscr & ~0x0001_F000) | fprf << 12
    }

    private func raise(_ bits: UInt32) {
        let newBits = bits & ~fpscr
        fpscr |= bits
        if newBits & 0x1FF8_0700 != 0 || newBits & 0x7000_0000 != 0 { fpscr |= 0x8000_0000 }
        // VX summary.
        if fpscr & 0x01F8_0700 != 0 { fpscr |= 0x2000_0000 }
    }

    private func checkInvalid(_ result: Double, _ inputs: [Double], kind: UInt32) {
        if inputs.contains(where: { $0.isSignalingNaN }) { raise(0x0100_0000) } // VXSNAN
        if result.isNaN && !inputs.contains(where: { $0.isNaN }) { raise(kind) }
    }

    private func finish(_ i: UInt32, _ d: Int, _ value: Double, single: Bool) {
        var result = single ? roundSingle(value) : value
        if result.isNaN { result = Double(bitPattern: result.bitPattern | 0x0008_0000_0000_0000) }
        if result.isInfinite && !(value.isInfinite) { raise(0x1000_0000) } // OX
        setF(d, result)
        setFPRF(result)
        if i & 1 != 0 { setField(1, fpscr >> 28) }
    }

    func floatingSingle(_ i: UInt32) throws {
        try requireFP()
        let d = Int((i >> 21) & 31), a = Int((i >> 16) & 31), b = Int((i >> 11) & 31), c = Int((i >> 6) & 31)
        let fa = f(a), fb = f(b), fc = f(c)
        switch (i >> 1) & 31 {
        case 18:
            if fb == 0 && !fa.isNaN && fa != 0 { raise(0x0400_0000) }
            let r = fa / fb; checkInvalid(r, [fa, fb], kind: fa == 0 ? 0x0020_0000 : 0x0040_0000); finish(i, d, r, single: true)
        case 20: let r = fa - fb; checkInvalid(r, [fa, fb], kind: 0x0080_0000); finish(i, d, r, single: true)
        case 21: let r = fa + fb; checkInvalid(r, [fa, fb], kind: 0x0080_0000); finish(i, d, r, single: true)
        case 24:
            if fb == 0 { raise(0x0400_0000) }
            finish(i, d, 1.0 / fb, single: true) // fres: exact reciprocal satisfies the estimate bound
        case 25: let r = fa * fc; checkInvalid(r, [fa, fc], kind: 0x0010_0000); finish(i, d, r, single: true)
        case 28, 29, 30, 31:
            let product = (i >> 1) & 1 == 0 ? (-fb).addingProduct(fa, fc) : fb.addingProduct(fa, fc)
            checkInvalid(product, [fa, fb, fc], kind: 0x0080_0000)
            finish(i, d, (i >> 1) & 31 >= 30 && !product.isNaN ? -product : product, single: true)
        default: throw PPCInterrupt.program(0x80000)
        }
    }

    func floatingDouble(_ i: UInt32) throws {
        try requireFP()
        let d = Int((i >> 21) & 31), a = Int((i >> 16) & 31), b = Int((i >> 11) & 31), c = Int((i >> 6) & 31)
        let fa = f(a), fb = f(b), fc = f(c)
        let short = (i >> 1) & 31
        if short >= 18 && short != 22 && short != 24 && short != 27 && short != 19 {
            switch short {
            case 18:
                if fb == 0 && !fa.isNaN && fa != 0 { raise(0x0400_0000) }
                let r = fa / fb; checkInvalid(r, [fa, fb], kind: fa == 0 ? 0x0020_0000 : 0x0040_0000); finish(i, d, r, single: false)
            case 20: let r = fa - fb; checkInvalid(r, [fa, fb], kind: 0x0080_0000); finish(i, d, r, single: false)
            case 21: let r = fa + fb; checkInvalid(r, [fa, fb], kind: 0x0080_0000); finish(i, d, r, single: false)
            case 23: // fsel: no FPSCR/FPRF update
                setF(d, (fa >= 0 && !fa.isNaN) ? fc : fb)
                if i & 1 != 0 { setField(1, fpscr >> 28) }
            case 25: let r = fa * fc; checkInvalid(r, [fa, fc], kind: 0x0010_0000); finish(i, d, r, single: false)
            case 26:
                if fb == 0 { raise(0x0400_0000) }
                if fb < 0 { raise(0x0000_0200) } // VXSQRT
                finish(i, d, 1.0 / fb.squareRoot(), single: false)
            default:
                let product = short & 1 == 0 ? (-fb).addingProduct(fa, fc) : fb.addingProduct(fa, fc)
                checkInvalid(product, [fa, fb, fc], kind: 0x0080_0000)
                finish(i, d, short >= 30 && !product.isNaN ? -product : product, single: false)
            }
            return
        }
        switch (i >> 1) & 1023 {
        case 0, 32: // fcmpu, fcmpo
            let field = d >> 2
            let code: UInt32 = fa.isNaN || fb.isNaN ? 1 : (fa < fb ? 8 : (fa > fb ? 4 : 2))
            fpscr = (fpscr & ~0xF000) | code << 12
            setField(field, code)
            if fa.isSignalingNaN || fb.isSignalingNaN { raise(0x0100_0000) }
            else if (i >> 1) & 1023 == 32 && code == 1 { raise(0x0008_0000) } // VXVC
        case 12: finish(i, d, fb, single: true) // frsp
        case 14, 15: // fctiw, fctiwz
            let mode = (i >> 1) & 1023 == 15 ? 1 : fpscr & 3
            var result: UInt32
            if fb.isNaN { result = 0x8000_0000; raise(0x0000_0100 | (fb.isSignalingNaN ? 0x0100_0000 : 0)) }
            else {
                let rounded: Double
                switch mode {
                case 0: rounded = fb.rounded(.toNearestOrEven)
                case 1: rounded = fb.rounded(.towardZero)
                case 2: rounded = fb.rounded(.up)
                default: rounded = fb.rounded(.down)
                }
                if rounded > 2147483647 { result = 0x7FFF_FFFF; raise(0x0000_0100) }
                else if rounded < -2147483648 { result = 0x8000_0000; raise(0x0000_0100) }
                else { result = UInt32(bitPattern: Int32(rounded)); if rounded != fb { raise(0x0200_0000) } }
            }
            fpr[d] = 0xFFF8_0000_0000_0000 | UInt64(result)
            if i & 1 != 0 { setField(1, fpscr >> 28) }
        case 38: fpscr |= 0x8000_0000 >> UInt32(d); if i & 1 != 0 { setField(1, fpscr >> 28) } // mtfsb1
        case 70: fpscr &= ~(0x8000_0000 >> UInt32(d)); if i & 1 != 0 { setField(1, fpscr >> 28) } // mtfsb0
        case 40: fpr[d] = fpr[b] ^ 0x8000_0000_0000_0000; if i & 1 != 0 { setField(1, fpscr >> 28) }
        case 72: fpr[d] = fpr[b]; if i & 1 != 0 { setField(1, fpscr >> 28) }
        case 136: fpr[d] = fpr[b] | 0x8000_0000_0000_0000; if i & 1 != 0 { setField(1, fpscr >> 28) }
        case 264: fpr[d] = fpr[b] & ~0x8000_0000_0000_0000; if i & 1 != 0 { setField(1, fpscr >> 28) }
        case 64: // mcrfs
            let shift = UInt32(28 - (a >> 2) * 4)
            let bits = (fpscr >> shift) & 15
            setField(d >> 2, bits)
            fpscr &= ~((bits & 0x9FF8_0700 >> shift) << shift & 0x9FF8_0700)
        case 134: // mtfsfi
            let shift = UInt32(28 - (d >> 2) * 4)
            fpscr = (fpscr & ~(15 << shift)) | ((i >> 12) & 15) << shift
            if i & 1 != 0 { setField(1, fpscr >> 28) }
        case 583: fpr[d] = 0xFFF8_0000_0000_0000 | UInt64(fpscr); if i & 1 != 0 { setField(1, fpscr >> 28) }
        case 711: // mtfsf
            let fields = (i >> 17) & 255
            var mask: UInt32 = 0
            for k in 0..<8 where fields & (0x80 >> UInt32(k)) != 0 { mask |= 0xF000_0000 >> UInt32(k * 4) }
            fpscr = (fpscr & ~mask) | (UInt32(truncatingIfNeeded: fpr[b]) & mask)
            if fpscr & 0x01F8_0700 != 0 { fpscr |= 0x2000_0000 } else { fpscr &= ~0x2000_0000 }
            if i & 1 != 0 { setField(1, fpscr >> 28) }
        default: throw PPCInterrupt.program(0x80000)
        }
    }
}
