/// Apple descriptor-based DMA (DBDMA) channel engine.
/// Channel registers (little-endian): 0x00 ChannelControl (mask<<16 | value),
/// 0x04 ChannelStatus, 0x08 CommandPtrHi, 0x0C CommandPtrLo, 0x10 InterruptSelect,
/// 0x14 BranchSelect, 0x18 WaitSelect. Status: RUN 0x8000, PAUSE 0x4000,
/// FLUSH 0x2000, WAKE 0x1000, DEAD 0x0800, ACTIVE 0x0400, BT 0x0100, S7–S0.
/// Descriptor (16 bytes LE): reqCount | cmd<<28 | key<<24 | i<<20 | b<<18 | w<<16;
/// address; cmdDep; resCount | xferStatus<<16.
/// Reference: Apple "DBDMA" chapter of the Macintosh Technology in the Common
/// Hardware Reference Platform (CHRP Mac I/O) documentation.
public final class DBDMAChannel {
    public var control: UInt32 { status }
    public private(set) var status: UInt32 = 0
    public var commandPointer: UInt32 = 0
    public var interruptSelect: UInt32 = 0, branchSelect: UInt32 = 0, waitSelect: UInt32 = 0
    public var interruptRaised = false
    /// Real-time pacing for streaming devices (audio): bytes the device can accept or
    /// produce per guest second; nil = unpaced. `credit` is whole bytes earned while the
    /// channel runs, `creditPhase` the exact fraction of a byte still owed.
    public var bytesPerSecond: Int? = nil
    /// Elapsed guest cycles per guest second: the unit `accrue` is given.
    public var cyclesPerSecond = 33_410_000
    /// A paced device whose clock the host keeps (the sound chip while the host plays its
    /// output, `SoundClock`): the bytes it has taken since this was last asked, or nil when
    /// the host has no such device after all and guest time paces the channel as before.
    /// Asked once a millisecond of guest time while the channel runs. What the channel may
    /// hold unspent is then the command it is waiting to finish, or 50 ms if that is more,
    /// so that time in which the guest did not run is not made up for in a burst.
    public var hostCredit: (() -> Int?)? = nil
    var credit = 0
    var creditPhase = 0
    private var unasked = 0, waitingFor = 0
    public func accrue(_ cycles: Int) {
        guard let rate = bytesPerSecond, status & 0x0400 != 0, cycles > 0 else { return }
        var cycles = cycles
        if let hostCredit {
            unasked += cycles
            guard unasked >= cyclesPerSecond / 1000 else { return }
            cycles = unasked
            unasked = 0
            if let earned = hostCredit() {
                credit = min(credit + earned, max(waitingFor, rate / 20))
                return
            }
        }
        // Whole seconds are split off before multiplying and the remainder is kept, so the
        // byte rate does not depend on how the caller divides up the elapsed time.
        let phase = creditPhase + (cycles % cyclesPerSecond) * rate
        credit = min(credit + (cycles / cyclesPerSecond) * rate + phase / cyclesPerSecond, 65536)
        creditPhase = phase % cyclesPerSecond
    }

    /// Hard reset: the channel stops and its registers clear. Device wiring and pacing are kept.
    public func reset() {
        status = 0; commandPointer = 0; interruptSelect = 0; branchSelect = 0; waitSelect = 0
        interruptRaised = false; credit = 0; creditPhase = 0; waitingNext = nil
        unasked = 0; waitingFor = 0
    }
    private var waitingNext: UInt32? = nil
    /// Device side: called for OUTPUT commands with the bytes read from memory.
    /// The flag marks OUTPUT_LAST, which ends a frame for devices that have frames.
    public var output: (([UInt8], Bool) -> Void)?
    /// Device side: false while the device cannot take OUTPUT data yet (the channel waits).
    /// An ATA drive's DBDMA program is started before the WRITE DMA command is issued.
    public var outputReady: (() -> Bool)?
    /// Device side: supplies bytes for INPUT commands (nil = device not ready, wait).
    public var input: ((Int) -> [UInt8]?)?
    /// Device status pins sampled after an INPUT transfer (e.g. Ethernet S6 end-of-frame).
    public var inputStatus: (() -> UInt8)?
    /// Diagnostic trace of INPUT descriptors.
    public var trace: ((String) -> Void)?

    public init() {}

    public func writeControl(_ raw: UInt32) {
        let mask = (raw >> 16) & 0xF0FF, value = raw & mask
        let wasRunning = status & 0x8000 != 0
        status = (status & ~mask) | value
        if status & 0x8000 != 0 && !wasRunning { status |= 0x0400; status &= ~0x0800 }
        // A STOP leaves RUN set. WAKE must reactivate that channel without a RUN edge.
        if value & 0x1000 != 0 && status & 0xC800 == 0x8000 { status |= 0x0400 }
        if status & 0x8000 == 0 { status &= ~0x0400 }
        if status & 0x0400 == 0 { status &= ~0x2000 } // FLUSH: nothing to do unless a command is executing (see run)
    }

    private func condition(_ select: UInt32, _ mode: UInt32) -> Bool {
        let mask = (select >> 16) & 0xFF, value = select & 0xFF
        let hit = (status & mask) == (value & mask)
        switch mode { case 1: return hit; case 2: return !hit; case 3: return true; default: return false }
    }

    /// Execute up to `budget` descriptors against physical memory.
    public func run(bus: MemoryBus, budget: Int) {
        var remaining = budget
        if status & 0x2000 != 0 {
            // FLUSH: a channel executing an INPUT command reports its progress in the descriptor
            // (xferStatus with the flush bit still set, and resCount), then clears the bit.
            // An INPUT that is still waiting here has received nothing: resCount = reqCount.
            if let w0 = try? bus.read(commandPointer).byteSwapped, w0 >> 28 == 2 || w0 >> 28 == 3 {
                try? bus.write(commandPointer &+ 12, value: (w0 & 0xFFFF | (status & 0xFFFF) << 16).byteSwapped)
            }
            status &= ~0x2000
        }
        if let next = waitingNext {
            if condition(waitSelect, 1) && status & 0x8400 == 0x8400 { return }
            waitingNext = nil
            commandPointer = next
        }
        while remaining > 0 && status & 0x8400 == 0x8400 && status & 0x4000 == 0 {
            remaining -= 1
            let p = commandPointer
            guard let w0 = try? bus.read(p).byteSwapped,
                  let address = try? bus.read(p + 4).byteSwapped,
                  let dependency = try? bus.read(p + 8).byteSwapped else {
                status |= 0x0800; status &= ~0x0400; return // DEAD
            }
            let command = w0 >> 28, key = (w0 >> 24) & 7
            let i = (w0 >> 20) & 3, b = (w0 >> 18) & 3, w = (w0 >> 16) & 3
            let count = Int(w0 & 0xFFFF)
            var residual = 0
            if bytesPerSecond != nil && command <= 3 {
                guard credit >= count else { waitingFor = count; return } // device still busy with earlier data
                credit -= count
                waitingFor = 0
            }
            switch command {
            case 0, 1: // OUTPUT_MORE / OUTPUT_LAST
                guard key == 0 else { status |= 0x0800; status &= ~0x0400; return }
                if let outputReady, !outputReady() { return }
                let bytes = bus.readDMA(address, count: count)
                output?(bytes, command == 1)
            case 2, 3: // INPUT_MORE / INPUT_LAST
                guard key == 0 else { status |= 0x0800; status &= ~0x0400; return }
                // Device not ready: retry later. Channels with no attached device
                // (e.g. sound input) complete immediately with silence.
                let supplied: [UInt8]? = input == nil ? [UInt8](repeating: 0, count: count) : input?(count)
                guard let bytes = supplied else { return }
                trace?("INPUT cmd \(command) req \(count) got \(bytes.count) at \(String(address, radix: 16)) descriptor \(String(p, radix: 16))")
                bus.writeDMA(address, bytes: bytes.prefix(count))
                residual = max(0, count - bytes.count)
                if let inputStatus { status = (status & ~0xFF) | UInt32(inputStatus()) }
            case 4: // STORE_QUAD: store cmdDep (1, 2 or 4 bytes) at address
                let width = count & 7 == 4 ? 4 : (count & 7 == 2 ? 2 : 1)
                let value = width == 4 ? dependency.byteSwapped : (width == 2 ? UInt32(UInt16(truncatingIfNeeded: dependency).byteSwapped) : dependency & 0xFF)
                try? bus.write(address, width: width, value: value)
            case 5: // LOAD_QUAD
                let width = count & 7 == 4 ? 4 : (count & 7 == 2 ? 2 : 1)
                if let raw = try? bus.read(address, width: width) {
                    let value = width == 4 ? raw.byteSwapped : (width == 2 ? UInt32(UInt16(truncatingIfNeeded: raw).byteSwapped) : raw)
                    try? bus.write(p + 8, value: value.byteSwapped)
                }
            case 6: break // NOP
            case 7: status &= ~0x0400; return // STOP
            default: status |= 0x0800; status &= ~0x0400; return
            }
            if condition(interruptSelect, i) { interruptRaised = true }
            let next: UInt32
            if condition(branchSelect, b) { next = dependency; status |= 0x0100 }
            else { next = p &+ 16; status &= ~0x0100 }
            // BT describes this command's branch, not the previous command's.
            try? bus.write(p + 12, value: (UInt32(residual) | (status & 0xFFFF) << 16).byteSwapped)
            if w != 0 && condition(waitSelect, w) { waitingNext = next; return }
            commandPointer = next
        }
    }
}
