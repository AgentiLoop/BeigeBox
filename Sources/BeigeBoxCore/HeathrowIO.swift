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

    /// True when an enabled interrupt event is pending (CPU external interrupt line).
    public var interruptPending: Bool {
        latchLevels()
        return (interruptEvents[0] & interruptEnables[0]) | (interruptEvents[1] & interruptEnables[1]) != 0
    }

    private func latchLevels() {
        for bank in 0..<2 { interruptEvents[bank] |= interruptLevels[bank] & interruptEnables[bank] }
    }

    public func memoryRead(_ address: UInt32, width: Int) throws -> UInt32 {
        let offset = address &- baseAddress
        switch offset {
        case 0x10..<0x30 where width == 4 && offset & 3 == 0:
            let bank = offset < 0x20 ? 1 : 0
            latchLevels()
            switch offset & 0xC {
            case 0x0: return interruptEvents[bank].byteSwapped
            case 0x4: return interruptEnables[bank].byteSwapped
            case 0x8: return 0
            default: return interruptLevels[bank].byteSwapped
            }
        case 0x30..<0x40 where width == 4 && offset & 3 == 0:
            return featureControl[Int(offset - 0x30) / 4].byteSwapped
        case 0x8000..<0x9000 where width == 4 && offset & 3 == 0:
            let channel = Int(offset - 0x8000) >> 8, register = Int(offset & 0xFF) >> 2
            return dbdma[channel][register].byteSwapped
        case 0x16000..<0x18000 where width == 1 && offset & 0x1FF == 0:
            return try via.read(offset: (offset - 0x16000) >> 9, width: 1)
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
        case 0x8000..<0x9000 where width == 4 && offset & 3 == 0:
            let channel = Int(offset - 0x8000) >> 8, register = Int(offset & 0xFF) >> 2
            let raw = value.byteSwapped
            if register == 0 {
                // DBDMA ChannelControl: upper 16 bits select which status bits change.
                let mask = raw >> 16
                guard (raw & mask) & 0x8000 == 0 else {
                    throw EmulationError.configuration("Heathrow DBDMA channel \(channel) RUN not implemented")
                }
                dbdma[channel][1] = (dbdma[channel][1] & ~mask) | (raw & mask & 0xFFFF)
            } else if register != 1 {
                dbdma[channel][register] = raw
            }
        case 0x16000..<0x18000 where width == 1 && offset & 0x1FF == 0:
            try via.write(offset: (offset - 0x16000) >> 9, width: 1, value: value)
        case 0x60000..<0x80000 where width == 1 && offset & 0xF == 0:
            nvram[Int(offset - 0x60000) >> 4] = UInt8(truncatingIfNeeded: value)
        default:
            throw EmulationError.configuration("Heathrow MMIO write\(width * 8) at +\(hex(offset)) = \(hex(value)) not implemented")
        }
    }
}
