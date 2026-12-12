/// Heathrow (Mac I/O) memory-mapped register decoding inside its 512 KiB BAR0.
///
/// Layout (Apple Mac I/O family; offsets as programmed by the Beige G3 ROM):
///   0x00010–0x0001F  interrupt bank for IRQs 32–63: events, enables, ack, levels
///   0x00020–0x0002F  interrupt bank for IRQs 0–31
///   0x00030–0x0003F  feature-control registers (stored, side effects not modeled)
///   0x08000–0x08FFF  16 DBDMA channel register blocks of 0x100 bytes
///   0x16000–0x17FFF  VIA (CUDA) with registers spaced 0x200 apart
///   0x60000–0x7FFFF  8 KiB NVRAM, one byte per 16-byte stride
/// All 32-bit registers are PCI little-endian; values arriving here are in CPU
/// (big-endian) lane order, so 32-bit registers are byte-swapped on access.
/// Unlisted ranges stop diagnostically rather than acting as RAM.
extension Heathrow: PCIMemoryTarget {
    public func decodes(_ address: UInt32) -> Bool {
        command & 0x2 != 0 && baseAddress != 0 &&
            address >= baseAddress && UInt64(address) < UInt64(baseAddress) + UInt64(Self.apertureSize)
    }

    /// Enabled active sources per bank.
    func activeSources(_ bank: Int) -> UInt32 {
        // The enabled sources latched in the event register. The output is driven by the
        // latch, not by the level: an enabled level source that the handler has already
        // acknowledged must not re-interrupt before its device asserts again, or a driver
        // that services its hardware from a thread never gets to run.
        interruptEvents[bank] & interruptEnables[bank] & 0x7FFF_FFFF
    }

    /// CPU external interrupt output. Modeled as a latch for each bank of sources: a
    /// bank's latch sets when one of its enabled sources becomes newly active and is cleared
    /// when the handler writes bit 31 to that bank's clear register, as the nanokernel does
    /// before reading enables & levels to find the cause (the ROM's at 0xFFF168D4, Mac OS
    /// 9.2.1's own at 0x001BCDB4: clear, enables and levels of sources 0–31, then the same
    /// for sources 32–63). This assumption avoids an interrupt livelock with level sources
    /// still asserted until the 68k-level handler services them.
    ///
    /// The latches are separate because the handler is not atomic. With one latch for both
    /// banks, a source of the first bank that asserted after the handler had read that bank's
    /// levels and before it wrote the second bank's clear register lost its interrupt to that
    /// write: the handler had not seen it, nothing would raise the output for it again, and a
    /// source that stays asserted until it is serviced never makes another edge. Mac OS 9.2.1
    /// froze that way on 2026-12-09, the VIA and the display both asserted and the processor
    /// idling with interrupts enabled; Mac OS 8.5 runs the same sequence. What the chip does
    /// with bit 31 of each clear register is not documented here: per bank is a model choice.
    public var interruptPending: Bool {
        for bank in 0..<2 {
            let now = activeSources(bank)
            // The output cannot outlive its cause: with nothing enabled and active, and
            // nothing left latched in the event register, the bank stops asserting even
            // if the handler never wrote bit 31 (Rhapsody's never does).
            if now == 0 { outputLatch[bank] = false }
            let newly = now & ~previousActive[bank]
            if newly != 0 {
                outputLatch[bank] = true
                // The event register latches a source that becomes active while enabled,
                // including one already asserted when the handler enables it: Rhapsody
                // reads events to find the cause and acks what it read.
                interruptEvents[bank] |= newly
            }
            previousActive[bank] = now
        }
        return outputLatch[0] || outputLatch[1]
    }

    /// Clear one bank's part of the CPU output; its sources still active re-raise it only on
    /// a new edge, except that anything active is remembered so a later re-enable re-raises.
    func rearmOutput(bank: Int) {
        outputLatch[bank] = false
        previousActive[bank] = activeSources(bank)
    }

    /// Drive interrupt source `number` (0–63). Edge sources (DMA) latch into the
    /// event register until acknowledged; level sources (VIA, IDE, SCC, …) are
    /// visible only while asserted. The ROM's handler (0xFFF168D4) computes the
    /// cause as enables & levels, so latched edges are also reported there.
    public func setInterrupt(_ number: Int, _ asserted: Bool, edge: Bool = false) {
        let bank = number < 32 ? 0 : 1, bit = UInt32(1) << UInt32(number & 31)
        if asserted {
            // Every source latches its own 0->1 transition into the event register, not
            // only the edge ones: Rhapsody's handler (0x1AC010) reads events and acks
            // what it read, so a level source whose event never latched interrupts
            // forever. Mac OS reads enables & levels and is unaffected.
            if interruptLevels[bank] & bit == 0 { interruptEvents[bank] |= bit }
            interruptLevels[bank] |= bit
        } else {
            interruptLevels[bank] &= ~bit
            if !edge { interruptEvents[bank] &= ~bit }
        }
    }

    public func memoryRead(_ address: UInt32, width: Int) throws -> UInt32 {
        let offset = address &- baseAddress
        if (offset >= 0x10 && offset < 0x40 || offset >= 0x14000 && offset < 0x14100)
            && width != 4 && offset & UInt32(width - 1) == 0 {
            // Sub-word access to a little-endian register: byte k of the
            // register is at address +k. Rhapsody's sound driver reads the
            // sound cell a byte at a time.
            let raw = try memoryRead(address & ~3, width: 4).byteSwapped
            var value: UInt32 = 0
            for lane in 0..<width { value = value << 8 | (raw >> (UInt32((Int(offset & 3) + lane) * 8)) & 0xFF) }
            return value
        }
        switch offset {
        case 0x10..<0x30 where width == 4 && offset & 3 == 0:
            let bank = offset < 0x20 ? 1 : 0
            switch offset & 0xC {
            case 0x0:
                // Latched edges plus the sources still asserted: Rhapsody's handler reads
                // only this register to find the cause, so a level source has to appear
                // here while it is active or its device is never serviced. Only enabled
                // sources: Mac OS X Server 1.2's handler (0x227FC4) calls or reports
                // ("{HEATHROW INT 14}") every bit it reads here, and the display's
                // interrupt, which its driver turns on at the chip and nothing enables
                // here, was reported on every other device's interrupt.
                return ((interruptEvents[bank] | interruptLevels[bank]) & interruptEnables[bank]).byteSwapped
            case 0x4: return interruptEnables[bank].byteSwapped
            case 0x8: return 0
            default: return (interruptLevels[bank] | interruptEvents[bank]).byteSwapped
            }
        case 0x30..<0x40 where width == 4 && offset & 3 == 0:
            return featureControl[Int(offset - 0x30) / 4].byteSwapped
        case 0x20000..<0x22000:
            let channel = ide[Int(offset - 0x20000) >> 12], local = offset & 0xFFF
            if local == 0x200 && width == 4 { return channel.timing.byteSwapped }
            guard local < 0x200, local & 0xF == 0 || (local == 0 && width >= 2) else { return 0 }
            return channel.read(register: Int(local >> 4), width: width)
        case 0x8000..<0x8D00 where width == 4 && offset & 3 == 0:
            let channel = dbdma[Int(offset - 0x8000) >> 8]
            let value: UInt32
            switch offset & 0xFF {
            case 0x00, 0x04: value = channel.status
            case 0x0C: value = channel.commandPointer
            case 0x10: value = channel.interruptSelect
            case 0x14: value = channel.branchSelect
            case 0x18: value = channel.waitSelect
            default: value = 0
            }
            return value.byteSwapped
        case 0x14000..<0x14100 where width == 4 && offset & 0xF == 0:
            // Sound cell (SoundCodec.swift). The ROM polls its status at 0xFFF042DC.
            return sound.read(slot: Int(offset - 0x14000) >> 4).byteSwapped
        case 0x16000..<0x18000 where width == 1 && offset & 0x1FF == 0:
            return try via.read(offset: (offset - 0x16000) >> 9, width: 1)
        case 0x13000..<0x13040 where width == 1 && offset & 0xF == 0:
            return UInt32(scc.read(offset - 0x13000))
        case 0x13090 where width == 1: return UInt32(scc.ltpcStart[0])
        case 0x130A0 where width == 1: return UInt32(scc.ltpcStart[1])
        case 0x130B0 where width == 1: return UInt32(scc.ltpcDetect)
        case 0x60000..<0x80000 where width == 1 && offset & 0xF == 0:
            return UInt32(nvram[Int(offset - 0x60000) >> 4])
        case 0x10000..<0x10100 where width == 1 && offset & 0xF == 0:
            return UInt32(mesh.read(Int(offset - 0x10000) >> 4))
        case 0x12000..<0x12008 where width == 1:
            // Legacy (compact) SCC decode: +0 B control, +2 A control, +4 B data, +6 A data.
            let local = offset & 7
            return UInt32(scc.read((local & 2 != 0 ? 0x20 : 0) | (local & 4 != 0 ? 0x10 : 0)))
        case 0x11000..<0x11800:
            return ethernet.read(offset: offset - 0x11000, width: width)
        case 0x15010 where width == 1:
            // SWIM3's timer expires instead of retaining its reload value forever.
            let value = scratch[offset, default: 0] >> 24
            scratch[offset] = (value > 0 ? value - 1 : 0) << 24
            return value
        case 0x10000..<0x14000, 0x15000..<0x16000:
            // MESH SCSI, BMAC Ethernet, SWIM3 floppy and the parts of the ESCC block
            // outside the modeled channel registers are not yet modeled: they read back
            // the last value written (counted in unmodeledAccesses).
            unmodeledAccesses[offset & ~0xFFF, default: 0] += 1
            unmodeledDetail[offset, default: 0] += 1
            return scratch[offset & ~3, default: 0] >> UInt32((4 - width - Int(offset & 3)) * 8) & (width == 4 ? ~0 : (1 << UInt32(width * 8)) - 1)
        default:
            throw EmulationError.configuration("Heathrow MMIO read\(width * 8) at +\(hex(offset)) not implemented")
        }
    }

    public func memoryWrite(_ address: UInt32, width: Int, value: UInt32) throws {
        let offset = address &- baseAddress
        if offset >= 0x10 && offset < 0x40 && width != 4 && offset & UInt32(width - 1) == 0 {
            var laneMask: UInt32 = 0, raw: UInt32 = 0
            for lane in 0..<width {
                let shift = UInt32((Int(offset & 3) + lane) * 8)
                laneMask |= 0xFF << shift
                raw |= ((value >> UInt32((width - 1 - lane) * 8)) & 0xFF) << shift
            }
            let word = offset & ~3
            if word >= 0x30 {
                let index = Int(word - 0x30) / 4
                featureControl[index] = (featureControl[index] & ~laneMask) | raw
            } else {
                let bank = word < 0x20 ? 1 : 0
                switch word & 0xC {
                case 0x4: interruptEnables[bank] = (interruptEnables[bank] & ~laneMask) | raw
                case 0x8:
                    interruptEvents[bank] &= ~raw
                    if raw & 0x8000_0000 != 0 { rearmOutput(bank: bank) }
                default: break
                }
            }
            return
        }
        switch offset {
        case 0x10..<0x30 where width == 4 && offset & 3 == 0:
            let bank = offset < 0x20 ? 1 : 0, raw = value.byteSwapped
            switch offset & 0xC {
            case 0x4: interruptEnables[bank] = raw
            case 0x8:
                interruptEvents[bank] &= ~raw
                if raw & 0x8000_0000 != 0 { rearmOutput(bank: bank) }
            default: return // events and levels are read-only
            }
        case 0x30..<0x40 where width == 4 && offset & 3 == 0:
            featureControl[Int(offset - 0x30) / 4] = value.byteSwapped
        case 0x20000..<0x22000:
            let channel = ide[Int(offset - 0x20000) >> 12], local = offset & 0xFFF
            if local == 0x200 && width == 4 { channel.timing = value.byteSwapped; return }
            guard local < 0x200, local & 0xF == 0 else { return }
            channel.write(register: Int(local >> 4), width: width, value: value)
        case 0x8000..<0x8D00 where width == 4 && offset & 3 == 0:
            let channel = dbdma[Int(offset - 0x8000) >> 8]
            let raw = value.byteSwapped
            switch offset & 0xFF {
            case 0x00: channel.writeControl(raw)
            case 0x0C: if channel.status & 0x0400 == 0 { channel.commandPointer = raw & ~0xF }
            case 0x10: channel.interruptSelect = raw
            case 0x14: channel.branchSelect = raw
            case 0x18: channel.waitSelect = raw
            default: break // CommandPtrHi and data2ptr are unused on 32-bit Heathrow
            }
        case 0x14000..<0x14100 where width == 4 && offset & 0xF == 0:
            sound.write(slot: Int(offset - 0x14000) >> 4, value.byteSwapped)
        case 0x16000..<0x18000 where width == 1 && offset & 0x1FF == 0:
            try via.write(offset: (offset - 0x16000) >> 9, width: 1, value: value)
        case 0x13000..<0x13040 where width == 1 && offset & 0xF == 0:
            scc.write(offset - 0x13000, UInt8(truncatingIfNeeded: value))
        case 0x13090 where width == 1: scc.ltpcStart[0] = UInt8(value & 1)
        case 0x130A0 where width == 1: scc.ltpcStart[1] = UInt8(value & 1)
        case 0x130B0 where width == 1: break // Detect AB is read-only
        case 0x60000..<0x80000 where width == 1 && offset & 0xF == 0:
            nvram[Int(offset - 0x60000) >> 4] = UInt8(truncatingIfNeeded: value)
        case 0x10000..<0x10100 where width == 1 && offset & 0xF == 0:
            mesh.write(Int(offset - 0x10000) >> 4, UInt8(truncatingIfNeeded: value))
        case 0x12000..<0x12008 where width == 1:
            let local = offset & 7
            scc.write((local & 2 != 0 ? 0x20 : 0) | (local & 4 != 0 ? 0x10 : 0), UInt8(truncatingIfNeeded: value))
        case 0x11000..<0x11800:
            ethernet.write(offset: offset - 0x11000, width: width, value: value)
        case 0x10000..<0x14000, 0x15000..<0x16000:
            unmodeledAccesses[offset & ~0xFFF, default: 0] += 1
            unmodeledDetail[offset | 0x8000_0000, default: 0] += 1
            let shift = UInt32((4 - width - Int(offset & 3)) * 8)
            let mask: UInt32 = (width == 4 ? ~0 : (1 << UInt32(width * 8)) - 1) << shift
            scratch[offset & ~3] = (scratch[offset & ~3, default: 0] & ~mask) | ((value << shift) & mask)
        default:
            throw EmulationError.configuration("Heathrow MMIO write\(width * 8) at +\(hex(offset)) = \(hex(value)) not implemented")
        }
    }
}
