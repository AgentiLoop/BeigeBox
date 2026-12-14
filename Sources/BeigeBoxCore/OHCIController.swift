/// OpenHCI USB host controller on a PCI card, with a two-port root hub. Optional: a machine
/// has one only when USB storage is attached, so nothing changes for anything else.
/// References: OpenHCI Open Host Controller Interface Specification for USB, release 1.0a
/// (1999): chapter 4 (ED/TD/HCCA layouts), 5.1 and 6 (list service, done queue, frame
/// management), 7 (registers, reset values, root hub); PCI Local Bus 2.1 chapter 6.
/// Model choices: identity 1033:0035 rev 0x43 (an NEC uPD720100-style OHCI function,
/// presented single-function); full-speed only; isochronous EDs are skipped (never
/// completed); every list is serviced once per 1 ms frame up to the full-speed budget of
/// 19 64-byte packets, control before bulk, instead of by bit-time accounting.
public final class OHCIController: MemoryMappedDevice, PCIMemoryTarget {
    public static let apertureSize: UInt32 = 0x1000
    public static let portCount = 2

    // PCI configuration.
    public private(set) var baseAddress: UInt32 = 0
    public private(set) var command: UInt16 = 0
    public private(set) var interruptLine: UInt8 = 0
    private var latencyTimer: UInt8 = 0, cacheLineSize: UInt8 = 0

    /// Level of INTA#, reported on change.
    public var onInterrupt: ((Bool) -> Void)?
    public private(set) var interruptAsserted = false

    private let bus: MemoryBus
    private let cyclesPerFrame: Int
    private var frameCycles = 0

    // Operational registers (OpenHCI 7.1-7.3).
    private(set) var control: UInt32 = 0
    private(set) var commandStatus: UInt32 = 0
    private(set) var interruptStatus: UInt32 = 0
    private(set) var interruptEnable: UInt32 = 0
    private var hcca: UInt32 = 0
    private var periodCurrentED: UInt32 = 0
    private var controlHeadED: UInt32 = 0, controlCurrentED: UInt32 = 0
    private var bulkHeadED: UInt32 = 0, bulkCurrentED: UInt32 = 0
    private var doneHead: UInt32 = 0
    private var fmInterval: UInt32 = 0x2EDF
    private var frameToggle = false
    private(set) var frameNumber: UInt32 = 0
    private var periodicStart: UInt32 = 0
    private var lsThreshold: UInt32 = 0x628
    private var descriptorA: UInt32 = 0x0100_1200 | UInt32(OHCIController.portCount)
    private var descriptorB: UInt32 = 0
    private var hubStatus: UInt32 = 0
    private var globalPower = false
    private var doneCounter = 7

    private struct Port {
        var device: USBStorageDevice?
        var power = false, enabled = false, suspended = false
        var resetCycles = 0
        var changes: UInt32 = 0
    }
    private var ports = [Port](repeating: Port(), count: OHCIController.portCount)

    /// Packets moved so far (diagnostics).
    public private(set) var packets: UInt64 = 0

    public init(bus: MemoryBus, cyclesPerSecond: Int) {
        self.bus = bus
        cyclesPerFrame = max(1, cyclesPerSecond / 1000)
    }

    /// One line of state for bring-up diagnostics.
    public var summary: String {
        let state = ["UsbReset", "UsbResume", "UsbOperational", "UsbSuspend"][Int(control >> 6) & 3]
        var line = "BAR \(hex(baseAddress)) command \(hex(UInt32(command))) line \(interruptLine) \(state) control \(hex(control)) status \(hex(interruptStatus)) enable \(hex(interruptEnable)) frame \(frameNumber) packets \(packets) INTA \(interruptAsserted)"
        for (index, port) in ports.enumerated() {
            line += " | port\(index + 1) \(hex(portStatus(index)))"
            if let device = port.device {
                line += " address \(device.address) configuration \(device.configuration) SCSI " +
                    device.storage.commands.sorted { $0.key < $1.key }.map { String(format: "%02Xx%d", $0.key, $0.value) }.joined(separator: " ")
            }
        }
        return line
    }

    // MARK: Devices

    /// Plug `device` into root-hub port `port` (or unplug with nil): a connect-status change.
    func connect(_ device: USBStorageDevice?, port: Int) {
        ports[port].device = device
        ports[port].enabled = false; ports[port].suspended = false; ports[port].resetCycles = 0
        ports[port].changes |= 1 // CSC
        device?.busReset()
        rootHubChanged()
    }

    // MARK: Reset

    /// Hardware reset (PCI RST#): configuration and every register to its reset value;
    /// the controller is in UsbReset. Attached devices stay plugged in.
    public func reset() {
        baseAddress = 0; command = 0; interruptLine = 0; latencyTimer = 0; cacheLineSize = 0
        softwareReset()
        control = 0 // HCFS = UsbReset
        descriptorA = 0x0100_1200 | UInt32(Self.portCount); descriptorB = 0
        hubStatus = 0; globalPower = false
        for index in ports.indices {
            let device = ports[index].device
            ports[index] = Port(device: device)
            if device != nil { ports[index].changes = 1 }
            device?.busReset()
        }
        updateInterrupt()
    }

    /// HcCommandStatus.HCR: operational registers reset, the controller left in UsbSuspend;
    /// the root hub is not affected (OpenHCI 7.1.2, 7.4).
    private func softwareReset() {
        control = 0xC0
        commandStatus = 0; interruptStatus = 0; interruptEnable = 0
        hcca = 0; periodCurrentED = 0
        controlHeadED = 0; controlCurrentED = 0; bulkHeadED = 0; bulkCurrentED = 0
        doneHead = 0; fmInterval = 0x2EDF; frameToggle = false; frameNumber = 0
        periodicStart = 0; lsThreshold = 0x628
        doneCounter = 7; frameCycles = 0
        updateInterrupt()
    }

    private var operational: Bool { control & 0xC0 == 0x80 }

    // MARK: PCI configuration space

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        try validate(offset, width: width)
        let contents: UInt32
        switch offset & ~3 {
        case 0x00: contents = 0x0035_1033
        case 0x04: contents = 0x0200_0000 | UInt32(command) // DEVSEL medium
        case 0x08: contents = 0x0C03_1043                   // serial bus, USB, OHCI; revision 0x43
        case 0x0C: contents = UInt32(latencyTimer) << 8 | UInt32(cacheLineSize)
        case 0x10: contents = baseAddress
        case 0x3C: contents = 0x2A01_0100 | UInt32(interruptLine) // max lat, min gnt, INTA#
        default: contents = 0
        }
        var value: UInt32 = 0
        for lane in 0..<width {
            value = (value << 8) | ((contents >> ((Int(offset & 3) + lane) * 8)) & 0xFF)
        }
        return value
    }

    public func write(offset: UInt32, width: Int, value: UInt32) throws {
        try validate(offset, width: width)
        func merged(_ old: UInt32) -> UInt32 {
            var candidate = old
            for lane in 0..<width {
                let shift = (Int(offset & 3) + lane) * 8
                let byte = (value >> ((width - 1 - lane) * 8)) & 0xFF
                candidate = (candidate & ~(UInt32(0xFF) << shift)) | (byte << shift)
            }
            return candidate
        }
        switch offset & ~3 {
        case 0x04: command = UInt16(merged(UInt32(command)) & 0x0156)
        case 0x0C:
            let word = merged(UInt32(latencyTimer) << 8 | UInt32(cacheLineSize))
            cacheLineSize = UInt8(word & 0xFF); latencyTimer = UInt8((word >> 8) & 0xFF)
        case 0x10: baseAddress = merged(baseAddress) & 0xFFFF_F000 // 4 KiB, 32-bit memory
        case 0x3C: interruptLine = UInt8(merged(UInt32(interruptLine)) & 0xFF)
        default: return // identification, unimplemented BARs, ROM BAR: read-only zero
        }
        updateInterrupt()
    }

    private func validate(_ offset: UInt32, width: Int) throws {
        guard [1, 2, 4].contains(width), UInt64(offset) + UInt64(width) <= 256,
              offset & UInt32(width - 1) == 0 else {
            throw EmulationError.configuration("Invalid OHCI configuration access at \(hex(offset)), width \(width)")
        }
    }

    // MARK: Operational registers (PCI little-endian; CPU lane order arrives here)

    public func decodes(_ address: UInt32) -> Bool {
        command & 2 != 0 && baseAddress != 0 &&
            address >= baseAddress && UInt64(address) < UInt64(baseAddress) + UInt64(Self.apertureSize)
    }

    public func memoryRead(_ address: UInt32, width: Int) throws -> UInt32 {
        let offset = address &- baseAddress
        guard [1, 2, 4].contains(width), offset & UInt32(width - 1) == 0 else {
            throw EmulationError.bus(address: address, width: width, write: false)
        }
        let raw = register(offset & ~3)
        var value: UInt32 = 0
        for lane in 0..<width { value = value << 8 | (raw >> UInt32((Int(offset & 3) + lane) * 8)) & 0xFF }
        return value
    }

    public func memoryWrite(_ address: UInt32, width: Int, value: UInt32) throws {
        let offset = address &- baseAddress
        guard width == 4, offset & 3 == 0 else {
            throw EmulationError.configuration("OHCI register write\(width * 8) at +\(hex(offset)) not supported")
        }
        setRegister(offset, value.byteSwapped)
    }

    private func register(_ offset: UInt32) -> UInt32 {
        switch offset {
        case 0x00: return 0x10
        case 0x04: return control
        case 0x08: return commandStatus
        case 0x0C: return interruptStatus
        case 0x10, 0x14: return interruptEnable
        case 0x18: return hcca
        case 0x1C: return periodCurrentED
        case 0x20: return controlHeadED
        case 0x24: return controlCurrentED
        case 0x28: return bulkHeadED
        case 0x2C: return bulkCurrentED
        case 0x30: return doneHead
        case 0x34: return fmInterval
        case 0x38:
            let interval = Int(fmInterval & 0x3FFF)
            let remaining = operational ? max(0, interval - frameCycles * (interval + 1) / cyclesPerFrame) : 0
            return (frameToggle ? 0x8000_0000 : 0) | UInt32(remaining)
        case 0x3C: return frameNumber
        case 0x40: return periodicStart
        case 0x44: return lsThreshold
        case 0x48: return descriptorA
        case 0x4C: return descriptorB
        case 0x50: return hubStatus
        case 0x54..<(0x54 + UInt32(Self.portCount) * 4): return portStatus(Int(offset - 0x54) / 4)
        default: return 0
        }
    }

    private func setRegister(_ offset: UInt32, _ value: UInt32) {
        switch offset {
        case 0x04:
            let wasOperational = operational
            let state = value & 0xC0
            // InterruptRouting (bit 8) belongs to system-management firmware; there is none.
            control = value & 0x6FF
            if state == 0 {
                // Entering UsbReset drives reset on the bus: every port loses its enable.
                for index in ports.indices {
                    ports[index].enabled = false; ports[index].suspended = false
                    ports[index].device?.busReset()
                }
            }
            if !wasOperational && operational { frameCycles = 0 }
        case 0x08:
            if value & 1 != 0 { softwareReset(); return }
            commandStatus |= value & 0x6 // CLF, BLF; OCR has no owner to notify
        case 0x0C: interruptStatus &= ~value
        case 0x10: interruptEnable |= value & 0xC000_007F
        case 0x14: interruptEnable &= ~value
        case 0x18: hcca = value & 0xFFFF_FF00
        case 0x20: controlHeadED = value & ~0xF
        case 0x24: controlCurrentED = value & ~0xF
        case 0x28: bulkHeadED = value & ~0xF
        case 0x2C: bulkCurrentED = value & ~0xF
        case 0x34: fmInterval = value & 0xFFFF_3FFF
        case 0x40: periodicStart = value & 0x3FFF
        case 0x44: lsThreshold = value & 0xFFF
        case 0x48: descriptorA = (descriptorA & 0x00FF) | (value & 0xFF00_1B00)
        case 0x4C:
            let mask = UInt32((1 << Self.portCount) - 1) << 1
            descriptorB = value & (mask | mask << 16)
        case 0x50:
            if value & 0x1 != 0 { globalPower = false }
            if value & 0x1_0000 != 0 { globalPower = true }
            if value & 0x8000 != 0 { hubStatus |= 0x8000 }
            if value & 0x8000_0000 != 0 { hubStatus &= ~0x8000 }
            hubStatus &= ~(value & 0x2_0000)
            for index in ports.indices where !powered(index) {
                ports[index].enabled = false; ports[index].suspended = false
            }
        case 0x54..<(0x54 + UInt32(Self.portCount) * 4):
            writePort(Int(offset - 0x54) / 4, value)
        default: break
        }
        updateInterrupt()
    }

    // MARK: Root hub

    private func powered(_ index: Int) -> Bool {
        if descriptorA & 0x200 != 0 { return true }                       // NoPowerSwitching
        if descriptorA & 0x100 != 0, descriptorB & (1 << (17 + UInt32(index))) != 0 {
            return ports[index].power                                       // per-port
        }
        return globalPower
    }

    private func portStatus(_ index: Int) -> UInt32 {
        let port = ports[index], on = powered(index)
        var status = port.changes << 16
        if on { status |= 0x100 }
        if on && port.device != nil { status |= 1 }
        if port.enabled { status |= 2 }
        if port.suspended { status |= 4 }
        if port.resetCycles > 0 { status |= 0x10 }
        return status
    }

    private func writePort(_ index: Int, _ value: UInt32) {
        let connected = powered(index) && ports[index].device != nil
        if value & 0x1 != 0 { ports[index].enabled = false }
        if value & 0x2 != 0 { if connected { ports[index].enabled = true } else { ports[index].changes |= 1 } }
        if value & 0x4 != 0 { if connected { ports[index].suspended = true } else { ports[index].changes |= 1 } }
        if value & 0x8 != 0, ports[index].suspended { ports[index].suspended = false; ports[index].changes |= 4 }
        if value & 0x10 != 0 {
            if connected { ports[index].resetCycles = cyclesPerFrame * 10 } else { ports[index].changes |= 1 }
        }
        if value & 0x100 != 0 { ports[index].power = true }
        if value & 0x200 != 0 {
            ports[index].power = false; ports[index].enabled = false; ports[index].suspended = false
        }
        ports[index].changes &= ~((value >> 16) & 0x1F)
        rootHubChanged()
    }

    private func rootHubChanged() {
        if ports.contains(where: { $0.changes != 0 }) { interruptStatus |= 0x40 } // RootHubStatusChange
        updateInterrupt()
    }

    private func updateInterrupt() {
        let level = command & 0x400 == 0 && interruptEnable & 0x8000_0000 != 0 &&
            interruptStatus & interruptEnable & 0x4000_007F != 0
        if level != interruptAsserted {
            interruptAsserted = level
            onInterrupt?(level)
        }
    }

    // MARK: Time

    /// Let `cycles` of guest time pass: port resets complete and, while operational,
    /// one frame is run for each millisecond.
    public func tick(_ cycles: Int) {
        for index in ports.indices where ports[index].resetCycles > 0 {
            ports[index].resetCycles -= cycles
            if ports[index].resetCycles <= 0 {
                ports[index].resetCycles = 0
                ports[index].device?.busReset()
                ports[index].enabled = powered(index) && ports[index].device != nil
                ports[index].changes |= 0x10 // PRSC
                rootHubChanged()
            }
        }
        guard operational else { return }
        frameCycles += cycles
        while frameCycles >= cyclesPerFrame && operational {
            frameCycles -= cyclesPerFrame
            frame()
        }
    }

    private var dmaFailed = false
    private var budget = 0

    private func frame() {
        frameToggle = fmInterval & 0x8000_0000 != 0
        let previous = frameNumber
        frameNumber = (frameNumber + 1) & 0xFFFF
        if previous & 0x8000 != frameNumber & 0x8000 { interruptStatus |= 0x20 } // FrameNumberOverflow
        guard command & 4 != 0, hcca != 0 else { interruptStatus |= 0x4; updateInterrupt(); return }
        dmaFailed = false
        write16(hcca + 0x80, UInt16(frameNumber)); write16(hcca + 0x82, 0)
        interruptStatus |= 0x4 // StartofFrame

        // Done queue write-back (OpenHCI 6.4.4).
        if doneCounter != 7 && doneCounter > 0 { doneCounter -= 1 }
        if doneCounter == 0 && doneHead != 0 && interruptStatus & 0x2 == 0 {
            let others = interruptStatus & interruptEnable & ~UInt32(0x2) & 0x7F != 0
            write32(hcca + 0x84, doneHead | (others ? 1 : 0))
            doneHead = 0; doneCounter = 7
            interruptStatus |= 0x2 // WritebackDoneHead
        }

        budget = 19
        if control & 0x4 != 0 {                                     // PeriodicListEnable
            var ed = read32(hcca + 4 * (frameNumber & 31)) & ~0xF
            var visited = 0
            while ed != 0 && visited < 256 && !dmaFailed {
                periodCurrentED = ed
                _ = service(ed)
                ed = read32(ed + 12) & ~0xF
                visited += 1
            }
            periodCurrentED = 0
        }
        if control & 0x10 != 0 && commandStatus & 0x2 != 0 {     // ControlListEnable, filled
            commandStatus &= ~0x2
            if serviceList(head: controlHeadED, current: &controlCurrentED) { commandStatus |= 0x2 }
        }
        if control & 0x20 != 0 && commandStatus & 0x4 != 0 {     // BulkListEnable, filled
            commandStatus &= ~0x4
            if serviceList(head: bulkHeadED, current: &bulkCurrentED) { commandStatus |= 0x4 }
        }
        if dmaFailed {
            interruptStatus |= 0x10  // UnrecoverableError: the controller stops (UsbSuspend)
            control = (control & ~0xC0) | 0xC0
        }
        updateInterrupt()
    }

    /// Service every ED of a control or bulk list; true when one still has work.
    private func serviceList(head: UInt32, current: inout UInt32) -> Bool {
        var ed = head, visited = 0, busy = false
        while ed != 0 && visited < 256 && !dmaFailed {
            current = ed
            if service(ed) { busy = true }
            ed = read32(ed + 12) & ~0xF
            visited += 1
        }
        current = 0
        return busy
    }

    /// Service one endpoint descriptor: run its TDs while the frame has packets left.
    /// True when it had a TD to work on.
    private func service(_ ed: UInt32) -> Bool {
        let flags = read32(ed)
        var headP = read32(ed + 8)
        let tailP = read32(ed + 4) & ~0xF
        // sKip, Format (isochronous): not serviced. Halted: waits for software.
        guard flags & 0xC000 == 0, headP & 1 == 0, headP & ~0xF != tailP else { return false }
        var worked = false
        while headP & ~0xF != tailP && headP & 1 == 0 && budget > 0 && !dmaFailed {
            worked = true
            guard let next = transfer(ed: ed, flags: flags, td: headP & ~0xF, toggleCarry: headP & 2 != 0) else { break }
            headP = next
            write32(ed + 8, headP)
        }
        return worked
    }

    /// Move one TD's packets. Returns the ED's new HeadP when the TD was retired, nil when
    /// it waits (NAK or the frame's budget ran out).
    private func transfer(ed: UInt32, flags: UInt32, td: UInt32, toggleCarry: Bool) -> UInt32? {
        var word0 = read32(td)
        var bufferPointer = read32(td + 4)
        let nextTD = read32(td + 8) & ~0xF
        let bufferEnd = read32(td + 12)
        let address = UInt8(flags & 0x7F), endpoint = Int((flags >> 7) & 0xF)
        let maxPacket = max(1, Int((flags >> 16) & 0x7FF))
        let token: USBStorageDevice.Token
        switch (flags >> 11) & 3 {
        case 1: token = .output
        case 2: token = .input
        default:
            switch (word0 >> 19) & 3 {
            case 0: token = .setup
            case 1: token = .output
            case 2: token = .input
            default: return retire(ed: ed, td: td, word0: word0, buffer: bufferPointer, next: nextTD, toggle: toggleCarry, code: 0x2, halt: true) // reserved PID: BitStuffing stands in
            }
        }
        var toggle = word0 & 0x0200_0000 != 0 ? word0 & 0x0100_0000 != 0 : toggleCarry
        if token == .setup { toggle = false }

        // Buffer: from CurrentBufferPointer to BufferEnd, crossing at most one 4 KiB page.
        var remaining = 0
        if bufferPointer != 0 {
            if bufferPointer & ~0xFFF == bufferEnd & ~0xFFF {
                remaining = Int(bufferEnd) - Int(bufferPointer) + 1
            } else {
                remaining = Int(0x1000 - (bufferPointer & 0xFFF)) + Int(bufferEnd & 0xFFF) + 1
            }
            guard remaining > 0, remaining <= 0x2000 else {
                return retire(ed: ed, td: td, word0: word0, buffer: bufferPointer, next: nextTD, toggle: toggle, code: 0x8, halt: true)
            }
        }
        guard let device = ports.first(where: {
            $0.enabled && !$0.suspended && $0.device?.address == address && $0.device != nil
        })?.device else {
            return retire(ed: ed, td: td, word0: word0, buffer: bufferPointer, next: nextTD, toggle: toggle, code: 0x5, halt: true) // DeviceNotResponding
        }
        func advance(_ pointer: UInt32, by count: Int) -> UInt32 {
            let end = (pointer & 0xFFF) + UInt32(count)
            return end >= 0x1000 && pointer & ~0xFFF != bufferEnd & ~0xFFF
                ? (bufferEnd & ~0xFFF) + (end - 0x1000) : pointer + UInt32(count)
        }
        func readBuffer(_ count: Int) -> [UInt8] {
            let first = min(count, Int(0x1000 - (bufferPointer & 0xFFF)))
            var bytes = readDMA(bufferPointer, first)
            if count > first { bytes += readDMA(bufferEnd & ~0xFFF, count - first) }
            return bytes
        }
        func writeBuffer(_ bytes: [UInt8]) {
            let first = min(bytes.count, Int(0x1000 - (bufferPointer & 0xFFF)))
            writeDMA(bufferPointer, bytes[0..<first])
            if bytes.count > first { writeDMA(bufferEnd & ~0xFFF, bytes[first...]) }
        }

        var first = true
        while (remaining > 0 || first) && budget > 0 {
            first = false
            budget -= 1; packets += 1
            let count = min(maxPacket, remaining)
            let result: USBMassStorage.Packet
            if token == .input {
                result = device.transfer(endpoint: endpoint, .input, [])
            } else {
                let payload = count > 0 ? readBuffer(count) : []
                if dmaFailed { return nil } // the device never sees a packet that could not be fetched
                result = device.transfer(endpoint: endpoint, token, payload)
            }
            if dmaFailed { return nil }
            switch result {
            case .nak:
                word0 = (word0 & ~0x0300_0000) | 0x0200_0000 | (toggle ? 0x0100_0000 : 0)
                write32(td, word0); write32(td + 4, bufferPointer)
                return nil
            case .stall:
                return retire(ed: ed, td: td, word0: word0, buffer: bufferPointer, next: nextTD, toggle: toggle, code: 0x4, halt: true)
            case .ack:
                toggle.toggle()
                remaining -= count
                bufferPointer = remaining == 0 ? 0 : advance(bufferPointer, by: count)
            case .data(let bytes):
                guard token == .input, bytes.count <= maxPacket, bytes.count <= remaining || remaining == 0 && bytes.isEmpty else {
                    return retire(ed: ed, td: td, word0: word0, buffer: bufferPointer, next: nextTD, toggle: toggle, code: 0x8, halt: true) // DataOverrun
                }
                toggle.toggle()
                if !bytes.isEmpty { writeBuffer(bytes) }
                remaining -= bytes.count
                let short = bytes.count < maxPacket
                bufferPointer = remaining == 0 ? 0 : advance(bufferPointer, by: bytes.count)
                if short && remaining > 0 {
                    // Short packet: an underrun unless the TD allows rounding.
                    let rounding = word0 & 0x0004_0000 != 0
                    return retire(ed: ed, td: td, word0: word0, buffer: bufferPointer, next: nextTD, toggle: toggle,
                                  code: rounding ? 0 : 0x9, halt: !rounding)
                }
            }
        }
        if remaining > 0 {
            word0 = (word0 & ~0x0300_0000) | 0x0200_0000 | (toggle ? 0x0100_0000 : 0)
            write32(td, word0); write32(td + 4, bufferPointer)
            return nil
        }
        return retire(ed: ed, td: td, word0: word0, buffer: 0, next: nextTD, toggle: toggle, code: 0, halt: false)
    }

    /// Complete a TD with condition `code`, put it on the done queue and return the ED's
    /// new HeadP (the next TD, the toggle carry and, after an error, Halted).
    private func retire(ed: UInt32, td: UInt32, word0: UInt32, buffer: UInt32, next: UInt32,
                        toggle: Bool, code: UInt32, halt: Bool) -> UInt32 {
        var word = word0 & ~0xFF00_0000
        word |= code << 28 | 0x0200_0000 | (toggle ? 0x0100_0000 : 0) // ErrorCount 0
        write32(td, word)
        write32(td + 4, buffer)
        write32(td + 8, doneHead)
        doneHead = td
        let delay = Int((word0 >> 21) & 7)
        if code != 0 { doneCounter = 0 } else if delay != 7 { doneCounter = min(doneCounter, delay) }
        return next | (toggle ? 2 : 0) | (halt ? 1 : 0)
    }

    // MARK: Bus-master access to guest RAM only

    private func readDMA(_ address: UInt32, _ count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        guard UInt64(address) + UInt64(count) <= UInt64(bus.ramSize) else { dmaFailed = true; return [UInt8](repeating: 0, count: count) }
        return bus.readDMA(address, count: count)
    }

    private func writeDMA(_ address: UInt32, _ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty else { return }
        guard UInt64(address) + UInt64(bytes.count) <= UInt64(bus.ramSize) else { dmaFailed = true; return }
        bus.writeDMA(address, bytes: bytes)
    }

    private func read32(_ address: UInt32) -> UInt32 {
        let b = readDMA(address, 4)
        return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }

    private func write32(_ address: UInt32, _ value: UInt32) {
        writeDMA(address, ArraySlice((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }))
    }

    private func write16(_ address: UInt32, _ value: UInt16) {
        writeDMA(address, [UInt8(value & 0xFF), UInt8(value >> 8)][...])
    }
}
