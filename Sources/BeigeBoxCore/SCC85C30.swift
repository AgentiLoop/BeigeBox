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
    let channels = [Channel(), Channel()] // [A, B]
    public var onTransmit: ((Int, UInt8) -> Void)?

    public init() {}

    private func channel(_ offset: UInt32) -> Channel { offset & 0x20 != 0 ? channels[0] : channels[1] }

    public func read(_ offset: UInt32) -> UInt8 {
        let c = channel(offset)
        if offset & 0x10 != 0 { return c.receive.isEmpty ? 0 : c.receive.removeFirst() }
        let register = c.pointer; c.pointer = 0
        switch register {
        case 0, 4: return (c.receive.isEmpty ? 0 : 0x01) | 0x04 | 0x20 | 0x08 // Rx avail, Tx empty, CTS, DCD
        case 1, 5: return 0x01 // all sent
        case 2, 6: return channels[1].write[2] // vector (unmodified)
        case 3, 7: return 0
        case 8: return c.receive.isEmpty ? 0 : c.receive.removeFirst()
        case 10, 14: return 0
        case 12: return c.write[12]
        case 13, 9: return c.write[13]
        case 15, 11: return c.write[15]
        default: return 0
        }
    }

    public func write(_ offset: UInt32, _ value: UInt8) {
        let c = channel(offset)
        if offset & 0x10 != 0 {
            c.transmitted.append(value)
            if c.transmitted.count > 4096 { c.transmitted.removeFirst(2048) }
            onTransmit?(offset & 0x20 != 0 ? 0 : 1, value)
            return
        }
        if c.pointer == 0 {
            c.pointer = Int(value & 7) | ((value >> 3) & 7 == 1 ? 8 : 0)
            if value & 0x38 != 0x08 { // commands other than "point high" act now; pointer still selected
                if value & 7 == 0 && value & 0x38 == 0 { c.pointer = 0 }
            }
            return
        }
        let register = c.pointer
        c.pointer = 0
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
