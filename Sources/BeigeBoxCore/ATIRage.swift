import Foundation

/// Onboard ATI 3D Rage Pro (mach64 GT-C, PCI 1002:4750) of the later Beige G3 boards; the
/// machine ROM carries its Mac OS driver. (The first boards had a Rage II+, 1002:4755.)
///
/// PCI: BAR0 = 16 MiB memory aperture, BAR1 = 256-byte I/O (registers),
/// BAR2 = 4 KiB auxiliary register aperture.
/// Aperture layout (mach64 family): 0–8 MiB little-endian aperture,
/// 8–16 MiB big-endian aperture (bytes swapped within 32 bits). In each half
/// the frame buffer starts at 0 and the 1 KiB register block sits in the last
/// 1 KiB. Registers are little-endian; byte k of register r is at r*4+k.
/// VRAM is stored in chip (little-endian) byte order.
///
/// Past 8 MiB of video memory the layout is this model's own (the reference stops at a 2×8 MiB
/// aperture and does not say where a 16 MiB card shows the rest). The Mac OS driver takes the
/// big-endian half as the start of one linear frame buffer: asked for a picture of 8.8 MiB
/// (1920×1200 in millions of colours) it writes straight on through that half's register
/// blocks and past the end of the BAR (trace of 2026-12-09: a write at aperture + 16 MiB). So:
/// - the big-endian view goes on for all 16 MiB of video memory, which takes it 8 MiB past
///   the end of the 16 MiB BAR, and the card answers there (`decodedSize`). A PCI card may
///   not answer outside its BARs; nothing else is assigned there in this machine. A 32 MiB
///   BAR was tried instead and is not used: with it Monitors & Sound grew a Geometry tab and
///   a Contrast and Brightness panel on every display, for a reason that was not found.
/// - while the CRTC's picture is long enough to cover them (`pictureCoversRegisterBlocks`),
///   the big-endian half's register blocks are picture instead. The one use the driver makes
///   of that block is host data, so a HOST_DATA write is still taken by the engine while a
///   host transfer is under way, and so are the words that pad the transfer's last block
///   of sixteen (`hostDataTail`). Shorter pictures leave the blocks exactly as they were.
/// - DST_OFF_PITCH and SRC_OFF_PITCH take bit 20 into their offset (`offsetMask`), for as long
///   as the picture is that long (`engineOffsetMask`).
/// The auxiliary aperture holds block 1 at offset 0 and block 0 (the register
/// block) at offset 0x400, with the upper 2 KiB reserved, and maps no frame
/// buffer (3D RAGE LT PRO Register Reference, section 5.1). A driver that maps
/// registers alone uses it instead of the top of the frame-buffer aperture.
/// Register meanings used here: CRTC_H_TOTAL_DISP(0x00), CRTC_V_TOTAL_DISP(0x08),
/// CRTC_VLINE_CRNT_VLINE(0x10), CRTC_OFF_PITCH(0x14), CRTC_INT_CNTL(0x18),
/// CRTC_GEN_CNTL(0x1C), CLOCK_CNTL(0x90), MEM_CNTL(0xB0), DAC_REGS(0xC0),
/// DAC_CNTL(0xC4), CONFIG_CHIP_ID(0xE0), FIFO_STAT(0x310), GUI_STAT(0x338).
/// The drawing engine (rectangle fills and blits) is in ATIRage+Engine.swift.
public final class ATIRage: MemoryMappedDevice, PCIMemoryTarget, PCIIOTarget {
    /// 16 MiB, the largest size MEM_CNTL's MEM_SIZE field encodes (15: 3D RAGE LT PRO Register
    /// Reference, MEM_CNTL) and deliberately more than the board's 6 MiB maximum. The Mac OS
    /// ROM's driver does not take the size from MEM_CNTL: it tests the sizes in its own tables,
    /// which end at 8 MiB, through the aperture. `VideoMemoryPatch` gives the last entry of
    /// those tables, in guest RAM, this size; the driver then tests 8 KiB below the top of the
    /// aperture, which is the same memory as 8 KiB below 8 MiB, and records 16 MiB (traces of
    /// 2026-12-09). How the processor reaches the second 8 MiB is in the type's description.
    public static let vramSize = 16 * 1024 * 1024
    /// Page-aligned, so that Metal can map it as a buffer the GPU reads the picture from
    /// without the processor copying or converting anything (GuestDisplay.swift).
    public static let vramAlignment = 16 * 1024
    public let vram: UnsafeMutablePointer<UInt8>
    var registers = [UInt32](repeating: 0, count: 256)
    var pll = [UInt8](repeating: 0, count: 64)
    var intControlWrites: [UInt8] = []
    /// Register block 1 (aperture 0x7FF800–0x7FFBFF: scaler/engine extensions), stored only.
    var block1 = [UInt8](repeating: 0, count: 1024)
    public var palette = [UInt8](repeating: 0, count: 768)
    var dacWriteIndex = 0, dacWriteComponent = 0, dacReadIndex = 0, dacReadComponent = 0, dacMask: UInt8 = 0xFF
    // PCI configuration.
    public private(set) var memoryBase: UInt32 = 0
    public private(set) var ioBase: UInt32 = 0
    /// BAR2: base of the 4 KiB auxiliary register aperture, zero until firmware assigns it.
    public private(set) var registerBase: UInt32 = 0
    public static let registerApertureSize: UInt32 = 0x1000
    /// BAR0: the 16 MiB frame-buffer aperture, and how far past its base the card answers
    /// (see the type's description for both).
    public static let apertureSize: UInt32 = 0x0100_0000
    static let decodedSize: UInt32 = 0x0200_0000
    public private(set) var command: UInt16 = 0
    public private(set) var romBase: UInt32 = 0
    /// Expansion ROM holding an original minimal FCode program (IEEE 1275 PCI
    /// binding: 55AA, pointer to FCode at 02h, PCIR with code type 1) that names
    /// the node "ATY,mach64_3DUPro" (the name the Mac OS ROM's Rage Pro NDRV matches),
    /// sets device_type "display", publishes reg for config, BAR0 and BAR2 (the NDRV uses the
    /// first assigned address as its aperture, so the I/O BAR is not published), and publishes the
    /// attached display's EDID block (ATIRage+Display.swift).
    public private(set) var expansionROM = ATIRage.makeExpansionROM(edid: ATIRage.displayEDID)
    /// The attached display's EDID block, published as the node's "EDID" property; empty
    /// for a display the card cannot read one from, which leaves the resolutions to the
    /// monitor sense code. Set it before the guest's firmware reads the expansion ROM.
    public var edid: [UInt8] = ATIRage.displayEDID {
        didSet { expansionROM = Self.makeExpansionROM(edid: edid) }
    }
    static let romSize: UInt32 = 0x1_0000

    static func makeExpansionROM(edid: [UInt8]) -> [UInt8] {
        var f: [UInt8] = []
        func token(_ t: Int) { if t > 0xFF { f.append(UInt8(t >> 8)) }; f.append(UInt8(t & 0xFF)) }
        func string(_ s: String) { token(0x12); f.append(UInt8(s.utf8.count)); f += Array(s.utf8) }
        func bytes(_ b: [UInt8]) { token(0x12); f.append(UInt8(b.count)); f += b }
        func literal(_ v: UInt32) { token(0x10); f += [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        let encodeString = 0x114, property = 0x110, encodeInt = 0x111, encodePlus = 0x112, encodePhys = 0x113
        let encodeBytes = 0x115
        let deviceName = 0x201, deviceType = 0x11A, myAddress = 0x102, mySpace = 0x103, or = 0x24
        string("ATY,mach64_3DUPro"); token(deviceName)
        string("display"); token(deviceType)
        string("ATY,mach64_3DUPro"); token(encodeString); string("compatible"); token(property)
        // reg: config space (size 0), BAR0 32-bit memory 16 MiB, BAR2 32-bit memory 4 KiB
        // (the auxiliary register aperture, for a driver that maps registers without the frame
        // buffer). The I/O BAR is left unpublished so that BAR0 stays the first assigned address.
        token(myAddress); token(mySpace); token(encodePhys); literal(0); token(encodeInt); token(encodePlus); literal(0); token(encodeInt); token(encodePlus)
        token(myAddress); token(mySpace); literal(0x0200_0010); token(or); token(encodePhys); token(encodePlus)
        literal(0); token(encodeInt); token(encodePlus); literal(apertureSize); token(encodeInt); token(encodePlus)
        token(myAddress); token(mySpace); literal(0x0200_0018); token(or); token(encodePhys); token(encodePlus)
        literal(0); token(encodeInt); token(encodePlus); literal(0x0000_1000); token(encodeInt); token(encodePlus)
        string("reg"); token(property)
        // EDID of the attached display, as a card's FCode publishes what it read over DDC.
        if !edid.isEmpty { bytes(edid); token(encodeBytes); string("EDID"); token(property) }
        // BootX opens the display through firmware before loading a native driver.
        // Publish an 8-bit console and program the same aperture the guest will draw into.
        let console = [
            "base @ hex 0 value bb-fb",
            ": bb-reg! bb-fb 7ffc00 + + >r 4 0 do dup ff and r@ i + c! 8 rshift loop drop r> drop ;",
            ": bb-map my-space 10 + \" config-l@\" $call-parent fffffff0 and 0 my-space 02000010 or 1000000 \" map-in\" $call-parent to bb-fb ;",
            ": bb-enable my-space 4 + \" config-w@\" $call-parent 2 or my-space 4 + \" config-w!\" $call-parent ;",
            ": bb-mode 004f0063 0 bb-reg! 01df020c 8 bb-reg! 14000000 14 bb-reg! 02000200 1c bb-reg! 100 c4 bb-reg! ;",
            ": bb-props 280 encode-int \" width\" property 1e0 encode-int \" height\" property 8 encode-int \" depth\" property 280 encode-int \" linebytes\" property frame-buffer-adr encode-int \" address\" property ;",
            ": bb-install bb-map bb-enable bb-mode bb-fb 800000 + to frame-buffer-adr default-font set-font 280 1e0 50 1e fb8-install bb-props ;",
            ": bb-remove bb-fb 1000000 \" map-out\" $call-parent 0 to bb-fb ;",
            ": set-colors swap bb-fb 7ffcc0 + c! 3 * 0 do dup i + c@ bb-fb 7ffcc1 + c! loop drop ;",
            "' bb-install is-install ' bb-remove is-remove base !"
        ]
        for line in console { string(line); token(0xCD) }
        token(0x00) // end0
        let length = UInt32(f.count + 8)
        let sum = f.reduce(0) { ($0 + Int($1)) & 0xFFFF }
        let header: [UInt8] = [0xF1, 0x08, UInt8(sum >> 8), UInt8(sum & 0xFF),
                               UInt8(length >> 24), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)]
        var rom = [UInt8](repeating: 0, count: Int(romSize))
        rom[0] = 0x55; rom[1] = 0xAA
        rom[2] = 0x40; rom[3] = 0x00         // FCode at 0x40
        rom[0x18] = 0x20; rom[0x19] = 0x00   // PCIR at 0x20
        let pcir: [UInt8] = [0x50, 0x43, 0x49, 0x52, 0x02, 0x10, 0x50, 0x47, 0, 0, 0x18, 0x00, 0x00,
                             0x00, 0x00, 0x03, 0x80, 0x00, 0x01, 0x00, 0x01, 0x80, 0, 0]
        for (k, b) in pcir.enumerated() { rom[0x20 + k] = b }
        for (k, b) in (header + f).enumerated() { rom[0x40 + k] = b }
        return rom
    }
    var configMisc = [UInt8](repeating: 0, count: 256)
    /// Diagnostic trace of memory-mapped register writes: register offset and its value afterwards.
    public var trace: ((Int, UInt32) -> Void)?
    /// Drawing engine (ATIRage+Engine.swift): a rectangle still waiting for host data, the
    /// rectangles started, and operations asked for but not implemented, by kind.
    var hostTransfer: Rectangle?
    /// Host switch for command execution only; does not change the guest's driver or disk.
    public var mach64Enabled = true {
        didSet { if !mach64Enabled { hostTransfer = nil } }
    }
    /// Non-Mach modes must stop rather than silently discard an unknown driver's drawing.
    public var requireSoftwareDrawing = false
    public internal(set) var rectangleCount = 0
    var metalRectangles: MetalRectangle?
    public var gpuRectangleCount: Int { metalRectangles?.operations ?? 0 }

    /// Enable host GPU drawing without changing the guest's graphics driver.
    @discardableResult public func enableMetalDrawing() -> Bool {
        if metalRectangles == nil { metalRectangles = MetalRectangle(pointer: vram, size: Self.vramSize) }
        return metalRectangles != nil
    }
    public internal(set) var unsupportedDraws: [String: Int] = [:]
    /// Writes into video memory from the processor. With `rectangleCount` it tells a guest
    /// that is drawing from one that is only polling, which is what the live window throttles.
    public internal(set) var drawCount: UInt64 = 0
    /// Instruction counter supplied by the machine for raster timing.
    public var clock: () -> UInt64 = { 0 }
    public var instructionsPerFrame: UInt64 = 2_000_000
    /// The MEM_SIZE code MEM_CNTL holds at reset: the one for `vramSize`.
    public static let memorySizeCode: UInt8 = 15
    /// Called when the guest reads MEM_CNTL's size byte, before it gets the value: a driver
    /// that sizes video memory reads it first (VideoMemoryPatch).
    public var memorySizeRead: (() -> Void)?
    /// The HOST_DATA register a padded host transfer would write next after its last word
    /// was taken, or -1: see `pictureCoversRegisterBlocks`.
    var hostDataTail = -1

    /// The CRTC's picture is longer than 8 MiB less the register blocks, so it runs through
    /// the place in the big-endian view where that half's register blocks would be.
    var pictureCoversRegisterBlocks: Bool {
        let offPitch = registers[0x14 / 4]
        return Int(offPitch & 0xF_FFFF) * 8 + Int(offPitch >> 22) * bitsPerPixel * displayHeight > 0x7F_F800
    }
    /// The offset field of CRTC_OFF_PITCH, DST_OFF_PITCH, SRC_OFF_PITCH and CUR_OFFSET, in
    /// 8-byte units. The reference gives it 20 bits, which reach 8 MiB; bit 20 is used here as
    /// well so that it reaches this card's 16 MiB (model choice).
    static let offsetMask: UInt32 = 0x1F_FFFF
    /// The offset bits the engine takes from DST_OFF_PITCH and SRC_OFF_PITCH: bit 20 with them
    /// only while the picture runs past 8 MiB, and the reference's 20 otherwise. Mac OS X
    /// Server's driver writes its frame buffer's place in the aperture there, which is in the
    /// big-endian half and so has bit 20 set (0x281000E0 at 1280×1024, trace of 2026-12-11),
    /// and means the first 8 MiB. While bit 20 counted, its window moves were copied 8 MiB up
    /// and never reached the picture.
    var engineOffsetMask: UInt32 { pictureCoversRegisterBlocks ? Self.offsetMask : 0xF_FFFF }

    public init() {
        vram = UnsafeMutableRawPointer.allocate(byteCount: Self.vramSize, alignment: Self.vramAlignment)
            .bindMemory(to: UInt8.self, capacity: Self.vramSize)
        vram.initialize(repeating: 0, count: Self.vramSize)
        reset()
    }

    /// Hard reset: configuration space and chip registers return to their startup values, so
    /// the display is off until firmware programs it again. VRAM contents are kept.
    public func reset() {
        registers = [UInt32](repeating: 0, count: 256)
        pll = [UInt8](repeating: 0, count: 64)
        block1 = [UInt8](repeating: 0, count: 1024)
        palette = [UInt8](repeating: 0, count: 768)
        dacWriteIndex = 0; dacWriteComponent = 0; dacReadIndex = 0; dacReadComponent = 0; dacMask = 0xFF
        memoryBase = 0; ioBase = 0; registerBase = 0; command = 0; romBase = 0
        hostTransfer = nil
        configMisc = [UInt8](repeating: 0, count: 256)
        registers[0xB0 / 4] = UInt32(Self.memorySizeCode) // MEM_CNTL: 16 MiB (size code of the GT-B and later; matches vramSize)
        registers[0xE0 / 4] = 0x7C00_4750           // CONFIG_CHIP_ID: GT-C (Rage Pro), revision byte 0x7C (model choice)
        registers[0xE4 / 4] = 0x0000_0205           // CONFIG_STAT0: SGRAM (model choice)
        registers[0xC4 / 4] = 0x0000_0100           // DAC_CNTL: 8-bit DAC
        pll[0x02] = 0x2D                            // PLL_REF_DIV (model choice)
        configMisc[0x3D] = 1                        // interrupt pin A
    }

    deinit { vram.deallocate() }

    // MARK: PCI configuration space

    public func read(offset: UInt32, width: Int) throws -> UInt32 {
        let contents: UInt32
        switch offset & ~3 {
        case 0x00: contents = 0x4750_1002
        case 0x04: contents = UInt32(command) | 0x0280_0000 // medium DEVSEL, fast back-to-back
        case 0x08: contents = 0x0300_005C                   // VGA-compatible display controller, rev 0x5C (model choice)
        case 0x0C: contents = UInt32(configMisc[0x0C]) | UInt32(configMisc[0x0D]) << 8
        case 0x10: contents = memoryBase
        case 0x14: contents = ioBase | 1
        case 0x18: contents = registerBase
        case 0x30: contents = romBase
        case 0x3C: contents = UInt32(configMisc[0x3C]) | UInt32(configMisc[0x3D]) << 8
        default: contents = 0
        }
        var value: UInt32 = 0
        for lane in 0..<width { value = value << 8 | ((contents >> UInt32((Int(offset & 3) + lane) * 8)) & 0xFF) }
        return value
    }

    public func write(offset: UInt32, width: Int, value: UInt32) throws {
        for lane in 0..<width {
            let address = Int(offset) + lane
            let byte = UInt32((value >> UInt32((width - 1 - lane) * 8)) & 0xFF)
            let shift = UInt32((address & 3) * 8)
            switch address & ~3 {
            case 0x04: if address < 6 { command = UInt16((UInt32(command) & ~(0xFF << shift)) | (byte << shift)) & 0x03FF }
            case 0x10: memoryBase = ((memoryBase & ~(0xFF << shift)) | (byte << shift)) & ~(Self.apertureSize - 1)
            case 0x14: ioBase = ((ioBase & ~(0xFF << shift)) | (byte << shift)) & 0xFFFF_FF00
            case 0x18: registerBase = ((registerBase & ~(0xFF << shift)) | (byte << shift)) & ~(Self.registerApertureSize - 1)
            case 0x30: romBase = ((romBase & ~(0xFF << shift)) | (byte << shift)) & (~(Self.romSize - 1) | 1)
            case 0x0C, 0x3C: configMisc[address] = UInt8(byte)
            default: break
            }
        }
    }

    // MARK: Memory aperture

    var romDecodes: Bool { command & 2 != 0 && romBase & 1 != 0 && romBase & ~1 != 0 }

    /// BAR2, the auxiliary register aperture: 4 KiB holding block 1 at offset 0 and the
    /// register block at offset 0x400, with no frame buffer and no big-endian alias.
    @inline(__always)
    func decodesRegisterAperture(_ address: UInt32) -> Bool {
        command & 2 != 0 && registerBase != 0 && address & ~(Self.registerApertureSize - 1) == registerBase
    }

    public func decodes(_ address: UInt32) -> Bool {
        if romDecodes && address & ~(Self.romSize - 1) == romBase & ~1 { return true }
        if decodesRegisterAperture(address) { return true }
        return command & 2 != 0 && memoryBase != 0 && address &- memoryBase < Self.decodedSize
    }

    public func memoryRead(_ address: UInt32, width: Int) throws -> UInt32 {
        if romDecodes && address & ~(Self.romSize - 1) == romBase & ~1 {
            var value: UInt32 = 0
            for k in 0..<width { value = value << 8 | UInt32(expansionROM[Int((address & (Self.romSize - 1)) + UInt32(k)) & Int(Self.romSize - 1)]) }
            return value
        }
        if decodesRegisterAperture(address) {
            let local = Int(address & (Self.registerApertureSize - 1))
            var value: UInt32 = 0
            for k in 0..<width {
                let byteAddress = (local + k) & Int(Self.registerApertureSize - 1)
                value = value << 8 | UInt32(byteAddress < 0x400 ? block1[byteAddress]
                                            : byteAddress < 0x800 ? readRegisterByte(byteAddress - 0x400) : 0)
            }
            return value
        }
        let offset = Int(address &- memoryBase)
        let bigEndian = offset >= 0x80_0000
        let local = bigEndian ? offset - 0x80_0000 : offset
        let pictureOnly = bigEndian && local + width > 0x7F_F800 && (local >= 0x80_0000 || pictureCoversRegisterBlocks || (registerBase != 0 && registers[0xB0 / 4] != UInt32(Self.memorySizeCode) && registers[0xB0 / 4] & 0xF == UInt32(Self.memorySizeCode)))
        var value: UInt32 = 0
        for k in 0..<width {
            var byteAddress = local + k
            if pictureOnly {
                byteAddress ^= frameBufferSwap
                value = value << 8 | UInt32(byteAddress < Self.vramSize ? vram[byteAddress] : 0xFF)
            } else {
                if bigEndian { byteAddress ^= local + k >= 0x7F_F800 ? 3 : frameBufferSwap }
                value = value << 8 | UInt32(readByte(byteAddress))
            }
        }
        return value
    }

    /// Big-endian aperture byte swap for frame-buffer data: by pixel size, so
    /// 8 bpp is unswapped, 16 bpp swaps within halfwords, 32 bpp within words.
    /// (Register blocks swap within 32-bit registers, except HOST_DATA.)
    var frameBufferSwap: Int {
        switch bitsPerPixel { case 16: return 1; case 32: return 3; default: return 0 }
    }

    /// A write of `width` bytes at `address` goes to picture memory and nowhere else: not
    /// to the ROM, a register block or host data (see `memoryWrite`). Such a write reads no
    /// clock and cannot fail, which is what host routines need to know of it.
    func writesPictureOnly(_ address: UInt32, _ width: Int) -> Bool {
        guard command & 2 != 0, memoryBase != 0, address &- memoryBase < Self.decodedSize,
              UInt64(address &- memoryBase) + UInt64(width) <= UInt64(Self.decodedSize) else { return false }
        if romDecodes && address & ~(Self.romSize - 1) == romBase & ~1 { return false }
        if decodesRegisterAperture(address) { return false }
        let offset = Int(address &- memoryBase)
        let local = offset >= 0x80_0000 ? offset - 0x80_0000 : offset
        return local + width <= 0x7F_F800 || local >= 0x80_0000
    }

    /// An aligned 32-bit write to picture memory, done exactly as `memoryWrite` does it,
    /// for the bus's short way here (`PCIMemorySpace.writePictureWord`). False, with
    /// nothing done, when the write is anything else: `memoryWrite` then takes it.
    @inline(__always)
    func writePictureWord(_ address: UInt32, _ value: UInt32) -> Bool {
        guard address & 3 == 0, writesPictureOnly(address, 4) else { return false }
        let offset = Int(address &- memoryBase)
        let bigEndian = offset >= 0x80_0000
        let local = bigEndian ? offset - 0x80_0000 : offset
        hostDataTail = -1
        let swap = bigEndian ? frameBufferSwap : 0
        drawCount &+= 1
        if local + 4 <= Self.vramSize && swap != 1 {
            // Bytes in bus order (swap 0), or reversed within the word (swap 3).
            UnsafeMutableRawPointer(vram + local).storeBytes(of: swap == 0 ? value.bigEndian : value.littleEndian, as: UInt32.self)
        } else {
            for k in 0..<4 {
                let byteAddress = (local + k) ^ swap
                if byteAddress < Self.vramSize { vram[byteAddress] = UInt8((value >> UInt32((3 - k) * 8)) & 0xFF) }
            }
        }
        return true
    }

    public func memoryWrite(_ address: UInt32, width: Int, value: UInt32) throws {
        if romDecodes && address & ~(Self.romSize - 1) == romBase & ~1 { return }
        if decodesRegisterAperture(address) {
            let local = Int(address & (Self.registerApertureSize - 1))
            if local < 0x400 {
                for k in 0..<width { block1[(local + k) & 1023] = UInt8((value >> UInt32((width - 1 - k) * 8)) & 0xFF) }
            } else if local < 0x800 {
                try writeRegisterBlock(local - 0x400, width: width, value: value, swapped: false)
            } else if (0xE00..<0xE40).contains(local) {
                // Mac OS 8.5 uploads menu pixels through BAR2 + 0xE00...0xE3C
                // (stmw at 0x004E089C/0x004E08C8), an alias of HOST_DATA0...15.
                try writeRegisterBlock(local - 0xC00, width: width, value: value, swapped: false)
            }
            return
        }
        let offset = Int(address &- memoryBase)
        let bigEndian = offset >= 0x80_0000
        let local = bigEndian ? offset - 0x80_0000 : offset
        if local >= 0x7F_F800 && local < 0x80_0000 && bigEndian && (pictureCoversRegisterBlocks || (registerBase != 0 && registers[0xB0 / 4] != UInt32(Self.memorySizeCode) && registers[0xB0 / 4] & 0xF == UInt32(Self.memorySizeCode))) {
            // A driver using all 16 MiB also places offscreen surfaces across this window,
            // even with a small scanout. Keep those pixels out of the control registers.
            // HOST_DATA remains available while the engine is taking a transfer.
            let register = local - 0x7F_FC00
            if width == 4 && register & 3 == 0 && (0x200..<0x240).contains(register) && (hostTransfer != nil || register == hostDataTail) {
                try writeRegisterBlock(register, width: width, value: value, swapped: true)
                hostDataTail = hostTransfer == nil ? register + 4 : -1
                return
            }
        } else if local >= 0x7F_F800 && local < 0x7F_FC00 {
            for k in 0..<width {
                var byteAddress = local + k
                if bigEndian { byteAddress ^= 3 }
                block1[(byteAddress - 0x7F_F800) & 1023] = UInt8((value >> UInt32((width - 1 - k) * 8)) & 0xFF)
            }
            return
        } else if local >= 0x7F_FC00 && local < 0x80_0000 {
            try writeRegisterBlock(local - 0x7F_FC00, width: width, value: value, swapped: bigEndian)
            return
        }
        hostDataTail = -1
        let swap = bigEndian ? frameBufferSwap : 0
        drawCount &+= 1
        for k in 0..<width {
            let byteAddress = (local + k) ^ swap
            if byteAddress < Self.vramSize { vram[byteAddress] = UInt8((value >> UInt32((width - 1 - k) * 8)) & 0xFF) }
        }
    }

    /// A write into the register block, from either the frame-buffer aperture's last 1 KiB or
    /// the auxiliary aperture: gathered into whole-register updates, with the engine acting on
    /// completed aligned 32-bit writes. `swapped` is the big-endian aperture, which reverses
    /// each register's bytes except HOST_DATA (0x200–0x23C), a byte stream that keeps bus byte
    /// order in both apertures (see ATIRage+Engine.swift).
    private func writeRegisterBlock(_ offset: Int, width: Int, value: UInt32, swapped: Bool) throws {
        if requireSoftwareDrawing && !mach64Enabled && width == 4 && offset & 3 == 0 {
            let command = swapped ? value : value.byteSwapped
            if [0x118, 0x2EC].contains(offset) || ([0x110, 0x120].contains(offset) && command & 0x8000_0000 == 0) {
                throw EmulationError.configuration("Guest requested Mach64 drawing in a software graphics mode; this ATI accelerator version is not supported by the in-memory fallback. Use --graphics mach.")
            }
        }
        let hostData = (0x200..<0x240).contains(offset)
        for k in 0..<width {
            var byteAddress = offset + k
            if swapped && !hostData { byteAddress ^= 3 }
            writeRegisterByte(byteAddress & 0x3FF, UInt8((value >> UInt32((width - 1 - k) * 8)) & 0xFF))
        }
        let first = offset & ~3
        if mach64Enabled && first >= 0x100 && width == 4 && offset & 3 == 0 { engineWrite(first) }
        trace?(first, registers[first >> 2])
    }

    @inline(__always) private func readByte(_ local: Int) -> UInt8 {
        if local >= 0x7F_FC00 { return readRegisterByte(local - 0x7F_FC00) }
        if local >= 0x7F_F800 { return block1[local - 0x7F_F800] }
        return local < Self.vramSize ? vram[local] : 0xFF
    }

    // MARK: I/O aperture (block I/O: same byte layout as the register block)

    public func decodesIO(_ port: UInt32) -> Bool {
        command & 1 != 0 && ioBase != 0 && port & ~0xFF == ioBase
    }

    public func ioRead(_ port: UInt32, width: Int) throws -> UInt32 {
        var value: UInt32 = 0
        for k in 0..<width { value = value << 8 | UInt32(readRegisterByte(Int((port + UInt32(k)) & 0xFF))) }
        return value
    }

    public func ioWrite(_ port: UInt32, width: Int, value: UInt32) throws {
        for k in 0..<width { writeRegisterByte(Int((port + UInt32(k)) & 0xFF), UInt8((value >> UInt32((width - 1 - k) * 8)) & 0xFF)) }
    }

    // MARK: Registers

    private var raster: (line: UInt32, vblank: Bool) {
        let height = UInt64(max(1, displayHeight))
        let total = height + height / 24 + 1
        let position = clock() % instructionsPerFrame * total / instructionsPerFrame
        return (UInt32(position), position >= height)
    }

    public var inVerticalBlank: Bool { raster.vblank }
    /// Start of vertical blanking: latches CRTC_VBLANK_INT when CRTC_VBLANK_INT_EN is set.
    public func verticalBlank() {
        if registers[0x18 / 4] & 0x02 != 0 { registers[0x18 / 4] |= 0x04 }
    }
    /// PCI INTA#: a vertical-blank interrupt is latched and enabled.
    public var interruptAsserted: Bool { registers[0x18 / 4] & 0x06 == 0x06 }

    /// Apple monitor sense code of the attached display: primary code in bits 10–8 (lines A, B, C
    /// with nothing driven), extended code in bits 5–0 (B C with A pulled low, A C with B low,
    /// A B with C low).
    public var monitorSense: UInt16 = 0x623

    /// The three sense lines as GP_IO (0x78) reads them: data bits 13 (A), 12 (B) and 8 (C); a
    /// line whose direction bit (29, 28, 24) is set reads what the chip drives. Bit assignment
    /// as the Mac OS ROM's driver uses it (trace of 2026-12-07: it writes 0x3100, then
    /// 0x20000000, 0x10000000 and 0x01000000, reading after each).
    private var senseLines: UInt32 {
        let io = registers[0x78 / 4], sense = UInt32(monitorSense)
        let data: [UInt32] = [13, 12, 8], direction: [UInt32] = [29, 28, 24]
        // Level of line `k` (0 = A) while line `low` is pulled down: the extended-code bit.
        let extended: [[UInt32]] = [[0, 5, 4], [3, 0, 2], [1, 0, 0]]
        var result: UInt32 = 0
        for k in 0..<3 {
            var level: UInt32
            if io >> direction[k] & 1 != 0 { level = io >> data[k] & 1 } else {
                level = sense >> UInt32(10 - k) & 1
                for low in 0..<3 where low != k && io >> direction[low] & 1 != 0 && io >> data[low] & 1 == 0 {
                    level = sense >> extended[low][k] & 1
                }
            }
            result |= level << data[k]
        }
        return result
    }

    func readRegisterByte(_ offset: Int) -> UInt8 {
        let index = offset >> 2, shift = UInt32((offset & 3) * 8)
        var value = registers[index]
        switch index {
        case 0x10 / 4: value = (value & 0x7FF) | (raster.line & 0x7FF) << 16
        case 0x18 / 4: value = (value & ~1) | (raster.vblank ? 1 : 0)
        case 0x90 / 4: // CLOCK_CNTL: byte 2 returns the addressed PLL register
            let address = Int((registers[index] >> 10) & 0x3F)
            value = (value & 0xFF00_FFFF) | UInt32(pll[address]) << 16
        case 0xC0 / 4:
            switch offset & 3 {
            case 0: return UInt8(dacWriteIndex)
            case 1:
                let byte = palette[dacReadIndex * 3 + dacReadComponent]
                dacReadComponent += 1
                if dacReadComponent == 3 { dacReadComponent = 0; dacReadIndex = (dacReadIndex + 1) & 255 }
                return byte
            case 2: return dacMask
            default: return UInt8(dacReadIndex)
            }
        case 0x78 / 4: value = (value & ~0x3100) | senseLines
        case 0xB0 / 4: if shift == 0 { memorySizeRead?() }
        case 0x310 / 4: value = 0 // FIFO_STAT: empty
        // GUI_STAT: engine idle. Bits 16–23 = free FIFO entries: before a mode change the Mac OS
        // driver loops until enough are free, so 0 here hung it on a grey screen.
        case 0x338 / 4: value = 64 << 16
        case 0x330 / 4: // GUI_TRAJ_CNTL reads back the four registers it combines
            value = registers[0x130 / 4] & 0xFFF | (registers[0x1B4 / 4] & 0x1F) << 16 | (registers[0x288 / 4] & 7) << 24 | (registers[0x240 / 4] & 1) << 28
        default: break
        }
        return UInt8((value >> shift) & 0xFF)
    }

    func writeRegisterByte(_ offset: Int, _ byte: UInt8) {
        let index = offset >> 2, shift = UInt32((offset & 3) * 8)
        switch index {
        case 0xC0 / 4:
            switch offset & 3 {
            case 0: dacWriteIndex = Int(byte); dacWriteComponent = 0
            case 1:
                palette[dacWriteIndex * 3 + dacWriteComponent] = byte
                dacWriteComponent += 1
                if dacWriteComponent == 3 { dacWriteComponent = 0; dacWriteIndex = (dacWriteIndex + 1) & 255 }
            case 2: dacMask = byte
            default: dacReadIndex = Int(byte); dacReadComponent = 0
            }
            return
        case 0xE0 / 4: return // CONFIG_CHIP_ID is read-only
        case 0x18 / 4 where shift == 0:
            if intControlWrites.count < 64 { intControlWrites.append(byte) }
            // CRTC_INT_CNTL: bits 1 and 3 enable the vertical-blank and line interrupts;
            // their status bits 2 and 4 are acknowledged by writing one.
            let status = registers[index] & 0x14 & ~UInt32(byte)
            registers[index] = (registers[index] & ~0xFF) | UInt32(byte & 0x0A) | status
            return
        default: break
        }
        registers[index] = (registers[index] & ~(0xFF << shift)) | UInt32(byte) << shift
        if index == 0x90 / 4 && shift == 16 {
            let control = registers[index]
            if control & 0x200 != 0 { pll[Int((control >> 10) & 0x3F)] = byte } // PLL_WR_EN
        }
    }

    // MARK: Display

    var generalControl: UInt32 { registers[0x1C / 4] }
    public var displayEnabled: Bool { generalControl & 0x0200_0000 != 0 && generalControl & 0x40 == 0 }
    public var displayWidth: Int { Int((registers[0] >> 16) & 0x1FF + 1) * 8 }
    public var displayHeight: Int { Int((registers[2] >> 16) & 0x7FF) + 1 }
    public var bitsPerPixel: Int { [0, 4, 8, 16, 16, 24, 32, 0][Int((generalControl >> 8) & 7)] }

    /// Set the CRTC to `width` x `height` at `depth` bits a pixel, frame buffer at the
    /// start of the aperture: what the firmware leaves programmed for its client
    /// (OpenFirmwareClient.boot). Only the registers displayState() reads are set; this
    /// is a mode for a client that inherits the display, not a timing simulation.
    public func setFirmwareMode(width: Int, height: Int, depth: Int) {
        let code: UInt32 = depth == 8 ? 2 : depth == 16 ? 3 : depth == 32 ? 6 : 2
        registers[0] = (registers[0] & 0x0000_FFFF) | UInt32((width / 8) - 1) << 16
        registers[0x08 / 4] = (registers[0x08 / 4] & 0x0000_FFFF) | UInt32(height - 1) << 16
        registers[0x14 / 4] = UInt32(width * depth / 8 / 8) << 22
        registers[0x1C / 4] = 0x0200_0000 | (code << 8)
    }

    /// What the CRTC is showing, for a renderer that reads video memory itself
    /// (ATIRage+Display.swift). Returns nil when the CRTC is off or not set up.
    public func displayState() -> DisplayState? {
        guard displayEnabled else { return nil }
        let width = displayWidth, height = displayHeight
        guard (64...2048).contains(width), (64...2048).contains(height), bitsPerPixel != 0 else { return nil }
        let offPitch = registers[0x14 / 4], position = registers[0x6C / 4], offset = registers[0x70 / 4]
        var state = DisplayState()
        state.width = width
        state.height = height
        state.depth = Int((generalControl >> 8) & 7)
        state.start = Int(offPitch & 0xF_FFFF) * 8
        state.pitch = Int(offPitch >> 22) * 8 * bitsPerPixel / 8
        state.dacMask = dacMask
        state.eightBitDAC = registers[0xC4 / 4] & 0x100 != 0
        state.palette = palette
        state.cursorVisible = registers[0xD0 / 4] & 0x80 != 0
        state.cursorBase = Int(registers[0x68 / 4] & 0xF_FFFF) * 8
        state.cursorLeft = Int(position & 0x7FF)
        state.cursorTop = Int((position >> 16) & 0x7FF)
        state.cursorSkipX = Int(offset & 0x3F)
        state.cursorSkipY = Int((offset >> 16) & 0x3F)
        state.cursorColor0 = registers[0x60 / 4]
        state.cursorColor1 = registers[0x64 / 4]
        return state
    }

    /// Render the current CRTC image as BGRA8 on the processor, for `--screenshot` and the
    /// tests. The live window does the same work on the GPU instead (GuestDisplay.swift).
    public func snapshot() -> (width: Int, height: Int, pixels: [UInt8])? {
        guard let state = displayState() else { return nil }
        let width = state.width, height = state.height, depth = state.depth
        let start = state.start, pitchBytes = state.pitch, eightBit = state.eightBitDAC
        func dac(_ v: UInt8) -> UInt8 { eightBit ? v : UInt8(min(255, Int(v) * 255 / 63)) }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let row = start + y * pitchBytes
            for x in 0..<width {
                var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0
                switch depth {
                case 1:
                    let a = row + x / 2
                    let index = a < Self.vramSize ? Int(x & 1 == 0 ? vram[a] >> 4 : vram[a] & 15) : 0
                    r = dac(palette[index * 3]); g = dac(palette[index * 3 + 1]); b = dac(palette[index * 3 + 2])
                case 2:
                    let a = row + x
                    let index = a < Self.vramSize ? Int(vram[a] & dacMask) : 0
                    r = dac(palette[index * 3]); g = dac(palette[index * 3 + 1]); b = dac(palette[index * 3 + 2])
                case 3, 4:
                    let a = row + x * 2
                    guard a + 1 < Self.vramSize else { break }
                    let p = UInt16(vram[a]) | UInt16(vram[a + 1]) << 8
                    if depth == 3 {
                        r = UInt8((p >> 10) & 31) << 3; g = UInt8((p >> 5) & 31) << 3; b = UInt8(p & 31) << 3
                    } else {
                        r = UInt8((p >> 11) & 31) << 3; g = UInt8((p >> 5) & 63) << 2; b = UInt8(p & 31) << 3
                    }
                case 5:
                    let a = row + x * 3
                    guard a + 2 < Self.vramSize else { break }
                    b = vram[a]; g = vram[a + 1]; r = vram[a + 2]
                default:
                    let a = row + x * 4
                    guard a + 3 < Self.vramSize else { break }
                    b = vram[a]; g = vram[a + 1]; r = vram[a + 2]
                }
                let o = (y * width + x) * 4
                out[o] = b; out[o + 1] = g; out[o + 2] = r; out[o + 3] = 255
            }
        }
        drawCursor(into: &out, width: width, height: height)
        return (width, height, out)
    }

    /// Hardware cursor registers: GEN_TEST_CNTL(0xD0) bit 7 enables it; CUR_CLR0/1(0x60/0x64)
    /// hold RGB in bits 31–8; CUR_OFFSET(0x68) is the image address in 8-byte units;
    /// CUR_HORZ_VERT_POSN(0x6C) and CUR_HORZ_VERT_OFF(0x70) hold X in the low half, Y in the high.
    var cursorRegisters: [UInt32] { [0xD0, 0x60, 0x64, 0x68, 0x6C, 0x70].map { registers[$0 / 4] } }

    /// Overlay the 64×64 hardware cursor: 2 bits per pixel, 16 bytes per row, leftmost pixel
    /// in the low bits of each byte. Codes: 0 = CUR_CLR0, 1 = CUR_CLR1, 2 = transparent,
    /// 3 = complement of the screen pixel. The OFF register skips leading columns and rows of
    /// the image, so the first row shown is `skipY` and the first column `skipX` — the GPU's
    /// scanout (MetalScanout.swift) addresses it the same way, and the two are compared pixel
    /// for pixel in MetalScanoutTests. (Until 2026-12-07 this skipped rows off the bottom
    /// instead of the top; Mac OS leaves CUR_HORZ_VERT_OFF zero, so nothing had shown it.)
    private func drawCursor(into out: inout [UInt8], width: Int, height: Int) {
        guard registers[0xD0 / 4] & 0x80 != 0 else { return }
        let base = Int(registers[0x68 / 4] & 0xF_FFFF) * 8
        let position = registers[0x6C / 4], offset = registers[0x70 / 4]
        let left = Int(position & 0x7FF), top = Int((position >> 16) & 0x7FF)
        let skipX = Int(offset & 0x3F), skipY = Int((offset >> 16) & 0x3F)
        let colors = [registers[0x60 / 4], registers[0x64 / 4]]
        for row in skipY..<64 where top + row - skipY < height {
            for column in skipX..<64 {
                let x = left + column - skipX
                guard x < width else { break }
                let a = base + row * 16 + column / 4
                guard a < Self.vramSize else { return }
                let code = Int(vram[a] >> UInt8((column & 3) * 2)) & 3
                let o = ((top + row - skipY) * width + x) * 4
                switch code {
                case 2: continue
                case 3: out[o] = ~out[o]; out[o + 1] = ~out[o + 1]; out[o + 2] = ~out[o + 2]
                default:
                    let c = colors[code]
                    out[o] = UInt8((c >> 8) & 0xFF); out[o + 1] = UInt8((c >> 16) & 0xFF); out[o + 2] = UInt8(c >> 24)
                }
            }
        }
    }
}
