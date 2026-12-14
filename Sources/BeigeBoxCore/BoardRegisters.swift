/// Beige G3 board configuration latch, read by the ROM as a halfword at
/// 0xFF000004 (MPC106 map-B ROM bank 1 space, 0xFF000000–0xFF7FFFFF).
///
/// Field meanings are derived from how both supplied 1997-11 ROMs consume
/// the value (no other emulator consulted):
/// - bits 3–1: index into ROM bus-frequency tables (0xFFF03714, 0xFFF04180);
///   index 6 selects 66,820,000 Hz (0x03FB97A0) in the revision ≥ 0x40 table.
/// - bit 14: selects the alternate timing word in those tables.
/// - bits 7–5: index into the ROM's L2 setting table at 0xFFF051F4;
///   7 selects the zero entry (no backside L2 configured).
/// - bit 15: when clear, ROM programs Heathrow MMIO at 0xF3000038 (0xFFF0329C).
/// Unlisted bits are unknown and read zero; a word read at 0xFF000004 returns the latch
/// in its high half. The default is a model choice,
/// not a measurement of a physical motherboard.
public final class BoardRegisters: MemoryMappedDevice {
    public static let base: UInt32 = 0xFF00_0000
    public static let size: UInt32 = 0x0000_1000
    public let machineID: UInt16

    public init(machineID: UInt16 = 0x00EC) { self.machineID = machineID }

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        switch (offset, width) {
        case (4, 2): return UInt32(machineID)
        // Word read (the Mac OS X 10.1 install CD's boot code): the latch in the high half.
        case (4, 4): return UInt32(machineID) << 16
        case (4, 1): return UInt32(machineID >> 8)
        case (5, 1): return UInt32(machineID & 0xFF)
        default: throw EmulationError.bus(address: Self.base &+ offset, width: width, write: false)
        }
    }

    public func write(offset: UInt32, width: Int, value: UInt32) throws {
        throw EmulationError.bus(address: Self.base &+ offset, width: width, write: true)
    }
}
