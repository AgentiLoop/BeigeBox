import Foundation

/// RV100 command processor (CP), synchronous model.
///
/// What Tiger's ATIRadeon.kext does (10.4.11, kext text): start_promo4_engine (0x18938)
/// writes CP_CSQ_CNTL (0x740) = mode << 28 with mode 1, 3, 5 or 7; submit_buffer
/// (0x178C4) polls CP_CSQ_CNTL & 0xFF (CSQ_CNT_PRIMARY, free PIO entries; the kext
/// stores register 0x740, mask 0xFF, shift 0 at ATIRadeon::start 0x15F30) for at least
/// 6, then pushes six dwords through the PIO aperture 0x1000–0x1014:
///   PACKET0(CP_IB_BASE, 2 regs) IB_BASE IB_BUFSZ, PACKET0(SCRATCH_REG0) stamp, PACKET2.
/// Packet encoding follows Linux drivers/gpu/drm/radeon (r100.c, radeon_reg.h):
/// type in bits 31:30, count (dwords − 1) in 29:16; type 0 register index (dwords) in
/// 12:0 with ONE_REG_WR bit 15; type 3 opcode in 15:8.
///
/// Every packet executes the moment it is complete, so the queue is always empty: the
/// free count read back is the full capacity, and the read pointers equal the writes.
extension ATIRadeon7000 {
    /// PIO FIFO capacity reported in CSQ_CNT_PRIMARY. Model value, not measured.
    static let pioCapacity: UInt32 = 0xC0

    struct CommandParser {
        var header: UInt32 = 0
        var remaining = 0          // dwords still expected for the current packet
        var register = 0           // type 0: next register byte offset
        var body: [UInt32] = []    // type 3 payload
        var idle: Bool { remaining == 0 }
    }

    /// CSQ mode (CP_CSQ_CNTL bits 31:28): 1/3/7 = primary queue fed by PIO.
    var primaryPIO: Bool { [1, 3, 7].contains(reg(0x740) >> 28) }

    /// One dword arriving at the primary queue, in the card's (register) byte order.
    func pushCommand(_ dword: UInt32) throws {
        var p = parser
        defer { parser = p }
        if p.idle {
            p.header = dword
            switch dword >> 30 {
            case 0:
                p.remaining = Int(dword >> 16 & 0x3FFF) + 1
                p.register = Int(dword & 0x1FFF) * 4
            case 1:
                p.remaining = 2
            case 2:
                return // PACKET2: filler
            default:
                p.remaining = Int(dword >> 16 & 0x3FFF) + 1
                p.body.removeAll(keepingCapacity: true)
            }
            return
        }
        p.remaining -= 1
        switch p.header >> 30 {
        case 0:
            let target = p.register
            if p.header & 0x8000 == 0 { p.register += 4 }
            parser = p
            try writeCommandRegister(target, dword)
            p = parser
        case 1:
            // PACKET1: two registers, indices in bits 10:0 and 21:11.
            let target = p.remaining == 1 ? Int(p.header & 0x7FF) * 4 : Int(p.header >> 11 & 0x7FF) * 4
            parser = p
            try writeCommandRegister(target, dword)
            p = parser
        default:
            p.body.append(dword)
            if p.remaining == 0 {
                let opcode = Int(p.header >> 8 & 0xFF), body = p.body
                parser = p
                try executePacket3(opcode, body)
                p = parser
            }
        }
    }

    /// CP_IB_BUFSZ written: fetch and run the indirect buffer at CP_IB_BASE.
    func runIndirectBuffer(base: UInt32, dwords: Int) throws {
        guard dwords <= 0x10_0000 else { throw cpFault("IB size \(dwords) dwords") }
        let saved = parser
        parser = CommandParser()
        metalBatchDepth += 1
        defer {
            parser = saved
            metalBatchDepth -= 1
            if metalBatchDepth == 0 { flushMetal3D("end of indirect buffer") }
        }
        for index in 0..<dwords {
            try pushCommand(try fetchCommand(base &+ UInt32(index * 4)))
        }
        guard parser.idle else { throw cpFault("indirect buffer ends inside a packet (header 0x\(String(parser.header, radix: 16)))") }
        indirectBuffers &+= 1
    }

    /// A command dword at a card address, swapped per CP_RB_CNTL BUF_SWAP (bits 17:16).
    func fetchCommand(_ address: UInt32) throws -> UInt32 {
        let raw = try cardRead32(address)   // bytes in memory order, first byte high
        switch reg(0x704) >> 16 & 3 {
        case 0: return raw.byteSwapped      // little-endian dwords
        case 2: return raw                  // BUF_SWAP_32BIT: big-endian dwords
        default: throw cpFault("CP_RB_CNTL BUF_SWAP 16-bit mode")
        }
    }

    /// Memory-controller view: frame buffer (MC_FB_LOCATION, 64 KiB units, start in the
    /// low half, top in the high half) or PCI GART (AIC_CNTL bit 0, AIC_LO/HI_ADDR, a
    /// table at AIC_PT_BASE of little-endian 32-bit physical page addresses).
    func cardRead32(_ address: UInt32) throws -> UInt32 {
        let fb = reg(0x148), fbStart = (fb & 0xFFFF) << 16, fbTop = (fb >> 16) << 16 | 0xFFFF
        if address >= fbStart && address <= fbTop {
            let offset = Int(address - fbStart)
            guard offset + 4 <= Self.vramSize else { throw cpFault(String(format: "VRAM read 0x%08X", address)) }
            return (0..<4).reduce(0) { $0 << 8 | UInt32(vram[offset + $1]) }
        }
        // AGP aperture (MC_AGP_LOCATION, same 64 KiB start/top encoding), forwarded at
        // AGP_BASE on the AGP bus and translated by the host bridge's GART.
        let agpLoc = reg(0x14C), agpStart = (agpLoc & 0xFFFF) << 16, agpTop = (agpLoc >> 16) << 16 | 0xFFFF
        if let agpTranslate, agpLoc != 0, address >= agpStart, address <= agpTop {
            return try systemRead32(try agpTranslate(reg(0x170) &+ (address - agpStart)))
        }
        return try systemRead32(try gartPhysical(address))
    }

    func gartPhysical(_ address: UInt32) throws -> UInt32 {
        guard reg(0x1D0) & 1 != 0, address >= reg(0x1DC), address <= reg(0x1E0) else {
            throw cpFault(String(format: "card address 0x%08X outside frame buffer and GART", address))
        }
        let entry = (address - reg(0x1DC)) >> 12
        let page = try systemRead32(reg(0x1D8) &+ entry * 4).byteSwapped
        return (page & ~0xFFF) | (address & 0xFFF)
    }

    /// Store one scratch register, little-endian, at SCRATCH_ADDR + 4n (card address:
    /// frame buffer, AGP aperture or PCI GART, as for command fetches).
    func scratchWriteback(_ n: Int, _ word: UInt32) throws {
        let address = (reg(0x774) & ~0x1F) &+ UInt32(n * 4)
        let fb = reg(0x148), fbStart = (fb & 0xFFFF) << 16, fbTop = (fb >> 16) << 16 | 0xFFFF
        if address >= fbStart && address <= fbTop {
            let offset = Int(address - fbStart)
            guard offset + 4 <= Self.vramSize else { throw cpFault(String(format: "scratch write 0x%08X", address)) }
            syncMetal(offset, offset + 4, "scratch write to VRAM")
            for i in 0..<4 { vram[offset + i] = UInt8(truncatingIfNeeded: word >> (8 * i)) }
        } else {
            let agpLoc = reg(0x14C), agpStart = (agpLoc & 0xFFFF) << 16, agpTop = (agpLoc >> 16) << 16 | 0xFFFF
            let physical: UInt32
            if let agpTranslate, agpLoc != 0, address >= agpStart, address <= agpTop {
                physical = try agpTranslate(reg(0x170) &+ (address - agpStart))
            } else {
                physical = try gartPhysical(address)
            }
            guard let store = systemStore else { throw cpFault("no system memory connection for scratch write-back") }
            try store(physical, word.byteSwapped)
        }
        scratchWritebacks &+= 1
    }

    func systemRead32(_ physical: UInt32) throws -> UInt32 {
        guard let read = systemMemory else { throw cpFault("no system memory connection") }
        return try read(physical)
    }

    func cpFault(_ what: String) -> EmulationError {
        .configuration("Radeon 7000 CP: \(what)")
    }

    /// Create REQUEST to capture the next CP draw. An empty request captures any draw;
    /// JSON {"watchStart": byteOffset, "watchLength": byteCount} waits for a change
    /// in that VRAM range. Off-target commands execute normally and leave it armed.
    /// .json/.vram hold pre-draw state; .after.json/.after.vram hold its result.
    static let captureRequest = ProcessInfo.processInfo.environment["BEIGEBOX_RADEON_CAPTURE"]

    func captureDraw(request: String?, command: [String: Any], operation: () throws -> Void) throws {
        guard let request, FileManager.default.fileExists(atPath: request) else {
            try operation()
            return
        }
        struct Watch: Decodable {
            let watchStart: Int
            let watchLength: Int
        }
        let requestData = try Data(contentsOf: URL(fileURLWithPath: request))
        let watch = requestData.isEmpty ? nil : try JSONDecoder().decode(Watch.self, from: requestData)
        if let watch {
            guard watch.watchStart >= 0, watch.watchStart < Self.vramSize,
                  watch.watchLength > 0, watch.watchLength <= Self.vramSize - watch.watchStart else {
                throw cpFault("capture watch range outside VRAM")
            }
        }
        func state(error: Error? = nil) -> [String: Any] {
            var state = command
            state["registers"] = stride(from: 0, to: 0x10000, by: 4).map { reg($0) }
            state["primitives"] = primitives3D
            state["rectangles"] = rectangles
            if let watch {
                state["watchStart"] = watch.watchStart
                state["watchLength"] = watch.watchLength
            }
            if let error { state["error"] = String(describing: error) }
            return state
        }
        // Retain pre-state in memory until we know whether this command matches.
        // This full VRAM copy is deliberately limited to an armed diagnostic request.
        let before = Data(bytes: vram, count: Self.vramSize)
        let beforeState = state()
        var operationError: Error?
        do { try operation() } catch { operationError = error }
        if let watch, operationError == nil {
            let end = watch.watchStart + watch.watchLength
            guard (watch.watchStart..<end).contains(where: { before[$0] != vram[$0] }) else { return }
        }
        func snapshot(_ suffix: String, bytes: Data, state: [String: Any]) throws {
            try bytes.write(to: URL(fileURLWithPath: request + suffix + ".vram"), options: .atomic)
            try JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
                .write(to: URL(fileURLWithPath: request + suffix + ".json"), options: .atomic)
        }
        try snapshot("", bytes: before, state: beforeState)
        try snapshot(".after", bytes: Data(bytes: vram, count: Self.vramSize), state: state(error: operationError))
        try FileManager.default.removeItem(atPath: request)
        if let operationError { throw operationError }
    }

    /// Coordinate/surface aliases, rectangle launches and destination-cache requests.
    static let queuedEngineWrites: Set<Int> = [0x1434, 0x1438, 0x1590, 0x1594, 0x143C, 0x1598,
                                               0x1404, 0x1408, 0x15AC, 0x15B0, 0x342C, 0x325C]
    func writeCommandRegister(_ offset: Int, _ word: UInt32, request: String? = captureRequest) throws {
        // Rectangle launch aliases and host-data words can change VRAM without PACKET3.
        let draws = offset == 0x143C || offset == 0x1598 || (0x17C0...0x17E0).contains(offset)
        // 3D state latches (SE_/PP_/RB3D_/RE_ setup) leave queued GPU triangles queued;
        // any other register may launch 2D work, a fence or a nested buffer.
        // 2D engine latches and launches are ordered too: drawRectangle queues GPU
        // rectangles or flushes before its CPU paths. Host data writes VRAM on the CPU.
        // WAIT_UNTIL (0x1720) needs no flush: queued GPU work runs in order and every
        // CPU-side VRAM access flushes first, so "engine idle" already holds for the guest.
        if request != nil || !((0x1C00..<0x1E00).contains(offset) || offset == 0x26C0 || offset == 0x1720
            || Self.engineRegisters.contains(offset) || Self.queuedEngineWrites.contains(offset)) {
            syncMetal(request != nil ? "capture" : String(format: "register 0x%04X", offset))
        }
        try captureDraw(request: draws ? request : nil,
                        command: ["kind": "register", "offset": offset, "value": word]) {
            try writeRegister(offset, width: 4, value: word.byteSwapped)
        }
    }

    /// Capture bounded packet/state diagnostics before dispatch, including supported draws.
    func executePacket3(_ opcode: Int, _ body: [UInt32], request: String? = captureRequest) throws {
        if opcode == 0x10 { return } // NOP
        if request != nil || ![0x25, 0x29, 0x9A, 0x9B].contains(opcode) {
            syncMetal(request != nil ? "capture" : String(format: "PACKET3 0x%02X", opcode))
        }
        if let packetLog, packetsLogged < 4096 {
            packetsLogged += 1
            packetLog(String(format: "P3 %02X n=%d", opcode, body.count) + " body " + body.map { String(format: "%08X", $0) }.joined(separator: " ")
                + " | " + ([0x2080, 0x2084, 0x1C38, 0x1C3C, 0x1C20, 0x1C4C, 0x1C50, 0x1C40, 0x1C44, 0x1C48, 0x26C0, 0x1D98, 0x1D9C, 0x1DA0, 0x1DA4]
                    + Array(stride(from: 0x1C54, through: 0x1C84, by: 4))
                    + Array(stride(from: 0x1D04, through: 0x1D10, by: 4)))
                    .map { String(format: "%04X=%08X", $0, reg($0)) }.joined(separator: " "))
        }
        try captureDraw(request: request, command: ["kind": "packet3", "opcode": opcode, "body": body]) {
            if opcode == 0x9A || opcode == 0x9B { try controlBlit(opcode, body); return }
            if opcode == 0x25 || opcode == 0x29 { try drawImmediate(body); return }
            guard survey else {
                throw cpFault(String(format: "unsupported PACKET3 opcode 0x%02X with %d dwords (first 0x%08X)",
                                     opcode, body.count, body.first ?? 0))
            }
            noteSurvey("P3_", opcode, UInt32(body.count))
        }
    }

    /// CNTL_PAINT_MULTI (0x9A) and CNTL_BITBLT_MULTI (0x9B): GUI_MASTER_CNTL, then
    /// SRC_PITCH_OFFSET / DST_PITCH_OFFSET when its bits 0 / 1 are set, the brush colour
    /// for a solid brush, then per rectangle (x << 16 | y) for the source (blits only),
    /// (x << 16 | y) for the destination and (w << 16 | h). Layout as Linux
    /// radeon_state.c (v3.10) emits them (radeon_cp_dispatch_clear/_texture).
    /// Clipping words, other brushes and mono sources are not decoded and stop.
    func controlBlit(_ opcode: Int, _ body: [UInt32]) throws {
        var words = body.map { $0 }[...]
        func next() throws -> UInt32 {
            guard let w = words.popFirst() else { throw cpFault(String(format: "PACKET3 0x%02X too short (%d dwords)", opcode, body.count)) }
            return w
        }
        let master = try next()
        guard master & 0xC == 0, master >> 12 & 3 == 3 else {
            throw cpFault(String(format: "PACKET3 0x%02X with GUI_MASTER_CNTL 0x%08X (clipping or mono source)", opcode, master))
        }
        put(0x146C, master)
        if master & 1 != 0 { put(0x1428, try next()) }
        if master & 2 != 0 { put(0x142C, try next()) }
        switch master >> 4 & 0xF {
        case 13: put(0x147C, try next())
        case 15: break
        default: throw cpFault(String(format: "PACKET3 0x%02X brush type %d", opcode, master >> 4 & 0xF))
        }
        let perRectangle = opcode == 0x9B ? 3 : 2
        guard words.count % perRectangle == 0 else {
            throw cpFault(String(format: "PACKET3 0x%02X: %d trailing dwords", opcode, words.count))
        }
        while !words.isEmpty {
            if opcode == 0x9B {
                let src = try next(); put(0x1414, src >> 16 & 0x3FFF); put(0x1418, src & 0x3FFF)
            }
            let dst = try next(), size = try next()
            put(0x141C, dst >> 16 & 0x3FFF); put(0x1420, dst & 0x3FFF)
            put(0x140C, size >> 16 & 0x3FFF); put(0x1410, size & 0x3FFF)
            try drawRectangle()
        }
    }
}
