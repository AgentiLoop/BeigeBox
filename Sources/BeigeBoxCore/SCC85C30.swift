/// Zilog Z85C30 SCC (serial) register model as wired into Heathrow:
/// +0x00 channel B control, +0x10 channel B data, +0x20 channel A control,
/// +0x30 channel A data (byte accesses). Reference: Zilog SCC User Manual
/// (UM010902), chapters 5–6: WR0 pointer/command, read registers RR0–RR15.
/// Transmit completes immediately; received bytes can be queued by the host.
public final class SCC85C30 {
    final class Channel {
        var write = [UInt8](repeating: 0, count: 16)
        var pointer = 0
        var receive: [UInt8] = []
        var transmitted: [UInt8] = []
    }

    /// Hard reset: write registers, pointers and queued bytes are cleared on both channels.
    public func reset() {
        for c in channels { c.write = [UInt8](repeating: 0, count: 16); c.pointer = 0; c.receive = []; c.transmitted = [] }
        ltpcStart = [0, 0]
    }
    /// LocalTalk (LTPC) Start A and Start B, bit 0 each: armed, the LTPC watches the transmit
    /// line for the marks that end a LocalTalk packet and then sets its bit in Detect AB
    /// (CHRP I/O Device Reference 9.8.2–9.8.4, offsets per change notice ACR00008).
    var ltpcStart: [UInt8] = [0, 0] // [A, B]
    /// LTPC Detect AB: bit 1 = A, bit 0 = B, set until Start is cleared. Bytes leave this
    /// model's transmitter at once, so an armed LTPC always finds the line already idle.
    var ltpcDetect: UInt8 { ltpcStart[0] << 1 | ltpcStart[1] }
    let channels = [Channel(), Channel()] // [A, B]
    public var onTransmit: ((Int, UInt8) -> Void)?
    /// Access histogram (diagnostics): "A R0", "B W5", "B data R" …
    public var stats: [String: Int] = [:]
    public var trace: ((String) -> Void)?

    public init() {}

    private func channel(_ offset: UInt32) -> Channel { offset & 0x20 != 0 ? channels[0] : channels[1] }

    public func read(_ offset: UInt32) -> UInt8 {
        let value = read2(offset)
        trace?("R " + lastAccess + String(format: " = %02X", value))
        return value
    }
    var lastAccess = ""

    func read2(_ offset: UInt32) -> UInt8 {
        let c = channel(offset)
        let name = offset & 0x20 != 0 ? "A" : "B"
        lastAccess = "\(name) data"
        if offset & 0x10 != 0 { stats["\(name) data R", default: 0] += 1; return c.receive.isEmpty ? 0 : c.receive.removeFirst() }
        let register = c.pointer; c.pointer = 0
        stats["\(name) R\(register)", default: 0] += 1
        lastAccess = "\(name) RR\(register)"
        switch register {
        // RR0 with nothing connected: Tx buffer empty, Tx underrun/EOM, receiver hunting (no carrier).
        case 0, 4: return (c.receive.isEmpty ? 0 : 0x01) | 0x04 | 0x40 | 0x10
        case 1, 5: return 0x01 // all sent
        case 2, 6: return channels[1].write[2] // vector (unmodified)
        case 3, 7: return 0
        case 8: return c.receive.isEmpty ? 0 : c.receive.removeFirst()
        // RR10: no missing clocks latched. Apple's LocalTalk driver (SCC LocalTalk B,
        // 68k code at its carrier-sense loop) resets the DPLL missing-clock latch,
        // waits an inter-dialog gap and treats bit 7 set as "line busy, defer".
        case 10, 14: return 0
        case 12: return c.write[12]
        case 13, 9: return c.write[13]
        case 15, 11: return c.write[15]
        default: return 0
        }
    }

    public func write(_ offset: UInt32, _ value: UInt8) {
        let c = channel(offset)
        let name = offset & 0x20 != 0 ? "A" : "B"
        if offset & 0x10 != 0 {
            trace?("W \(name) data = " + String(format: "%02X", value))
            stats["\(name) data W", default: 0] += 1
            c.transmitted.append(value)
            if c.transmitted.count > 4096 { c.transmitted.removeFirst(2048) }
            onTransmit?(offset & 0x20 != 0 ? 0 : 1, value)
            return
        }
        if c.pointer == 0 {
            c.pointer = Int(value & 7) | ((value >> 3) & 7 == 1 ? 8 : 0)
            stats["\(name) W0 cmd \((value >> 3) & 7)", default: 0] += 1
            if value & 0xF8 != 0 && (value >> 3) & 7 != 1 || value & 0xC0 != 0 { trace?("W \(name) WR0 = " + String(format: "%02X", value)) }
            if value & 0x38 != 0x08 { // commands other than "point high" act now; pointer still selected
                if value & 7 == 0 && value & 0x38 == 0 { c.pointer = 0 }
            }
            return
        }
        let register = c.pointer
        c.pointer = 0
        stats["\(name) W\(register)", default: 0] += 1
        trace?("W \(name) WR\(register) = " + String(format: "%02X", value))
        if register == 9 {
            // WR9 is shared; reset commands (bits 7–6) clear channel state.
            channels[0].write[9] = value; channels[1].write[9] = value
            if value & 0xC0 == 0xC0 { for ch in channels { ch.receive = [] } }
            return
        }
        c.write[register] = value
        if register == 2 { channels[0].write[2] = value; channels[1].write[2] = value }
    }
}
