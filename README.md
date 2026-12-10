# BeigeBox

An original Swift emulator project targeting the **Beige Power Macintosh G3** and eventually **Mac OS 8, Mac OS 9, and Mac OS X 10.0**.

**Status: not stable yet.** This is early bring-up software; expect bugs, missing hardware and breaking changes. It boots the Mac OS 8.5 install disc. With no disk attached, both supplied ROMs run power-on self test, Open Firmware and the Mac OS ROM (nanokernel + 68k emulator) to the classic gray desktop with the flashing "no bootable disk" icon at 640×480×8 on the emulated ATI Rage Pro, in about 20 s (≈30 MIPS on Apple M4). Run `swift run -c release BeigeBox --rom PATH --steps 2000000000 --display` for a live window, or `--screenshot out.png` for a headless capture. Attach a CD image with `--cdrom PATH` (IDE) or `--scsi-cdrom PATH` (SCSI), and a hard-disk image with `--disk PATH`. The live window plays the guest's sound output (startup chime, Mac OS alert sounds) on the Mac's default output device, and holds emulation to real time while a sound plays; sound input is not emulated. The sections below were written at earlier milestones and lag behind this status.

## Rhapsody DR2 quick start

Verified on December 10, 2026: DR2 boots from its CD into the visible installer
in a live macOS window, with a writable 2 GiB installation disk attached.
This is **CD installer boot**, not a verified boot from an installed hard disk.

From the repository root, with the ROM and CD image at the paths below:

```sh
swift build -c release
disk="$PWD/disks/RhapsodyDR2-install-$(date +%Y%m%d-%H%M%S).img"
nohup ./.build/release/BeigeBox \
  --rom "roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM" \
  --ram-mib 256 \
  --cdrom cds/rhapsody_dr2_ppc-desktop-fixed.iso --cdrom-channel 0 \
  --disk "$disk" --disk-unit 1 --new-disk-mib 2048 \
  --direct-boot flat --survey --boot-args "rd=cdrom" \
  --steps 100000000000000 --display \
  > /tmp/dr2-install-disk-live.log 2>&1 < /dev/null &
echo "PID=$! DISK=$disk"
```

The CD is IDE channel 0 **master**; the writable disk is channel 0 **slave**.
At the verified installer disk-selection prompt, enter **`1`** for
**`1. IDE Disk 0 (Type 255) - 2047 MB`**. Confirm that the displayed disk and
size match before proceeding: installation will repartition the selected disk.
Click the live window to capture input; Escape releases the mouse.

The verified run used `disks/RhapsodyDR2-install-20261210-153419.img` and stopped
at disk selection without starting formatting or installation. To reuse that
image, do not generate another timestamped path. See **Quick start** in
`Docs/RhapsodyDR2Boot.md` for the relaunch command and verification details.

## Build and run

, plus the **libslirp** system library and `pkg-config` (tested with libslirp 4.9.4). Install them with `brew install libslirp pkgconf` before building. Homebrew libraries must support the macOS version where the executable runs; the locally installed bottles target newer systems, so this build does not establish macOS 13 runtime compatibility.

### Ethernet

Ethernet is connected by default using shared IPv4 networking (`--ethernet shared`). In the guest's TCP/IP control panel choose **Ethernet → Using DHCP Server**. The shared network supplies an address starting at **10.0.2.15**, subnet mask **255.255.255.0**, router **10.0.2.2** and DNS server **10.0.2.3**. No BPF permissions or host interface selection are needed. Restart BeigeBox itself after updating an older executable; restarting only the guest does not load the new host backend.

`SharedEthernetLink` passes Ethernet frames between BMAC and libslirp, services socket readiness and timers on the emulation thread, and uses the host's network sockets rather than sending the guest's MAC address through a physical adapter (`Sources/BeigeBoxCore/SharedEthernetLink.swift:31–119`). This is shared/NAT networking, not a LAN bridge or AppleTalk transport. `--ethernet off` disconnects the port; `--ethernet en0` retains the explicit BPF bridge, requiring read/write access to `/dev/bpf*` (`Sources/BeigeBox/BeigeBoxCommand.swift:129–142`).

Headless tests complete DHCP Discover/Offer/Request/Ack through BMAC, verify the assigned address/router/DNS, resolve the virtual router by ARP, and exchange UDP data with a real host socket (`Tests/BeigeBoxCoreTests/SharedEthernetTests.swift:61–122`). These tests do not establish Mac OS application-level Internet connectivity; that still needs a guest session check.

Requires Swift 6 and macOS 13 or later. No third-party package dependencies.

```sh
swift build -c release
swift test
swift test -c release

swift run -c release BeigeBox \
  --rom '/path/to/1997-11 - 78F57389 - Power Mac G3 (v3).ROM' \
  --steps 100000 --trace 20

swift run -c release BeigeBox \
  --rom '/path/to/1997-11 - 79D68D63 - Power Mac G3 desktop.ROM' \
  --steps 100000
```

Open `Package.swift` in Xcode to browse the package. The command-line build and test routes above were exercised; an Xcode application project is not included.

Options: `--rom PATH` (required), `--steps N` (default 1,000,000), `--ram-mib N` (default 64), `--trace N` (default 0). Run with `--help` for bounds. Exit 0 means the instruction budget expired, **not** that an OS booted. Exit 1 is an input error; exit 2 is an explicit emulation stop.

## Implemented foundation

### Early Metal host display

```sh
swift run -c release BeigeBox --video-test
swift run -c release BeigeBox --video-self-test
swift run -c release BeigeBox --video-smoke-test
```

These are standalone modes; do not combine them with ROM options. `--video-test` opens a resizable window labeled **HOST VIDEO TEST — not guest output**. Close the window or press Command-Q to exit. `--video-self-test` checks every BGRA byte of four GPU-rendered images without opening a window. `--video-smoke-test` additionally presents three frames and exits, with a ten-second window watchdog. All modes require a Metal-capable GPU; failures return exit 1 rather than pretending a display exists.

The original presenter uses a 320×240 host pattern, nearest-pixel sampling and aspect-preserving black borders (`Sources/BeigeBox/MetalDisplay.swift:27`, `:78`, `:87`). Readback tests cover native size, 2× scale, horizontal/vertical borders and successive texture uploads (`:197`). The path is synchronous and deliberately not a performance implementation. It does not execute a ROM, emulate a video adapter, or generate a Macintosh boot screen.


### Display and resolutions

The emulated ATI 3D Rage Pro offers the guest two descriptions of the attached monitor (`Sources/BeigeBoxCore/ATIRage+Display.swift`):

- the Apple sense code on the three sense lines (`BEIGEBOX_SENSE=623`, `717`, …), which by itself limits Mac OS to that display type's resolutions — 640×480 and 832×624 for the multiple-scan code `623`, up to 1024×768 for the VGA code `717`;
- an EDID 1.3 block, published as the device node's `EDID` property by the card's FCode exactly as a real card publishes what it read over DDC. `BEIGEBOX_EDID=PATH` attaches a different display, `BEIGEBOX_EDID=none` one with no EDID at all.

Measured on 2026-12-07 with the `78F57389` ROM and Mac OS 8.5 (Monitors & Sound, Show: All): with the EDID the panel is titled from its name descriptor ("BeigeBox 21") and offers 640×480, 800×600, 832×624, 1024×768, 1152×870, 1280×1024 and **1600×1200 at 60 and 75 Hz**; 1600×1200 was selected and ran at 256 colours and at millions (7.3 MiB of the 8 MiB the card then had), and screenshots at both depths are legible. The card now carries 16 MiB (`MEM_CNTL` size code 15 at reset). The `78F57389` ROM's driver sizes video memory itself, from a table of sizes that ends at 8 MiB, so `Sources/BeigeBoxCore/VideoMemoryPatch.swift` gives that table's last entry the card's size in guest RAM each time the driver is loaded (the ROM file and the disk are not touched). Measured 2026-12-09: the driver then records 16 MiB and leaves size code 15 in `MEM_CNTL`, and Mac OS 8.5 boots to the same desktop picture as before at 1280×1024 in 256 colours and at 1600×1200 in millions. At 1600×1200 in millions the one change in what the driver writes to the drawing engine is the bottom of its default scissor, row 2619 instead of 1309: it now lets the engine draw through the whole 16 MiB. Its test for the new size reads and writes 8 KiB below the top of the aperture, which in this model is the same memory as 8 KiB below 8 MiB; the second 8 MiB is used by one mode, 1920×1200 in millions of colours on the XHD display (below). Colour depth is limited by a second table in the driver, not by the size: for each memory type, the largest pixel clock × bytes per pixel it will run. SGRAM's entry allows millions of colours up to 189 MHz, so 1600×1200 at 75 Hz (202.50 MHz) offered thousands at most, with 8 MiB and with 16. The same patch raises the entry for the card's memory type to cover the fastest clock in the driver's mode table (216 MHz); measured 2026-12-09 in Monitors & Sound, 1600×1200 at 75 Hz then lists Millions, and selecting it runs 1600×1200 at 32 bits per pixel with the driver on its 75 Hz record.

What the Mac OS ROM's Rage Pro driver does with an EDID, measured by varying the block: it reads the established timings (bytes 35–37) and the standard timings (38–53) and ignores the detailed timing descriptors — a block whose only 1600×1200 was a detailed timing produced no 1600×1200. Modes it has no timing for are dropped: 1152×864, 1280×960, 1920×1080 at 60 and 72 Hz and 1920×1200 at 76 Hz were all advertised and none appeared. Its mode table (in the ROM at `0x2AA281`–`0x2AA678`, 36-byte records, run-length encoded) ends with two 1920×1080 entries (180.00 and 216.00 MHz, 2560 × 1172 total) that carry no Apple timing ID, which is why no EDID can select them; patching an ID into the table's copy in the ROM stopped the boot (at 205 M instructions, PC `0xFFF11A04`), so the driver's blob is not safely patchable that way, and publishing `ATY,ReplaceMode` with an `ATIReplaceInfo` record in that format changed nothing. So the default display cannot be offered 1920×1080 by its EDID alone.

`BEIGEBOX_DISPLAY=hd` attaches a separate display instead, "BeigeBox HD", which does run **1920×1080**, with 1280×720 and 960×540 (`Sources/BeigeBoxCore/DisplayModePatch.swift`). Three of the driver's mode records are re-aimed in guest RAM when the driver loads — the ROM file and the disk are not touched: the records of 1600×1200 at 60 Hz, 1280×1024 at 75 Hz and 1024×768 at 75 Hz keep their mode numbers and Apple timing IDs and take the HD sizes, 60 Hz and timings to match, and the display's EDID advertises those three timings. Measured 2026-12-09 with the `78F57389` ROM and Mac OS 8.5: Monitors & Sound lists "960 x 540, 60Hz", "1280 x 720, 60Hz" and "1920 x 1080, 60Hz" beside the display's smaller modes, since it writes each entry from the size and rate the driver reports; 1920×1080 was selected there and then set to millions of colours, and ran at 1920×1080 and 32 bits per pixel. What matches an EDID to a timing ID is the Display Manager, not the driver: its routine for a standard timing (68k code at RAM `0x1A0020` in that boot) returns an ID for widths of 640, 800, 1024, 1280 and 1600 only, so no EDID can ask for a 1920-wide mode by name, which is why existing IDs are borrowed. On this display 1600×1200, 1280×1024 and 1024×768 at 75 Hz are therefore not available; the default 21-inch display is unchanged.

`BEIGEBOX_DISPLAY=xhd` attaches a third display, "BeigeBox XHD", which has both: the 4:3 and 5:4 sizes from 1024×768 to 1600×1200 at their true sizes, and 1920×1200, 1920×1080, 1280×720 and 960×540 beside them. It borrows only records whose size stays available at another rate — 1600×1200 at 65 and 70 Hz, 1280×1024 at 60 Hz and 1024×768 at 85 Hz — so nothing is lost but those rates. Measured 2026-12-09 with the `78F57389` ROM and Mac OS 8.5: Monitors & Sound is titled "BeigeBox XHD" and its Recommended list reads 640×480, 800×600, 832×624, 960×540, 1024×768, 1152×870, 1280×720, 1280×960, 1280×1024, 1600×1200, 1920×1080 and 1920×1200 (60 Hz for the wide sizes, 75 Hz for the others), and Show: All adds the other rates — 21 entries, among them 1024×768 at 60 and 70 Hz and 1600×1200 at 60 Hz; 1920×1080, 1600×1200 and 1280×960 were each selected and ran in millions of colours. So does 1920×1200, which needs 8.8 MiB and is the one mode that uses the card's second 8 MiB: selected in millions it ran at 32 bits per pixel, was restarted into, and its menus opened and closed leaving every pixel as it was. The driver treats the big-endian half of the aperture as one linear frame buffer and simply writes on — through that half's register blocks and past the end of the 16 MiB BAR — so for a picture that long the emulated card shows picture there instead (`Sources/BeigeBoxCore/ATIRage.swift` describes the layout, which is this model's own: the ATI reference stops at 8 MiB per half, and a real PCI card could not answer past its BAR). The test disk, which had never seen this display, started at 1920×1200 in 256 colours.

No DDC traffic reaches the card: in a boot to the desktop with Monitors & Sound opened, every write to GP_IO was the Apple sense-line protocol (261 × `0x3100`, 29 each of `0x20000000`, `0x10000000`, `0x01000000`), so the driver takes EDID from the property, not from the pins.

Verified on Apple M4: debug/release readback tests passed with Metal API validation enabled; the debug window smoke test completed three frames. The release window's warning label, resize and Command-Q close were exercised through accessibility. Non-Apple-Silicon GPUs have not been tested. API references: Apple's `MTKView` and `MTLCommandBuffer.waitUntilCompleted()` documentation.

### Scanout on the GPU

Nothing about the guest's picture is computed on the processor when a GPU is present. `Sources/BeigeBoxCore/MetalScanout.swift` hands Metal the card's video memory as it stands — one `MTLBuffer` over the emulation's own pages, which is why `ATIRage.vramAlignment` is page-aligned — and one fragment shader does the colour-table lookup, the 4/8/15/16/24/32-bit unpacking and the 64 × 64 hardware cursor for every pixel it draws. The emulation thread publishes only `DisplayState`, the CRTC and cursor registers, once a guest frame.

One pipeline is then used three ways, the arrangement `../MacXT` (`MetalDisplay.renderOffscreen`) and `../Macxine` (`MetalFramebufferRenderer` in the core library, with tests that render offscreen) arrived at:

* the live window (`--display`) encodes it into its drawable, and redraws only when the guest's picture moved, so an idle desktop costs the main thread nothing;
* `--screenshot` draws the same shader into an offscreen texture and reads it back — no window and no desktop needed. The line it prints ends in `drawn by the GPU`, or `drawn by the processor` on a host with no Metal device, where `ATIRage.snapshot()` stands in;
* `Tests/BeigeBoxCoreTests/MetalScanoutTests.swift` renders offscreen and compares the result with `ATIRage.snapshot()` pixel for pixel at every depth, with a screen offset, a pitch wider than the screen, the DAC mask, and the cursor at four offsets.

Two implementations of one picture only stay in step while something checks them, and that comparison immediately found two places where they did not: the shader expanded 15/16-bit colour to the full range (31 → 255) where the processor zero-fills the missing low bits (31 → 248), and `snapshot()` clipped the cursor's skipped rows off the bottom of its image instead of the top (`CUR_HORZ_VERT_OFF`, which Mac OS leaves at zero, so nothing had shown it). Both now agree bit for bit; the single difference left is the six-bit colour table, where the GPU rounds the 255/63 scale and the processor truncates it — at most one step apart, which the test allows and names.

### Drawing modes

`--graphics direct|standard|mach` selects drawing independently of Metal scanout
(`Sources/BeigeBox/BeigeBoxCommand.swift:114–143`):

- **direct** executes guest software QuickDraw, without Mach64 drawing commands.
- **standard** executes a verified 128-byte native QuickDraw solid-span loop on the
  host after guest clipping. Other operations remain in the guest interpreter;
  this is not a replacement graphics card or general QuickDraw implementation
  (`Sources/BeigeBoxCore/QuickDrawAcceleration.swift:3–54`).
- **mach** retains the existing Mach64 engine and is the default.

Software modes bypass the exact, SHA-256-verified ATI Graphics Accelerator 3.4
INIT **in RAM**. No extension is moved or edited on disk. An unsupported driver
that still requests Mach64 drawing causes an explicit stop, rather than silently
losing its drawing. Use `mach` for that driver. `--mach64 on|off` remains an alias
for `mach|direct`; it cannot be combined with `--graphics`.

The final graphics counters report INIT patches, host QuickDraw spans and Mach64
rectangles. Per-instruction tracing and bus observers use normal interpretation
instead of skipping observable instructions. `standard` is a limited host fast
path, not a promise of an overall speedup. Restart the host executable to load
updated code; restarting only the guest keeps the old executable running.

### 2D drawing engine and the register apertures

The mach64 draw engine (`Sources/BeigeBoxCore/ATIRage+Engine.swift`) carries out rectangle fills and blits, Bresenham lines (`DST_BRES_LNTH`/`ERR`/`INC`/`DEC` with the major axis, direction and last-pixel bits of `DST_CNTL`), monochrome expansion from the pattern registers, from host data and from a bitmap in video memory, the sixteen logical mixes, the write mask, the scissors and colour compare (`CLR_CMP_CLR`/`MSK`/`CNTL`), at 8, 15/16 and 32 bits per pixel. Operations still missing — polygons, colour patterns, the averaging mix, 1/4/24-bit destinations, a blit or host source for a line — draw nothing and are counted per kind in the `DIAG ATI engine:` line, so a drawing fault names itself instead of appearing as corruption.

Registers are reachable three ways, as on the chip: the last 1 KiB of each half of the 16 MiB frame-buffer aperture (BAR0), the 256-byte block I/O range (BAR1), and the 4 KiB auxiliary register aperture (BAR2) that holds block 1 at offset 0 and block 0 at offset `0x400` and maps no frame buffer. The card's FCode publishes BAR2 in its `reg` property; Open Firmware assigned it `0x80800000` in a boot of the `78F57389` ROM, and a boot to the Mac OS 8.5 desktop afterwards still drew 3047 engine rectangles at 1280×1024. BAR2 exists for a driver that maps the register block alone — the way a DriverKit display driver under Rhapsody/Mac OS X Server 1.0 would. **No Rhapsody or Mac OS X Server 1.0 system has been booted here**: the engine and apertures are modelled from the ATI documents and from Mac OS 8.5 traces, and nothing about those systems' own drivers has been measured.


### CPU and chipset

- Original instruction-at-a-time 32-bit PowerPC interpreter: integer arithmetic, carry/overflow, comparisons, condition registers, branches, rotates/masks, shifts, scalar and multiple loads/stores, byte-reversed accesses, reservations, selected SPRs, and segment/BAT register storage (`Sources/BeigeBoxCore/PowerPC750.swift:6`).
- Separate instruction/data BAT translation, validity and protection checks. Translation misses stop; there is no silent identity-map fallback (`Sources/BeigeBoxCore/PowerPC750.swift:340`).
- Checked big-endian RAM, read-only 4 MiB ROM at `0xFFC00000`, and non-overlapping MMIO mappings (`Sources/BeigeBoxCore/MemoryBus.swift:29`). Reset execution begins at `0xFFF00100` (`Sources/BeigeBoxCore/PowerPC750.swift:8`).
- MPC106/Grackle map-B PCI configuration transport, host identification, PICR1/PICR2 and PMCR1/PMCR2/ODCR subsets: byte-lane access, read-only straps, sticky flash lockout and disabled-L2 flush requests. PMCR1 PM is accepted and retained (`powerManagementEnabled`); arming power management keeps the bridge in full-power mode and no doze/nap/sleep transition is modeled. Reserved memory-driver encodings are still rejected atomically (`Sources/BeigeBoxCore/Grackle.swift:13`, `:55`). Timing and electrical settings are retained, not simulated.
- Local PCI configuration routing with per-function endpoints, byte-lane preservation and decoded unsupported-target diagnostics (`Sources/BeigeBoxCore/Grackle.swift:21`). The CLI now attaches a Heathrow identity/BAR0 subset at device 16 (`Sources/BeigeBox/BeigeBoxCommand.swift:80–82`).
- Heathrow read-only identity, 512 KiB BAR0 assignment/sizing and a guarded command-register subset (`Sources/BeigeBoxCore/Heathrow.swift:1–80`). Command bits `0x16` are retained as permissions; other command bits and nonzero status writes are rejected atomically. Status reads remain unsupported. Initial disabled command/unassigned BAR values are model choices. MMIO, interrupts and DMA remain unimplemented; setting permissions does not fabricate transfers or memory mappings.
- Standalone VIA port direction, timer, IFR/IER and IRQ model. **Not connected to the machine**; timers use abstract decrement ticks, not accurate PHI2 timing (`Sources/BeigeBoxCore/VIA6522.swift:1`).
- ROM size checking, SHA-256 reporting, bounded execution, recent-instruction history, register dumps (`Sources/BeigeBox/BeigeBoxCommand.swift:69`).

The interpreter is cacheless: ordering instructions are synchronous and cache maintenance does not simulate cache lines. L1 flash/L2 invalidation complete immediately. Time base increments once per retired instruction, **not at real hardware frequency**. The decrementer does not run and guest exceptions/interrupts are not delivered. Processor version `0x00080000` and Grackle revision `0x40` are selected initial model identities, not measurements of a particular physical machine. RAM is zero-filled independently of Grackle memory-controller programming. Those shortcuts are bring-up limitations, not claims of hardware fidelity.

## Verified milestone — December 6, 2026

On Apple Silicon with Apple Swift 6.4.2:

- Debug and release builds succeeded.
- 55 XCTest cases passed in both debug and release: 19 CPU/bus, 19 chip/MMIO, 7 PCI transport and 10 Heathrow tests. Five new tests cover command lanes, all 65,536 command encodings, inert zero status writes, atomic rejection and CPU/bus integration without fabricated MMIO. Tests are an initial regression suite, not architectural certification.
- Both supplied ROMs executed **286 instructions** from reset with a 1,000,000-instruction budget in both debug and release, up from 277.
- Both stop at **PC `0xFFF040E8`**, instruction **`0xA0840000`**, attempting an unmapped **16-bit read at `0xFF000004`**. The Heathrow command write now succeeds. The new address's board-level meaning remains to be verified; this is not a boot screen or OS boot.
- Both ROMs were SHA-256 checked before and after execution and remained unchanged. Neither ROM is copied into the repository.
- CLI help, missing file, invalid/unknown options, and a one-instruction budget were exercised.

| Supplied ROM header | Size | SHA-256 |
| --- | --- | --- |
| `78F57389` | 4,194,304 bytes | `6e389f7f2621d0a8e0302a68946cb49eef4fe17a650a0b5da1c0314e53b5c55c` |
| `79D68D63` | 4,194,304 bytes | `024a58cbd78d2f019b36cf7c043e4e0c9a493935fed5b8b835279d8496b4aedb` |

These are observed file hashes, not an authenticity certification. Supply your own legally obtained ROM and OS media; neither is distributed here.

## Roadmap toward the requested operating systems

1. Verify the board-level mapping behind the observed read at `0xFF000004` and implement its documented behavior. Continue Heathrow status/memory decoding and Grackle memory-controller programming one documented interaction at a time. Do not substitute writable fixtures for real device behavior.
2. Finish PowerPC privileged/exception behavior, page-table MMU, protection, interrupt delivery, decrementer/time-base scheduling, remaining integer/string instructions and FPU/FPSCR. Add independent instruction conformance vectors.
3. Implement Heathrow PCI configuration and BARs, interrupt controller and DBDMA; establish documented reset mappings. Wire VIA to CUDA/ADB/RTC with real clock domains and protocol state machines.
4. Connect the Metal presenter to an implemented onboard video adapter rather than the host diagnostic pattern. Implement input devices and boot storage controllers with read-only disk-image support first. Add serial/debug output and firmware diagnostics.
5. Reach ROM/Open Firmware operation, then validate separately with user-supplied Mac OS 8, 9 and X 10.0 install media. Record exact release compatibility, boot evidence and failures rather than assuming one OS validates another.

No emulator source was copied or consulted in this implementation. See `Docs/References.md` for primary hardware manuals and explicit modeling boundaries.

## License

MIT — see [LICENSE](LICENSE). ROMs and operating-system media are not covered by this license and are not included.
