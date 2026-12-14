import Foundation

/// Lets the Mac OS ROM's Rage Pro driver find more than 8 MiB of video memory.
///
/// The driver does not take the card's size from MEM_CNTL. It carries two tables — six
/// sizes (512 KiB, 1, 2, 4, 6 and 8 MiB) and the MEM_SIZE code of each (0, 1, 3, 7, 9, 11)
/// — and sizes the card by testing them, largest first: it writes the code into MEM_CNTL,
/// writes and reads back sixteen words 8 KiB below the top of every size up to that one,
/// and keeps the first size that passes. 8 MiB is the last entry and the first one tried
/// (disassembly of 2026-12-09: sizing at 0x55650, test at 0x553EC, tables at TOC + 0x1168
/// and + 0x1188 in a `78F57389` boot), so a card with more is used as an 8 MiB card.
///
/// The tables are data the driver unpacks into guest RAM, so they are changed there, the
/// way `DisplayModePatch` changes its mode table: the last entry becomes the card's real
/// size and code. Neither the ROM file nor the disk is touched. `Machine` applies it each
/// time the guest reads MEM_CNTL, which the driver does before it looks at the tables.
///
/// Measured with a 16 MiB card (2026-12-09, both supplied ROMs find the tables): the driver
/// records 16 MiB, leaves MEM_SIZE code 15 in MEM_CNTL, and at 1600×1200 in millions sets
/// the bottom of its default scissor to row 2619 instead of 1309. Its test of the new size
/// goes through the big-endian half of the aperture, which shows the first 8 MiB again
/// (ATIRage.vramSize), so it passes without touching the second 8 MiB.
public enum VideoMemoryPatch {
    static let sizes: [UInt32] = [0x08_0000, 0x10_0000, 0x20_0000, 0x40_0000, 0x60_0000, 0x80_0000, 0, 0]
    static let codes: [UInt8] = [0, 1, 3, 7, 9, 11, 0xFF, 0xFF]

    /// Both tables as they lie in guest memory: big-endian sizes, then the codes.
    static let signature: [UInt8] = sizes.flatMap { [UInt8($0 >> 24), UInt8($0 >> 16 & 0xFF), UInt8($0 >> 8 & 0xFF), UInt8($0 & 0xFF)] } + codes

    /// Gives the last entry of every copy of the tables in `ram` the size `videoMemory`
    /// and the MEM_SIZE code `code`. Returns where each copy was found. A changed copy no
    /// longer matches the signature, so each is changed once; a card of 8 MiB or less
    /// needs nothing changed.
    public static func patch(ram: UnsafeMutablePointer<UInt8>, size: Int, videoMemory: Int, code: UInt8) -> [Int] {
        guard videoMemory > 0x80_0000, videoMemory <= 0x100_0000 else { return [] }
        var found: [Int] = [], from = 0
        while size - from >= signature.count,
              let match = signature.withUnsafeBytes({ bytes -> UnsafeMutableRawPointer? in
                  guard let base = bytes.baseAddress else { return nil }
                  return memmem(ram + from, size - from, base, bytes.count)
              }) {
            let at = UnsafeRawPointer(match) - UnsafeRawPointer(ram)
            for k in 0..<4 { ram[at + 20 + k] = UInt8(truncatingIfNeeded: videoMemory >> ((3 - k) * 8)) }
            ram[at + 32 + 5] = code
            found.append(at)
            from = at + signature.count
        }
        return found
    }

    /// The driver's limit on colour depth, which is not the memory's size: for each memory
    /// type (CONFIG_STAT0 bits 2–0) the largest product of pixel clock, in 10 kHz, and bytes
    /// per pixel it will run. A mode's deepest pixel is the smaller of (size − 4 KiB) / (width ×
    /// height) and limit / clock bytes (disassembly of 2026-12-09: 0x5361C, table at TOC + 0xF94
    /// in a `78F57389` boot). The three SGRAM types have 75600, which is 189 MHz in millions
    /// of colours, so 1600×1200 at 75 Hz (202.50 MHz) stopped at thousands whatever the size.
    static let bandwidths: [UInt32] = [0, 23200, 23200, 23200, 75600, 75600, 75600, 43200]
    static let bandwidthSignature: [UInt8] = bandwidths.flatMap { [UInt8($0 >> 24), UInt8($0 >> 16 & 0xFF), UInt8($0 >> 8 & 0xFF), UInt8($0 & 0xFF)] }

    /// Millions of colours at the fastest pixel clock in the driver's mode table, 216.00 MHz:
    /// the emulated memory has no bandwidth to run out of.
    public static let bandwidth: UInt32 = 4 * 21600

    /// Gives the entry for `memoryType` in every copy of the limit table in `ram` the value
    /// `bandwidth`. Returns where each copy was found; each is changed once.
    public static func patchBandwidth(ram: UnsafeMutablePointer<UInt8>, size: Int, memoryType: Int) -> [Int] {
        guard (0..<8).contains(memoryType), bandwidths[memoryType] < bandwidth else { return [] }
        var found: [Int] = [], from = 0
        while size - from >= bandwidthSignature.count,
              let match = bandwidthSignature.withUnsafeBytes({ bytes -> UnsafeMutableRawPointer? in
                  guard let base = bytes.baseAddress else { return nil }
                  return memmem(ram + from, size - from, base, bytes.count)
              }) {
            let at = UnsafeRawPointer(match) - UnsafeRawPointer(ram)
            for k in 0..<4 { ram[at + memoryType * 4 + k] = UInt8(truncatingIfNeeded: bandwidth >> UInt32((3 - k) * 8)) }
            found.append(at)
            from = at + bandwidthSignature.count
        }
        return found
    }
}
