/// VIA register/timer model, wired to Heathrow and CUDA by Machine.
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
    public private(set) var auxiliary: UInt8 = 0
    /// Shift register contents; external-clock modes are clocked by the attached peripheral.
    public var shiftRegister: UInt8 = 0
    /// Called after port B output or direction changes (peripheral handshake lines).
    public var onPortBChange: ((UInt8) -> Void)?
    /// Called after the CPU writes or reads the shift register.
    public var onShiftRegisterAccess: ((_ write: Bool) -> Void)?
    /// ACR bits 4–2 (W65C22 Table 2-6): 3 = shift in, 7 = shift out, external clock.
    public var shiftOut: Bool { auxiliary & 0x10 != 0 }
    /// Peripheral completed an 8-bit shift (sets IFR bit 2).
    public func completeShift() { interruptFlags |= 0x04 }
    public var portBValue: UInt8 { (outputB & directionB) | (inputB & ~directionB) }
    private var timer1Latch: UInt16 = 0
    private var timer1: UInt16 = 0
    private var timer2Low: UInt8 = 0
    private var timer2: UInt16 = 0
    private var timer1Running = false
    private var timer2Running = false
    private var timer1Armed = false
    private var timer2Armed = false


    /// Hard reset: registers, timers and flags return to this model's startup state.
    /// Input pin levels belong to the attached peripherals and are left alone.
    public func reset() {
        outputA = 0; outputB = 0; directionA = 0; directionB = 0
        interruptFlags = 0; interruptEnable = 0; auxiliary = 0; shiftRegister = 0
        timer1Latch = 0; timer1 = 0; timer2Low = 0; timer2 = 0
        timer1Running = false; timer2Running = false; timer1Armed = false; timer2Armed = false
    }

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
        case 10:
            interruptFlags &= ~0x04
            value = shiftRegister
            onShiftRegisterAccess?(false)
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
        case 0: outputB = byte; onPortBChange?(portBValue)
        case 1, 15: outputA = byte
        case 2: directionB = byte; onPortBChange?(portBValue)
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
        case 10:
            interruptFlags &= ~0x04
            shiftRegister = byte
            onShiftRegisterAccess?(true)
        case 11:
            let shiftMode = (byte >> 2) & 7
            guard byte & 0xA3 == 0, [0, 3, 7].contains(shiftMode) else {
                throw EmulationError.configuration("VIA ACR \(String(format: "0x%02X", byte)): PB7 output, pulse counting, latching or internally clocked shift modes not implemented")
            }
            auxiliary = byte
        case 12:
            guard byte == 0 else { throw EmulationError.configuration("VIA handshake control not implemented") }
        case 13: interruptFlags &= ~(byte & 0x7F)
        case 14:
            if byte & 0x80 != 0 { interruptEnable |= byte & 0x7F }
            else { interruptEnable &= ~(byte & 0x7F) }
        default: throw EmulationError.configuration("VIA register \(offset) not implemented")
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

    /// Advance the timers by `count` ticks at once, with the same result as calling
    /// `tick()` that many times. The host rests an idle guest by letting whole frames of
    /// its time pass (Machine.idle), and stepping a frame's worth one tick at a time —
    /// 33,000 calls a frame — cost more processor than the emulation it stood in for.
    public func tick(_ count: Int) {
        guard count > 0 else { return }
        if count == 1 { tick(); return }
        let steps = UInt32(count)
        if timer1Running {
            if auxiliary & 0x40 != 0 {
                // Free-running: counts down to zero, reloads from the latch and raises the
                // flag on each pass; the period is latch + 1 ticks.
                let value = UInt32(timer1), period = UInt32(timer1Latch) + 1
                if steps <= value {
                    timer1 = UInt16(value - steps)
                } else {
                    if timer1Armed { interruptFlags |= 0x40 }
                    timer1 = UInt16(UInt32(timer1Latch) - (steps - value - 1) % period)
                }
            } else {
                // One-shot: raises once as it passes zero, then keeps counting down.
                if timer1Armed && steps > UInt32(timer1) { interruptFlags |= 0x40; timer1Armed = false }
                timer1 = timer1 &- UInt16(truncatingIfNeeded: steps)
            }
        }
        if timer2Running {
            if timer2Armed && steps > UInt32(timer2) { interruptFlags |= 0x20; timer2Armed = false }
            timer2 = timer2 &- UInt16(truncatingIfNeeded: steps)
        }
    }

    private func validate(_ offset: UInt32, width: Int, write: Bool) throws {
        guard offset < 16, width == 1 else {
            throw EmulationError.bus(address: offset, width: width, write: write)
        }
    }
}
