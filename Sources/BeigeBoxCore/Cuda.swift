import Foundation

/// CUDA (68HC05-based system controller) as seen through the VIA:
/// PB3 = TREQ (CUDA → host, active low), PB4 = TACK/BYTEACK and PB5 = TIP
/// (host → CUDA, active low); bytes travel through the VIA shift register,
/// externally clocked by CUDA. The handshake follows the host side as
/// documented in Apple's CUDA notes and the Linux via-cuda driver's
/// description of the protocol (a driver, not an emulator).
///
/// Packets: [type, ...]. Type 0 = ADB, 1 = CUDA pseudo-command.
/// Replies: [type, flags, command, data...].
public final class Cuda {
    static let treq: UInt8 = 0x08, tack: UInt8 = 0x10, tip: UInt8 = 0x20

    public let via: VIA6522
    public var pram = [UInt8](repeating: 0, count: 256)
    public var adb = ADBBus()
    /// I²C devices behind CUDA, keyed by 8-bit write address (e.g. DIMM SPD at 0xA0).
    public var i2c: [UInt8: [UInt8]] = [:]
    /// Real-time clock: seconds since 1904-01-01 00:00 local time, taken from the host's clock
    /// and time zone. `clockOffset` is what the guest has added by setting the clock.
    public var clockOffset: Int64 = 0
    /// Diagnostics: when set, the clock starts at this Unix time and advances with guest
    /// instructions instead of host time, so runs are reproducible.
    public var fixedClock: Int64?
    private var ticked = 0
    public private(set) var log: [String] = []
    public var onReset: (() -> Void)?
    public var onPowerDown: (() -> Void)?

    private enum State { case idle, receiving, sending, sendingTail }
    private var state = State.idle
    private var incoming: [UInt8] = []
    private var outgoing: [UInt8] = []
    private var outgoingIndex = 0
    private var queue: [[UInt8]] = []
    private var lastPortB: UInt8 = 0xFF
    private var events: [(delay: Int, action: () -> Void)] = []
    private var autopoll = false
    private var oneSecondMode = 0
    private var secondTimer = 0
    /// Elapsed guest cycles per guest second: the unit `tick` is given. Machine keeps this
    /// equal to the CPU's cycle rate, so CUDA's rates stay fixed in guest time.
    public var instructionsPerSecond = 16_700_000 * 8 / 8

    public init(via: VIA6522) {
        self.via = via
        via.inputB = 0xFF
        via.onPortBChange = { [unowned self] value in self.portB(value) }
        via.onShiftRegisterAccess = { _ in }
        // Default PRAM signature-free: Mac OS rebuilds it on first boot.
    }

    /// System reset as CUDA sees it: the transaction in progress and everything queued for
    /// the host are dropped and the ADB devices return to their default addresses. CUDA
    /// itself keeps running, so PRAM, the clock and the I²C devices are untouched.
    public func reset() {
        state = .idle
        incoming = []; outgoing = []; outgoingIndex = 0; queue = []; events = []
        lastPortB = 0xFF
        autopoll = false; oneSecondMode = 0; secondTimer = 0; pollTimer = 0; settle = nil
        adb = ADBBus()
        inputLock.lock()
        hostKeys = []; heldKeys = []; hostButtons = []; hostDX = 0; hostDY = 0; hostPX = 0; hostPY = 0; curveWait = 0; mouseButtons = 0; nudges = []
        inputLock.unlock()
        via.inputB = 0xFF
    }

    private var treqAsserted: Bool { via.inputB & Self.treq == 0 }
    private func setTREQ(_ asserted: Bool) {
        via.inputB = asserted ? via.inputB & ~Self.treq : via.inputB | Self.treq
    }

    /// Schedule a CUDA-side reaction a short time after a host handshake edge.
    private func later(_ delay: Int = 40, _ action: @escaping () -> Void) {
        let total = (events.last?.delay ?? 0) + delay
        events.append((total, action))
    }

    /// In force after a CUDA → host transfer ends, until the next packet may be offered:
    /// instructions spent waiting for the host to collect the final shift interrupt
    /// (VIA IFR bit 2), and instructions of quiet bus since it did.
    private var settle: (pending: Int, quiet: Int)? = nil

    /// A transfer, a timed event or a queued packet is in progress: the VIA handshake with
    /// the host needs fine-grained ticks (Machine runs 64-instruction slices meanwhile).
    public var busy: Bool { state != .idle || !events.isEmpty || !queue.isEmpty || settle != nil }
    public func tick(_ instructions: Int) {
        ticked += instructions
        if state == .receiving { settle = nil } // the reply to a host command is offered promptly
        if !events.isEmpty {
            let wasSending = state == .sending || state == .sendingTail
            for k in events.indices { events[k].delay -= instructions }
            while let first = events.first, first.delay <= 0 { events.removeFirst(); first.action() }
            if wasSending && state == .idle { settle = (0, 0) }
        } else if state == .idle && via.portBValue & Self.tip != 0 {
            if let s = settle {
                // A new packet's attention byte raises the same VIA flag as the final byte of
                // the transfer before it, and the host acknowledges both with one read: offered
                // too early, the packet is never collected and all later input queues behind it.
                // So the next packet waits until the host has collected that interrupt and the
                // bus has then been quiet for about 3 ms. If the host never collects it (one
                // second), the packet is offered anyway, as before. Both times are model
                // choices, not measured CUDA timings.
                let collected = via.interruptFlags & 0x04 == 0
                let pending = s.pending + (collected ? 0 : instructions), quiet = collected ? s.quiet + instructions : 0
                settle = quiet >= instructionsPerSecond / 300 || pending >= instructionsPerSecond ? nil : (pending, quiet)
            } else if !queue.isEmpty {
                beginSend(queue.removeFirst())
            }
        }
        if oneSecondMode != 0 {
            // One-second mode: each time the clock reaches a new second the host is sent the
            // time as an unrequested GET_REAL_TIME reply, [1, 0, 3, seconds]. Mac OS never asks
            // for the time on this machine; the G3 ROM's handler for CUDA's one-second packets
            // (68k code at 0xFFC0A494) loads the low-memory global Time from such a packet and
            // only adds one second for a tick packet (type 3), whatever the tick carries.
            // Sending the time every second keeps the guest on the clock when emulation runs
            // faster or slower than the machine, or a packet is dropped; which of the two
            // packets the CUDA firmware sends in each mode is not modelled.
            secondTimer += instructions
            let period = max(1, instructionsPerSecond / 64) // the clock is consulted 64 times per guest second
            if secondTimer >= period {
                // Keep the overshoot instead of resetting: a batch longer than the period must
                // not push the next deadline a whole period further away.
                secondTimer %= period
                let t = now
                if t != lastSecond {
                    lastSecond = t
                    if queue.count < 4 { queue.append([1, 0, 0x03] + Self.bytes(t)) }
                }
            }
        }
        pollTimer += instructions
        let pollPeriod = max(1, instructionsPerSecond / 90) // ADB autopoll, about every 11 ms
        if pollTimer >= pollPeriod {
            // One poll per crossing, however long the batch: queued input is delivered in order,
            // and the retained remainder keeps the average rate at 90 polls per guest second.
            pollTimer %= pollPeriod
            if autopoll && queue.isEmpty { autopollInput() }
        }
    }

    // Host keyboard/mouse input: queued from the UI thread under a lock and delivered
    // as ADB autopoll packets [0, 0x40, Talk R0 command, data...].
    private let inputLock = NSLock()
    private var hostKeys: [UInt8] = []
    private var heldKeys: Set<UInt8> = []
    private var hostButtons: [UInt8] = []
    private var hostDX = 0, hostDY = 0
    /// Host pointer motion in Mac points not yet sent as counts (`hostMouse`).
    private var hostPX = 0.0, hostPY = 0.0
    /// Horizontal moves each sent in an autopoll packet of their own (`nudge`).
    private var nudges: [Int] = []
    private var mouseButtons: UInt8 = 0
    /// Guest cycles accumulated since the last autopoll deadline (visible for tests).
    var pollTimer = 0

    /// Emulation thread: keep input timers in real time through delivery of releases.
    public var inputNeedsPacing: Bool {
        inputLock.lock()
        let pending = !heldKeys.isEmpty || !hostKeys.isEmpty || !hostButtons.isEmpty || mouseButtons != 0
        inputLock.unlock()
        return pending || queue.contains { $0.starts(with: [0, 0x40]) }
            || ((state == .sending || state == .sendingTail) && outgoing.starts(with: [0, 0x40]))
    }

    /// Queue a key transition (thread-safe). `code` is the 7-bit ADB key code.
    public func key(_ code: UInt8, down: Bool) {
        inputLock.lock()
        if down { heldKeys.insert(code & 0x7F) } else { heldKeys.remove(code & 0x7F) }
        hostKeys.append(code & 0x7F | (down ? 0 : 0x80))
        inputLock.unlock()
    }

    /// Queue relative mouse motion (+x right, +y down) and the button state (thread-safe).
    public func mouse(dx: Int, dy: Int, button: Bool) { mouse(dx: dx, dy: dy, buttons: button ? 1 : 0) }

    /// The same for both of the mouse's buttons: bit 0 of `buttons` is the first (left)
    /// button, bit 1 the second (right); set = held down.
    public func mouse(dx: Int, dy: Int, buttons: UInt8) {
        inputLock.lock()
        hostDX += dx; hostDY += dy
        if buttons & 3 != (hostButtons.last ?? mouseButtons) { hostButtons.append(buttons & 3) }
        inputLock.unlock()
    }

    /// The host's pointer motion in Mac points, fractions included, and the buttons held
    /// (thread-safe). A point is one count of a 200-cpi mouse, as before, and two counts of the
    /// 400-cpi extended mouse: the same speed through a guest that scales by the resolution
    /// it reads (Mac OS X: IOHIPointing's acceleration curve is in inches, `resolution()` from
    /// register 1), in steps half the size.
    public func hostMouse(dx: Double, dy: Double, buttons: UInt8) {
        inputLock.lock()
        hostPX += dx; hostPY += dy
        if buttons & 3 != (hostButtons.last ?? mouseButtons) { hostButtons.append(buttons & 3) }
        inputLock.unlock()
    }

    /// Mac OS X's acceleration of the extended mouse's reports. When set, host motion is one
    /// guest pixel a point: each poll sends the report that moves the pointer furthest toward
    /// the pixels still owed without passing them, as ../MacXT does for NeXTSTEP.
    public var pointerCurve: PointerCurve?
    /// Polls to skip before the next `pointerCurve` report. IOHIDSystem::relativePointerEventGated
    /// (IOHIDFamily-172.8) rescales a report that comes less than a display frame after the
    /// last by frame time over the time since the last posted move, or holds it for the next
    /// one: measured, four 11 ms reports for 300 pixels moved 261. Every other poll (22 ms)
    /// each report moves what PointerCurve says, as ../MacXT sends NeXTSTEP one every 16 ms.
    private var curveWait = 0

    /// Move the pointer 40 counts right and back, in two packets (thread-safe). With its display
    /// asleep, Mac OS X 10.4 wakes it only for pointer motion of 20 counts within 50 ms
    /// (IOHIDFamily-172.8 IOHIDSystem::relativePointerEventGated, kIOHIDRelativeTickleThresholdPixel),
    /// which ordinary host mouse movement spread over 11 ms polls does not reach.
    public func nudge() {
        inputLock.lock()
        if nudges.isEmpty { nudges = [40, -40] }
        inputLock.unlock()
    }

    private func autopollInput() {
        inputLock.lock(); defer { inputLock.unlock() }
        if !hostKeys.isEmpty {
            // Keyboard register 0: two transitions, bit 7 set = key up, 0xFF = none.
            let first = hostKeys.removeFirst()
            let second = hostKeys.isEmpty ? 0xFF : hostKeys.removeFirst()
            queue.append([0, 0x40, adb.devices[0].address << 4 | 0x0C, first, second])
        } else if !nudges.isEmpty {
            queue.append([0, 0x40, adb.devices[1].address << 4 | 0x0C]
                         + adb.mouseReport(dx: nudges.removeFirst(), dy: 0, buttons: mouseButtons))
        } else {
            let extended = adb.devices[1].handler == 4
            if extended, let curve = pointerCurve {
                if curveWait > 0 {
                    curveWait -= 1
                } else if let r = curve.report(toward: hostPX, hostPY, limit: 127) {
                    hostPX -= r.x; hostPY -= r.y
                    hostDX += r.dx; hostDY += r.dy
                    curveWait = 1
                }
            } else {
                let perPoint = Double(extended ? ADBBus.extendedResolution / 200 : 1)
                let cx = Int(hostPX * perPoint), cy = Int(hostPY * perPoint)
                hostPX -= Double(cx) / perPoint; hostPY -= Double(cy) / perPoint
                hostDX += cx; hostDY += cy
            }
            guard hostDX != 0 || hostDY != 0 || !hostButtons.isEmpty else { return }
            if !hostButtons.isEmpty { mouseButtons = hostButtons.removeFirst() }
            // The extended protocol carries ten-bit movements; 127 keeps the old 63-count
            // limit's distance at twice the resolution.
            let limit = extended ? 127 : 63
            let dx = max(-limit, min(limit, hostDX)), dy = max(-limit, min(limit, hostDY))
            hostDX -= dx; hostDY -= dy
            queue.append([0, 0x40, adb.devices[1].address << 4 | 0x0C]
                         + adb.mouseReport(dx: dx, dy: dy, buttons: mouseButtons))
        }
    }


    public var trace: ((String) -> Void)?

    private func portB(_ value: UInt8) {
        trace?("PB \(String(value, radix: 16)) state \(state) SR \(String(via.shiftRegister, radix: 16)) out \(via.shiftOut)")
        let changed = value ^ lastPortB
        lastPortB = value
        let tipAsserted = value & Self.tip == 0
        if state == .sending && !tipAsserted && changed & Self.tip == 0 && changed & Self.tack != 0 {
            // A TACK pulse without TIP while CUDA is offering a packet is a host
            // resynchronisation request: abandon the transfer and handle it as a sync.
            state = .idle
            outgoing = []
            events.removeAll()
        }
        switch state {
        case .idle:
            if changed & Self.tip != 0 && tipAsserted && via.shiftOut {
                // Host starts a packet: first byte already in SR.
                state = .receiving
                incoming = []
                later { [unowned self] in self.incoming.append(self.via.shiftRegister); self.via.completeShift() }
            } else if changed & Self.tack != 0 && !tipAsserted {
                // Sync handshake: TACK asserted → TREQ asserted; TACK negated → TREQ negated.
                let asserted = value & Self.tack == 0
                later { [unowned self] in self.setTREQ(asserted) }
                later(200) { [unowned self] in self.via.completeShift() }
            }
        case .receiving:
            if changed & Self.tip != 0 && !tipAsserted {
                state = .idle
                let packet = incoming
                incoming = []
                later { [unowned self] in self.process(packet) }
            } else if changed & Self.tack != 0 {
                later { [unowned self] in self.incoming.append(self.via.shiftRegister); self.via.completeShift() }
            }
        case .sending:
            if changed & Self.tip != 0 && tipAsserted || (changed & Self.tack != 0 && tipAsserted) {
                later { [unowned self] in self.sendNextByte() }
            } else if changed & Self.tip != 0 && !tipAsserted {
                // Host ends the transfer early (e.g. it has read enough I²C bytes):
                // CUDA drops TREQ and clocks one final byte, as at a normal end.
                setTREQ(false)
                later { [unowned self] in
                    self.state = .idle
                    self.via.shiftRegister = 0
                    self.via.completeShift()
                }
            }
        case .sendingTail:
            if changed & Self.tip != 0 && !tipAsserted {
                later { [unowned self] in
                    self.state = .idle
                    self.via.shiftRegister = 0
                    self.via.completeShift()
                }
            }
        }
    }

    private func beginSend(_ packet: [UInt8]) {
        trace?("begin send \(packet)")
        outgoing = packet
        outgoingIndex = 0
        state = .sending
        setTREQ(true)
        via.shiftRegister = 0x01 // attention byte, discarded by the host
        via.completeShift()
    }

    private func sendNextByte() {
        trace?("send byte index \(outgoingIndex) of \(outgoing.count)")
        guard outgoingIndex < outgoing.count else { return }
        let byte = outgoing[outgoingIndex]
        outgoingIndex += 1
        if outgoingIndex == outgoing.count { setTREQ(false); state = .sendingTail }
        via.shiftRegister = byte
        via.completeShift()
    }

    private func reply(_ bytes: [UInt8]) {
        trace?("reply " + bytes.prefix(10).map { String(format: "%02X", $0) }.joined(separator: " "))
        queue.append(bytes)
    }

    public private(set) var packetCount = 0
    public var debugState: String {
        "state \(state) queue \(queue.count) events \(events.count) treq \(treqAsserted) autopoll \(autopoll) oneSecond \(oneSecondMode) incoming \(incoming.count) outgoing \(outgoingIndex)/\(outgoing.count)"
    }

    private var now: UInt32 {
        let unix = fixedClock.map { $0 + Int64(ticked / instructionsPerSecond) } ?? Int64(Date().timeIntervalSince1970) + Int64(TimeZone.current.secondsFromGMT())
        return UInt32(truncatingIfNeeded: unix + 2_082_844_800 + clockOffset)
    }
    /// Clock value of the last one-second packet.
    private var lastSecond: UInt32 = 0
    private static func bytes(_ t: UInt32) -> [UInt8] { [UInt8(t >> 24), UInt8((t >> 16) & 0xFF), UInt8((t >> 8) & 0xFF), UInt8(t & 0xFF)] }

    private func process(_ packet: [UInt8]) {
        guard let type = packet.first else { return }
        log.append(packet.map { String(format: "%02X", $0) }.joined(separator: " "))
        packetCount += 1
        trace?("process " + (log.last ?? ""))
        if log.count > 64 { log.removeFirst() }
        if type == 0 {
            guard packet.count >= 2 else { return }
            let (data, timeout) = adb.command(packet[1], Array(packet.dropFirst(2)))
            reply([0, timeout ? 0x02 : 0x00, packet[1]] + data)
            return
        }
        guard type == 1, packet.count >= 2 else {
            reply([2, 0x02, type]) // error packet
            return
        }
        let command = packet[1], args = Array(packet.dropFirst(2))
        var data: [UInt8] = []
        switch command {
        case 0x01: autopoll = args.first.map { $0 != 0 } ?? false
        case 0x03: data = Self.bytes(now)
        case 0x07: // get PRAM: address hi, lo
            let address = args.count >= 2 ? Int(args[0]) << 8 | Int(args[1]) : 0
            data = [pram[address & 0xFF]]
        case 0x09:
            if args.count >= 4 {
                let t = UInt32(args[0]) << 24 | UInt32(args[1]) << 16 | UInt32(args[2]) << 8 | UInt32(args[3])
                clockOffset += Int64(t) - Int64(now)
            }
        case 0x0A: onPowerDown?()
        case 0x0C: // set PRAM: address hi, lo, bytes...
            if args.count >= 2 {
                var address = Int(args[0]) << 8 | Int(args[1])
                for byte in args.dropFirst(2) { pram[address & 0xFF] = byte; address += 1 }
            }
        case 0x11: onReset?()
        case 0x1B: oneSecondMode = Int(args.first ?? 0)
        case 0x22, 0x25: // GET_SET_IIC: [address, sub, data...]; COMBINED_FORMAT_IIC: [address, sub, readAddress]
            guard !args.isEmpty else { break }
            let device = args[0] & 0xFE
            guard i2c[device] != nil || device == 0x8A else {
                reply([2, 0x02, 1, command, 0, 0, 0, 0]) // no acknowledge from the I²C device
                return
            }
            let reading = command == 0x25 || args[0] & 1 != 0
            if reading {
                let contents = i2c[device] ?? []
                let index = args.count > 1 ? Int(args[1]) : 0
                // I²C reads stream until the host ends the transfer by negating TIP.
                data = (index..<(index + 32)).map { $0 < contents.count ? contents[$0] : 0xFF }
            } else if device != 0x8A, args.count > 2 {
                for (k, byte) in args.dropFirst(2).enumerated() where Int(args[1]) + k < 256 {
                    i2c[device]?[Int(args[1]) + k] = byte
                }
            }
        default: break // Accepted without side effects (rates, IPL, power messages, tickle, etc.).
        }
        reply([1, 0x00, command] + data)
    }

    /// JEDEC SDRAM serial-presence-detect image for one DIMM of 1–2 equal ranks.
    /// Rank size = 2^(rows+cols) × 4 internal banks × 8 bytes.
    public static func spd(rankMiB: Int, ranks: Int) -> [UInt8] {
        var rom = [UInt8](repeating: 0, count: 256)
        let (rows, cols): (UInt8, UInt8) = rankMiB >= 128 ? (12, 10) : rankMiB >= 64 ? (12, 9) : rankMiB >= 32 ? (12, 8) : (11, 8)
        let header: [UInt8] = [0x80, 0x08, 0x04, rows, cols, UInt8(ranks), 0x40, 0x00, 0x01, 0xA0, 0x60,
                               0x00, 0x80, 0x08, 0x00, 0x01, 0x8F, 0x04, 0x06, 0x01, 0x01, 0x00, 0x0E,
                               0xA0, 0x60, 0x00, 0x00, 0x14, 0x0F, 0x14, 0x32]
        for (k, byte) in header.enumerated() { rom[k] = byte }
        rom[31] = UInt8(truncatingIfNeeded: max(4, rankMiB) / 4) // bank density: bit n = 4 MiB << n
        rom[62] = 0x12 // SPD revision 1.2
        rom[63] = UInt8(truncatingIfNeeded: rom[0..<63].reduce(0) { $0 + Int($1) })
        return rom
    }
}

/// Minimal Apple Desktop Bus: keyboard at address 2, mouse at address 3.
/// Command byte: aaaa ccrr — Talk = 11, Listen = 10, Flush = 0001, SendReset = 0000.
public struct ADBBus {
    public struct Device { var address: UInt8; var handler: UInt8; var pending: [UInt8] = [] }
    public var devices = [Device(address: 2, handler: 1), Device(address: 3, handler: 1)]
    /// Counts to the inch the extended (handler 4) mouse reports in register 1.
    public static let extendedResolution = 400

    public init() {}

    /// The mouse's register 0 for a movement of `dx`, `dy` (−63...63 each) with `buttons`
    /// held (bit 0 first, bit 1 second).
    ///
    /// Handlers 1 and 2, the classic protocol of Apple's one-button mouse: [button up |
    /// 7-bit Y, 1 | 7-bit X]. The second button is not reported: a host that left the mouse
    /// there takes it for a one-button mouse.
    ///
    /// Handler 4, the extended protocol, adds a byte: [first up | Y6-0, second up | X6-0,
    /// third up | Y9-7 | fourth up | X9-7]. This mouse has two buttons and reports the
    /// second in all three of the other buttons' bits, which is what Rhapsody's and Mac OS X
    /// Server's driver asks of it: `dispatchPointerEvent:` (0x130C24 in Rhapsody DR2's
    /// kernel, 0x15AAD8 in Server 1.2's) takes the right button to be down only when the
    /// device has more than one button and its second, third and fourth are all down.
    func mouseReport(dx: Int, dy: Int, buttons: UInt8) -> [UInt8] {
        let first: UInt8 = buttons & 1 != 0 ? 0 : 0x80, second: UInt8 = buttons & 2 != 0 ? 0 : 0x80
        guard devices[1].handler == 4 else {
            return [first | UInt8(truncatingIfNeeded: dy) & 0x7F, 0x80 | UInt8(truncatingIfNeeded: dx) & 0x7F]
        }
        let high = (UInt8(truncatingIfNeeded: dy >> 7) & 7) << 4 | UInt8(truncatingIfNeeded: dx >> 7) & 7
        return [first | UInt8(truncatingIfNeeded: dy) & 0x7F, second | UInt8(truncatingIfNeeded: dx) & 0x7F,
                second | second >> 4 | high]
    }

    mutating func command(_ command: UInt8, _ data: [UInt8]) -> ([UInt8], Bool) {
        let address = command >> 4
        let kind = (command >> 2) & 3
        let register = command & 3
        if command & 0x0F == 0 { // SendReset
            for k in devices.indices { devices[k].pending = [] }
            return ([], false)
        }
        guard let index = devices.firstIndex(where: { $0.address == address }) else { return ([], true) }
        switch kind {
        case 3: // Talk
            if register == 3 {
                return ([0x60 | devices[index].address, devices[index].handler], false)
            }
            if register == 1 && index == 1 && devices[index].handler == 4 {
                // The extended mouse's description: identifier, 400 counts to the inch,
                // a host assumes of handler 2), class 1 = mouse, two buttons.
                return (Array("bbox".utf8) + [UInt8(Self.extendedResolution >> 8), UInt8(Self.extendedResolution & 0xFF), 0x01, 0x02], false)
            }
            if register == 0 {
                if devices[index].pending.isEmpty { return ([], true) }
                let bytes = Array(devices[index].pending.prefix(2))
                devices[index].pending.removeFirst(bytes.count)
                return (bytes, false)
            }
            return ([], true)
        case 2: // Listen
            if register == 3 && data.count >= 2 {
                let newHandler = data[1]
                if newHandler == 0xFE { // address change
                    devices[index].address = data[0] & 0x0F
                } else if index == 1 ? newHandler == 1 || newHandler == 2 || newHandler == 4 : newHandler != 0 && newHandler < 0xFD {
                    // The mouse takes the classic 100 and 200 cpi protocols and the extended one.
                    devices[index].handler = newHandler
                }
            }
            return ([], false)
        default:
            return ([], false)
        }
    }
}
