import Foundation
import Darwin

/// Backing store for a disk or CD image (read/write file, or read-only).
public final class BlockImage {
    public let url: URL
    public let readOnly: Bool
    public let size: UInt64
    private let handle: FileHandle

    public init(url: URL, readOnly: Bool) throws {
        self.url = url
        self.readOnly = readOnly
        handle = readOnly ? try FileHandle(forReadingFrom: url) : try FileHandle(forUpdating: url)
        size = try handle.seekToEnd()
    }

    /// Create a blank (all-zero, sparse) image file of `mebibytes` MiB. Never overwrites.
    public static func createBlank(url: URL, mebibytes: Int) throws {
        guard !FileManager.default.fileExists(atPath: url.path),
              FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw EmulationError.configuration("Cannot create disk image at \(url.path)")
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(mebibytes) << 20)
        try handle.close()
    }

    public func read(_ offset: UInt64, _ count: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        read(offset, count, into: &bytes)
        return bytes
    }

    public func readExact(_ offset: UInt64, count: Int) throws -> [UInt8] {
        guard count >= 0, count <= 32 * 1024 * 1024, offset <= size,
              UInt64(count) <= size - offset else { throw OpticalMediaError.readFailure }
        var bytes = [UInt8](repeating: 0, count: count)
        try bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var done = 0
            while done < count {
                let n = pread(handle.fileDescriptor, base + done, count - done, off_t(offset) + off_t(done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw OpticalMediaError.readFailure }
                done += n
            }
        }
        return bytes
    }

    func read(_ offset: UInt64, _ count: Int, into bytes: inout [UInt8]) {
        if bytes.count != count { bytes = [UInt8](repeating: 0, count: count) }
        guard count > 0 else { return }
        bytes.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var done = 0
            while offset < size && done < count {
                let n = pread(handle.fileDescriptor, base + done, count - done, off_t(offset) + off_t(done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { break }
                done += n
            }
            if done < count { memset(base + done, 0, count - done) }
        }
    }

    public func write(_ offset: UInt64, _ bytes: [UInt8]) {
        guard !readOnly, offset <= size, UInt64(bytes.count) <= size - offset else { return }
        bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var done = 0
            while done < bytes.count {
                let n = pwrite(handle.fileDescriptor, base + done, bytes.count - done, off_t(offset) + off_t(done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { break }
                done += n
            }
        }
    }
}

/// One ATA (hard disk) or ATAPI (CD-ROM) device.
/// References: ANSI ATA/ATAPI-4 (T13/1153D) for task-file protocol, IDENTIFY
/// data and commands; SFF-8020i / MMC-2 for ATAPI packet commands.
public final class ATADevice {
    public enum Kind { case disk, cdrom }
    public let kind: Kind
    public let image: BlockImage?
    public private(set) var media: (any OpticalMedia)?
    private var ejected = false
    private var preventRemoval = false
    var sectorSize: Int { kind == .cdrom ? 2048 : 512 }
    var sectorCount: UInt64 { (kind == .cdrom ? media?.size ?? 0 : image?.size ?? 0) / UInt64(sectorSize) }
    var mediaPresent: Bool { !ejected && media?.isPresent == true }
    // ATAPI sense data.
    var senseKey: UInt8 = 0, asc: UInt8 = 0
    var mediaChanged = true
    var multipleCount = 16
    /// SSD mode (disks only): IDENTIFY reports a non-rotating medium (word 217) and
    /// multiword DMA modes 0-2 (word 63), so the guest moves whole transfers through the
    /// channel's DBDMA engine instead of 16-bit PIO register loads. Off: the PIO-only disk.
    public var solidState = true
    /// The multiword DMA mode the host selected with SET FEATURES 03h, if any.
    var dmaMode: Int? = nil

    public init(kind: Kind, image: BlockImage) {
        self.kind = kind
        self.image = kind == .disk ? image : nil
        media = kind == .cdrom ? image : nil
    }

    public init(cdrom media: (any OpticalMedia)? = nil) {
        kind = .cdrom; image = nil; self.media = media
    }

    /// Replace the disc, not the drive. Call between guest execution slices.
    public func replaceMedia(_ medium: (any OpticalMedia)?) throws {
        guard kind == .cdrom else { throw EmulationError.configuration("Not a CD/DVD drive") }
        guard !preventRemoval || !mediaPresent else {
            throw EmulationError.configuration("Eject the CD/DVD inside the guest first")
        }
        if let medium {
            guard medium.isPresent, medium.size >= 2048, medium.size % 2048 == 0,
                  medium.size / 2048 <= UInt64(UInt32.max) else {
                throw EmulationError.configuration("Invalid or unavailable CD/DVD")
            }
        }
        media = medium; ejected = false; mediaChanged = true
        senseKey = 0; asc = 0
    }

    func startStop(_ flags: UInt8) -> Bool {
        guard flags & 2 != 0 else { return true }
        if flags & 1 == 0 {
            guard !preventRemoval else { senseKey = 5; asc = 0x53; return false }
            ejected = true; mediaChanged = true
        } else {
            guard media?.isPresent == true else { senseKey = 2; asc = 0x3A; return false }
            ejected = false; mediaChanged = true
        }
        return true
    }

    func prevent(_ value: Bool) { preventRemoval = value }

    /// The drive's CHS geometry (IDENTIFY words 1, 3 and 6): 16 heads, and the most sectors to
    /// a track, 63 at most, that divide the medium into whole cylinders, so that the geometry
    /// and the LBA capacity (words 60-61) name the same number of sectors, as they do on the
    /// drives of the time. Rhapsody's IDE driver takes the capacity from the geometry: with 63
    /// sectors on every image it saw "2080 cylinders, 16 heads, 63 spt", 1023 MB of a 1024 MB
    /// disk, while Mac OS had partitioned it by the LBA count. Its installer's newfs then
    /// failed on its first write, to the partition's last block, 500 sectors past what the
    /// driver would address ("write error: 1047546 / wtfs: Invalid argument", DISK
    /// INITIALIZATION FAILED; trace of 2026-12-11). A medium that no track length divides
    /// keeps 63 sectors, and the remainder is out of reach of whoever goes by the geometry.
    var geometry: (cylinders: Int, heads: Int, sectors: Int) {
        for sectors in stride(from: 63, through: 1, by: -1) where sectorCount % UInt64(16 * sectors) == 0 {
            let cylinders = sectorCount / UInt64(16 * sectors)
            if cylinders <= 65535 { return (Int(cylinders), 16, sectors) }
        }
        return (Int(min(16383, sectorCount / (16 * 63))), 16, 63)
    }
    /// The translation CHS addresses are read by: the drive's geometry, until the host sets
    /// its own with INITIALIZE DEVICE PARAMETERS.
    var translation: (heads: Int, sectors: Int)? = nil
    var heads: Int { translation?.heads ?? geometry.heads }
    var sectorsPerTrack: Int { translation?.sectors ?? geometry.sectors }

    func identify() -> [UInt8] {
        var words = [UInt16](repeating: 0, count: 256)
        func string(_ text: String, _ start: Int, _ length: Int) {
            let padded = Array((text + String(repeating: " ", count: length * 2)).utf8.prefix(length * 2))
            for k in 0..<length { words[start + k] = UInt16(padded[2 * k]) << 8 | UInt16(padded[2 * k + 1]) }
        }
        if kind == .cdrom {
            words[0] = 0x85C0 // ATAPI, CD-ROM, removable, 12-byte packets, DRQ within 50 µs
            string("BB0001", 10, 10); string("1.0", 23, 4); string("BeigeBox ATAPI CD-ROM", 27, 20)
            words[49] = 0x0200 // LBA
            words[53] = 0x0002; words[64] = 0x0003; words[80] = 0x0010
        } else {
            let lba = UInt32(min(sectorCount, 0x0FFF_FFFF))
            words[0] = 0x0040 // fixed disk
            let geometry = self.geometry
            words[1] = UInt16(geometry.cylinders); words[3] = UInt16(geometry.heads); words[6] = UInt16(geometry.sectors)
            string("BB0001", 10, 10); string("1.0", 23, 4); string("BeigeBox ATA Disk", 27, 20)
            words[47] = 0x8010 // READ/WRITE MULTIPLE up to 16 sectors
            words[49] = 0x0200 // LBA supported
            words[53] = 0x0001
            // The current translation: the geometry, or what the host set in its place.
            let cylinders = translation == nil ? UInt64(geometry.cylinders) : min(65535, sectorCount / UInt64(heads * sectorsPerTrack))
            words[54] = UInt16(cylinders); words[55] = UInt16(heads); words[56] = UInt16(sectorsPerTrack)
            let chs = UInt32(cylinders) * UInt32(heads * sectorsPerTrack)
            words[57] = UInt16(chs & 0xFFFF); words[58] = UInt16(chs >> 16)
            words[59] = 0x0100 | UInt16(multipleCount)
            words[60] = UInt16(lba & 0xFFFF); words[61] = UInt16(lba >> 16)
            words[64] = 0x0003; words[80] = 0x0010; words[82] = 0x4000; words[83] = 0x4000; words[84] = 0x4000
            if solidState {
                string("BeigeBox SSD", 27, 20)
                words[53] = 0x0003 // words 64-70 valid
                words[63] = 0x0007 | (dmaMode.map { UInt16(0x0100) << UInt16($0) } ?? 0) // MW DMA 0-2
                words[65] = 120; words[66] = 120; words[67] = 120; words[68] = 120 // ns cycle times
                words[217] = 0x0001 // nominal media rotation rate: non-rotating (solid state)
            }
        }
        return words.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    }
}

/// ATA channel task file as wired into Heathrow (byte registers spaced 16
/// bytes apart; register 22 at +0x160 is alternate status / device control).
public final class ATAChannel {
    public var devices: [ATADevice?] = [nil, nil]
    public var onInterrupt: ((Bool) -> Void)?
    var features: UInt8 = 0, count: UInt8 = 0, sector: UInt8 = 0, cylinderLow: UInt8 = 0, cylinderHigh: UInt8 = 0
    var deviceHead: UInt8 = 0xA0
    var status: [UInt8] = [0x50, 0x50]
    var error: UInt8 = 0x01
    var control: UInt8 = 0
    var buffer: [UInt8] = []
    var bufferIndex = 0
    private var readBlockEnd = 0
    var interruptPending = false
    /// Remaining work after the current buffer drains (multi-sector transfers).
    var pendingRead: (lba: UInt64, sectors: Int)? = nil
    var pendingWrite: (lba: UInt64, sectors: Int)? = nil
    var packetPhase = false
    var atapiRemaining: ArraySlice<UInt8> = []
    var atapiChunk = 0
    public var timing: UInt32 = 0
    /// Commands received, by opcode (diagnostics only).
    public private(set) var commandCounts: [UInt8: Int] = [:]
    /// Commands accepted, in all. The live window watches it: a guest reading or writing a
    /// drive is working, however little it is drawing.
    public private(set) var commandTotal: UInt64 = 0
    private let tracesCommands = ProcessInfo.processInfo.environment["BEIGEBOX_ATA_TRACE"] == "1"
    private var traceLines = 0

    private func trace(_ event: String) {
        guard tracesCommands, traceLines < 512 else { return }
        traceLines += 1
        print("ATA: \(event) unit=\(selected) status=\(status[selected]) control=\(control) pending=\(interruptPending)")
    }

    public init() {}

    public func replaceCDMedia(_ media: (any OpticalMedia)?, unit: Int = 0) throws {
        guard devices.indices.contains(unit), let drive = devices[unit], drive.kind == .cdrom else {
            throw EmulationError.configuration("No CD/DVD drive on this connection; choose Start first")
        }
        guard selected != unit || (buffer.isEmpty && atapiRemaining.isEmpty && !packetPhase && completing == nil) else {
            throw EmulationError.configuration("CD/DVD transfer in progress; try again after the guest finishes")
        }
        try drive.replaceMedia(media)
    }

    var selected: Int { Int(deviceHead >> 4) & 1 }
    var device: ATADevice? { devices[selected] }

    func setSignature(_ d: ATADevice?) {
        count = 1; sector = 1
        if d?.kind == .cdrom { cylinderLow = 0x14; cylinderHigh = 0xEB } else { cylinderLow = 0; cylinderHigh = 0 }
    }

    /// Instructions a drive stays busy between accepting a command or a data block and
    /// reporting the outcome (0 = at once). A drive that answers within the very instruction
    /// that wrote the command interrupts the host inside its own request-start code: the
    /// Mac OS ATA manager is then re-entered on every read and, with virtual memory on,
    /// never releases its hold on the VM system (the "bus error" at "Welcome to Mac OS").
    public var completionDelay = 0
    private var completing: (unit: Int, status: UInt8, remaining: Int)? = nil

    /// The outcome just placed in the status register is reported: at once, or after
    /// `completionDelay` instructions during which the drive shows BSY.
    func raise() {
        guard completionDelay > 0 else { interrupt(); return }
        completing = (selected, status[selected], completionDelay)
        status[selected] = 0x80
    }

    private func interrupt() {
        if control & 0x02 == 0 { interruptPending = true; onInterrupt?(true) }
        if tracesCommands { trace("completion") }
    }

    public func tick(_ instructions: Int) {
        guard var c = completing else { return }
        c.remaining -= instructions
        completing = c.remaining > 0 ? c : nil
        if completing == nil { status[c.unit] = c.status; interrupt() }
    }

    func reset() {
        for k in 0..<2 { status[k] = devices[k].map { $0.kind == .cdrom ? 0x00 : 0x50 } ?? 0 }
        error = 0x01
        deviceHead = 0xA0
        setSignature(devices[0])
        buffer = []; bufferIndex = 0; pendingRead = nil; pendingWrite = nil; packetPhase = false
        completing = nil; dmaTransfer = nil
    }

    // MARK: DMA (SSD mode)

    /// The READ/WRITE DMA command the channel's DBDMA engine has still to move: the unit,
    /// the next byte's offset in the image, the bytes left and the direction.
    private var dmaTransfer: (unit: Int, offset: UInt64, remaining: Int, write: Bool)? = nil

    /// DBDMA INPUT: the next `count` bytes of a READ DMA, or nil (the channel waits) while
    /// none is in progress.
    public func dmaInput(_ count: Int) -> [UInt8]? {
        guard let t = dmaTransfer, !t.write, let image = devices[t.unit]?.image else { return nil }
        let n = min(count, t.remaining)
        var bytes: [UInt8] = []
        image.read(t.offset, n, into: &bytes)
        advanceDMA(n)
        return bytes
    }

    /// Whether a WRITE DMA is waiting for data; DBDMA OUTPUT waits until one is.
    public var dmaOutputReady: Bool { dmaTransfer?.write == true }

    /// DBDMA OUTPUT: bytes of a WRITE DMA, committed to the image as they arrive.
    public func dmaOutput(_ bytes: [UInt8]) {
        guard let t = dmaTransfer, t.write, let image = devices[t.unit]?.image else { return }
        let n = min(bytes.count, t.remaining)
        image.write(t.offset, n == bytes.count ? bytes : Array(bytes.prefix(n)))
        advanceDMA(n)
    }

    private func advanceDMA(_ n: Int) {
        guard var t = dmaTransfer else { return }
        t.offset += UInt64(n); t.remaining -= n
        guard t.remaining == 0 else { dmaTransfer = t; return }
        dmaTransfer = nil
        setLBA(t.offset / 512 - 1)
        count = 0
        status[t.unit] = 0x50
        raise()
    }

    /// Hardware reset line: besides `reset()`, clears the remaining task-file state, the
    /// interrupt, the timing register and each drive's negotiated settings.
    func hardReset() {
        features = 0; control = 0; timing = 0
        atapiRemaining = []; atapiChunk = 0
        readMultiple = 1; writeMultiple = 1; writtenInBlock = 0
        if interruptPending { interruptPending = false; onInterrupt?(false) }
        for d in devices { d?.senseKey = 0; d?.asc = 0; d?.mediaChanged = true; d?.multipleCount = 16; d?.translation = nil; d?.dmaMode = nil }
        reset()
    }

    public func read(register: Int, width: Int) -> UInt32 {
        if register == 0 {
            let end = pendingRead == nil ? buffer.count : readBlockEnd
            if width == 4, bufferIndex + 4 <= min(buffer.count, end) {
                let index = bufferIndex
                let value = buffer.withUnsafeBytes {
                    UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: index, as: UInt32.self))
                }
                bufferIndex += 4
                if bufferIndex == end { bufferDrained() }
                return value
            }
            var value: UInt32 = 0
            for _ in 0..<(width == 4 ? 2 : 1) { value = value << 16 | UInt32(readDataWord().byteSwapped) }
            return value
        }
        guard device != nil else { return 0 }
        switch register {
        case 1: return UInt32(error)
        case 2: return UInt32(count)
        case 3: return UInt32(sector)
        case 4: return UInt32(cylinderLow)
        case 5: return UInt32(cylinderHigh)
        case 6: return UInt32(deviceHead)
        case 7:
            if tracesCommands && interruptPending { trace("status acknowledgement") }
            if interruptPending { interruptPending = false; onInterrupt?(false) }
            return UInt32(status[selected])
        case 22: return UInt32(status[selected])
        default: return 0
        }
    }

    public func write(register: Int, width: Int, value: UInt32) {
        let byte = UInt8(truncatingIfNeeded: value)
        switch register {
        case 0:
            if width == 4, !packetPhase, pendingWrite != nil,
               status[selected] & 0x08 != 0, buffer.count % 512 < 508 {
                var bytes = value.bigEndian
                withUnsafeBytes(of: &bytes) { buffer.append(contentsOf: $0) }
                return
            }
            for k in (0..<(width == 4 ? 2 : 1)).reversed() {
                writeDataWord(UInt16(truncatingIfNeeded: value >> UInt32(16 * k)).byteSwapped)
            }
        case 1: features = byte
        case 2: count = byte
        case 3: sector = byte
        case 4: cylinderLow = byte
        case 5: cylinderHigh = byte
        case 6: deviceHead = byte | 0xA0
        case 7: command(byte)
        case 22:
            if tracesCommands { trace("device control -> \(byte)") }
            if byte & 0x04 != 0 && control & 0x04 == 0 { reset() }
            control = byte
            if control & 0x02 != 0 && interruptPending { onInterrupt?(false) }
        default: break
        }
    }

    private var lba: UInt64 {
        if deviceHead & 0x40 != 0 {
            return UInt64(deviceHead & 0x0F) << 24 | UInt64(cylinderHigh) << 16 | UInt64(cylinderLow) << 8 | UInt64(sector)
        }
        let cylinder = UInt64(cylinderHigh) << 8 | UInt64(cylinderLow)
        let heads = UInt64(device?.heads ?? 16), sectors = UInt64(device?.sectorsPerTrack ?? 63)
        return (cylinder * heads + UInt64(deviceHead & 0x0F)) * sectors + UInt64(max(sector, 1)) - 1
    }

    private func setLBA(_ value: UInt64) {
        if deviceHead & 0x40 != 0 {
            sector = UInt8(value & 0xFF); cylinderLow = UInt8((value >> 8) & 0xFF)
            cylinderHigh = UInt8((value >> 16) & 0xFF); deviceHead = (deviceHead & 0xF0) | UInt8((value >> 24) & 0x0F)
        }
    }

    private func fail(_ code: UInt8 = 0x04) {
        error = code
        status[selected] = 0x51
        raise()
    }

    private func command(_ op: UInt8) {
        guard let d = device else { return }
        if tracesCommands { trace("command \(String(op, radix: 16)) features=\(features) count=\(count)") }
        commandCounts[op, default: 0] += 1
        commandTotal &+= 1
        completing = nil
        pendingRead = nil; pendingWrite = nil; packetPhase = false; dmaTransfer = nil
        error = 0
        if d.kind == .cdrom && ![0xA0, 0xA1, 0x08, 0x90, 0xEF, 0xE5, 0x00].contains(op) {
            if op == 0xEC { setSignature(d); fail(0x04); return } // ATAPI aborts IDENTIFY DEVICE
            fail(); return
        }
        switch op {
        case 0xEC, 0xA1: provide(d.identify())
        case 0xC8, 0xC9, 0xCA, 0xCB where d.solidState:
            // READ/WRITE DMA: the data moves through this channel's DBDMA engine
            // (dmaInput/dmaOutput); the drive interrupts once, when the last byte has moved.
            let sectors = count == 0 ? 256 : Int(count), start = lba
            guard start + UInt64(sectors) <= d.sectorCount else { fail(0x10); return }
            dmaTransfer = (selected, start * 512, sectors * 512, op >= 0xCA)
            status[selected] = 0x58
        case 0x20, 0x21, 0xC4, 0xC8:
            let sectors = count == 0 ? 256 : Int(count)
            buffer.removeAll(keepingCapacity: true); bufferIndex = 0
            pendingRead = (lba, sectors)
            nextReadBlock(d, multiple: op == 0xC4 ? d.multipleCount : 1)
        case 0x30, 0x31, 0xC5, 0xCA:
            let sectors = count == 0 ? 256 : Int(count)
            pendingWrite = (lba, sectors)
            writeMultiple = op == 0xC5 ? d.multipleCount : 1; writtenInBlock = 0
            buffer.removeAll(keepingCapacity: true); bufferIndex = 0
            buffer.reserveCapacity(min(writeMultiple, sectors) * 512)
            status[selected] = 0x58 // DRQ for first block (no interrupt before first data on PIO out)
        case 0x91:
            // INITIALIZE DEVICE PARAMETERS: sectors to a track in the count register, the
            // last head's number in the head field. CHS addresses are read by it from now on.
            if count > 0 { d.translation = (Int(deviceHead & 0x0F) + 1, Int(count)) }
            status[selected] = 0x50; raise()
        case 0xEF where features == 0x03 && count & 0xF8 == 0x20 && count & 7 <= 2 && d.solidState:
            d.dmaMode = Int(count & 7) // SET FEATURES: select multiword DMA mode
            status[selected] = 0x50; raise()
        case 0x40, 0x41, 0x10, 0x70, 0xE0, 0xE1, 0xE2, 0xE3, 0xE6, 0xE7, 0xEA, 0xEF, 0x00:
            status[selected] = 0x50; raise()
        case 0xE5: count = 0xFF; status[selected] = 0x50; raise()
        case 0xC6: d.multipleCount = max(1, Int(count)); status[selected] = 0x50; raise()
        case 0x08, 0x90:
            setSignature(d); error = 0x01
            status[selected] = d.kind == .cdrom ? 0x00 : 0x50; raise()
        case 0xA0:
            packetPhase = true
            buffer = []; bufferIndex = 0
            count = 0x01 // C/D=1, I/O=0: host sends command packet
            status[selected] = 0x58
        default: fail()
        }
    }

    private func provide(_ data: [UInt8]) {
        buffer = data; bufferIndex = 0
        status[selected] = 0x58
        raise()
    }

    private func nextReadBlock(_ d: ATADevice, multiple: Int) {
        // Last block read: the transfer is over, DRQ drops (no further interrupt).
        guard let pending = pendingRead, pending.sectors > 0 else { pendingRead = nil; status[selected] = 0x50; return }
        let n = min(multiple, pending.sectors)
        guard pending.lba + UInt64(n) <= d.sectorCount else { pendingRead = nil; fail(0x10); return }
        // Read ahead only within this command; retain the guest's block/interrupt boundaries.
        if bufferIndex >= buffer.count {
            let sectors = Int(min(UInt64(pending.sectors), d.sectorCount - pending.lba))
            d.image?.read(pending.lba * 512, sectors * 512, into: &buffer)
            bufferIndex = 0
        }
        readBlockEnd = bufferIndex + n * 512
        pendingRead = (pending.lba + UInt64(n), pending.sectors - n)
        setLBA(pending.lba + UInt64(n) - 1)
        count = UInt8(truncatingIfNeeded: pending.sectors - n)
        readMultiple = multiple
        status[selected] = 0x58
        raise()
    }
    private var readMultiple = 1
    /// Sectors per interrupt on the current write (WRITE MULTIPLE block size, else 1).
    private var writeMultiple = 1, writtenInBlock = 0

    func readDataWord() -> UInt16 {
        guard bufferIndex + 1 < buffer.count else { return 0 }
        let index = bufferIndex
        let word = buffer.withUnsafeBytes {
            UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: index, as: UInt16.self))
        }
        bufferIndex += 2
        if bufferIndex >= (pendingRead == nil ? buffer.count : readBlockEnd) { bufferDrained() }
        return word
    }

    func writeDataWord(_ word: UInt16) {
        guard status[selected] & 0x08 != 0 else { return }
        buffer.append(UInt8(word & 0xFF)); buffer.append(UInt8(word >> 8))
        if packetPhase && buffer.count >= 12 { packetPhase = false; packet(Array(buffer.prefix(12))); return }
        if buffer.count % 512 == 0, let pending = pendingWrite, let d = device {
            guard pending.lba < d.sectorCount else { pendingWrite = nil; buffer = []; fail(0x10); return }
            pendingWrite = pending.sectors > 1 ? (pending.lba + 1, pending.sectors - 1) : nil
            setLBA(pending.lba)
            status[selected] = pendingWrite == nil ? 0x50 : 0x58
            writtenInBlock += 1
            // Commit before acknowledging the block; never retain acknowledged writes.
            // At the image boundary, preserve valid sectors before reporting the next error.
            if pendingWrite == nil || writtenInBlock >= writeMultiple || pending.lba + 1 == d.sectorCount {
                d.image?.write((pending.lba + 1 - UInt64(buffer.count / 512)) * 512, buffer)
                buffer.removeAll(keepingCapacity: true)
            }
            if pendingWrite == nil || writtenInBlock >= writeMultiple { writtenInBlock = 0; raise() }
        }
    }

    private func bufferDrained() {
        if let d = device, pendingRead != nil {
            nextReadBlock(d, multiple: readMultiple)
            if pendingRead == nil { buffer.removeAll(keepingCapacity: true); bufferIndex = 0 }
            return
        }
        bufferIndex = 0
        buffer.removeAll(keepingCapacity: true)
        if !atapiRemaining.isEmpty {
            sendATAPIChunk()
        } else if device?.kind == .cdrom && count & 0x02 != 0 {
            atapiComplete()
        } else {
            status[selected] = 0x50
        }
    }

    // MARK: ATAPI

    private func atapiComplete(check: Bool = false) {
        count = 0x03 // C/D=1, I/O=1: status phase
        status[selected] = check ? 0x51 : 0x50
        error = check ? (device?.senseKey ?? 0) << 4 : 0
        raise()
    }

    private func atapiData(_ data: [UInt8], allocation: Int) {
        let payload = data.prefix(allocation)
        if payload.isEmpty { atapiComplete(); return }
        let limit = Int(cylinderHigh) << 8 | Int(cylinderLow)
        atapiChunk = limit == 0 || limit == 0xFFFF ? 0xFFFE : limit & ~1
        atapiRemaining = payload
        sendATAPIChunk()
    }

    private func sendATAPIChunk() {
        let length = min(atapiRemaining.count, max(2, atapiChunk))
        buffer.removeAll(keepingCapacity: true)
        buffer.append(contentsOf: atapiRemaining.prefix(length))
        bufferIndex = 0
        atapiRemaining.removeFirst(length)
        if atapiRemaining.isEmpty { atapiRemaining = [] }
        cylinderLow = UInt8(length & 0xFF); cylinderHigh = UInt8(length >> 8)
        count = 0x02 // I/O=1, C/D=0: data to host
        status[selected] = 0x58
        raise()
    }

    private func check(_ key: UInt8, _ code: UInt8) {
        device?.senseKey = key; device?.asc = code
        atapiComplete(check: true)
    }

    private func packet(_ p: [UInt8]) {
        guard let d = device else { return }
        print("ATAPI packet: " + p.map { String(format: "%02X", $0) }.joined(separator: " "))
        buffer = []; bufferIndex = 0
        let be32 = { (k: Int) -> Int in Int(p[k]) << 24 | Int(p[k + 1]) << 16 | Int(p[k + 2]) << 8 | Int(p[k + 3]) }
        let be16 = { (k: Int) -> Int in Int(p[k]) << 8 | Int(p[k + 1]) }
        if p[0] != 0x03 && p[0] != 0x12 && d.mediaChanged {
            d.mediaChanged = false
            check(0x06, 0x28); return // UNIT ATTENTION: medium may have changed
        }
        if ![0x03, 0x12, 0x1B, 0x1E, 0x46, 0xBD, 0x5A, 0x1A].contains(p[0]) && !d.mediaPresent {
            check(0x02, 0x3A); return
        }
        switch p[0] {
        case 0x1B:
            if d.startStop(p[4]) { d.senseKey = 0; d.asc = 0; atapiComplete() }
            else { atapiComplete(check: true) }
        case 0x1E: d.prevent(p[4] & 1 != 0); d.senseKey = 0; d.asc = 0; atapiComplete()
        case 0x00, 0x2B, 0x35, 0x55, 0x15, 0xBB: d.senseKey = 0; atapiComplete()
        case 0x03:
            var sense = [UInt8](repeating: 0, count: 18)
            sense[0] = 0x70; sense[2] = d.senseKey; sense[7] = 10; sense[12] = d.asc
            d.senseKey = 0; d.asc = 0
            atapiData(sense, allocation: Int(p[4]))
        case 0x12:
            var inquiry = [UInt8](repeating: 0x20, count: 36)
            inquiry[0] = 0x05; inquiry[1] = 0x80; inquiry[2] = 0x00; inquiry[3] = 0x21; inquiry[4] = 31
            inquiry[5] = 0; inquiry[6] = 0; inquiry[7] = 0
            for (k, c) in "BEIGEBOXCD-ROM          1.0 ".utf8.enumerated() where 8 + k < 36 { inquiry[8 + k] = c }
            atapiData(inquiry, allocation: Int(p[4]))
        case 0x25:
            let last = UInt32(max(1, d.sectorCount) - 1)
            atapiData([UInt8(last >> 24), UInt8((last >> 16) & 0xFF), UInt8((last >> 8) & 0xFF), UInt8(last & 0xFF), 0, 0, 0x08, 0], allocation: 8)
        case 0x28, 0xA8:
            let start = UInt64(be32(2))
            let blocks = p[0] == 0x28 ? be16(7) : be32(6)
            if blocks == 0 { atapiComplete(); return }
            guard start + UInt64(blocks) <= d.sectorCount else { check(0x05, 0x21); return }
            guard blocks <= 16384 else { check(0x05, 0x24); return }
            guard let media = d.media else { check(0x02, 0x3A); return }
            do {
                let bytes = try media.readBytes(start * 2048, count: blocks * 2048)
                guard bytes.count == blocks * 2048 else { check(0x03, 0x11); return }
                atapiData(bytes, allocation: bytes.count)
            } catch OpticalMediaError.notReady { check(0x02, 0x3A) }
            catch { check(0x03, 0x11) }
        case 0x43: // READ TOC: formatted, session, or full TOC
            let msf = p[1] & 0x02 != 0
            let format = p[2] & 0x0F == 0 ? p[9] >> 6 : p[2] & 0x0F
            guard !(msf || format == 2) || d.sectorCount + 150 < 256 * 4500 else { check(0x05, 0x24); return }
            func msfAddress(_ lba: UInt64) -> [UInt8] {
                let f = lba + 150
                return [UInt8(f / 4500), UInt8((f / 75) % 60), UInt8(f % 75)]
            }
            func address(_ lba: UInt64) -> [UInt8] {
                if msf { return [0] + msfAddress(lba) }
                return [UInt8(lba >> 24), UInt8((lba >> 16) & 0xFF), UInt8((lba >> 8) & 0xFF), UInt8(lba & 0xFF)]
            }
            var toc: [UInt8] = [0, 0, 1, 1]
            switch format {
            case 0:
                guard p[6] <= 1 || p[6] == 0xAA else { check(0x05, 0x24); return }
                if p[6] <= 1 { toc += [0, 0x14, 1, 0] + address(0) }
                toc += [0, 0x14, 0xAA, 0] + address(d.sectorCount)
            case 1:
                toc += [0, 0x14, 1, 0] + address(0)
            case 2:
                guard p[6] <= 1 else { check(0x05, 0x24); return }
                // Full TOC uses 11-byte Q-subchannel descriptors in MSF.
                let points: [(UInt8, [UInt8])] = [
                    (0xA0, [1, 0, 0]), (0xA1, [1, 0, 0]),
                    (0xA2, msfAddress(d.sectorCount)), (1, msfAddress(0))
                ]
                for (point, location) in points {
                    toc += [1, 0x14, 0, point, 0, 0, 0, 0] + location
                }
            default: check(0x05, 0x24); return
            }
            toc[1] = UInt8(toc.count - 2)
            atapiData(toc, allocation: be16(7))
        case 0x5A, 0x1A: // MODE SENSE: header only plus CD capabilities page when asked
            let page = p[2] & 0x3F
            var body: [UInt8] = []
            if page == 0x2A || page == 0x3F {
                body = [0x2A, 0x12, 0x0B, 0, 0x71, 0x60, 0x29, 0, 0x02, 0xC2, 0, 2, 0x02, 0, 0x02, 0xC2, 0, 0, 0, 0]
            }
            let data: [UInt8] = p[0] == 0x5A ? [UInt8((body.count + 6) >> 8), UInt8((body.count + 6) & 0xFF), 0x01, 0, 0, 0, 0, 0] + body
                                              : [UInt8(body.count + 3), 0x01, 0, 0] + body
            atapiData(data, allocation: p[0] == 0x5A ? be16(7) : Int(p[4]))
        case 0x51: // READ DISC INFORMATION
            var info = [UInt8](repeating: 0, count: 34)
            info[1] = 32; info[2] = 0x0E; info[3] = 1; info[4] = 1; info[5] = 1; info[6] = 1
            atapiData(info, allocation: be16(7))
        case 0x46:
            let profile: UInt8 = !d.mediaPresent ? 0 : (d.sectorCount > 450_000 ? 0x10 : 0x08)
            atapiData([0, 0, 0, 4, 0, 0, 0, profile], allocation: be16(7))
        case 0xAD: // READ DVD STRUCTURE, physical format information
            guard d.sectorCount > 450_000, p[1] == 0, p[6] == 0, p[7] == 0 else {
                check(0x05, 0x24); return
            }
            var data = [UInt8](repeating: 0, count: 2052)
            data[0] = 0x08; data[1] = 0x02
            data[4] = 0x01; data[5] = 0x0F; data[6] = 0x01
            let last = UInt32(0x30000 + d.sectorCount - 1)
            data[9] = 0x03
            data[13] = UInt8(truncatingIfNeeded: last >> 16)
            data[14] = UInt8(truncatingIfNeeded: last >> 8)
            data[15] = UInt8(truncatingIfNeeded: last)
            atapiData(data, allocation: be16(8))
        case 0xBD: atapiData([0, 6, 0, 0, 1, 0, 0, 0], allocation: be16(8)) // MECHANISM STATUS
        default: check(0x05, 0x20) // ILLEGAL REQUEST: invalid command
        }
    }
}
