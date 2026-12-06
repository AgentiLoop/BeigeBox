import Foundation

/// Original, instruction-at-a-time, 32-bit PowerPC interpreter.
/// Reference: Motorola MPCFPE32B ch. 8 and MPC750UM ch. 2/4.
/// This bring-up core supports BAT translation, not page tables, FPU, or exceptions.
public final class PowerPC750 {
    public var gpr = [UInt32](repeating: 0, count: 32)
    public var pc: UInt32 = 0xFFF0_0100
    public var cr: UInt32 = 0
    public var xer: UInt32 = 0
    public var lr: UInt32 = 0
    public var ctr: UInt32 = 0
    public var msr: UInt32 = 0x40
    public private(set) var timeBase: UInt64 = 0
    public private(set) var retired: UInt64 = 0
    public private(set) var lastInstruction: UInt32 = 0
    public let bus: MemoryBus
    private var spr: [Int: UInt32] = [18: 0, 19: 0, 22: 0xFFFF_FFFF, 25: 0,
                                     26: 0, 27: 0, 272: 0, 273: 0, 274: 0, 275: 0,
                                     1008: 0, 1010: 0, 1013: 0, 1017: 0]
    private var segments = [UInt32](repeating: 0, count: 16)
    private var reservation: (address: UInt32, generation: UInt64)?
    private static let carry: UInt32 = 0x2000_0000
    private static let overflow: UInt32 = 0x4000_0000
    private static let summaryOverflow: UInt32 = 0x8000_0000

    public init(bus: MemoryBus) { self.bus = bus }

    @discardableResult
    public func step() throws -> UInt32 {
        guard msr & 0x4001 == 0 else {
            throw stop(0, "User mode or little-endian execution is not implemented")
        }
        guard pc & 3 == 0 else { throw stop(0, "Unaligned instruction address") }
        let instruction = try fetchInstruction()
        lastInstruction = instruction
        let op = instruction >> 26
        let d = Int((instruction >> 21) & 31)
        let a = Int((instruction >> 16) & 31)
        let b = Int((instruction >> 11) & 31)
        let uimm = instruction & 0xFFFF
        let simm = Self.signExtend(uimm, bits: 16)
        let base = a == 0 ? 0 : gpr[a]
        var next = pc &+ 4

        switch op {
        case 3: // twi
            if trapCondition(UInt32(d), gpr[a], simm) { throw stop(instruction, "Trap exception not implemented") }
        case 7: gpr[d] = gpr[a] &* simm // mulli
        case 8: gpr[d] = add(~gpr[a], simm, carryIn: 1, setCarry: true) // subfic
        case 10, 11:
            guard instruction & 0x0020_0000 == 0 else { throw stop(instruction, "64-bit compare") }
            compare(gpr[a], op == 10 ? uimm : simm, field: d >> 2, signed: op == 11)
        case 12, 13:
            gpr[d] = add(gpr[a], simm, setCarry: true)
            if op == 13 { record(gpr[d]) }
        case 14: gpr[d] = base &+ simm
        case 15: gpr[d] = base &+ (simm << 16)
        case 16:
            let taken = branchCondition(bo: d, bi: a)
            if instruction & 1 != 0 { lr = next }
            if taken {
                let displacement = Self.signExtend(instruction & 0xFFFC, bits: 16)
                next = instruction & 2 == 0 ? pc &+ displacement : displacement
            }
        case 17: throw stop(instruction, "System-call exception not implemented")
        case 18:
            let displacement = Self.signExtend(instruction & 0x03FF_FFFC, bits: 26)
            if instruction & 1 != 0 { lr = next }
            next = instruction & 2 == 0 ? pc &+ displacement : displacement
        case 19: try group19(instruction, next: &next)
        case 20, 21, 23:
            let shift = op == 23 ? Int(gpr[b] & 31) : b
            let mask = Self.mask(begin: Int((instruction >> 6) & 31), end: Int((instruction >> 1) & 31))
            let rotated = Self.rotate(gpr[d], by: shift)
            gpr[a] = op == 20 ? (gpr[a] & ~mask) | (rotated & mask) : rotated & mask
            if instruction & 1 != 0 { record(gpr[a]) }
        case 24: gpr[a] = gpr[d] | uimm
        case 25: gpr[a] = gpr[d] | (uimm << 16)
        case 26: gpr[a] = gpr[d] ^ uimm
        case 27: gpr[a] = gpr[d] ^ (uimm << 16)
        case 28: gpr[a] = gpr[d] & uimm; record(gpr[a])
        case 29: gpr[a] = gpr[d] & (uimm << 16); record(gpr[a])
        case 31: try group31(instruction)
        case 32...45:
            let width: Int = [32, 33, 36, 37].contains(op) ? 4 : ([34, 35, 38, 39].contains(op) ? 1 : 2)
            let store = [36, 37, 38, 39, 44, 45].contains(op)
            let update = op & 1 != 0
            try transfer(instruction, register: d, base: a, address: base &+ simm,
                         width: width, store: store, update: update, signed: op == 42 || op == 43)
        case 46, 47:
            let address = base &+ simm
            try aligned(address, width: 4, instruction: instruction)
            if op == 46 && a >= d { throw stop(instruction, "Invalid lmw base register") }
            for r in d..<32 {
                let ea = address &+ UInt32((r - d) * 4)
                if op == 46 { gpr[r] = try readData(ea) }
                else { try writeData(ea, value: gpr[r]) }
            }
        default: throw stop(instruction, "Unsupported primary opcode \(op)")
        }
        pc = next
        retired &+= 1
        timeBase &+= 1 // Diagnostic time only; not a modeled bus clock.
        return instruction
    }

    private func group19(_ i: UInt32, next: inout UInt32) throws {
        let xo = (i >> 1) & 1023
        let d = Int((i >> 21) & 31), a = Int((i >> 16) & 31), b = Int((i >> 11) & 31)
        switch xo {
        case 0:
            let source = (cr >> (28 - (a >> 2) * 4)) & 15
            setField(d >> 2, source)
        case 16, 528:
            if xo == 528 && d & 4 == 0 { throw stop(i, "bcctr may not decrement CTR") }
            let target = (xo == 16 ? lr : ctr) & ~3
            let taken = branchCondition(bo: d, bi: a)
            if i & 1 != 0 { lr = next }
            if taken { next = target }
        case 50: throw stop(i, "Return-from-interrupt not implemented")
        case 150: break // isync: execution is already serial and memory is coherent.
        case 33, 129, 193, 225, 257, 289, 417, 449:
            let left = crBit(a), right = crBit(b)
            let result: Bool
            switch xo {
            case 33: result = !(left || right)
            case 129: result = left && !right
            case 193: result = left != right
            case 225: result = !(left && right)
            case 257: result = left && right
            case 289: result = left == right
            case 417: result = left || !right
            default: result = left || right
            }
            let bit = UInt32(1) << (31 - d)
            cr = result ? cr | bit : cr & ~bit
        default: throw stop(i, "Unsupported opcode 19 XO \(xo)")
        }
    }

    private func group31(_ i: UInt32) throws {
        let d = Int((i >> 21) & 31), a = Int((i >> 16) & 31), b = Int((i >> 11) & 31)
        let xo = Int((i >> 1) & 1023)
        let x = gpr[a], y = gpr[b], s = gpr[d]
        let ea = (a == 0 ? 0 : x) &+ y
        let rc = i & 1 != 0
        // XO-form arithmetic uses bit 21 as OE rather than part of the opcode.
        let arithmetic = xo & 511
        if [8, 10, 40, 104, 136, 138, 200, 202, 232, 234, 235, 266, 459, 491].contains(arithmetic) {
            let oe = xo & 512 != 0
            let carryIn: UInt32 = xer & Self.carry == 0 ? 0 : 1
            let result: UInt32
            switch arithmetic {
            case 8: result = add(~x, y, carryIn: 1, setCarry: true, setOverflow: oe)
            case 10: result = add(x, y, setCarry: true, setOverflow: oe)
            case 40: result = add(~x, y, carryIn: 1, setOverflow: oe)
            case 104: result = add(~x, 0, carryIn: 1, setOverflow: oe)
            case 136: result = add(~x, y, carryIn: carryIn, setCarry: true, setOverflow: oe)
            case 138: result = add(x, y, carryIn: carryIn, setCarry: true, setOverflow: oe)
            case 200: result = add(~x, 0, carryIn: carryIn, setCarry: true, setOverflow: oe)
            case 202: result = add(x, 0, carryIn: carryIn, setCarry: true, setOverflow: oe)
            case 232: result = add(~x, .max, carryIn: carryIn, setCarry: true, setOverflow: oe)
            case 234: result = add(x, .max, carryIn: carryIn, setCarry: true, setOverflow: oe)
            case 235:
                let product = Int64(Int32(bitPattern: x)) * Int64(Int32(bitPattern: y))
                result = UInt32(truncatingIfNeeded: product)
                if oe { setOverflow(product < Int64(Int32.min) || product > Int64(Int32.max)) }
            case 266: result = add(x, y, setOverflow: oe)
            case 459, 491:
                let signed = arithmetic == 491
                let invalid = y == 0 || (signed && x == 0x8000_0000 && y == 0xFFFF_FFFF)
                if invalid { throw stop(i, "Undefined integer division result") }
                result = signed ? UInt32(bitPattern: Int32(bitPattern: x) / Int32(bitPattern: y)) : x / y
                if oe { setOverflow(false) }
            default: throw stop(i, "Arithmetic decode error")
            }
            gpr[d] = result
            if rc { record(result) }
            return
        }
        switch xo {
        case 0, 32:
            guard i & 0x0020_0000 == 0 else { throw stop(i, "64-bit compare") }
            compare(x, y, field: d >> 2, signed: xo == 0)
        case 4:
            if trapCondition(UInt32(d), x, y) { throw stop(i, "Trap exception not implemented") }
        case 11, 75:
            if xo == 11 { gpr[d] = UInt32((UInt64(x) * UInt64(y)) >> 32) }
            else { gpr[d] = UInt32(truncatingIfNeeded: (Int64(Int32(bitPattern: x)) * Int64(Int32(bitPattern: y))) >> 32) }
            if rc { record(gpr[d]) }
        case 19: gpr[d] = cr
        case 20:
            try aligned(ea, width: 4, instruction: i)
            let physical = try translate(ea, instruction: false, write: false)
            guard UInt64(physical) + 4 <= UInt64(bus.ram.count) else { throw stop(i, "lwarx outside RAM") }
            gpr[d] = try bus.read(physical)
            reservation = (physical, bus.writeGeneration)
        case 150:
            guard rc else { throw stop(i, "stwcx requires Rc=1") }
            try aligned(ea, width: 4, instruction: i)
            let physical = try translate(ea, instruction: false, write: true)
            let success = reservation?.address == physical && reservation?.generation == bus.writeGeneration
            if success { try bus.write(physical, value: s) }
            reservation = nil
            setField(0, (success ? 2 : 0) | ((xer >> 31) & 1))
        case 23, 55, 87, 119, 151, 183, 215, 247, 279, 311, 343, 375, 407, 439:
            let store = [151, 183, 215, 247, 407, 439].contains(xo)
            let width = [87, 119, 215, 247].contains(xo) ? 1 : ([279, 311, 343, 375, 407, 439].contains(xo) ? 2 : 4)
            try transfer(i, register: d, base: a, address: ea, width: width, store: store,
                         update: xo & 32 != 0, signed: xo == 343 || xo == 375)
        case 24, 26, 28, 60, 124, 284, 316, 412, 444, 476, 536, 792, 824, 922, 954:
            var result: UInt32
            let shift = Int(y & 63)
            switch xo {
            case 24: result = shift >= 32 ? 0 : s << shift
            case 26: result = UInt32(s.leadingZeroBitCount)
            case 28: result = s & y
            case 60: result = s & ~y
            case 124: result = ~(s | y)
            case 284: result = ~(s ^ y)
            case 316: result = s ^ y
            case 412: result = s | ~y
            case 444: result = s | y
            case 476: result = ~(s & y)
            case 536: result = shift >= 32 ? 0 : s >> shift
            case 792, 824:
                let count = xo == 824 ? b : shift
                result = UInt32(bitPattern: Int32(bitPattern: s) >> min(count, 31))
                let lost = count >= 32 ? s != 0 : (count > 0 && s & ((UInt32(1) << count) - 1) != 0)
                setCarry(s & 0x8000_0000 != 0 && lost)
            case 922: result = Self.signExtend(s & 0xFFFF, bits: 16)
            default: result = Self.signExtend(s & 0xFF, bits: 8)
            }
            gpr[a] = result
            if rc { record(result) }
        case 83: gpr[d] = msr
        case 144:
            let fields = (i >> 12) & 255
            for field in 0..<8 where fields & (UInt32(0x80) >> field) != 0 {
                setField(field, (s >> (28 - field * 4)) & 15)
            }
        case 146: msr = s
        case 210: segments[a & 15] = s
        case 242: segments[Int(y >> 28)] = s
        case 339, 371:
            let number = Int((i >> 16) & 31) | Int((i >> 11) & 31) << 5
            if xo == 371 && number != 268 && number != 269 { throw stop(i, "Invalid time-base register") }
            gpr[d] = try readSPR(number, instruction: i)
        case 467:
            let number = Int((i >> 16) & 31) | Int((i >> 11) & 31) << 5
            try writeSPR(number, value: s, instruction: i)
        case 512:
            setField(d >> 2, xer >> 28)
            xer &= 0x0FFF_FFFF
        case 534, 790:
            let width = xo == 534 ? 4 : 2
            try aligned(ea, width: width, instruction: i)
            let value = try readData(ea, width: width)
            gpr[d] = width == 4 ? value.byteSwapped : UInt32(UInt16(value).byteSwapped)
        case 662, 918:
            let width = xo == 662 ? 4 : 2
            try aligned(ea, width: width, instruction: i)
            let value = width == 4 ? s.byteSwapped : UInt32(UInt16(truncatingIfNeeded: s).byteSwapped)
            try writeData(ea, width: width, value: value)
        case 595: gpr[d] = segments[a & 15]
        case 659: gpr[d] = segments[Int(y >> 28)]
        case 598, 854: break // sync/eieio: all accesses execute synchronously.
        case 54, 86, 246, 278, 470, 982: break // No data/instruction cache in this interpreter.
        case 306, 370, 566: break // BAT translation has no cached TLB entries.
        case 1014:
            guard spr[1008, default: 0] & 0x4000 != 0 else { throw stop(i, "dcbz with data cache disabled") }
            let start = try translate(ea & ~UInt32(31), instruction: false, write: true, zeroBlock: true)
            guard UInt64(start) + 32 <= UInt64(bus.ram.count) else { throw stop(i, "dcbz outside RAM") }
            for offset in stride(from: UInt32(0), to: 32, by: 4) { try bus.write(start + offset, value: 0) }
        default: throw stop(i, "Unsupported opcode 31 XO \(xo)")
        }
    }

    private func readSPR(_ number: Int, instruction: UInt32) throws -> UInt32 {
        switch number {
        case 1: return xer
        case 8: return lr
        case 9: return ctr
        case 268: return UInt32(truncatingIfNeeded: timeBase)
        case 269: return UInt32(timeBase >> 32)
        case 287: return 0x0008_0000 // Selected MPC750 v1.0 model, not host CPU identity.
        case 528...543: return spr[number, default: 0]
        default:
            guard let value = spr[number] else { throw stop(instruction, "Unsupported SPR \(number)") }
            return value
        }
    }

    private func writeSPR(_ number: Int, value: UInt32, instruction: UInt32) throws {
        switch number {
        case 1: xer = value
        case 8: lr = value
        case 9: ctr = value
        case 284: timeBase = (timeBase & 0xFFFF_FFFF_0000_0000) | UInt64(value)
        case 285: timeBase = (timeBase & 0xFFFF_FFFF) | UInt64(value) << 32
        case 528...543: spr[number] = value
        case 1008: spr[number] = value & ~0xC00 // Immediate I/D cache flash invalidation.
        case 1017:
            guard value & 0x8020_0000 != 0x8020_0000 else {
                throw stop(instruction, "L2 invalidation requested while enabled")
            }
            // No cache lines are retained: invalidation completes synchronously (L2IP=0).
            spr[number] = value & 0xFFFF_E000
        default:
            guard spr[number] != nil else { throw stop(instruction, "Unsupported/read-only SPR \(number)") }
            spr[number] = value
        }
    }

    private func transfer(_ i: UInt32, register: Int, base: Int, address: UInt32,
                          width: Int, store: Bool, update: Bool, signed: Bool) throws {
        if update && (base == 0 || (!store && base == register)) { throw stop(i, "Invalid update-form operands") }
        try aligned(address, width: width, instruction: i)
        if store { try writeData(address, width: width, value: gpr[register]) }
        else {
            let value = try readData(address, width: width)
            gpr[register] = signed ? Self.signExtend(value, bits: 16) : value
        }
        if update { gpr[base] = address }
    }

    public func fetchInstruction() throws -> UInt32 {
        try bus.read(translate(pc, instruction: true, write: false))
    }

    private func readData(_ address: UInt32, width: Int = 4) throws -> UInt32 {
        try bus.read(translate(address, instruction: false, write: false), width: width)
    }

    private func writeData(_ address: UInt32, width: Int = 4, value: UInt32) throws {
        try bus.write(translate(address, instruction: false, write: true), width: width, value: value)
    }

    /// BAT-only MMU. A miss is a diagnostic stop, never an identity-map fallback.
    private func translate(_ address: UInt32, instruction: Bool, write: Bool, zeroBlock: Bool = false) throws -> UInt32 {
        guard msr & (instruction ? 0x20 : 0x10) != 0 else { return address }
        let first = instruction ? 528 : 536
        for index in stride(from: first, to: first + 8, by: 2) {
            let upper = spr[index, default: 0], lower = spr[index + 1, default: 0]
            guard upper & 2 != 0 else { continue } // Supervisor-valid; PR mode is stopped above.
            let length = (upper >> 2) & 0x7FF
            guard length & (length + 1) == 0 else { throw stop(lastInstruction, "Invalid BAT block length") }
            let offsetMask = (length << 17) | 0x1FFFF
            guard address & ~offsetMask == upper & 0xFFFE_0000 & ~offsetMask else { continue }
            let permission = lower & 3
            guard permission != 0 && (!write || permission == 2) else {
                throw stop(lastInstruction, "BAT protection fault at \(hex(address)); guest exception not implemented")
            }
            if zeroBlock && lower & 0x60 != 0 { throw stop(lastInstruction, "dcbz on write-through/cache-inhibited BAT") }
            return (lower & 0xFFFE_0000 & ~offsetMask) | (address & offsetMask)
        }
        throw stop(lastInstruction, "\(instruction ? "Instruction" : "Data") BAT miss at \(hex(address)); page-table translation not implemented")
    }

    private func aligned(_ address: UInt32, width: Int, instruction: UInt32) throws {
        if address & UInt32(width - 1) != 0 { throw stop(instruction, "Alignment exception at \(hex(address)) not implemented") }
    }

    private func branchCondition(bo: Int, bi: Int) -> Bool {
        if bo & 4 == 0 { ctr &-= 1 }
        let countOK = bo & 4 != 0 || ((ctr != 0) != (bo & 2 != 0))
        let conditionOK = bo & 16 != 0 || (crBit(bi) == (bo & 8 != 0))
        return countOK && conditionOK
    }

    private func crBit(_ bit: Int) -> Bool { cr & (UInt32(1) << (31 - bit)) != 0 }
    private func setField(_ field: Int, _ value: UInt32) {
        let shift = 28 - field * 4
        cr = (cr & ~(UInt32(15) << shift)) | ((value & 15) << shift)
    }
    private func compare(_ left: UInt32, _ right: UInt32, field: Int, signed: Bool) {
        let less = signed ? Int32(bitPattern: left) < Int32(bitPattern: right) : left < right
        setField(field, (left == right ? 2 : (less ? 8 : 4)) | (xer >> 31))
    }
    private func record(_ value: UInt32) { compare(value, 0, field: 0, signed: true) }
    private func setCarry(_ value: Bool) { xer = value ? xer | Self.carry : xer & ~Self.carry }
    private func setOverflow(_ value: Bool) {
        xer = value ? xer | Self.overflow | Self.summaryOverflow : xer & ~Self.overflow
    }
    private func add(_ x: UInt32, _ y: UInt32, carryIn: UInt32 = 0,
                     setCarry: Bool = false, setOverflow: Bool = false) -> UInt32 {
        let sum = UInt64(x) + UInt64(y) + UInt64(carryIn)
        let result = UInt32(truncatingIfNeeded: sum)
        if setCarry { self.setCarry(sum > UInt64(UInt32.max)) }
        if setOverflow {
            let signedSum = Int64(Int32(bitPattern: x)) + Int64(Int32(bitPattern: y)) + Int64(carryIn)
            self.setOverflow(signedSum < Int64(Int32.min) || signedSum > Int64(Int32.max))
        }
        return result
    }
    private func trapCondition(_ options: UInt32, _ x: UInt32, _ y: UInt32) -> Bool {
        (options & 16 != 0 && Int32(bitPattern: x) < Int32(bitPattern: y)) ||
        (options & 8 != 0 && Int32(bitPattern: x) > Int32(bitPattern: y)) ||
        (options & 4 != 0 && x == y) || (options & 2 != 0 && x < y) || (options & 1 != 0 && x > y)
    }
    private func stop(_ instruction: UInt32, _ reason: String) -> EmulationError {
        .unsupported(pc: pc, instruction: instruction, reason: reason)
    }
    private static func signExtend(_ value: UInt32, bits: Int) -> UInt32 {
        UInt32(bitPattern: Int32(bitPattern: value << (32 - bits)) >> (32 - bits))
    }
    private static func rotate(_ value: UInt32, by shift: Int) -> UInt32 {
        shift == 0 ? value : (value << shift) | (value >> (32 - shift))
    }
    private static func mask(begin: Int, end: Int) -> UInt32 {
        let left = UInt32.max >> begin, right = UInt32.max << (31 - end)
        return begin <= end ? left & right : left | right
    }
}
