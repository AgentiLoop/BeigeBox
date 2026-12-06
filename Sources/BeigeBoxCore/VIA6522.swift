/// Standalone VIA register/timer foundation, not yet wired into Heathrow/CUDA.
/// Register semantics: WDC W65C22S data sheet, sections 2.1, 2.5–2.9, 2.13.
/// tick() is an abstract decrement tick, NOT a pin/cycle-accurate PHI2 model.
public final class VIA6522: MemoryMappedDevice {
    public var inputA: UInt8 = 0xFF
    public var inputB: UInt8 = 0xFF
    public private(set) var outputA: UInt8 = 0
    public private(set) var outputB: UInt8 = 0
    public private(set) var directionA: UInt8 = 0
    public private(set) var directionB: UInt8 = 0
    public private(set) var interruptFlags: UInt8 = 0
    public private(set) var interruptEnable: UInt8 = 0
    public var irq: Bool { interruptFlags & interruptEnable & 0x7F != 0 }
    private var auxiliary: UInt8 = 0
    private var timer1Latch: UInt16 = 0
    private var timer1: UInt16 = 0
    private var timer2Low: UInt8 = 0
    private var timer2: UInt16 = 0
    private var timer1Running = false
    private var timer2Running = false
    private var timer1Armed = false
    private var timer2Armed = false

    public init() {}

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        try validate(offset, width: width, write: false)
        let value: UInt8
        switch offset {
        case 0: value = (outputB & directionB) | (inputB & ~directionB)
        case 1, 15: value = (outputA & directionA) | (inputA & ~directionA)
        case 2: value = directionB
        case 3: value = directionA
        case 4: interruptFlags &= ~0x40; value = UInt8(truncatingIfNeeded: timer1)
        case 5: value = UInt8(timer1 >> 8)
        case 6: value = UInt8(truncatingIfNeeded: timer1Latch)
        case 7: value = UInt8(timer1Latch >> 8)
        case 8: interruptFlags &= ~0x20; value = UInt8(truncatingIfNeeded: timer2)
        case 9: value = UInt8(timer2 >> 8)
        case 11: value = auxiliary
        case 12: value = 0 // Only reset PCR state is modeled; handshake lines are not wired.
        case 13: value = interruptFlags | (irq ? 0x80 : 0)
        case 14: value = interruptEnable | 0x80
        default: throw EmulationError.configuration("VIA shift register not implemented")
        }
        return UInt32(value)
    }

    public func write(offset: UInt32, width: Int, value: UInt32) throws {
        try validate(offset, width: width, write: true)
        let byte = UInt8(truncatingIfNeeded: value)
        switch offset {
        case 0: outputB = byte
        case 1, 15: outputA = byte
        case 2: directionB = byte
        case 3: directionA = byte
        case 4, 6: timer1Latch = (timer1Latch & 0xFF00) | UInt16(byte)
        case 5:
            timer1Latch = (timer1Latch & 0xFF) | UInt16(byte) << 8
            timer1 = timer1Latch
            timer1Running = true; timer1Armed = true
            interruptFlags &= ~0x40
        case 7:
            timer1Latch = (timer1Latch & 0xFF) | UInt16(byte) << 8
            interruptFlags &= ~0x40
        case 8: timer2Low = byte
        case 9:
            timer2 = UInt16(byte) << 8 | UInt16(timer2Low)
            timer2Running = true; timer2Armed = true
            interruptFlags &= ~0x20
        case 11:
            guard byte & ~0x40 == 0 else {
                throw EmulationError.configuration("VIA PB7 output, pulse counting, shift modes, and input latching not implemented")
            }
            auxiliary = byte
        case 12:
            guard byte == 0 else { throw EmulationError.configuration("VIA handshake control not implemented") }
        case 13: interruptFlags &= ~(byte & 0x7F)
        case 14:
            if byte & 0x80 != 0 { interruptEnable |= byte & 0x7F }
            else { interruptEnable &= ~(byte & 0x7F) }
        default: throw EmulationError.configuration("VIA shift register not implemented")
        }
    }

    /// A zero counter underflows on the next abstract tick; continuous T1 reloads immediately.
    /// The real chip's load/reload pipeline and PHI2 edge timing remain unimplemented.
    public func tick() {
        if timer1Running {
            if timer1 == 0 {
                if timer1Armed { interruptFlags |= 0x40 }
                if auxiliary & 0x40 != 0 { timer1 = timer1Latch }
                else { timer1 &-= 1; timer1Armed = false }
            } else { timer1 &-= 1 }
        }
        if timer2Running {
            if timer2 == 0 {
                if timer2Armed { interruptFlags |= 0x20 }
                timer2Armed = false
            }
            timer2 &-= 1
        }
    }

    private func validate(_ offset: UInt32, width: Int, write: Bool) throws {
        guard offset < 16, width == 1 else {
            throw EmulationError.bus(address: offset, width: width, write: write)
        }
    }
}
