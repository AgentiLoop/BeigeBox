import Foundation

/// The display attached to the card, as the Mac OS driver can discover it.
///
/// Two independent descriptions reach the guest, and the driver uses whichever it finds:
///
/// - The Apple monitor sense code on the three sense lines (`ATIRage.monitorSense`,
///   read through GP_IO). It names one of Apple's display types, and the Mac OS ROM's
///   Rage Pro driver then offers that type's fixed list of resolutions: 640×480 to
///   1024×768 for the VGA code 0x717, 640×480 and 832×624 for the multiple-scan code
///   0x623 (measured 2026-12-07 in Monitors & Sound).
/// - An EDID block, published as the node's "EDID" property by the card's FCode, the
///   way a real card's FCode publishes what it read over DDC from the monitor. Both
///   Mac OS ROM NDRVs (ATY,mach64_3DU and ATY,mach64_3DUPro) carry the string "EDID"
///   (v3 ROM 0x298A82 and 0x2AAACF), as do both of the ROM's own mach64 FCode
///   programs (0x348B4A, 0x34ACCA).
///
/// No DDC traffic appears on GP_IO: in a boot to the desktop with Monitors & Sound
/// opened, the only writes to GP_IO were 261 × 0x3100 and 29 each of 0x20000000,
/// 0x10000000 and 0x01000000 — the sense-line protocol, nothing resembling I²C
/// clocking. The driver therefore reads EDID from the property, not from the pins.
extension ATIRage {
    /// The EDID 1.3 block the FCode publishes: a multiple-scan display that accepts
    /// everything from 640×480 to 1920×1200, so that the guest's resolution list is
    /// not limited to what a sense code describes. Detailed timings (the ones a driver
    /// is most likely to program) are VESA 1600×1200 at 60 Hz, CTA 1920×1080 at 60 Hz
    /// and CVT reduced-blanking 1920×1200 at 60 Hz; the established and standard
    /// timing bytes carry the smaller modes.
    public static let displayEDID: [UInt8] = makeEDID()

    /// An 18-byte detailed timing descriptor. Sizes are pixels and lines; `clock` is in
    /// units of 10 kHz. Horizontal and vertical sync are both positive (flags 0x1E).
    private static func detailedTiming(clock: Int, hActive: Int, hBlank: Int, hFront: Int, hSync: Int,
                                       vActive: Int, vBlank: Int, vFront: Int, vSync: Int,
                                       widthMM: Int, heightMM: Int) -> [UInt8] {
        func low(_ v: Int) -> UInt8 { UInt8(v & 0xFF) }
        let horizontalHigh = UInt8((hActive >> 8) << 4 | (hBlank >> 8) & 0xF)
        let verticalHigh = UInt8((vActive >> 8) << 4 | (vBlank >> 8) & 0xF)
        let verticalSync = UInt8((vFront & 0xF) << 4 | vSync & 0xF)
        let horizontalSyncHigh = (hFront >> 8) << 6 | (hSync >> 8) << 4
        let verticalSyncHigh = (vFront >> 4) << 2 | vSync >> 4
        let syncHigh = UInt8(horizontalSyncHigh | verticalSyncHigh)
        let sizeHigh = UInt8((widthMM >> 8) << 4 | (heightMM >> 8) & 0xF)
        return [low(clock), low(clock >> 8),
                low(hActive), low(hBlank), horizontalHigh,
                low(vActive), low(vBlank), verticalHigh,
                low(hFront), low(hSync), verticalSync, syncHigh,
                low(widthMM), low(heightMM), sizeHigh,
                0, 0, 0x1E]
    }

    /// A monitor descriptor holding text, such as the display's name (tag 0xFC).
    private static func textDescriptor(tag: UInt8, _ text: String) -> [UInt8] {
        var block: [UInt8] = [0, 0, 0, tag, 0] + Array(text.utf8.prefix(13))
        if block.count < 18 { block.append(0x0A) }
        return block + [UInt8](repeating: 0x20, count: 18 - block.count)
    }

    static func makeEDID() -> [UInt8] {
        var e: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        // Manufacturer "BBX" (five bits a letter), product 1, no serial number, week 1 of 1998.
        let id = (2 << 10) | (2 << 5) | 24
        e += [UInt8(id >> 8), UInt8(id & 0xFF), 0x01, 0x00, 0, 0, 0, 0, 1, 8]
        // EDID 1.3; analogue input, 0.700 V, separate and composite sync; 48 × 30 cm; gamma 2.2;
        // RGB colour display with a preferred timing and GTF support.
        e += [0x01, 0x03, 0x0F, 48, 30, 0x78, 0x0B]
        // Chromaticity of the sRGB primaries and white point.
        e += [0xEE, 0x91, 0xA3, 0x54, 0x4C, 0x99, 0x26, 0x0F, 0x50, 0x54]
        // Established timings: 640×480 at 60/67/72/75, 800×600 at 56/60/72/75, 832×624 at 75,
        // 1024×768 at 60/70/75, 1280×1024 at 75 and Apple's 1152×870 at 75.
        e += [0x3F, 0xEF, 0x80]
        // Standard timings: horizontal pixels / 8 - 31, then aspect (0 = 16:10, 1 = 4:3,
        // 2 = 5:4, 3 = 16:9) and refresh - 60.
        e += [0x81, 0x8F,  // 1280 × 1024 at 75 Hz
              0xA9, 0x40,  // 1600 × 1200 at 60 Hz
              0xA9, 0x4F,  // 1600 × 1200 at 75 Hz
              0xD1, 0xC0,  // 1920 × 1080 at 60 Hz
              0xD1, 0x00,  // 1920 × 1200 at 60 Hz
              0x71, 0x4F,  // 1152 × 864 at 75 Hz
              0x81, 0x40,  // 1280 × 960 at 60 Hz
              0x01, 0x01]  // unused
        e += detailedTiming(clock: 16200, hActive: 1600, hBlank: 560, hFront: 64, hSync: 192,
                            vActive: 1200, vBlank: 50, vFront: 1, vSync: 3, widthMM: 480, heightMM: 360)
        e += detailedTiming(clock: 14850, hActive: 1920, hBlank: 280, hFront: 88, hSync: 44,
                            vActive: 1080, vBlank: 45, vFront: 4, vSync: 5, widthMM: 480, heightMM: 270)
        e += detailedTiming(clock: 15400, hActive: 1920, hBlank: 160, hFront: 48, hSync: 32,
                            vActive: 1200, vBlank: 35, vFront: 3, vSync: 6, widthMM: 480, heightMM: 300)
        e += textDescriptor(tag: 0xFC, "BeigeBox 21")
        e += [0, 0]                                     // no extension blocks, checksum below
        e[127] = UInt8((256 - e.reduce(0) { ($0 + Int($1)) & 0xFF }) & 0xFF)
        return e
    }

    /// A separate display: "BeigeBox HD", 16:9 and 48 × 27 cm, offering 1920×1080, 1280×720
    /// and 960×540. It is its own EDID block, built on its own; `displayEDID` — the 21-inch
    /// 4:3 display that offers up to 1600×1200 at 60 and 75 Hz — is not touched by any of it.
    ///
    /// The HD modes themselves cannot come from this block alone: the Mac OS ROM's driver
    /// only offers a mode that has a record in its own table, found by Apple timing ID, and
    /// it has no ID for any 16:9 mode (DisplayModePatch). So this block also carries the
    /// three 4:3 and 5:4 standard timings whose records that file re-aims to the HD sizes
    /// while this display is the attached one.
    public static let hdDisplayEDID: [UInt8] = makeHDEDID()

    static func makeHDEDID() -> [UInt8] {
        var e: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        // Manufacturer "BBX", product 2 — a different display from product 1, the 21-inch
        // one — no serial number, week 1 of 1998.
        let id = (2 << 10) | (2 << 5) | 24
        e += [UInt8(id >> 8), UInt8(id & 0xFF), 0x02, 0x00, 0, 0, 0, 0, 1, 8]
        // EDID 1.3; analogue input, 0.700 V, separate and composite sync; 48 × 27 cm (16:9);
        // gamma 2.2; RGB colour display with a preferred timing and GTF support.
        e += [0x01, 0x03, 0x0F, 48, 27, 0x78, 0x0B]
        // Chromaticity of the sRGB primaries and white point.
        e += [0xEE, 0x91, 0xA3, 0x54, 0x4C, 0x99, 0x26, 0x0F, 0x50, 0x54]
        // Established timings: the small modes an HD panel still accepts, so that a guest
        // that falls back to one of them has a picture (640×480 at 60/67/72/75, 800×600 at
        // 56/60/72/75, 832×624 at 75, 1024×768 at 60/70/75, 1280×1024 at 75, 1152×870 at 75).
        e += [0x3F, 0xEF, 0x80]
        // Standard timings: horizontal pixels / 8 - 31, then aspect (0 = 16:10, 1 = 4:3,
        // 2 = 5:4, 3 = 16:9) and refresh - 60. The three 16:9 modes are what the display is,
        // and the three 4:3/5:4 ones are the timing IDs the driver will actually ask for.
        e += [0xD1, 0xC0,  // 1920 × 1080 at 60 Hz
              0x81, 0xC0,  // 1280 × 720 at 60 Hz
              0x59, 0xC0,  // 960 × 540 at 60 Hz
              0xA9, 0x40,  // 1600 × 1200 at 60 Hz -> the 1920 × 1080 record
              0x81, 0x8F,  // 1280 × 1024 at 75 Hz -> the 1280 × 720 record
              0x61, 0x4F,  // 1024 × 768 at 75 Hz  -> the 960 × 540 record
              0x01, 0x01,  // unused
              0x01, 0x01]  // unused
        // CTA-861 1920×1080 and 1280×720 at 60 Hz, then 960×540 at 60 Hz over 1280 × 562.
        e += detailedTiming(clock: 14850, hActive: 1920, hBlank: 280, hFront: 88, hSync: 44,
                            vActive: 1080, vBlank: 45, vFront: 4, vSync: 5, widthMM: 480, heightMM: 270)
        e += detailedTiming(clock: 7425, hActive: 1280, hBlank: 370, hFront: 110, hSync: 40,
                            vActive: 720, vBlank: 30, vFront: 5, vSync: 5, widthMM: 480, heightMM: 270)
        e += detailedTiming(clock: 4320, hActive: 960, hBlank: 320, hFront: 32, hSync: 96,
                            vActive: 540, vBlank: 22, vFront: 3, vSync: 5, widthMM: 480, heightMM: 270)
        e += textDescriptor(tag: 0xFC, "BeigeBox HD")
        e += [0, 0]                                     // no extension blocks, checksum below
        e[127] = UInt8((256 - e.reduce(0) { ($0 + Int($1)) & 0xFF }) & 0xFF)
        return e
    }

    /// A third display: "BeigeBox XHD", 16:10 and 52 × 32 cm. It has the 4:3 and 5:4 sizes from
    /// 1024×768 to 1600×1200 at their own true sizes, and beside them 1920×1200, 1920×1080,
    /// 1280×720 and 960×540. The wide sizes ride on four mode records whose own size stays
    /// available at another rate (`DisplayModePatch.xhd`), so this block advertises the
    /// timings of those four records as well as the ones it means literally. `displayEDID`
    /// and `hdDisplayEDID` are separate blocks and are not touched by any of it.
    public static let xhdDisplayEDID: [UInt8] = makeXHDEDID()

    static func makeXHDEDID() -> [UInt8] {
        var e: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        // Manufacturer "BBX", product 3, no serial number, week 1 of 1998.
        let id = (2 << 10) | (2 << 5) | 24
        e += [UInt8(id >> 8), UInt8(id & 0xFF), 0x03, 0x00, 0, 0, 0, 0, 1, 8]
        // EDID 1.3; analogue input, 0.700 V, separate and composite sync; 52 × 32 cm (16:10);
        // gamma 2.2; RGB colour display with a preferred timing and GTF support.
        e += [0x01, 0x03, 0x0F, 52, 32, 0x78, 0x0B]
        // Chromaticity of the sRGB primaries and white point.
        e += [0xEE, 0x91, 0xA3, 0x54, 0x4C, 0x99, 0x26, 0x0F, 0x50, 0x54]
        // Established timings: 640×480 at 60/67/72/75, 800×600 at 56/60/72/75, 832×624 at 75,
        // 1024×768 at 60/70/75, 1280×1024 at 75 and 1152×870 at 75.
        e += [0x3F, 0xEF, 0x80]
        // Standard timings: horizontal pixels / 8 - 31, then aspect (0 = 16:10, 1 = 4:3,
        // 2 = 5:4, 3 = 16:9) and refresh - 60.
        e += [0xA9, 0x40,  // 1600 × 1200 at 60 Hz
              0xA9, 0x4F,  // 1600 × 1200 at 75 Hz
              0x81, 0x4F,  // 1280 × 960 at 75 Hz
              0xA9, 0x45,  // 1600 × 1200 at 65 Hz -> the 1920 × 1080 record
              0xA9, 0x4A,  // 1600 × 1200 at 70 Hz -> the 1920 × 1200 record
              0x81, 0x80,  // 1280 × 1024 at 60 Hz -> the 1280 × 720 record
              0x61, 0x59,  // 1024 × 768 at 85 Hz  -> the 960 × 540 record
              0xD1, 0xC0]  // 1920 × 1080 at 60 Hz, as itself (no system timing has this width)
        // CVT reduced-blanking 1920×1200, CTA-861 1920×1080 and VESA 1600×1200, all at 60 Hz.
        e += detailedTiming(clock: 15400, hActive: 1920, hBlank: 160, hFront: 48, hSync: 32,
                            vActive: 1200, vBlank: 35, vFront: 3, vSync: 6, widthMM: 520, heightMM: 325)
        e += detailedTiming(clock: 14850, hActive: 1920, hBlank: 280, hFront: 88, hSync: 44,
                            vActive: 1080, vBlank: 45, vFront: 4, vSync: 5, widthMM: 520, heightMM: 293)
        e += detailedTiming(clock: 16200, hActive: 1600, hBlank: 560, hFront: 64, hSync: 192,
                            vActive: 1200, vBlank: 50, vFront: 1, vSync: 3, widthMM: 433, heightMM: 325)
        e += textDescriptor(tag: 0xFC, "BeigeBox XHD")
        e += [0, 0]                                     // no extension blocks, checksum below
        e[127] = UInt8((256 - e.reduce(0) { ($0 + Int($1)) & 0xFF }) & 0xFF)
        return e
    }
}

/// What the CRTC is showing: where the picture is in video memory, how its pixels are
/// stored, the colour table and the hardware cursor. It is everything a renderer needs
/// besides video memory itself, so the live window can hand video memory to the GPU and
/// convert nothing on the processor (ATIRage.displayState(), GuestDisplay.swift).
public struct DisplayState: Sendable, Equatable {
    public var width = 0, height = 0
    /// CRTC_GEN_CNTL's pixel format: 1 = 4, 2 = 8, 3 = 15, 4 = 16, 5 = 24, 6 = 32 bits a pixel.
    public var depth = 0
    /// First byte of the picture, and the distance between rows, in bytes.
    public var start = 0, pitch = 0
    public var dacMask: UInt8 = 0xFF
    /// False while the DAC holds six-bit colour values, which are scaled to eight.
    public var eightBitDAC = true
    public var palette = [UInt8](repeating: 0, count: 768)
    public var cursorVisible = false
    /// Rage 128 uses an MSB-first mask followed by source (eight bytes each per row).
    /// Its base already skips clipped top rows; cursorSkipY only reduces the height.
    public var cursorPlanar = false
    /// Radeon 32-bit cursor (CRTC_GEN_CNTL CRTC_CUR_MODE 2 or 3): 64 × 64 little-endian
    /// A-R-G-B words, 256 bytes a row; 1 = straight alpha, 2 = premultiplied (mode 3).
    public var cursorARGB = 0
    public var cursorBase = 0, cursorLeft = 0, cursorTop = 0, cursorSkipX = 0, cursorSkipY = 0
    /// CUR_CLR0/CUR_CLR1: red in bits 31–24, green in 23–16, blue in 15–8.
    public var cursorColor0: UInt32 = 0, cursorColor1: UInt32 = 0

    public init() {}
}
