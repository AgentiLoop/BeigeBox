# BeigeBox

An original Swift emulator of the **Beige Power Macintosh G3** (PowerPC 750, Grackle, Heathrow, ATI 3D Rage Pro) for Apple Silicon Macs. It runs real Apple ROMs and real install media. No emulator source was copied or consulted.

**Download:** [the latest release](https://github.com/AgentiLoop/BeigeBox/releases/latest) (Apple silicon, signed and notarized), or build it with `Bundle/make-app.sh`.

**Status: not stable yet.** Expect bugs, missing hardware and breaking changes. What has been seen running so far:

| System | What runs | Notes |
| --- | --- | --- |
| **Mac OS 8.5** | Installer CD and installed disk to the Finder | Sound, Ethernet, Monitors & Sound up to 1920×1200 |
| **Mac OS 9.2.1** | Installer CD, installed disk, apps and web browsing | Usually run with `BEIGEBOX_DISPLAY=xhd` |
| **Rhapsody Developer Release 2** | Boots from CD into the installer; Mac-side install; root login reaches Workspace Manager | Needs the `79D68D63` (OF 2.0f1) ROM for its installed NVRAM script |
| **Mac OS X Server 1.2** | Installed from CD; boots from disk to the login panel and Workspace Manager; Blue Box (Mac OS 8.6) runs | Use `--cpu-speed 4.5` |
| **Mac OS X Tiger 10.4.11** | Boots from disk to the desktop and Dock | `--video-card radeon7000-agp --cpu-speed 4.5`; Radeon drawing on Metal |

The screenshots below were taken from the live BeigeBox window. The repository has Mac OS **9.2.1** media (`cds/MacOS921.iso`, `disks/MacOS921.img`); 9.2.2 has not been tested separately.

### Mac OS 8.5

![Mac OS 8.5 with About This Computer](Docs/screenshots/macos85-about.png)
![Mac OS 8.5 Monitors & Sound](Docs/screenshots/macos85-monitors.png)

### Mac OS 9.2.1

![Mac OS 9.2.1 About This Computer, 256 MB](Docs/screenshots/macos921-about.png)
![MacSurf browsing on Mac OS 9.2.1](Docs/screenshots/macos921-macsurf.png)

### Rhapsody Developer Release 2

![Rhapsody DR2 Welcome](Docs/screenshots/rhapsody-dr2-welcome.png)
![Rhapsody DR2 installer](Docs/screenshots/rhapsody-dr2-installer.png)

### Mac OS X Server 1.2

![Mac OS X Server 1.2 verbose kernel boot](Docs/screenshots/server12-verbose-boot.png)
![Mac OS X Server 1.2 Workspace Manager](Docs/screenshots/server12-workspace.png)
![Mac OS X Server 1.2 Blue Box running Mac OS](Docs/screenshots/server12-bluebox.png)

## Apple downloads

[Mac OS X (early) manuals and downloads — Apple Support](https://support.apple.com/en-us/docs/mac/pl120)

## What is emulated

* **CPU**: an original PowerPC 750 interpreter with FPU, MMU (BATs and page tables), exceptions, decrementer and time base (`Sources/BeigeBoxCore/PowerPC750*.swift`). An optional **PowerPC → ARM64 JIT** is described below.
* **Chipset**: MPC106 Grackle host bridge and PCI, Heathrow mac-io with interrupt controller, DBDMA and NVRAM, VIA 6522, Cuda with ADB keyboard and mouse, Z85C30 serial.
* **Storage**: IDE/ATA hard disks and ATAPI CD-ROM (`ATA.swift`), MESH SCSI with CD-ROM (`MESH.swift`), physical CD/DVD drives read-only, blank disk creation.
* **Video**: ATI 3D Rage Pro with a Mach64 2D drawing engine, 16 MiB VRAM, EDID displays up to 1920×1200 in millions of colours, drawn by a Metal shader.
* **Sound**: Screamer/AWACS codec out through the Mac's default output device (startup chime, alerts). No sound input.
* **Network**: BMAC Ethernet with shared NAT networking through libslirp (DHCP), or a BPF bridge.
* **Firmware**: the ROM's own Open Firmware and Mac OS ROM, plus a host Open Firmware client interface and Forth subset for `--direct-boot` of Rhapsody / Mac OS X Server loaders.

## JIT: PowerPC to ARM64

`--jit on` (default **off**) compiles straight-line PowerPC code into AArch64 machine code (`Sources/BeigeBoxCore/PowerPC750+JIT.swift`, arm64 hosts only; elsewhere it prints `JIT: not available on this host; interpreting`).

* A block is the instructions at consecutive addresses in one page, up to and including the first branch. Its words are compared with memory before every run, so code the guest rewrites is compiled again.
* The commonest instructions get their own ARM64 code; other register-only instructions call the interpreter for that one instruction. Anything that can change how code is fetched or interrupts are taken ends the block and is interpreted. Loads and stores go through the interpreter's own address translation and bus.
* The compiled code is held to exactly what the interpreter does, instruction for instruction. `Tests/BeigeBoxCoreTests/JITDifferentialTests.swift` compares the two on random programs and a boot.
* At the end of a run it prints how many blocks were compiled and what share of instructions ran compiled.
* `--direct-boot` always runs interpreted.

It compiles blocks as they run; it is not a static translator. Separately, `--host-routines all|NAME` runs specific known guest loops (recognised by their exact instruction words) as host code; see `Docs/GuestRoutines.md`.

## Build

Requires Swift 6 on macOS 13 or later, plus the **libslirp** system library and `pkg-config` (tested with libslirp 4.9.4):

```sh
brew install libslirp pkgconf
swift build -c release
swift test -c release
```

Open `Package.swift` in Xcode to browse the package; there is no Xcode application project. ROMs and OS media are not included; supply your own legally obtained copies. The examples below use paths under `roms/`, `cds/` and `disks/` (all ignored by git).

## The app

`Bundle/make-app.sh` builds `.build/BeigeBox.app` (`--release` signs it with a Developer ID and the Hardened Runtime, notarizes and staples it, and writes `.build/BeigeBox-<version>-arm64.zip` with `SHA256SUMS.txt`) (this Mac's architecture, with its "BB" icon, libslirp and its libraries inside, ad-hoc signed; `SIGN_ID` names another identity). Opened from the Finder it shows its window as MacXT does. The toolbar has Start, Pause and Reset; ROM, Hard Disk and CD-ROM; and pop-ups for CPU speed, JIT or interpreter, and the display (21", HD, XHD). The menus:

* **Machine**: Start, Pause, Reset; ROM, memory, CPU speed (`--cpu-speed`), JIT compiler (`--jit`), host routines, network (shared NAT, off, or bridged onto an interface: `--ethernet`); NVRAM file (`--nvram`); Command-Line Options…, every option of the next Start as one command line to edit by hand.
* **Drives**: hard disk image, new blank image, IDE master or slave (`--disk-unit`); CD-ROM image (ISO) or a disc in this Mac's drive (`--physical-cdrom`), eject, and the CD's connection: IDE channel 1 or 0 (`--cdrom-channel`) or SCSI ID 3 (`--scsi-cdrom`).
* **Boot**: boot as NVRAM says, an Open Firmware boot device, file and command (`--boot-device`, `--boot-file`, `--boot-command`), direct boot of a flat or Mach-O loader (`--direct-boot`) and its boot arguments (`--boot-args`).
* **View**: display (`BEIGEBOX_DISPLAY`) and graphics mode (`--graphics`).
* **Debug**: log unmapped accesses (`--survey`) and the serial output file (`BEIGEBOX_SERIAL`).
* **Window**: minimize, zoom, 50–200% size.

These choices are kept and apply at Start, which starts BeigeBox with them as command-line options. Pause and Reset act on the running machine. `.build/BeigeBox.app/Contents/MacOS/BeigeBox` also takes every command-line option below, and a `--display` run started from Terminal gets the same toolbar and menus.

## Running each system

Click the live window to capture mouse and keyboard; **Escape** releases the pointer. Shut Down in the guest ends emulation.

**Mac OS 8.5** installer CD with a new 2 GiB disk:

```sh
./.build/release/BeigeBox --rom "roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM" \
  --ram-mib 256 --cdrom PATH/MacOS85.iso --disk disks/MacOS85.img --new-disk-mib 2048 \
  --steps 100000000000000 --display
```

**Mac OS 9.2.1** installed disk, with the wide display modes:

```sh
BEIGEBOX_DISPLAY=xhd ./.build/release/BeigeBox --rom "roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM" \
  --ram-mib 256 --disk disks/MacOS921.img --jit on --steps 100000000000000 --display
```

**Rhapsody DR2**, CD plus the installed disk (the command line of the current live session):

```sh
BEIGEBOX_NVRAM=disks/RhapsodyDR2-macside-1GiB.nvram ./.build/release/BeigeBox \
  --rom "roms/1997-11 - 79D68D63 - Power Mac G3 desktop.ROM" --ram-mib 256 --jit on --cpu-speed 4.5 \
  --cdrom cds/rhapsody_dr2_ppc-desktop-fixed.iso --disk disks/RhapsodyDR2-macside-1GiB.img \
  --display --ethernet off --steps 100000000000000
```

DR2's installer writes an `nvramrc` with hard-coded Open Firmware 2.0f1 addresses, so the installed system needs the `79D68D63` ROM (the `78F57389` ROM is Open Firmware 2.4). The CD-only installer boot through `--direct-boot` is in **Rhapsody DR2 quick start** below and in `Docs/RhapsodyDR2Boot.md`.

**Mac OS X Server 1.2** installed disk:

```sh
BEIGEBOX_NVRAM=disks/MacOSXServer12-installed.nvram ./.build/release/BeigeBox \
  --rom "roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM" --ram-mib 256 --jit on --cpu-speed 4.5 \
  --disk disks/MacOSXServer12-installed.img --steps 100000000000000 --display
```

Its kernel calibrates the CPU clock with a timing loop; below 134.5 million instructions per guest second it reads wrong clock speeds and keeps time 15× slow, hence `--cpu-speed 4.5`. Install routes, and what does not work, are in `Docs/MacOSXServer12Boot.md`.

## Command line

`BeigeBox --help` prints the full list. Main options:

| Option | Meaning |
| --- | --- |
| `--rom PATH` | Beige G3 ROM (required); read-only |
| `--steps N` | instruction budget, default 1,000,000 (up to 100,000,000,000,000) |
| `--ram-mib N` | RAM, default 64 (1…768) |
| `--display` | live Metal window with sound and input |
| `--screenshot PATH` | headless PNG of the guest screen at the end of the run |
| `--jit on\|off` | PowerPC → ARM64 block compiler, default off |
| `--host-routines all\|none\|NAME[,NAME]` | run known guest loops as host code, default none |
| `--cpu-speed 1\|1.5\|2\|4.5\|8` | guest instructions per guest second (1 = 33.41 M); devices keep real time |
| `--cdrom PATH` / `--cdrom-channel N` | CD image on IDE (default channel 1 master) |
| `--scsi-cdrom PATH` | CD image as SCSI ID 3 on the MESH bus |
| `--physical-cdrom DEVICE` / `--list-optical` | real data CD/DVD, read-only |
| `--disk PATH` / `--disk-unit 0\|1` | writable IDE hard-disk image, master or slave |
| `--new-disk-mib N` | create a blank image at `--disk PATH` if missing (16…8192) |
| `--nvram PATH` | keep the 8 KiB NVRAM (Open Firmware settings, nvramrc) in a file between runs; same as `BEIGEBOX_NVRAM` |
| `--boot-device`, `--boot-file`, `--boot-command` | set Open Firmware boot variables |
| `--direct-boot flat\|macho` / `--boot-args TEXT` | load a Rhapsody/Server secondary loader directly, firmware answered by the host |
| `--graphics direct\|standard\|mach` | drawing mode, default mach (Mach64 engine) |
| `--ethernet shared\|off\|IF` | network, default shared NAT |
| `--survey` | log unmapped accesses instead of stopping (bring-up aid) |
| `--trace N` | print the first N instructions |
| `--video-test`, `--video-self-test`, `--video-smoke-test` | standalone host Metal diagnostics |

Environment variables: `BEIGEBOX_NVRAM=PATH` keeps the 8 KiB NVRAM between runs (written back at restart, shutdown and exit); `BEIGEBOX_DISPLAY=hd|xhd` attaches a wide display; `BEIGEBOX_EDID=PATH|none` and `BEIGEBOX_SENSE=code` choose the monitor; `BEIGEBOX_MAC=xx:xx:xx:xx:xx:xx` sets the Ethernet address; `BEIGEBOX_SERIAL=PATH` saves serial output.

Exit codes: 0 = budget exhausted (not boot success) or guest shut down, 1 = input error, 2 = emulation stopped.

## Rhapsody DR2 quick start (CD installer through `--direct-boot`)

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

## Ethernet

Ethernet is connected by default using shared IPv4 networking (`--ethernet shared`). In the guest's TCP/IP control panel choose **Ethernet → Using DHCP Server**. The shared network supplies an address starting at **10.0.2.15**, subnet mask **255.255.255.0**, router **10.0.2.2** and DNS server **10.0.2.3**. No BPF permissions or host interface selection are needed. Restart BeigeBox itself after updating an older executable; restarting only the guest does not load the new host backend.

`SharedEthernetLink` passes Ethernet frames between BMAC and libslirp, services socket readiness and timers on the emulation thread, and uses the host's network sockets rather than sending the guest's MAC address through a physical adapter (`Sources/BeigeBoxCore/SharedEthernetLink.swift:31–119`). This is shared/NAT networking, not a LAN bridge or AppleTalk transport. `--ethernet off` disconnects the port; `--ethernet en0` retains the explicit BPF bridge, requiring read/write access to `/dev/bpf*` (`Sources/BeigeBox/BeigeBoxCommand.swift:129–142`).

Headless tests complete DHCP Discover/Offer/Request/Ack through BMAC, verify the assigned address/router/DNS, resolve the virtual router by ARP, and exchange UDP data with a real host socket (`Tests/BeigeBoxCoreTests/SharedEthernetTests.swift:61–122`). These tests do not establish Mac OS application-level Internet connectivity; that still needs a guest session check.

## Display and graphics details

### Host Metal diagnostics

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

Registers are reachable three ways, as on the chip: the last 1 KiB of each half of the 16 MiB frame-buffer aperture (BAR0), the 256-byte block I/O range (BAR1), and the 4 KiB auxiliary register aperture (BAR2) that holds block 1 at offset 0 and block 0 at offset `0x400` and maps no frame buffer. The card's FCode publishes BAR2 in its `reg` property; Open Firmware assigned it `0x80800000` in a boot of the `78F57389` ROM, and a boot to the Mac OS 8.5 desktop afterwards still drew 3047 engine rectangles at 1280×1024. BAR2 exists for a driver that maps the register block alone — the way a DriverKit display driver under Rhapsody/Mac OS X Server 1.0 would. The engine and apertures are modelled from the ATI documents and from Mac OS 8.5 traces. Rhapsody DR2 and Mac OS X Server 1.2 now boot, but how their own display drivers use the engine has not been measured.


## ROMs

| Supplied ROM header | Open Firmware | Size | SHA-256 |
| --- | --- | --- | --- |
| `78F57389` | 2.4 | 4,194,304 bytes | `6e389f7f2621d0a8e0302a68946cb49eef4fe17a650a0b5da1c0314e53b5c55c` |
| `79D68D63` | 2.0f1 | 4,194,304 bytes | `024a58cbd78d2f019b36cf7c043e4e0c9a493935fed5b8b835279d8496b4aedb` |

These are observed file hashes, not an authenticity certification. Supply your own legally obtained ROM and OS media; neither is distributed here.


## License

MIT — see [LICENSE](LICENSE). ROMs and operating-system media are not covered by this license and are not included.
