import Foundation

/// The HD display: 1920×1080, 1280×720 and 960×540, all 16:9.
///
/// The Mac OS ROM's Rage Pro driver carries its own table of display modes, run-length
/// encoded in the ROM (v3 ROM 0x2AA281–0x2AA678: 36-byte records of big-endian fields —
/// mode, Apple timing ID, refresh, flags, pixel clock in 10 kHz, then hActive, hTotal,
/// hSyncOffset, hSyncWidth, vActive, vTotal, vSyncOffset, vSyncWidth). The guest can only
/// be offered a mode that has a record there, and the driver finds the record for a mode
/// an EDID asks for by its Apple timing ID (ATIRage+Display.swift).
///
/// The table's last two records are 1920×1080, at 180.00 and 216.00 MHz over 2560 × 1172,
/// and both carry Apple timing ID 0, so nothing can select them. Measured 2026-12-07:
/// giving those two records the IDs of VESA 1920×1080 at 60 Hz (290) and 72 Hz (292), in
/// every copy of the decompressed table in guest RAM and within 400,000 instructions of
/// each copy appearing, changed nothing — the driver never asks for those IDs, so an
/// EDID's 1920×1080 standard timing cannot reach them. (Re-encoding the compressed table
/// in the ROM instead broke the boot.)
///
/// What does reach a record is one of the 4:3 and 5:4 timings the system already knows, so
/// this gives three of those records 16:9 geometry: the mode that was 1600×1200 at 60 Hz runs
/// 1920×1080, 1280×1024 at 75 Hz runs 1280×720 and 1024×768 at 75 Hz runs 960×540. The
/// resolution, refresh rate, pitch and CRTC timings all come from the record, so the guest,
/// the card and the window are all working at the HD size, and Monitors & Sound, which
/// writes each entry from the size and rate the driver reports for it, lists them as
/// "1920 x 1080, 60Hz", "1280 x 720, 60Hz" and "960 x 540, 60Hz" (measured 2026-12-09; the
/// Apple timing ID, which is left alone, only decides whether the entry is offered).
///
/// It is not the driver that matches an EDID to a timing ID but the Display Manager: its
/// routine for a standard timing (68k code, at RAM 0x1A0020 in a Mac OS 8.5 boot) knows
/// 640×480, 800×600, 1024×768, 1280×960, 1280×1024 and 1600×1200 at their VESA rates and
/// returns no ID for any other width, which is why 1920×1080 cannot be asked for directly.
///
/// The tables are data the driver unpacks before its first instruction runs, and its first
/// act is to size video memory, so `Machine` applies this when the guest reads MEM_CNTL
/// (as it does `VideoMemoryPatch`) rather than searching guest RAM on a timer.
///
/// None of this runs unless one of the two separate wide displays is the attached one:
/// "BeigeBox HD" (`BEIGEBOX_DISPLAY=hd`, `ATIRage.hdDisplayEDID`, the three records above) or
/// "BeigeBox XHD" (`BEIGEBOX_DISPLAY=xhd`, `ATIRage.xhdDisplayEDID`, the records in `xhd`,
/// which keep 1600×1200, 1280×1024 and 1024×768 and borrow rates of theirs that a wide panel
/// has no use for). The 21-inch display is a different display with a different EDID, and its
/// list — 640×480 up to 1600×1200 at 60 and 75 Hz, each at its own true size — is left
/// exactly as it was.
public enum DisplayModePatch {
    /// A record to re-aim, by what it is in the ROM and what it becomes. `signature` and
    /// `replacement` are bytes 16–35 of the record: pixel clock (10 kHz), hActive, hTotal,
    /// hSyncOffset, hSyncWidth, vActive, vTotal, vSyncOffset, vSyncWidth. `refresh` goes into
    /// bytes 8–9, the rate the driver reports for the mode.
    public struct Mode: Sendable {
        let name: String, timingID: UInt32, refresh: UInt16, signature: [UInt8], replacement: [UInt8]
    }

    /// Bytes 16–35 of a record. The pixel clock is a 32-bit field whose high half is always
    /// zero in this table; every other field is 16-bit.
    static func bytes(clock: Int, hActive: Int, hTotal: Int, hSyncOffset: Int, hSyncWidth: Int,
                      vActive: Int, vTotal: Int, vSyncOffset: Int, vSyncWidth: Int) -> [UInt8] {
        [0, 0] + [clock, hActive, hTotal, hSyncOffset, hSyncWidth, vActive, vTotal, vSyncOffset, vSyncWidth]
            .flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }

    /// 1920×1080 keeps the timings the ROM's own two 1920×1080 records use (180.00 MHz over
    /// 2560 × 1172). 1280×720 is CTA-861 720p at 60 Hz; 960×540 is half of 1080p's width and
    /// height at 60 Hz over 1280 × 562.
    public static let hd: [Mode] = [
        Mode(name: "1920x1080 (VESA 1600x1200 at 60 Hz)", timingID: 280, refresh: 60,
             signature: bytes(clock: 16200, hActive: 1600, hTotal: 2160, hSyncOffset: 64, hSyncWidth: 192,
                              vActive: 1200, vTotal: 1250, vSyncOffset: 1, vSyncWidth: 3),
             replacement: bytes(clock: 18000, hActive: 1920, hTotal: 2560, hSyncOffset: 48, hSyncWidth: 216,
                                vActive: 1080, vTotal: 1172, vSyncOffset: 3, vSyncWidth: 3)),
        Mode(name: "1280x720 (VESA 1280x1024 at 75 Hz)", timingID: 262, refresh: 60,
             signature: bytes(clock: 13500, hActive: 1280, hTotal: 1688, hSyncOffset: 16, hSyncWidth: 144,
                              vActive: 1024, vTotal: 1066, vSyncOffset: 1, vSyncWidth: 3),
             replacement: bytes(clock: 7425, hActive: 1280, hTotal: 1650, hSyncOffset: 110, hSyncWidth: 40,
                                vActive: 720, vTotal: 750, vSyncOffset: 5, vSyncWidth: 5)),
        Mode(name: "960x540 (VESA 1024x768 at 75 Hz)", timingID: 204, refresh: 60,
             signature: bytes(clock: 7875, hActive: 1024, hTotal: 1312, hSyncOffset: 16, hSyncWidth: 96,
                              vActive: 768, vTotal: 800, vSyncOffset: 1, vSyncWidth: 3),
             replacement: bytes(clock: 4320, hActive: 960, hTotal: 1280, hSyncOffset: 32, hSyncWidth: 96,
                                vActive: 540, vTotal: 562, vSyncOffset: 3, vSyncWidth: 5)),
    ]

    /// The XHD display has the 4:3 and 5:4 sizes from 1024×768 to 1600×1200 at their own true
    /// sizes and the wide ones beside them, so it borrows only records whose size stays
    /// available at another rate: 1600×1200 at 65 and 70 Hz (60 and 75 Hz remain), 1280×1024
    /// at 60 Hz (75 Hz remains) and 1024×768 at 85 Hz (60, 70 and 75 Hz remain).
    ///
    /// 1920×1200 in millions of colours would need 8.8 MiB, and the processor can address
    /// only the first 8 MiB of video memory, less the register blocks (ATIRage.vramSize). The
    /// driver allows a mode pixel clock × bytes per pixel up to 864.00 MHz
    /// (VideoMemoryPatch.bandwidth), so this record's timing is 2720 × 1330 at 60 Hz,
    /// 217.06 MHz: just past a quarter of that, which makes thousands of colours (4.4 MiB) the
    /// deepest the driver offers for it.
    public static let xhd: [Mode] = [
        Mode(name: "1920x1080 (VESA 1600x1200 at 65 Hz)", timingID: 282, refresh: 60,
             signature: bytes(clock: 17550, hActive: 1600, hTotal: 2160, hSyncOffset: 64, hSyncWidth: 192,
                              vActive: 1200, vTotal: 1250, vSyncOffset: 1, vSyncWidth: 3),
             replacement: bytes(clock: 18000, hActive: 1920, hTotal: 2560, hSyncOffset: 48, hSyncWidth: 216,
                                vActive: 1080, vTotal: 1172, vSyncOffset: 3, vSyncWidth: 3)),
        Mode(name: "1920x1200 (VESA 1600x1200 at 70 Hz)", timingID: 284, refresh: 60,
             signature: bytes(clock: 18900, hActive: 1600, hTotal: 2160, hSyncOffset: 64, hSyncWidth: 192,
                              vActive: 1200, vTotal: 1250, vSyncOffset: 1, vSyncWidth: 3),
             replacement: bytes(clock: 21706, hActive: 1920, hTotal: 2720, hSyncOffset: 48, hSyncWidth: 216,
                                vActive: 1200, vTotal: 1330, vSyncOffset: 3, vSyncWidth: 6)),
        Mode(name: "1280x720 (VESA 1280x1024 at 60 Hz)", timingID: 260, refresh: 60,
             signature: bytes(clock: 10800, hActive: 1280, hTotal: 1688, hSyncOffset: 48, hSyncWidth: 112,
                              vActive: 1024, vTotal: 1066, vSyncOffset: 1, vSyncWidth: 3),
             replacement: bytes(clock: 7425, hActive: 1280, hTotal: 1650, hSyncOffset: 110, hSyncWidth: 40,
                                vActive: 720, vTotal: 750, vSyncOffset: 5, vSyncWidth: 5)),
        Mode(name: "960x540 (VESA 1024x768 at 85 Hz)", timingID: 208, refresh: 60,
             signature: bytes(clock: 9450, hActive: 1024, hTotal: 1376, hSyncOffset: 48, hSyncWidth: 96,
                              vActive: 768, vTotal: 808, vSyncOffset: 1, vSyncWidth: 3),
             replacement: bytes(clock: 4320, hActive: 960, hTotal: 1280, hSyncOffset: 32, hSyncWidth: 96,
                                vActive: 540, vTotal: 562, vSyncOffset: 3, vSyncWidth: 5)),
    ]

    /// Finds the records of `modes` in a block of guest memory and gives them their new geometry.
    /// Returns a line for each record it changed, with the address it was found at. A
    /// patched record no longer matches its signature, so each copy is changed once.
    public static func patch(ram: UnsafeMutablePointer<UInt8>, size: Int, modes: [Mode] = hd) -> [String] {
        var report: [String] = []
        for mode in modes {
            var at = 0
            while let found = search(ram: ram, size: size, from: at, bytes: mode.signature) {
                at = found + 1
                // Bytes 4-7 of the record, 16 bytes ahead of the signature, are the Apple
                // timing ID: the record is only re-aimed if it is the one it looks like.
                let start = found - 16
                guard start >= 0, identifier(ram: ram, at: start + 4) == mode.timingID else { continue }
                for k in 0..<mode.replacement.count { ram[found + k] = mode.replacement[k] }
                ram[start + 8] = UInt8(mode.refresh >> 8); ram[start + 9] = UInt8(mode.refresh & 0xFF)
                let record = (0..<36).map { String(format: "%02X", ram[start + $0]) }.joined(separator: " ")
                report.append("\(mode.name) at 0x\(String(start, radix: 16, uppercase: true)): \(record)")
            }
        }
        return report
    }

    private static func identifier(ram: UnsafeMutablePointer<UInt8>, at index: Int) -> UInt32 {
        (UInt32(ram[index]) << 24) | (UInt32(ram[index + 1]) << 16)
            | (UInt32(ram[index + 2]) << 8) | UInt32(ram[index + 3])
    }

    /// `memmem` over 64 MiB of guest RAM for a signature that begins with zero bytes costs
    /// tens of milliseconds, which is why this is not run on a timer.
    private static func search(ram: UnsafeMutablePointer<UInt8>, size: Int, from: Int, bytes: [UInt8]) -> Int? {
        let start = max(0, from)
        guard size - start >= bytes.count else { return nil }
        return bytes.withUnsafeBytes { needle in
            memmem(ram + start, size - start, needle.baseAddress!, bytes.count)
                .map { start + UnsafeRawPointer($0) - UnsafeRawPointer(ram + start) }
        }
    }
}
