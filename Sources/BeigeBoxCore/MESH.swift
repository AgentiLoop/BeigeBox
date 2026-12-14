import Foundation

/// A SCSI target on the MESH bus.
public protocol SCSITarget: AnyObject {
    /// Execute a CDB. Returns data-in bytes (or nil for a data-out command
    /// expecting `dataOutLength` bytes) and a status byte.
    func execute(_ cdb: [UInt8]) -> (dataIn: [UInt8], dataOutLength: Int, status: UInt8)
    /// Receive data-out bytes for the last command.
    func receive(_ data: [UInt8])
}

/// SCSI CD-ROM target backed by a CD image of 2048-byte sectors.
/// Commands: SCSI-2 (X3.131-1994) direct-access/CD-ROM subset.
/// The INQUIRY identity is that of an Apple-branded Sony CD-ROM drive, which
/// the Apple CD-ROM driver on Mac OS media recognizes.
public final class SCSICDROM: SCSITarget {
    private(set) var image: (any OpticalMedia)?
    var blockSize = 2048
    var sense: (key: UInt8, asc: UInt8) = (0, 0)
    var pendingModeSelect = 0
    private var ejected = false
    private var preventRemoval = false

    public init(image: BlockImage) { self.image = image }
    public init(media: (any OpticalMedia)?) { image = media }

    var blocks: Int { Int(image?.size ?? 0) / blockSize }

    public func replaceMedia(_ medium: (any OpticalMedia)?) throws {
        guard !preventRemoval || ejected || image?.isPresent != true else {
            throw EmulationError.configuration("Eject the CD/DVD inside the guest first")
        }
        if let medium {
            guard medium.isPresent, medium.size >= 2048, medium.size % 2048 == 0,
                  medium.size / UInt64(blockSize) <= UInt64(UInt32.max) else {
                throw EmulationError.configuration("Invalid or unavailable CD/DVD")
            }
        }
        image = medium; ejected = false; pendingModeSelect = 0
        sense = (0x06, 0x28)
    }

    private func check(_ key: UInt8, _ asc: UInt8) -> ([UInt8], Int, UInt8) {
        sense = (key, asc); return ([], 0, 0x02)
    }

    public func execute(_ c: [UInt8]) -> (dataIn: [UInt8], dataOutLength: Int, status: UInt8) {
        guard let op = c.first, c.count >= MESH.cdbLength(op) else { return check(0x05, 0x24) }
        func be(_ k: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 << 8 | Int(c[k + $1]) } }
        if op != 0x03 && op != 0x12 && sense.key == 0x06 {
            return check(0x06, 0x28)
        }
        if ![0x03, 0x12, 0x1B, 0x1E].contains(op) && (ejected || image?.isPresent != true) {
            return check(0x02, 0x3A)
        }
        switch op {
        case 0x1B:
            if c[4] & 0x02 != 0 {
                if c[4] & 0x01 == 0 {
                    guard !preventRemoval else { return check(0x05, 0x53) }
                    ejected = true // Guest-only eject; never eject or unmount host media.
                } else {
                    guard image?.isPresent == true else { return check(0x02, 0x3A) }
                    ejected = false; sense = (0x06, 0x28)
                    return ([], 0, 0)
                }
            }
            sense = (0, 0); return ([], 0, 0)
        case 0x1E: preventRemoval = c[4] & 1 != 0; sense = (0, 0); return ([], 0, 0)
        case 0x0A, 0x2A, 0xAA: return check(0x07, 0x27)
        case 0x00, 0x2B, 0x35, 0x2F, 0x01, 0x16, 0x17: sense = (0, 0); return ([], 0, 0)
        case 0x03:
            var data = [UInt8](repeating: 0, count: 18)
            data[0] = 0x70; data[2] = sense.key; data[7] = 10; data[12] = sense.asc
            sense = (0, 0)
            return (Array(data.prefix(Int(c[4]) == 0 ? 4 : Int(c[4]))), 0, 0)
        case 0x12:
            var data = [UInt8](repeating: 0x20, count: 36)
            data[0] = 0x05; data[1] = 0x80; data[2] = 0x02; data[3] = 0x02; data[4] = 31 + 22
            data[5] = 0; data[6] = 0; data[7] = 0
            for (k, b) in "SONY    CD-ROM CDU-8005 1.0j".utf8.enumerated() { data[8 + k] = b }
            data += Array("APPLE COMPUTER, INC   ".utf8)
            return (Array(data.prefix(Int(c[4]))), 0, 0)
        case 0x25:
            let last = UInt32(max(1, blocks) - 1), size = UInt32(blockSize)
            return ([UInt8(last >> 24), UInt8((last >> 16) & 0xFF), UInt8((last >> 8) & 0xFF), UInt8(last & 0xFF),
                     UInt8(size >> 24), UInt8((size >> 16) & 0xFF), UInt8((size >> 8) & 0xFF), UInt8(size & 0xFF)], 0, 0)
        case 0x08, 0x28, 0xA8:
            let lba = op == 0x08 ? be(1, 3) & 0x1F_FFFF : be(2, 4)
            var count = op == 0x08 ? Int(c[4]) : (op == 0x28 ? be(7, 2) : be(6, 4))
            if op == 0x08 && count == 0 { count = 256 }
            guard lba + count <= blocks else { return check(0x05, 0x21) }
            guard count <= (32 * 1024 * 1024) / blockSize else { return check(0x05, 0x24) }
            guard let image else { return check(0x02, 0x3A) }
            sense = (0, 0)
            do {
                let data = try image.readBytes(UInt64(lba) * UInt64(blockSize), count: count * blockSize)
                guard data.count == count * blockSize else { return check(0x03, 0x11) }
                return (data, 0, 0)
            } catch OpticalMediaError.notReady { return check(0x02, 0x3A) }
            catch { return check(0x03, 0x11) }
        case 0x1A, 0x5A:
            let ten = op == 0x5A
            let page = c[2] & 0x3F
            let bs = UInt32(blockSize), n = UInt32(blocks)
            let descriptor: [UInt8] = [0, UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF),
                                       0, UInt8((bs >> 16) & 0xFF), UInt8((bs >> 8) & 0xFF), UInt8(bs & 0xFF)]
            var pages: [UInt8] = []
            if page == 0x01 || page == 0x3F { pages += [0x01, 0x06, 0, 0, 0, 0, 0, 0] }
            if page == 0x0D || page == 0x3F { pages += [0x0D, 0x06, 0, 0x02, 0, 0x3C, 0, 0x4B] }
            if page == 0x0E || page == 0x3F { pages += [0x0E, 0x0E, 0x04, 0, 0, 0, 0, 0x4B, 0x01, 0xFF, 0x02, 0xFF, 0, 0, 0, 0] }
            if page == 0x2A || page == 0x3F { pages += [0x2A, 0x12, 0x03, 0, 0x71, 0x60, 0x29, 0, 0x02, 0xC2, 0, 2, 0x02, 0, 0x02, 0xC2, 0, 0, 0, 0] }
            let disableBlock = c[1] & 0x08 != 0
            let body = (disableBlock ? [] : descriptor) + pages
            let header: [UInt8] = ten ? [UInt8((body.count + 6) >> 8), UInt8((body.count + 6) & 0xFF), 0, 0x80, 0, 0, 0, disableBlock ? 0 : 8]
                                      : [UInt8(body.count + 3), 0, 0x80, disableBlock ? 0 : 8]
            let allocation = ten ? be(7, 2) : Int(c[4])
            return (Array((header + body).prefix(allocation)), 0, 0)
        case 0x15, 0x55:
            let length = op == 0x15 ? Int(c[4]) : be(7, 2)
            pendingModeSelect = op == 0x15 ? 6 : 10
            return ([], length, 0)
        case 0x43:
            let msf = c[1] & 0x02 != 0
            let total = Int(image?.size ?? 0) / 2048
            // One synthetic data track, not the host audio/session TOC.
            guard c[2] & 0x0F == 0, c[6] <= 1 || c[6] == 0xAA,
                  !msf || total + 150 < 256 * 4500 else { return check(0x05, 0x24) }
            func address(_ lba: Int) -> [UInt8] {
                if msf { let f = lba + 150; return [0, UInt8(f / 4500), UInt8((f / 75) % 60), UInt8(f % 75)] }
                return [UInt8(lba >> 24), UInt8((lba >> 16) & 0xFF), UInt8((lba >> 8) & 0xFF), UInt8(lba & 0xFF)]
            }
            var toc: [UInt8] = [0, c[6] == 0xAA ? 10 : 18, 1, 1]
            if c[6] != 0xAA { toc += [0, 0x14, 1, 0] + address(0) }
            toc += [0, 0x14, 0xAA, 0] + address(total)
            return (Array(toc.prefix(be(7, 2))), 0, 0)
        case 0x42: // READ SUB-CHANNEL: no audio playing
            return (Array([0, 0x15, 0, 0].prefix(be(7, 2))), 0, 0)
        default:
            return check(0x05, 0x20)
        }
    }


    public func receive(_ data: [UInt8]) {
        // MODE SELECT: honor the block descriptor's block length (512 or 2048).
        let headerLength = pendingModeSelect == 10 ? 8 : 4
        pendingModeSelect = 0
        guard data.count >= headerLength + 8 else { return }
        let descriptorLength = headerLength == 8 ? Int(data[6]) << 8 | Int(data[7]) : Int(data[3])
        guard descriptorLength >= 8 else { return }
        let d = headerLength
        let size = Int(data[d + 5]) << 16 | Int(data[d + 6]) << 8 | Int(data[d + 7])
        if size == 512 || size == 2048 { blockSize = size }
    }
}

/// Apple MESH (Macintosh Enhanced SCSI Hardware) controller, initiator mode.
/// Register layout and bit meanings: Linux drivers/scsi/mesh.h (Paul
/// Mackerras) — registers at 16-byte stride in Heathrow +0x10000.
/// Bus phases are modeled at transaction level; transfers complete at once
/// (PIO through the 16-byte FIFO, or DMA through DBDMA channel 0).
public final class MESH {
    public var targets: [Int: SCSITarget] = [:]
    public var onInterrupt: ((Bool) -> Void)?
    public var dma: DBDMAChannel?
    public var log: [String] = []
    public var cdbCount = 0
    /// Commands a target ended with a status other than GOOD (diagnostics only).
    public private(set) var failedCommands: [String] = []

    var count = 0
    var fifo: [UInt8] = []
    var sequence: UInt8 = 0
    var exception: UInt8 = 0, error: UInt8 = 0, intrMask: UInt8 = 0, interrupt: UInt8 = 0
    var sourceID: UInt8 = 7, destID: UInt8 = 0, syncParams: UInt8 = 2, selTimeout: UInt8 = 25
    var resetAsserted = false

    // SCSI bus / target state.
    enum Phase: UInt8 { case dataOut = 0, dataIn = 1, command = 2, status = 3, messageOut = 6, messageIn = 7 }
    var busy = false, arbitrated = false
    var phase: Phase? = nil
    var target: SCSITarget?
    var commandBytes: [UInt8] = []
    var dataIn: [UInt8] = [], dataInIndex = 0
    var dataOutRemaining = 0, dataOutBuffer: [UInt8] = []
    var statusByte: UInt8 = 0
    var messageIn: [UInt8] = []
    var dmaActive = false

    public init() {}

    public func replaceCDMedia(_ media: (any OpticalMedia)?, id: Int = 3) throws {
        guard let drive = targets[id] as? SCSICDROM else {
            throw EmulationError.configuration("No SCSI CD/DVD drive; choose Start first")
        }
        guard !busy else { throw EmulationError.configuration("SCSI transfer in progress; try again after the guest finishes") }
        try drive.replaceMedia(media)
    }

    /// Hard reset: registers return to their startup values and the bus is released.
    /// Attached targets stay attached.
    public func reset() {
        busFree()
        count = 0; fifo = []; sequence = 0
        exception = 0; error = 0; intrMask = 0; interrupt = 0
        sourceID = 7; destID = 0; syncParams = 2; selTimeout = 25
        resetAsserted = false
        commandBytes = []; dataOutBuffer = []; statusByte = 0
        reqLowReads = 0; pendingDMAOut = []
        updateIRQ()
    }

    public func read(_ register: Int) -> UInt8 {
        switch register {
        case 0: return UInt8(count & 0xFF)
        case 1: return UInt8((count >> 8) & 0xFF)
        case 2:
            let b = fifo.isEmpty ? 0 : fifo.removeFirst()
            pump()
            return b
        case 3: return sequence
        case 4:
            guard let phase else { return 0 }
            // After each completed transfer the target briefly drops REQ before
            // requesting in the next phase (REQ/ACK handshake); model it as the
            // next two status reads seeing REQ low.
            if reqLowReads > 0 { reqLowReads -= 1; return phase.rawValue }
            return 0x20 | phase.rawValue
        case 5: return (busy ? 0x40 : 0) | (resetAsserted ? 0x80 : 0)
        case 6: return UInt8(min(fifo.count, 16))
        case 7: return exception
        case 8: return error
        case 9: return intrMask
        case 10: return interrupt
        case 11: return sourceID
        case 12: return destID
        case 13: return syncParams
        case 14: return 0x02 // MESH id/revision (model choice)
        case 15: return selTimeout
        default: return 0
        }
    }

    public func write(_ register: Int, _ value: UInt8) {
        switch register {
        case 0: count = (count & 0xFF00) | Int(value)
        case 1: count = (count & 0x00FF) | Int(value) << 8
        case 2: fifo.append(value); pump()
        case 3: sequence = value; command(value)
        case 5:
            resetAsserted = value & 0x80 != 0
            if resetAsserted { busFree() }
        case 7: exception &= ~value
        case 8: error &= ~value
        case 9: intrMask = value; updateIRQ()
        case 10:
            interrupt &= ~value
            if interrupt & 0x02 == 0 { exception = 0 }
            if interrupt & 0x04 == 0 { error = 0 }
            updateIRQ()
        case 11: sourceID = value
        case 12: destID = value
        case 13: syncParams = value
        case 15: selTimeout = value
        default: break
        }
    }

    /// Diagnostic trace of sequence commands, CDBs and their outcomes.
    public var trace: ((String) -> Void)?

    private func updateIRQ() { onInterrupt?(interrupt & intrMask != 0) }
    private func done() { trace?("done count \(count) phase \(phase.map { "\($0)" } ?? "-") data \(dataInIndex)/\(dataIn.count)"); interrupt |= 0x01; reqLowReads = 2; updateIRQ() }
    var reqLowReads = 0
    private func raiseException(_ bits: UInt8) { trace?("exception \(bits) count \(count) phase \(phase.map { "\($0)" } ?? "-") data \(dataInIndex)/\(dataIn.count)"); exception |= bits; interrupt |= 0x02; updateIRQ() }
    private func raiseError(_ bits: UInt8) { trace?("error \(bits)"); error |= bits; interrupt |= 0x04; updateIRQ() }

    private func busFree() {
        busy = false; arbitrated = false; phase = nil; target = nil
        dataIn = []; dataInIndex = 0; dataOutRemaining = 0; messageIn = []; dmaActive = false; pending = nil
    }

    private var transferLength: Int { count == 0 ? 65536 : count }

    private func command2(_ value: UInt8) { logging = false; command(value) }
    private var logging = true

    private func command(_ value: UInt8) {
        let op = value & 0x0F, useDMA = value & 0x80 != 0, attention = value & 0x20 != 0
        if logging && log.count > 3000 { log.removeFirst(1000) }
        if logging { log.append(String(format: "seq %02X count %d phase %@", value, count, phase.map { "\($0)" } ?? "-")) }
        trace?("seq \(String(value, radix: 16)) count \(count) phase \(phase.map { "\($0)" } ?? "-") fifo \(fifo.count)")
        switch op {
        case 0x1: // ARBITRATE
            if busy && target != nil { raiseException(0x04); return }
            arbitrated = true; busy = true; done()
        case 0x2: // SELECT
            guard let t = targets[Int(destID & 7)] else {
                busFree(); raiseException(0x01) // selection timeout
                return
            }
            target = t; busy = true
            commandBytes = []
            phase = attention ? .messageOut : .command
            done()
        case 0x7: transfer(.messageOut, useDMA: useDMA, atn: attention)
        case 0x3: transfer(.command, useDMA: useDMA, atn: attention)
        case 0x5: transfer(.dataOut, useDMA: useDMA, atn: attention)
        case 0x6: transfer(.dataIn, useDMA: useDMA, atn: attention)
        case 0x4: transfer(.status, useDMA: useDMA, atn: attention)
        case 0x8: transfer(.messageIn, useDMA: useDMA, atn: attention)
        case 0x9: // BUSFREE: release the bus whether or not a target is connected.
            // The driver uses it both to finish a transaction and to drop a target it
            // only wanted to probe (its scan is ARBITRATE, DISRESEL, SELECT+ATN,
            // ENBRESEL, BUSFREE), so this is not a phase mismatch.
            busFree(); done()
        case 0xA, 0xB, 0xC, 0xD: done()
        case 0xE: // RESETMESH
            fifo = []; count = 0; exception = 0; error = 0; interrupt = 0; busFree(); done()
        case 0xF: fifo = []; done()
        default: raiseError(0x10)
        }
    }

    /// Active information-transfer command: phase, bytes remaining, DMA.
    var pending: (phase: Phase, dma: Bool, atn: Bool)? = nil

    /// Start an information-transfer command for `expected` phase. PIO
    /// transfers progress as the host fills/drains the FIFO; DMA transfers as
    /// DBDMA channel 0 moves data. CMDDONE when the count reaches zero; a
    /// phase change with bytes left raises a phase-mismatch exception.
    private func transfer(_ expected: Phase, useDMA: Bool, atn: Bool) {
        guard let current = phase, target != nil else { raiseError(0x40); return } // unexpected disconnect
        guard current == expected else { raiseException(0x02); return }       // phase mismatch
        if count == 0 { count = 65536 }
        pending = (expected, useDMA, atn)
        if useDMA { dmaActive = true }
        pump()
    }

    /// Advance the pending transfer as far as the FIFO/target allow.
    func pump() {
        guard let p = pending else { return }
        switch p.phase {
        case .messageOut, .command, .dataOut:
            if p.dma { pendingDMAOut.removeAll(); return }
            while count > 0 && !fifo.isEmpty {
                let byte = fifo.removeFirst(); count -= 1
                accept(byte, p.phase)
                if phase != p.phase { break }
            }
        case .dataIn, .status, .messageIn:
            if p.dma { return }
            while count > 0 && fifo.count < 16, phase == p.phase, let byte = nextInputByte(p.phase) {
                fifo.append(byte); count -= 1
            }
        }
        settle(p.phase)
    }

    private func settle(_ expected: Phase) {
        guard pending != nil else { return }
        if count == 0 {
            if expected == .messageOut && !(pending?.atn ?? false) && phase == .messageOut { phase = .command }
            pending = nil; dmaActive = false; done()
        } else if phase != expected {
            pending = nil; dmaActive = false; raiseException(0x02)
        }
    }

    private func accept(_ byte: UInt8, _ p: Phase) {
        switch p {
        case .messageOut:
            break // identify / other messages accepted
        case .command:
            commandBytes.append(byte)
            if commandBytes.count >= Self.cdbLength(commandBytes[0]) {
                execute(commandBytes); commandBytes = []
            }
        case .dataOut: receiveDataOut([byte])
        default: break
        }
    }

    private func nextInputByte(_ p: Phase) -> UInt8? {
        switch p {
        case .dataIn:
            guard dataInIndex < dataIn.count else { return nil }
            let b = dataIn[dataInIndex]; dataInIndex += 1
            if dataInIndex >= dataIn.count { phase = .status }
            return b
        case .status:
            phase = .messageIn; messageIn = [0x00] // COMMAND COMPLETE follows
            return statusByte
        case .messageIn:
            guard !messageIn.isEmpty else { return nil }
            let m = messageIn.removeFirst()
            if messageIn.isEmpty { phase = nil; target = nil; busy = false } // target releases the bus
            return m
        default: return nil
        }
    }

    var pendingDMAOut: [UInt8] = []

    private func execute(_ cdb: [UInt8]) {
        guard let target else { return }
        cdbCount += 1
        let result = target.execute(cdb)
        statusByte = result.status
        dataIn = result.dataIn; dataInIndex = 0
        dataOutRemaining = result.dataOutLength; dataOutBuffer = []
        log.append("CDB " + cdb.map { String(format: "%02X", $0) }.joined(separator: " ") + " -> \(result.dataIn.count) bytes, status \(result.status)")
        trace?(log[log.count - 1])
        if result.status != 0 && failedCommands.count < 1000 { failedCommands.append(log[log.count - 1]) }
        if !dataIn.isEmpty { phase = .dataIn }
        else if dataOutRemaining > 0 { phase = .dataOut }
        else { phase = .status }
    }

    private func receiveDataOut(_ bytes: [UInt8]) {
        dataOutBuffer += bytes
        if dataOutBuffer.count >= dataOutRemaining {
            target?.receive(Array(dataOutBuffer.prefix(dataOutRemaining)))
            dataOutRemaining = 0
            phase = .status
        }
    }

    /// DBDMA device side: bytes requested by INPUT descriptors.
    func dmaInput(_ want: Int) -> [UInt8]? {
        guard let p = pending, p.dma, [.dataIn, .status, .messageIn].contains(p.phase) else { return nil }
        var bytes: [UInt8] = []
        while bytes.count < want && count > 0 && phase == p.phase, let b = nextInputByte(p.phase) {
            bytes.append(b); count -= 1
        }
        settle(p.phase)
        return bytes
    }

    /// DBDMA device side: bytes supplied by OUTPUT descriptors.
    func dmaOutput(_ bytes: [UInt8]) {
        guard let p = pending, p.dma else { return }
        for b in bytes where count > 0 && phase == p.phase { count -= 1; accept(b, p.phase) }
        settle(p.phase)
    }

    static func cdbLength(_ op: UInt8) -> Int {
        switch op >> 5 { case 0: return 6; case 1, 2: return 10; case 5: return 12; default: return 6 }
    }
}
