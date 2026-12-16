import Foundation

/// Firmware-owned hashed page table. Guest page-table walks perform the translations;
/// no host address remapping remains once the kernel takes over the MMU.
final class FirmwarePageTable {
    private unowned let machine: Machine
    let base: UInt32
    let size: UInt32
    private var installed = false

    init(machine: Machine, limit: UInt32) {
        self.machine = machine
        var bytes: UInt32 = 0x10000
        while UInt64(bytes) < UInt64(machine.bus.ramSize) / 4096 * 8 { bytes <<= 1 }
        size = bytes
        base = (limit - bytes) & ~(bytes - 1)
    }

    private func entry(_ virtual: UInt32) throws -> UInt32 {
        let vsid = virtual >> 28
        let page = (virtual >> 12) & 0xFFFF
        let hash = vsid ^ page
        for secondary: UInt32 in 0...1 {
            let group = base + (((secondary == 0 ? hash : ~hash) << 6) & (size - 1))
            let expected = 0x80000000 | (vsid << 7) | (secondary << 6) | (page >> 10)
            for index: UInt32 in 0..<8 {
                let address = group + index * 8
                let high = try machine.bus.read(address)
                if high == expected || high & 0x80000000 == 0 { return address }
            }
        }
        throw Forth.Fault(code: -8, description: "firmware page table full")
    }

    private func writePage(_ virtual: UInt32, physical: UInt32, mode: UInt32) throws {
        let address = try entry(virtual)
        let page = (virtual >> 12) & 0xFFFF
        let hash = (virtual >> 28) ^ page
        let primary = base + ((hash << 6) & (size - 1))
        let secondary: UInt32 = address & ~63 == primary ? 0 : 1
        try machine.bus.write(address, value: 0x80000000 | ((virtual >> 28) << 7) | (secondary << 6) | (page >> 10))
        try machine.bus.write(address + 4, value: physical | mode)
    }

    func map(physical: UInt32, virtual: UInt32, size length: UInt32, mode: UInt32) throws {
        guard physical & 0xFFF == 0, virtual & 0xFFF == 0, length & 0xFFF == 0,
              UInt64(physical) + UInt64(length) <= UInt64(machine.bus.ramSize),
              UInt64(virtual) + UInt64(length) <= UInt64(machine.bus.ramSize) else {
            throw Forth.Fault(code: -9, description: "invalid firmware RAM mapping")
        }
        if !installed && physical == virtual { return }
        let cpu = machine.cpu
        if !installed {
            memset(machine.bus.ramPointer + Int(base), 0, Int(size))
            machine.bus.touched(Int(base), Int(size))
            for page in stride(from: UInt32(0), to: UInt32(machine.bus.ramSize), by: 4096) {
                try writePage(page, physical: page, mode: 2)
            }
            cpu.segments = (0..<16).map { UInt32($0) }
            cpu.sdr1 = base | ((size >> 16) - 1)
            cpu.ibat = [UInt32](repeating: 0, count: 8)
            cpu.dbat = [0, 0, 0xF0001FFE, 0xF000003A, 0x80001FFE, 0x8000003A, 0, 0]
            installed = true
        }
        for offset in stride(from: UInt32(0), to: length, by: 4096) {
            // The loader requests mode zero; writable RAM is the firmware default.
            try writePage(virtual + offset, physical: physical + offset,
                          mode: mode == 0 || mode == .max ? 2 : mode & 0x7F)
        }
        cpu.flushTLB()
        cpu.msr |= PowerPC750.msrIR | PowerPC750.msrDR
    }

    func unmap(virtual: UInt32, size length: UInt32) throws {
        guard virtual & 0xFFF == 0, length & 0xFFF == 0,
              UInt64(virtual) + UInt64(length) <= UInt64(machine.bus.ramSize) else {
            throw Forth.Fault(code: -9, description: "invalid firmware unmap")
        }
        guard installed else { return }
        for offset in stride(from: UInt32(0), to: length, by: 4096) {
            try machine.bus.write(entry(virtual + offset), value: 0)
        }
        machine.cpu.flushTLB()
    }
}
