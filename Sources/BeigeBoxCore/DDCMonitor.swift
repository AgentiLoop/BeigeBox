import Foundation

/// A monitor's DDC2B EEPROM (VESA E-DDC: I²C slave 0x50, 8-bit word pointer, sequential
/// reads that wrap at 256) on two open-drain lines. Master and slave drives are
/// wired-AND; `update` returns the line levels the master reads back. The slave only
/// changes SDA while SCL is low, as I²C requires, so any SDA change with SCL high is
/// the master's START or STOP.
struct DDCMonitor {
    var edid: [UInt8]
    private enum Phase { case idle, receive, ackOut, send, ackIn }
    private var phase = Phase.idle
    private var lastClock = true, lastData = true
    private var slaveLow = false
    private var isAddress = true, readMode = false, pointerSet = false, masterAck = false
    private var shift: UInt8 = 0, bitCount = 0
    private var pointer = 0
    /// Diagnostics: START conditions seen, addresses acknowledged, bytes sent.
    private(set) var starts = 0, acknowledged = 0, bytesSent = 0

    init(edid: [UInt8]) { self.edid = edid }

    mutating func update(clockLow: Bool, dataLow: Bool) -> (clock: Bool, data: Bool) {
        let clock = !clockLow
        var data = !dataLow && !slaveLow
        if clock && lastClock && data != lastData {
            if !data { phase = .receive; isAddress = true; bitCount = 0; slaveLow = false; starts += 1 }   // START
            else { phase = .idle; slaveLow = false }                                          // STOP
        } else if clock && !lastClock {
            if phase == .receive { shift = shift << 1 | (data ? 1 : 0); bitCount += 1 }
            else if phase == .ackIn { masterAck = !data }
        } else if !clock && lastClock {
            fallingEdge()
        }
        data = !dataLow && !slaveLow
        lastClock = clock; lastData = data
        return (clock, data)
    }

    private mutating func fallingEdge() {
        switch phase {
        case .idle: slaveLow = false
        case .receive:
            guard bitCount == 8 else { return }
            if isAddress {
                guard shift >> 1 == 0x50, !edid.isEmpty else { phase = .idle; return }
                acknowledged += 1
                readMode = shift & 1 != 0
                pointerSet = false
            } else if !pointerSet {
                pointer = Int(shift); pointerSet = true
            }
            phase = .ackOut; slaveLow = true
        case .ackOut:
            slaveLow = false
            if readMode { startByte() } else { phase = .receive; isAddress = false; bitCount = 0 }
        case .send:
            if bitCount < 8 { driveBit() } else { slaveLow = false; phase = .ackIn }
        case .ackIn:
            if masterAck { startByte() } else { phase = .idle; slaveLow = false }
        }
    }

    private var outByte: UInt8 = 0

    private mutating func startByte() {
        outByte = pointer < edid.count ? edid[pointer] : 0xFF
        bytesSent += 1
        pointer = (pointer + 1) & 0xFF
        phase = .send; bitCount = 0
        driveBit()
    }

    private mutating func driveBit() {
        slaveLow = outByte & 0x80 == 0
        outByte <<= 1
        bitCount += 1
    }
}
