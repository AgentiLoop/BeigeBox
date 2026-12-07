/// Apple "BMAC" (Big Mac) Ethernet controller, Heathrow +0x11000 on the Beige
/// Power Macintosh G3, with its transmit/receive DBDMA channels (+0x8200/+0x8300).
///
/// Apple published no register manual for this part. The register offsets, the
/// serial-EEPROM (station address) protocol and the receive framing below follow
/// the Linux drivers `drivers/net/ethernet/apple/bmac.h` and `bmac.c`
/// (Randy Gobbel, 1998), which run on this hardware. Registers are little-endian
/// and spaced sixteen bytes apart; a value arriving here is in CPU (big-endian)
/// lane order, as everywhere else in Heathrow.
///
/// What is modeled: the station-address EEPROM, transmit and receive through the
/// two DBDMA channels, address filtering, the status/interrupt-disable pair and
/// the transmit/receive resets. What is not: collision, FIFO, counter and
/// electrical behavior (those registers are retained only), the MII management
/// interface, and any timing — a frame is handed to the host link in the slice
/// its last descriptor executes.
public final class BMAC {
    /// Offset of the register block inside the Heathrow aperture, and its size.
    public static let base: UInt32 = 0x0001_1000
    public static let size: UInt32 = 0x0800

    // Register offsets (bmac.h). Registers not named here are retained as written.
    static let xifc: UInt32 = 0x000, txfifocsr: UInt32 = 0x100, rxfifocsr: UInt32 = 0x120
    static let xcvrif: UInt32 = 0x160
    static let chipid: UInt32 = 0x170, mifcsr: UInt32 = 0x180, sromcsr: UInt32 = 0x190
    static let status: UInt32 = 0x200, intdisable: UInt32 = 0x210
    static let txrst: UInt32 = 0x420, txcfg: UInt32 = 0x430
    static let rxrst: UInt32 = 0x620, rxcfg: UInt32 = 0x630
    static let madd2: UInt32 = 0x660, madd1: UInt32 = 0x670, madd0: UInt32 = 0x680

    // Bits (bmac.h).
    static let txMACEnable: UInt32 = 0x0001, txResetBit: UInt32 = 0x0001
    static let rxMACEnable: UInt32 = 0x0001, rxPromiscEnable: UInt32 = 0x0040
    static let rxGroupPromisc: UInt32 = 0x0400, rxRejectOwnPackets: UInt32 = 0x0200
    static let frameReceived: UInt32 = 0x0000_0001, frameSent: UInt32 = 0x0000_0100
    /// XCVRIF bit 8 is active-low: zero reports a live link. Apple's OS X driver reads it
    /// here when there is no MII PHY to ask (AppleBMacEthernet BMacEnet.cpp:921).
    static let linkStatus: UInt32 = 0x0100
    /// CHIPID of the controller in a Heathrow machine. Apple's driver names the
    /// values: Heathrow 0xB0, Paddington 0xC0 (AppleBMacEthernet BMacEnetRegisters.h:158).
    static let heathrowChipID: UInt32 = 0xB0

    /// The host side of the wire; nil means the port is unplugged.
    public var link: (any EthernetLink)?

    /// Station address, served to the guest by the serial EEPROM. The default is a
    /// locally administered address: this emulator is not a licensed OUI holder.
    public var macAddress: [UInt8] = [0x02, 0xBE, 0x16, 0xB0, 0x00, 0x01] {
        didSet { loadEEPROM() }
    }

    /// Asserted while an unmasked STATUS event is pending (the "misc" interrupt).
    public var onInterrupt: ((Bool) -> Void)?
    /// Diagnostic trace of register accesses and frames.
    public var trace: ((String) -> Void)?

    public private(set) var framesSent = 0
    public private(set) var framesReceived = 0
    /// Frames the host link offered that the receiver was not ready to take.
    public private(set) var framesDropped = 0
    /// Frames the address filter rejected.
    public private(set) var framesFiltered = 0

    /// Sixteen-byte-spaced registers, each held as its little-endian value.
    /// STATUS and INTDISABLE are 32 bits wide; the rest are 16.
    private var registers = [UInt32](repeating: 0, count: Int(size) / 16)
    private var events: UInt32 = 0
    private var transmitAssembly: [UInt8] = []
    private var receiveQueue: [[UInt8]] = []
    /// Frames the link has offered but the DMA has not taken yet.
    private static let receiveQueueLimit = 64

    // Serial EEPROM (93C46-style, read command 110, six address bits, sixteen
    // data bits, most significant first), bit-banged through SROMCSR.
    private var eeprom = [UInt16](repeating: 0, count: 64)
    private var eepromShift: UInt32 = 0
    private var eepromBits = 0
    private var eepromData: UInt16 = 0
    private var eepromReading = false
    private var eepromClock = false
    private var eepromOut = false

    public init() { reset() }

    /// Hard reset: registers, EEPROM shifter and both directions return to their
    /// power-on state. The attached link and station address are kept.
    public func reset() {
        registers = [UInt32](repeating: 0, count: Int(Self.size) / 16)
        registers[Int(Self.intdisable) >> 4] = 0xFFFF_FFFF // every event masked off
        registers[Int(Self.chipid) >> 4] = Self.heathrowChipID
        events = 0
        transmitAssembly = []
        receiveQueue = []
        eepromShift = 0; eepromBits = 0; eepromData = 0
        eepromReading = false; eepromClock = false; eepromOut = false
        loadEEPROM()
        onInterrupt?(false)
    }

    /// Word 10–12 of the EEPROM hold the station address, each byte bit-reversed
    /// (bmac.c `bmac_get_station_address`).
    private func loadEEPROM() {
        eeprom = [UInt16](repeating: 0, count: 64)
        for i in 0..<3 where macAddress.count == 6 {
            eeprom[10 + i] = UInt16(Self.bitReverse(macAddress[2 * i]))
                | UInt16(Self.bitReverse(macAddress[2 * i + 1])) << 8
        }
    }

    static func bitReverse(_ byte: UInt8) -> UInt8 {
        var value: UInt8 = 0
        for bit in 0..<8 where byte & (1 << bit) != 0 { value |= 1 << (7 - bit) }
        return value
    }

    // MARK: - Register access

    public func read(offset: UInt32, width: Int) -> UInt32 {
        let slot = Int(offset >> 4), lane = Int(offset & 0xF)
        var contents = slot < registers.count ? registers[slot] : 0
        switch offset & ~0xF {
        case Self.status:
            // Reading STATUS reports and clears the pending events (bmac.h:48).
            contents = events
            events = 0
            updateInterrupt()
        case Self.sromcsr:
            contents = (contents & ~0x4) | (eepromOut ? 0x4 : 0)
        case Self.xcvrif:
            // A link is live exactly while a host link is attached.
            contents = (contents & ~Self.linkStatus) | (link == nil ? Self.linkStatus : 0)
        default: break
        }
        var value: UInt32 = 0
        for k in 0..<width {
            let byte = lane + k < 4 ? (contents >> UInt32((lane + k) * 8)) & 0xFF : 0
            value = (value << 8) | byte
        }
        trace?("R\(width * 8) +\(String(offset, radix: 16)) = \(String(value, radix: 16))")
        return value
    }

    public func write(offset: UInt32, width: Int, value: UInt32) {
        let slot = Int(offset >> 4), lane = Int(offset & 0xF)
        guard slot < registers.count else { return }
        var candidate = registers[slot]
        for k in 0..<width where lane + k < 4 {
            let shift = UInt32((lane + k) * 8)
            let byte = (value >> UInt32((width - 1 - k) * 8)) & 0xFF
            candidate = (candidate & ~(0xFF << shift)) | (byte << shift)
        }
        registers[slot] = candidate
        trace?("W\(width * 8) +\(String(offset, radix: 16)) = \(String(value, radix: 16))")
        switch offset & ~0xF {
        case Self.sromcsr: clockEEPROM(candidate)

        case Self.txrst:
            // The driver waits for the reset bit to clear (bmac.c bmac_init_registers).
            registers[slot] = 0
            transmitAssembly = []
        case Self.rxrst:
            registers[slot] = 0
            receiveQueue = []
        case Self.status:
            registers[slot] = 0 // events are not writable
        case Self.intdisable:
            updateInterrupt()
        default: break
        }
    }

    // MARK: - Serial EEPROM

    /// SROMCSR: bit 0 chip select, bit 1 clock, bit 3 data in, bit 2 data out
    /// (bmac.c `bmac_clock_in_bit`, `bmac_clock_out_bit`).
    private func clockEEPROM(_ value: UInt32) {
        let select = value & 1 != 0, clock = value & 2 != 0, dataIn = value & 8 != 0
        guard select else {
            eepromShift = 0; eepromBits = 0; eepromReading = false
            eepromClock = false; eepromOut = false
            return
        }
        defer { eepromClock = clock }
        guard clock && !eepromClock else { return }
        if eepromReading {
            eepromOut = eepromData & 0x8000 != 0
            eepromData <<= 1
            return
        }
        eepromShift = (eepromShift << 1) | (dataIn ? 1 : 0)
        eepromBits += 1
        // Three command bits then six address bits; 110 is read.
        guard eepromBits == 9 else { return }
        let command = (eepromShift >> 6) & 7, address = Int(eepromShift & 0x3F)
        eepromBits = 0; eepromShift = 0
        guard command == 0b110 else { return }
        eepromData = eeprom[address]
        eepromReading = true
    }

    // MARK: - Transmit

    private var transmitEnabled: Bool {
        registers[Int(Self.txcfg) >> 4] & Self.txMACEnable != 0
    }
    private var receiveEnabled: Bool {
        registers[Int(Self.rxcfg) >> 4] & Self.rxMACEnable != 0
    }

    /// DBDMA channel 2: bytes of an outgoing frame. `last` marks OUTPUT_LAST, which
    /// ends the frame; the frame goes on the wire then.
    public func dmaOutput(_ bytes: [UInt8], last: Bool) {
        transmitAssembly += bytes
        guard last else { return }
        var frame = transmitAssembly
        transmitAssembly = []
        guard transmitEnabled, frame.count >= 14 else { return }
        // The transmitter pads a short frame to the 60-byte minimum and appends
        // the frame check sequence; the host link carries frames without it.
        if frame.count < 60 { frame += [UInt8](repeating: 0, count: 60 - frame.count) }
        trace?("TX \(frame.count) " + frame.map { String(format: "%02x", $0) }.joined())
        link?.send(frame)
        framesSent += 1
        events |= Self.frameSent
        updateInterrupt()
    }

    // MARK: - Receive

    /// Take whatever the link has to offer, so the host side never backs up while
    /// the guest's receive channel is stopped.
    public func poll() {
        guard let link else { return }
        while let frame = link.receive() {
            trace?("RX \(frame.count) " + frame.map { String(format: "%02x", $0) }.joined())
            guard accepts(frame) else { framesFiltered += 1; continue }
            receiveQueue.append(frame)
            if receiveQueue.count > Self.receiveQueueLimit {
                receiveQueue.removeFirst()
                framesDropped += 1
            }
        }
    }

    /// DBDMA channel 3: the next received frame, or nil while none is waiting.
    /// The receiver writes the frame, its four-byte frame check sequence and two
    /// bytes of status, which is the length the driver subtracts (bmac.c:696).
    public func dmaInput(_ count: Int) -> [UInt8]? {
        poll()
        guard receiveEnabled, !receiveQueue.isEmpty else { return nil }
        let frame = receiveQueue.removeFirst()
        var bytes = frame
        bytes += Self.frameCheckSequence(frame)
        // The Mac OS 8.5 receive path reads this big-endian length/status word
        // and subtracts four CRC bytes before passing the frame to Open Transport.
        let receivedLength = bytes.count
        bytes += [UInt8(truncatingIfNeeded: receivedLength >> 8), UInt8(truncatingIfNeeded: receivedLength)]
        guard bytes.count <= count else { framesDropped += 1; return nil }
        framesReceived += 1
        events |= Self.frameReceived
        updateInterrupt()
        return bytes
    }

    /// Destination filter: our address, broadcast and (while group or full
    /// promiscuous mode is on) everything else. The 64-bit hash filter is not
    /// modeled, so multicast is accepted and left to the guest's software filter.
    private func accepts(_ frame: [UInt8]) -> Bool {
        guard frame.count >= 14 else { return false }
        let configuration = registers[Int(Self.rxcfg) >> 4]
        if configuration & Self.rxRejectOwnPackets != 0,
           Array(frame[6..<12]) == macAddress { return false }
        if configuration & (Self.rxPromiscEnable | Self.rxGroupPromisc) != 0 { return true }
        let destination = Array(frame[0..<6])
        if destination == macAddress { return true }
        return destination[0] & 1 != 0 // broadcast and multicast
    }

    /// Ethernet FCS: CRC-32, reflected, appended least significant byte first.
    static func frameCheckSequence(_ frame: [UInt8]) -> [UInt8] {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in frame {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 != 0 ? 0xEDB8_8320 : 0) }
        }
        crc = ~crc
        return (0..<4).map { UInt8(truncatingIfNeeded: crc >> UInt32($0 * 8)) }
    }

    private func updateInterrupt() {
        onInterrupt?(events & ~registers[Int(Self.intdisable) >> 4] != 0)
    }

    /// Diagnostic summary.
    public var state: String {
        let configuration = registers[Int(Self.rxcfg) >> 4]
        let address = macAddress.map { String(format: "%02X", $0) }.joined(separator: ":")
        return "address \(address) tx \(transmitEnabled) rx \(receiveEnabled) RXCFG \(hex(configuration)) "
            + "INTDISABLE \(hex(registers[Int(Self.intdisable) >> 4])) events \(hex(events)) "
            + "sent \(framesSent) received \(framesReceived) filtered \(framesFiltered) "
            + "dropped \(framesDropped) queued \(receiveQueue.count) link \(link == nil ? "none" : "attached")"
    }
}

/// The host side of the Ethernet port.
public protocol EthernetLink: AnyObject {
    /// Put a complete frame (destination first, no frame check sequence) on the wire.
    func send(_ frame: [UInt8])
    /// The next frame from the wire, or nil when none is waiting.
    func receive() -> [UInt8]?
}

/// A link that keeps what the guest sends and hands back what the test queues.
public final class LoopbackEthernetLink: EthernetLink {
    public private(set) var sent: [[UInt8]] = []
    public var incoming: [[UInt8]] = []
    public init() {}
    public func send(_ frame: [UInt8]) { sent.append(frame) }
    public func receive() -> [UInt8]? { incoming.isEmpty ? nil : incoming.removeFirst() }
}
