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

    /// CPU external interrupt line: any enabled latched event or asserted level.
    public var interruptPending: Bool {
        ((interruptEvents[0] | interruptLevels[0]) & interruptEnables[0]) |
            ((interruptEvents[1] | interruptLevels[1]) & interruptEnables[1]) != 0
    }

    /// Drive interrupt source `number` (0–63); rising edges latch into the event register.
    public func setInterrupt(_ number: Int, _ asserted: Bool) {
        let bank = number < 32 ? 0 : 1, bit = UInt32(1) << UInt32(number & 31)
        if asserted {
            if interruptLevels[bank] & bit == 0 { interruptEvents[bank] |= bit }
            interruptLevels[bank] |= bit
        } else {
            interruptLevels[bank] &= ~bit
        }
    }

    public func memoryRead(_ address: UInt32, width: Int) throws -> UInt32 {
        let offset = address &- baseAddress
        switch offset {
        case 0x10..<0x30 where width == 4 && offset & 3 == 0:
            let bank = offset < 0x20 ? 1 : 0
            switch offset & 0xC {
            case 0x0: return interruptEvents[bank].byteSwapped
            case 0x4: return interruptEnables[bank].byteSwapped
            case 0x8: return 0
            default: return interruptLevels[bank].byteSwapped
            }
        case 0x30..<0x40 where width == 4 && offset & 3 == 0:
            return featureControl[Int(offset - 0x30) / 4].byteSwapped
        case 0x8000..<0x8C00 where width == 4 && offset & 3 == 0:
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
            // Sound codec (AWACS-family) block. Status: ready (bit 22) and
            // codec revision in bits 15–12, as polled by the ROM at 0xFFF042DC.
            // Codec control's busy bit (24) always reads clear: commands complete at once.
            if offset == 0x14020 { return (0x0040_0000 | Self.codecRevision << 12).byteSwapped }
            return soundRegisters[Int(offset - 0x14000) >> 4].byteSwapped & (offset == 0x14010 ? ~0x0000_0001 : ~0)
        case 0x16000..<0x18000 where width == 1 && offset & 0x1FF == 0:
            return try via.read(offset: (offset - 0x16000) >> 9, width: 1)
        case 0x13000..<0x13040 where width == 1 && offset & 0xF == 0:
            return UInt32(scc.read(offset - 0x13000))
        case 0x60000..<0x80000 where width == 1 && offset & 0xF == 0:
            return UInt32(nvram[Int(offset - 0x60000) >> 4])
        default:
            throw EmulationError.configuration("Heathrow MMIO read\(width * 8) at +\(hex(offset)) not implemented")
        }
    }

    public func memoryWrite(_ address: UInt32, width: Int, value: UInt32) throws {
        let offset = address &- baseAddress
        switch offset {
        case 0x10..<0x30 where width == 4 && offset & 3 == 0:
            let bank = offset < 0x20 ? 1 : 0, raw = value.byteSwapped
            switch offset & 0xC {
            case 0x4: interruptEnables[bank] = raw
            case 0x8: interruptEvents[bank] &= ~raw
            default: return // events and levels are read-only
            }
        case 0x30..<0x40 where width == 4 && offset & 3 == 0:
            featureControl[Int(offset - 0x30) / 4] = value.byteSwapped
        case 0x8000..<0x8C00 where width == 4 && offset & 3 == 0:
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
            soundRegisters[Int(offset - 0x14000) >> 4] = value.byteSwapped & (offset == 0x14010 ? ~0x0100_0000 : ~0)
        case 0x16000..<0x18000 where width == 1 && offset & 0x1FF == 0:
            try via.write(offset: (offset - 0x16000) >> 9, width: 1, value: value)
        case 0x13000..<0x13040 where width == 1 && offset & 0xF == 0:
            scc.write(offset - 0x13000, UInt8(truncatingIfNeeded: value))
        case 0x60000..<0x80000 where width == 1 && offset & 0xF == 0:
            nvram[Int(offset - 0x60000) >> 4] = UInt8(truncatingIfNeeded: value)
        default:
            throw EmulationError.configuration("Heathrow MMIO write\(width * 8) at +\(hex(offset)) = \(hex(value)) not implemented")
        }
    }
}
