# Rage 128 Pro: experimental 2D and 3D device

## Status

`ATIRage128Pro` is an experimental `BeigeBoxCore` device with optional machine
PCI attachment. Call `try machine.attachRage128Pro()` before boot; the card is
then available as `machine.rage128Pro` at PCI device 14, function 0. Slot 14 is
a model assignment, not a verified physical-board slot mapping. The existing
onboard `machine.video` mach64 card remains at device 18 and is not replaced.

Attachment connects configuration, memory and I/O routing, and machine reset.
Duplicate attachment or an occupied configuration slot throws before adding
memory/I/O targets. Reset retains the attached object and VRAM, but clears its
BARs, command decoding, scanout and engine state. No Rage 128 interrupt or DMA
source is fabricated.

Select `--video-card rage128p` or the View menu's video-card option for the next
start. `mach64` remains the default. Core callers can use
`try machine.selectDisplay(.rage128Pro)` to attach and select the card;
attachment alone does not change the display owner. Selection survives reset.
The live Metal renderer and GPU screenshots use the selected card's VRAM and
display state. Processor screenshot fallback remains mach64-only. The mach64
`--graphics direct|standard` options are rejected with `rage128p`.

Host `--direct-boot flat|macho` initializes a 1024x768, 32-bit Rage framebuffer.
The device tree publishes `/pci/pci1002,5046@E`, BARs at 0x90000000 and
0x94000000, and a CPU framebuffer address of 0x92000000 through the second,
byte-swapped aperture. `screen`, `stdout`, Forth framebuffer access and palette
updates target the selected card. It does not publish mach64's NDRV or invent
Rage interrupts. This is the host firmware's bounded loader path, not a card
expansion ROM or proof of Tiger boot/native ATI driver compatibility.

The ten machine tests cover attachment/routing/reset plus display selection,
VRAM ownership, firmware mode validation, byte order and palette bounds. Two
direct-boot tests check the PCI tree, stdout, resources, pixels and palette
routing. A Metal test checks all five firmware depths and captured-frame
immutability independently of onboard VRAM. On December 14, 2026:
`swift test --filter 'Rage128MachineTests|ATIRage128ProTests|ATIEngineTests|ATIDisplayTests|PCIConfigurationTests|MetalScanoutTests|MachineResetTests|DeviceClockTests|QuickDrawAccelerationTests|DirectBootTests'`
executed 186 tests, with 2 skipped and zero failures. CLI smoke checks verified
help, invalid-card rejection, and rejection of direct/standard graphics with
Rage. Window presentation and an intended guest's native driver remain unverified.

The device executes synchronous 2D rectangles and untextured or single-textured
3D triangles into VRAM. This is software emulation of the guest engine, not
host-GPU acceleration, complete OpenGL support, or Quartz Extreme.

## Implemented subset

- PCI identity 1002:5046, configuration byte lanes, command decode gates,
  BAR probing/alignment, and read-only identification fields.
- Fixed 32 MiB VRAM and a 64 MiB framebuffer BAR containing two views of it.
  Each view independently selects no swapping, 16-bit swapping, or 32-bit
  swapping through CONFIG_CNTL. No mach64 register overlay occupies VRAM.
- A 16 KiB register BAR with mirrored 8 KiB register windows; a 256-byte I/O
  BAR; MM_INDEX/MM_DATA indirect register access; PCI configuration readback.
- Linear CRTC display state for indexed 8-bit, RGB555, RGB565, 24-bit, and
  32-bit pixels, including pitch, offset, palette, and display-disable checks.
- Palette word transfers with auto-increment and six/eight-bit components.
  Partial palette-data transfers are explicitly unsupported.
- Reset clears configuration, scanout, engine registers, and partial PM4
  packets while preserving VRAM.

### Indirect framebuffer transfers

MM_INDEX (0x0000) bit 31 selects VRAM through MM_DATA (0x0004).
Bits 26:2 hold the aligned byte address; the MM_DATA lane supplies bits 1:0.
Byte, halfword and word transfers share the index through MMIO, its mirror
and I/O. Transfers must fit within one data word and the allocated 32 MiB.
Out-of-allocation addresses reject rather than wrap. The index does not
advance after a transfer.

The model uses aperture-0 CONFIG_CNTL swapping independently of aperture 1.
CPU byte order matches direct framebuffer transfers. Writes validate every lane
before mutation and increment drawCount once. Reads do not change drawCount.
The framebuffer BAR need not be assigned; MMIO/I/O decoding still applies.
GUI reset permits CPU transfers; full reset clears the index and decoding,
not VRAM. Register access and recursion rejection remain intact.

Reference: ATI's RAGE 128 PRO Register Reference Manual OEM, MM_INDEX/MM_DATA
(page 3-191) and CONFIG_CNTL, inspected as a Manuals.plus text transcription.
These describe the address field, aperture selection, widths and endian controls.
Direct PDF retrieval failed. Earlier chat citation IDs and claims of successful
VGA Museum PDF retrieval in this cycle were unsupported and must be disregarded.
Aperture-0 swapping for indirect accesses, no auto-increment, allocation-bound
rejection and reset interactions remain model policies, not hardware validation.

```text
https://manuals.plus/m/3c905b1ae7b627e49575c36787fa1f9f035cf1fbf24730c62caf8a473ce4eb96
```

Seven Rage128IndirectVRAMTests passed on December 14, 2026 at 19:28:11.
Coverage includes widths/lanes, swapping, routing, index masking, bounds,
recursion, PCI decoding, reset and partial PM4 preservation. The obsolete
rejection test now selects an address beyond 32 MiB instead of VRAM zero.
Graphics regression passed 168 tests, 2 skipped, zero failures at 19:29:46.
Logs: `/tmp/rage128-indirect-tests.log` and
`/tmp/rage128-indirect-graphics-fixed.log`. Implementation build passed with
linked-library deployment-target warnings. The full suite was not rerun;
earlier recorded failures remain unresolved. Tiger compatibility is unverified.

### CRTC framebuffer-offset locking

CRTC_OFFSET (0x0224) and CRTC_OFFSET_CNTL (0x0228) expose a shared
modeled lock at bit 31 and read-only pending status at bit 30. Offset data
is masked to 0x01FFFFF8. Locked offset writes update register readback while
scanout retains its previously published address. Writing either register with
the lock clear publishes the offset synchronously and clears pending status.
A control-only lock does not itself mark an offset pending. Partial writes
preserve untouched lanes; software cannot directly set or clear pending status.

The active address is used for scanout bounds checks. Locking alone no longer
suppresses display-state publication; nonzero lower OFFSET_CNTL controls still
do. MMIO, its mirror and indirect I/O share the latch. GUI reset retains it;
full device reset and firmware mode setup clear it. Offset programming does not
write VRAM or increment drawCount.

Reference check: the retrieved NetBSD xsrc copy of X.Org `r128_reg.h`, lines
343–344 (one-based), confirms the two register addresses. It does not establish
the lock/pending semantics. The ATI register guide was not verified for this
increment. Shared bits, read-only pending behavior, masks, reset retention
and immediate publication are therefore documented as unverified model policies,
not hardware guarantees. There is no horizontal/vertical blank clock, timed
page flip, or Tiger native-driver validation.

Six `Rage128OffsetTests` passed on December 14, 2026 at 19:39:21. They cover
both unlock aliases, read-only status, partial writes, mirrors, indirect I/O,
active bounds, unsupported controls, rejected transactions, PCI decoding,
reset and firmware setup, and VRAM/drawCount preservation. Graphics regression
passed 174 tests, with 2 skipped and zero failures at 19:39:54. Logs:
`/tmp/rage128-offset-tests.log` and `/tmp/rage128-offset-graphics.log`.
The implementation build passed with linked-library deployment-target warnings.
The full suite was not rerun; its earlier recorded failures remain unresolved.

### 2D rectangle engine

Register-driven solid fills, 8x8 monochrome pattern fills and VRAM-to-VRAM
copies support indexed 8-bit, RGB555, RGB565, and 32-bit pixels, ternary raster
operations, write masks, destination scissors, surface offsets/pitches,
coordinate aliases, and directional overlapping copies. Source-dependent
operations require a color VRAM source. Brush-dependent operations accept a
solid brush or the monochrome modes below. Width writes at DST_WIDTH,
DST_HEIGHT_WIDTH, or DST_WIDTH_HEIGHT trigger drawing.

Surface bounds are checked first. Unsupported brush/source modes, tiled
surfaces and auxiliary clipping fail explicitly. Accepted operations finish
synchronously; GUI_STAT reports 64 free FIFO slots.

#### 8x8 monochrome brushes

Brush types 0 and 1 select opaque foreground/background and transparent
background respectively. BRUSH_DATA0/1 (0x1480/0x1484) hold eight pattern rows;
the model maps each word's low-to-high bytes to four successive rows.
DP_BRUSH_FRGD_CLR/BKGD_CLR (0x147C/0x1478) supply packed destination colors.
Master-control bit 14 (DP_DATATYPE bit 30) selects LSB-first when set and
MSB-first when clear within each row byte.

BRUSH_Y_X (0x1474) accepts X phase in bits 2:0 and Y phase in bits 10:8.
The model adds these phases to destination coordinates modulo eight, without
restarting at clipping boundaries or when traversal direction changes.
Other offset bits are retained on write but reject a draw using the pattern.
Transparent zero bits preserve destination pixels even for pattern-independent
ROPs. Nontransparent pixels use the existing source comparison, ternary ROP,
and write-mask path. Opaque patterns are ignored when the ROP does not use them.
All surface validation still happens before writes; these new registers share
word-only writes, mirrors, indirect I/O, PM4 and reset with the rectangle engine.

Reference cross-check: X.Org `r128_reg.h` defines brush selectors and byte
order; `r128_accel.c` functions `R128SetupForMono8x8PatternFill` and
`R128SubsequentMono8x8PatternFillRect` program the two words, colors and
`(patterny << 8) | patternx`. XAA's `XAA.HOWTO` describes byte bit order and
screen-relative offsets; `xaaFillRect.c` negates the requested origin modulo
eight before passing it to the driver. Addition of the phase is inferred from
that caller/driver pairing. These references do not establish hardware-exact
reserved-bit behavior, all transparency/ROP combinations, timing or Tiger
compatibility. Master-control brush-load side effects are not modeled.

```text
https://raw.githubusercontent.com/NetBSD/xsrc/trunk/external/mit/xf86-video-r128/dist/src/r128_reg.h
https://raw.githubusercontent.com/NetBSD/xsrc/netbsd-7/external/mit/xf86-video-r128/dist/src/r128_accel.c
https://raw.githubusercontent.com/NetBSD/xsrc/netbsd-7/external/mit/xorg-server/dist/hw/xfree86/xaa/XAA.HOWTO
https://raw.githubusercontent.com/NetBSD/xsrc/netbsd-7/external/mit/xorg-server/dist/hw/xfree86/xaa/xaaFillRect.c
```

Six tests in `Tests/BeigeBoxCoreTests/Rage128BrushTests.swift` passed on
December 14, 2026. They cover all supported depths, both byte bit orders, all
64 phases, transparency, clipping, four directions, ROP/write masks, comparison,
register routing, reset and atomic rejection/recovery. The older rejection
test now uses unsupported color-brush type 10 instead of newly supported type 0.
The graphics regression command in the verification section passed 147 tests,
2 skipped, zero failures at 18:58:09. Logs: `/tmp/rage128-brush-tests.log` and
`/tmp/rage128-brush-graphics-final.log`. Build passed with linked-library
minimum-deployment warnings. The full suite was not rerun; its earlier failures
remain unresolved. No hardware-oracle or Tiger native-driver test was performed.

#### Source color comparison

The rectangle engine accepts CLR_CMP_CNTL (0x15C0) values zero (disabled),
0x01000004 (draw equal source pixels), and 0x01000005 (draw unequal source
pixels). CLR_CMP_CLR_SRC (0x15C4) supplies the key and CLR_CMP_MASK (0x15CC)
selects compared bits. The model compares `(source & mask) == (key & mask)`
on packed pixels before the raster operation and destination write mask.
A zero comparison mask therefore passes every pixel in equality mode and
none in inequality mode. Indexed 8-bit, RGB555, RGB565 and 32-bit rectangles
use the existing packed source reads; hardware treatment of unused high key
bits at narrow depths has not been validated.

Comparison requires a supported color VRAM source even for source-independent
raster operations. Source bounds are checked before drawing. Clipping retains
the source-to-destination coordinate mapping, and overlapping copies compare
source pixels in the programmed traversal order. Other selectors, destination
comparison, combined comparison and 3D color comparison remain unsupported.
Unsupported control values reject the draw without changing VRAM or its draw
counter; the triggering width/height write is rolled back. Register storage,
word-only writes, mirrors, indirect I/O, PM4 submission, master-control clearing
and reset use the existing engine paths.

Encoding reference: X.Org's `r128_reg.h` defines source equality as 4,
inequality as 5 and source selection as bit 24. The NetBSD `netbsd-7` copy of
`r128_accel.c`, `R128SetupForScreenToScreenCopy`, programs the source key,
comparison mask and source inequality for transparent copies. These driver
references establish encodings and a programming pattern, not hardware-exact
mask behavior, overlap timing or Tiger compatibility.

```text
https://raw.githubusercontent.com/NetBSD/xsrc/trunk/external/mit/xf86-video-r128/dist/src/r128_reg.h
https://raw.githubusercontent.com/NetBSD/xsrc/netbsd-7/external/mit/xf86-video-r128/dist/src/r128_accel.c
```

`Tests/BeigeBoxCoreTests/Rage128ColorKeyTests.swift` adds six model tests for
formats, equality/inequality/disabled modes, full/partial/zero masks, ROP/write
mask ordering, clipping, directional overlap, source-independent ROPs, register
routing, PM4, reset, atomic rejection and recovery. On December 14, 2026, all
six passed; the broader graphics command listed in the cursor verification
section passed 141 tests with 2 skipped and zero failures at 18:44:58.
Logs: `/tmp/rage128-colorkey-tests.log` and `/tmp/rage128-colorkey-graphics.log`.
The build passed with linked-library deployment-target warnings. The full suite
was not rerun for this increment; the earlier failures recorded below remain
unresolved. No guest/native-driver or hardware-oracle validation was performed.

Non-GUI pixel-cache flush

PC_NGUI_CTLSTAT (0x0184) accepts low-byte requests (mask 0xFF), including
zero, and reads as zero immediately. Accepted drawing already writes VRAM
synchronously, so there is no dirty cache to drain. Flushes do not modify
pixels, display state, engine registers, drawCount, or incomplete PM4 packets.
PM4 status continues to report a partial packet until its remaining words arrive.
This register is not added to the accepted PM4 register-packet destinations.

Byte, halfword and word accesses use the existing little-endian register lanes
through MMIO, its mirror and MM_INDEX/MM_DATA (including indirect I/O).
Nonzero bits outside 0xFF, including writes setting busy bit 31, are rejected
without changing state. Immediate zero readback, acceptance of every low-byte
combination and rejection of other bits are bounded model policies, not verified
hardware reserved-bit or timing behavior. PCI decode gates still apply.

Reference checked for this increment: X.Org's NetBSD xsrc `r128_reg.h`,
PC_NGUI_CTLSTAT definitions, gives offset 0x0184, FLUSH_ALL 0x00FF and BUSY
bit 31. The `netbsd-7` `r128_accel.c` function `R128EngineFlush` performs a
masked flush request followed by busy polling. These support the register
encoding and normal driver sequence, not Tiger compatibility.

```text
https://raw.githubusercontent.com/NetBSD/xsrc/trunk/external/mit/xf86-video-r128/dist/src/r128_reg.h
https://raw.githubusercontent.com/NetBSD/xsrc/netbsd-7/external/mit/xf86-video-r128/dist/src/r128_accel.c
```

Six `Rage128CacheTests` passed on December 14, 2026 at 19:08:46. They cover
flush/poll, all low-byte requests, completed pixels and state, partial PM4
preservation/completion, aliases, byte lanes, rejected controls, reset and decode.
The graphics regression command in the verification section passed 153 tests,
with 2 skipped and zero failures at 19:09:14. Logs:
`/tmp/rage128-cache-tests.log` and `/tmp/rage128-cache-graphics.log`.
Build passed with linked-library deployment-target warnings. The full suite
was not rerun; earlier recorded failures remain unresolved. No hardware-oracle
or Tiger native-driver validation was performed for this increment.

### GUI soft reset and clock-force controls

GEN_RESET_CNTL (0x00F0) accepts only SOFT_RESET_GUI, bit 0. Assertion
synchronously discards an incomplete PM4 packet. The reset level reads back
until software clears it. While held, engine/render register writes, both FIFO
ports and PM4 mode writes reject explicitly through direct, mirrored and
indirect access. Reads remain available. Clearing reset permits fresh packets
and drawing with retained state.

This bounded model preserves completed VRAM pixels, drawCount, engine/render
registers, PM4 mode and display state. CPU framebuffer writes remain available.
Unsupported reset bits reject before changing the reset level or pending packet.
Byte, halfword and word lanes share MMIO, mirrored MMIO, direct I/O and
MM_INDEX/MM_DATA routing. Full device reset remains distinct: it disables
PCI decoding and clears the register banks while retaining VRAM.

MCLK_CNTL at indexed clock register 15 accepts FORCE_GCP and FORCE_PIPE3D_CP
(bits 16 and 17, mask 0x00030000). These are retained controls, not simulated
clocks. Existing write-enable and lane rules apply; other bits, including
FORCE_RCP, remain unsupported. GUI reset does not clear this bank.

Reference check: the NetBSD xsrc copies of X.Org r128_reg.h define the reset
register/bit at lines 627–632 and MCLK index/force bits at lines 712–715.
The netbsd-7 r128_accel.c R128EngineReset routine (lines 137–161) flushes,
saves controls, forces clocks, asserts/releases GUI reset with readbacks and
restores controls. The sources were retrieved for this check; earlier chat
citation markers without corresponding retrieval were unsupported. These
references establish encodings and a driver sequence, not hardware-exact
state retention, reset timing or Tiger compatibility.

```text
https://raw.githubusercontent.com/NetBSD/xsrc/trunk/external/mit/xf86-video-r128/dist/src/r128_reg.h
https://raw.githubusercontent.com/NetBSD/xsrc/netbsd-7/external/mit/xf86-video-r128/dist/src/r128_accel.c
```

Eight Rage128ResetTests passed on December 14, 2026 at 19:18:47. Coverage
includes the driver-style sequence, partial-packet cancellation and recovery,
held-reset submission rejection, completed pixels/display preservation,
register lanes/routing, invalid-bit atomicity, MCLK write-enable and masks,
and full reset/PCI decode gates. The graphics regression command below passed
161 tests, with 2 skipped and zero failures at 19:19:13. Logs:
`/tmp/rage128-reset-tests.log` and `/tmp/rage128-reset-graphics.log`.
The implementation build passed with linked-library deployment-target warnings.
The full suite was not rerun; earlier recorded failures remain unresolved.
No hardware-oracle or Tiger native-driver validation was performed. 


### PM4 and triangles

PM4_BUFFER_CNTL accepts disabled mode or 192-word PIO mode (0x10000000).
32-bit FIFO writes feed packet 0 sequential/repeated register writes, packet 1
two-register writes, packet 2 padding, packet 3 NOP, and 3D_RNDR_GEN_PRIM
(0x2500) inline vertices. Formats 8/9 contain float X/Y/Z, optional RHW, and
packed ARGB diffuse color; formats 0x88/0x89 append float S/T.

Triangle lists, fans, and strips support flat/Gouraud shading, face culling,
scissoring, top-left coverage, RGB555/RGB565/32-bit color targets, and plane
masks. Linear 16/24-bit depth supports comparisons and optional writes; the
unused high depth byte is preserved. Alpha testing precedes depth writes.
Clamped additive blending supports factor encodings 0 through 10.

Screen coordinates must be finite within +/-8192; Z is normalized to [0, 1].
RHW must be finite and positive. All vertices and affected surface bounds are
validated before any triangle in a primitive packet changes VRAM. Rejected
complete packets are discarded; reset/mode changes discard partial packets.
Register packets validate destinations first but do not roll back earlier
triggers if a later write fails. Packets are capped at 4096 words. Accepted
commands finish synchronously; status tracks incomplete packets.

Empty PM4 end-of-list requests

PM4_BUFFER_DL_WPTR (0x0714) accepts word writes of zero or DL_DONE
(bit 31) with a zero pointer. DL_DONE rejects while a PIO packet is incomplete;
it never discards that packet or acknowledges unexecuted DMA. Readback retains
the accepted word. Mirrors and indirect accesses share the register; full reset
clears it, and held GUI reset rejects writes. Nonzero pointers, other bits and
partial writes remain unsupported. These are bounded model policies, not a DMA
implementation or hardware-verified flush/readback semantics.

X.Org's r128_reg.h in NetBSD xsrc defines the address and DL_DONE at lines
1005–1006 (one-based). It was retrieved for this increment; earlier chat citation
markers without retrievable results were invalid. The header establishes the
encodings, not the model's retention or rejection policies.

On December 14, 2026, the release build and 18 flush/reset/cache tests passed.
A separate Tiger clone without XPostFacto passed the previous 0x714 stop and
stopped next at unsupported 0x710, PC 0x1FAE36D4. Logs:
`/tmp/tiger-pm4-flush-build.log`, `/tmp/tiger-pm4-flush-tests.log`, and
`/tmp/tiger-pm4-flush.log`; RAM: `/tmp/tiger-pm4-flush.ram`.
No screenshot was produced. GUI, native-driver completion, colors and guest
acceleration remain unverified.

###Bounded PM4 pointer reset

PM4_BUFFER_OFFSET (0x0700) and PM4_BUFFER_DL_RPTR (0x0710) now
read zero and accept only full-word zero writes. Nonzero addresses/pointers
remain rejected; no DMA is executed or acknowledged. PM4_BUFFER_CNTL
(0x0704) accepts NOUPDATE (bit 27) with disabled or PIO mode. Toggling
NOUPDATE alone retains an incomplete PIO packet; changing mode or rewriting
the same control word retains the existing packet-discard policy. Held GUI
reset rejects these writes. These are bounded model policies, not verified
hardware timing or reset semantics.

Encoding reference: Linux v6.1, drivers/gpu/drm/r128/r128_drv.h,
R128_PM4_BUFFER_OFFSET, R128_PM4_BUFFER_DL_RPTR and
R128_PM4_BUFFER_CNTL_NOUPDATE. Earlier chat citation markers were invalid;
this header was subsequently retrieved directly. No ATI manual verification
is claimed here.

Release build passed and 186 DirectBootTests|Rage128 tests passed after
updating the unsupported-register regression to use 0x0708. A disposable
Tiger clone passed the previous pointer/reset sequence and stopped at
unsupported 0x1748, PC 0x1FAE3820, after 5,224,885,115 instructions.
Evidence: /tmp/tiger-pm4-reset.log:1181,1215 and
/tmp/tiger-pm4-reset.ram; test log: /tmp/tiger-pm4-reset-tests-fixed.log.
No screenshot was created; GUI, colors and guest acceleration remain
unverified. Linux's same header names 0x1748 PC_GUI_CTLSTAT; inspect the
guest operation and cache-control semantics before implementing it. 


GUI pixel-cache flush

PC_GUI_CTLSTAT (0x1748) accepts low-byte flush requests and reads zero
because accepted drawing writes VRAM synchronously. It shares the bounded
flush policy of PC_NGUI_CTLSTAT (0x184); it does not complete or discard
partial PM4 packets. Controls outside the low byte remain unsupported.
Register lanes, mirrors and indirect MMIO/I/O use the same behavior.
Implementation: Sources/BeigeBoxCore/ATIRage128Pro.swift:787,928–931.
Regression coverage: Tests/BeigeBoxCoreTests/Rage128CacheTests.swift:32–112.

Encoding reference: Linux v6.1 drivers/gpu/drm/r128/r128_drv.h,
lines 251–256 (one-based): PC_GUI_CTLSTAT, PC_NGUI_CTLSTAT,
PC_FLUSH_ALL and PC_BUSY. This establishes encodings, not hardware timing.

Release build passed; 190 DirectBootTests|Rage128 tests passed.
A disposable Tiger clone passed the 0x1748 flush and stopped at unsupported
0x30, PC 0x1FAE389C, after 4,885,826,018 retired instructions.
Evidence: /tmp/tiger-gui-cache.log:1181,1215,1264 (zero unmapped accesses),
/tmp/tiger-gui-cache.ram, /tmp/tiger-gui-cache-build.log and
/tmp/tiger-gui-cache-tests.log. No screenshot was created; GUI, colors and
guest acceleration remain unverified. Next inspect the guest access to 0x30
(BUS_CNTL in the same Linux header) before extending the register model.

### Bounded bus-master disable control

BUS_CNTL (0x30) now retains BUS_MASTER_DIS (bit 6). Other bits remain
unsupported. Both accepted values leave DMA modes and nonzero display-list
pointers rejected; this is control readback, not bus-master execution.
Implementation: Sources/BeigeBoxCore/ATIRage128Pro.swift:794,920–924.
Tests: Tests/BeigeBoxCoreTests/Rage128BusControlTests.swift:1–93.
Encoding reference: Linux v6.1 drivers/gpu/drm/r128/r128_drv.h,
one-based lines 198–199, retrieved directly during final cycle verification.
Zero reset state and retention are bounded model policy, not hardware-verified
reset defaults.

Release build passed and 194 DirectBootTests|Rage128 tests passed.
The disposable Tiger boot stopped again at 0x30, but at PC 0x092ED08C
rather than 0x1FAE389C. It retired 5,145,535,565 instructions; zero unmapped
accesses were tolerated. Evidence: /tmp/tiger-bus-control.log:1181,1215,1264;
RAM: /tmp/tiger-bus-control.ram. No screenshot was produced. GUI, colors
and guest acceleration remain unverified.

Cycle 6 adds rejection diagnostics without widening the accepted control mask
(Sources/BeigeBoxCore/ATIRage128Pro.swift:923–928). Two regression tests
check full-word and indirect byte-lane diagnostics and preserved state
(Tests/BeigeBoxCoreTests/Rage128BusControlTests.swift:76–106).

Release build passed; 196 DirectBootTests|Rage128 tests passed. A fresh
disposable Tiger boot captured a direct four-byte write at offset 0x0030:
busValue=0x40A3B371, mergedWord=0x71B3A340, previousWord=0x00000000,
indirect=0. This is device-dispatch evidence, not an inferred register value.
Evidence: /tmp/tiger-bus-access.log:1181. The boot stopped at PC 0x092ED08C
after 5,079,162,006 retired instructions (line 1215), with zero survey
unmapped accesses (line 1264). RAM: /tmp/tiger-bus-access.ram.
Build/test logs: /tmp/tiger-bus-access-build.log and
/tmp/tiger-bus-access-tests-fixed.log. No screenshot was produced;
responsive GUI, colors and guest acceleration remain unverified.

Cycle 7 retains BUS_CNTL transaction policy bits 0, 6, 8–11, 13–21 and
23–31 (mask 0xFFBFEF41), including the captured word 0x71B3A340.
Reference: ATI RAGE 128 PRO Register Reference Guide, RRG-G04500-C,
Rev 1.01, January 2000, section 3.18, pages 3-106–3-108. Field tables
verified from web-search excerpts of the Bitsavers and VGA Museum copies.
Direct PDF open failed; curl downloads failed with HTTP 401/403.
Reset/flush, queue controls, ROM controls and suspend remain rejected.
Retention is bounded model policy: bus timing and DMA are not implemented,
and the zero reset value is not a hardware reset-default claim.
Implementation: Sources/BeigeBoxCore/ATIRage128Pro.swift:920–930.
Coverage: Tests/BeigeBoxCoreTests/Rage128BusControlTests.swift:61–173.

Commits decb85f and 836f588 add the policy and four new regression tests,
including the exact captured bus-endian write, independent policy bits,
indirect byte/halfword lanes, and reset retention. Release build passed;
200 focused DirectBootTests|Rage128 tests passed. Logs:
/tmp/tiger-bus-policy-build.log and /tmp/tiger-bus-policy-tests.log.
The disposable boot advanced beyond 0x30 and stopped at unsupported 0x34
(/tmp/tiger-bus-policy.log:1181), PC 0x092ED08C, after 5,208,232,857
instructions (line 1215). Zero unmapped accesses were tolerated (line 1264).
RAM: /tmp/tiger-bus-policy.ram. No screenshot was produced; responsive GUI,
correct colors and guest acceleration remain unverified. Boot exited.
Cycle 8 captured a direct four-byte BUS_CNTL1 write at 0x34, bus value
0x1F000000 (/tmp/tiger-bus-cntl1-diag.log:1181). Commit 9c2b14e adds
bounded readback of decoded bits 0–4; other bits remain rejected.
ATI RRG-G04500-C pages 3-191–3-192 identify PMI disable fields at bits
0–3 and BUS_EN_WAIT_ON_LOCK at bit 4. These tables were retrieved during
cycle 8 with web search from the ATI manual transcription hosted at
manuals.plus (document 3c905b1ae7b627e49575c36787fa1f9f035cf1fbf24730c62caf8a473ce4eb96).
This models retention only, not PMI transitions or Triton bus timing.
Earlier chat citation markers without matching tool results are not evidence.

Commit e3b3f71 adds four regressions for captured writes, independent bits,
access lanes, mirrors, indirect I/O, rejection diagnostics and reset/PIO
isolation, and removes the obsolete unsupported-0x34 expectation.
Release build passed; all 204 focused tests passed:
/tmp/tiger-bus-cntl1-build.log and /tmp/tiger-bus-cntl1-tests-fixed.log.
Fresh disposable boot passed 0x34, then stopped at unsupported 0x130
(/tmp/tiger-bus-cntl1.log:1181), PC 0x092ED08C after 5,160,722,520
instructions (line 1215), with zero unmapped accesses (line 1264).
RAM: /tmp/tiger-bus-cntl1.ram. No screenshot was produced. Boot exited;
responsive GUI, correct colors and guest acceleration remain unverified.
Cycle 9 captured a direct width-4 write at 0x130, bus value 0x54200000
(/tmp/tiger-host-path-diag.log:1181). Commit 4359ce9 retains HOST_PATH_CNTL
timing/arbitration fields (mask 0x737F, excluding arbitration encoding 3).
This is configuration readback, not bus timing or cache implementation;
the zero reset value remains model policy, not the documented hardware default.
ATI RRG-G04500-C pp. 3-149–3-151 was actually opened and searched in cycle 9:
the manuals.plus transcription identified above, lines 8424–8531, gives
timing fields 1:0, 3:2, 6:4, 14:12 and arbitration values 0–2 at 9:8.
Cache controls and test reset remain rejected. Earlier unmatched chat
citation identifiers must not be reused as evidence.

Commit d6ad83e adds four regression tests for the captured write, policy
fields, access lanes/mirrors/indirect I/O, atomic rejection and reset/PIO
isolation (Tests/BeigeBoxCoreTests/Rage128HostPathTests.swift:1–111).
Release build passed; 208 focused tests passed:
/tmp/tiger-host-path-build.log and /tmp/tiger-host-path-tests.log.
Fresh disposable boot passed 0x130, then stopped at unsupported 0x128
(/tmp/tiger-host-path.log:1181), PC 0x0929D08C after 4,898,562,177
instructions (line 1215), zero unmapped accesses (line 1264).
RAM: /tmp/tiger-host-path.ram. No screenshot was produced; boot exited.
Responsive GUI, correct colors and guest acceleration remain unverified.
Cycle 10 captured a direct four-byte HW_DEBUG write at 0x128, bus value
0x08006900 (/tmp/tiger-hw-debug-diag.log:1181). Commit c25bba7 adds
bit-3 readback and diagnostics for rejected controls; commit 770f0fe adds
four regressions covering lanes, indirect I/O, captured-write rejection,
pending PIO preservation and reset behavior.

The ATI RRG-G04500-C transcription identified above was retrieved with
web.run open/find in this cycle. Pages 3-134–3-136 (transcription lines
7684–7688, 7764–7788, 7792–7796) describe bit 3 as a pixel-cache fix,
but provide no behavior descriptions for bits 16, 19, 21 and 22.
Only bit 3 is retained in this synchronous model; unknown controls remain
rejected. This does not implement a hardware cache or its stalls.

Release build passed; all 212 focused tests passed:
/tmp/tiger-hw-debug-build.log and /tmp/tiger-hw-debug-tests.log.
Fresh disposable boot still stops at 0x128: decoded word 0x00690008,
unsupported bits 0x00690000, previous value zero, direct width-4 write
(/tmp/tiger-hw-debug.log:1181). PC 0x092ED08C after 5,119,866,649
instructions (line 1215); zero unmapped accesses (line 1264).
RAM: /tmp/tiger-hw-debug.ram. No screenshot was produced; boot exited.
GUI, colors and guest acceleration remain unverified. This cycle improves
diagnostics and bounded coverage but does not advance the boot boundary.
Cycle 11 adds an explicitly approximate compatibility latch for observed
HW_DEBUG bits 16, 19, 21 and 22, alongside bit 3 (mask 0x00690008).
Commit 3f44627 changes readback only; the four bits' hardware effects remain
unknown and unimplemented. This is not hardware-accurate debug emulation.
Implementation: Sources/BeigeBoxCore/ATIRage128Pro.swift:949–961.
Commit 7df79be updates rejection/retention tests and adds independent-bit
and halfword-lane coverage. Release build passed; 213 focused tests passed
(/tmp/tiger-debug-latch-build.log, /tmp/tiger-debug-latch-tests.log).

Source checked during cycle 11: ATI RRG-G04500-C Rev 1.01 transcription
at manuals.plus/m/3c905b1ae7b627e49575c36787fa1f9f035cf1fbf24730c62caf8a473ce4eb96.
The returned web.open text at line 7658 marks HW_DEBUG RW; lines 7764–7796
leave those four bits undescribed. This supports register accessibility,
not the assumption that the bits have no effects. Earlier unmatched chat
citations are not evidence; this check does not retroactively verify them.

The disposable boot passed 0x128 and stopped at unsupported 0x16A0
(/tmp/tiger-debug-latch.log:1181), PC 0x0929D08C after 4,921,867,928
instructions (1215), zero unmapped accesses (1264).
RAM: /tmp/tiger-debug-latch.ram. No screenshot was produced; boot exited.
GUI, correct colors and guest acceleration remain unverified.
Next inspect the exact 0x16A0 access and its register behavior. The opaque
HW_DEBUG latch remains a hardware-fidelity limitation requiring research.
The guest instruction's physical mapping remains unresolved; candidate-page
disassembly from cycle 5 must not be treated as a verified mapping.

### 


### Single-texture subset

- One linear, tightly packed, power-of-two image, up to 1024 by 1024 pixels.
  Formats: ARGB1555, RGB565, ARGB8888, ARGB4444; 32-byte-aligned VRAM base.
- Mipmapping must be disabled and all eleven level offsets must name the same
  image. Pitch/height exponents specify width/height; size is their maximum.
- Equal nearest or bilinear minification/magnification filters. Normalized S/T
  coordinates support repeat, mirror, and clamp-to-edge on each axis.
- Affine interpolation with perspective disabled, otherwise RHW-weighted
  perspective interpolation. Perspective mode requires RHW in the vertex.
- Restricted combiners: texture/input copy, 1x/2x/4x modulation, saturated
  addition, and texture-alpha RGB decal. Color inputs are texture and diffuse
  color; alpha inputs are texture alpha and diffuse or constant alpha.
  Disabled RGB and alpha combination pass the respective texture channels
  through. Modulation accepts complemented texture RGB and/or alpha, computing
  scale * input * (1 - texture). RGB and alpha scales are independent.
  Complement selectors with other operations remain rejected. The model scales
  the channel product before nearest rounding and clamps the result to 255.
- Texture combination happens before alpha testing, depth, and blending.
- Finite S/T within +/-8192, image bounds, and overlap with color or writable
  depth targets are checked before drawing. Overlap checks conservatively
  include the triangles' bounding address ranges.

These are model semantics, not hardware-oracle results. Exact filtering,
rounding, subtexel placement, and native-driver compatibility remain unverified.
Implementation: `Sources/BeigeBoxCore/ATIRage128Pro.swift`, particularly
`textureState`, `textureColor`, and `drawPrimitive`.
It produces VRAM pixels and `DisplayState`, not a timed display.

### Indexed pixel-clock registers

`CLOCK_CNTL_INDEX` (0x08) and `CLOCK_CNTL_DATA` (0x0C) expose a bounded
primary pixel-PLL register bank. MMIO, its mirror, I/O and MM_INDEX/MM_DATA
share this state. Byte, halfword and word transfers preserve little-endian
register lanes on the big-endian CPU bus. Index bits 0–5 select the register;
bit 7 enables data writes; bits 8–9 retain the divider selection independently.
Writes to supported data registers are ignored when write-enable is clear.

Supported indices and accepted masks:

| Index | Register | Accepted bits |
| --- | --- | --- |
| 2 | PPLL_CNTL | 0x00030003: reset, sleep, atomic/VGA atomic enable |
| 3 | PPLL_REF_DIV | 0x000083FF: reference divider and update request |
| 4–7 | PPLL_DIV_0 through PPLL_DIV_3 | 0x000707FF: feedback/post divider |
| 8 | VCLK_ECP_CNTL | 0x00000303: source and ECP divider |
| 9 | HTOTAL_CNTL | Zero only |
| 15 | MCLK_CNTL | 0x00030000: FORCE_GCP and FORCE_PIPE3D_CP; no clock timing |

Post-divider encoding 5 and VCLK source selections other than 0/3 are rejected.
Unsupported indices and enabled writes with unsupported bits throw without
changing the bank. Reset clears the index and bank while preserving VRAM.

This is register programming, not a clock simulation. Writes take effect
immediately; reference-divider update bit 15 clears synchronously. There is no
pending/active latch, oscillator frequency, lock delay, raster synchronization,
or clock-based scanout gating. Reset/sleep/source controls are retained but do
not change DisplayState. Zero bank reset values are model defaults, not verified
board power-on values. These policies do not establish native-driver compatibility.

### Monochrome hardware cursor

CRTC_GEN_CNTL bit 16 enables the modeled 64x64 two-color cursor; mode bits
19:17 must remain zero. MMIO, its mirror and indirect MM_INDEX/MM_DATA access
(including I/O) share byte, halfword and word transfers for:

| Register | Offset | Retained data bits |
| --- | --- | --- |
| CUR_OFFSET | 0x260 | 0x01FFFFF0: 16-byte-aligned VRAM byte address |
| CUR_HORZ_VERT_POSN | 0x264 | 0x07FF07FF: X high, Y low |
| CUR_HORZ_VERT_OFF | 0x268 | 0x003F003F: horizontal/vertical clipping offsets |
| CUR_CLR0 / CUR_CLR1 | 0x26C / 0x270 | 0x00FFFFFF: RGB colors independent of framebuffer depth |

Bit 31 in the three geometry registers is modeled as one shared CUR_LOCK.
Readback exposes pending geometry; scanout keeps the last unlocked group.
Writing any geometry register with the lock clear publishes all three values
synchronously. Partial writes preserve the other lanes, including the lock.
Colors and cursor enable are independent of that geometry latch. Reset clears
both pending and active geometry, colors and lock while retaining VRAM.

Each image row contains eight MSB-first AND-mask bytes followed by eight
MSB-first source/XOR bytes. The four mask/source pairs select color 0,
color 1, transparency or inverted framebuffer RGB. The Metal renderer retains
the existing packed mach64 cursor path separately. Cursor data and state are
included in immutable window captures, including images above the first 8 MiB.

CUR_OFFSET already includes the guest's adjustment for clipped top rows;
CUR_VERT_OFF reduces the visible height rather than advancing that address
again. Horizontal clipping skips source columns. An enabled cursor whose
remaining rows exceed VRAM prevents display-state publication; a disabled
cursor does not. Reserved bits are masked, not interpreted as extra features.

This is a synchronous model, not raster-timed cursor hardware. Shared-lock
readback, unlocking through any geometry register, retained masks, reset values
and immediate publication remain model policies rather than hardware-oracle
results. The driver references below support the normal programming sequence,
not every register behavior or the inverted-pixel case. Hardware traces and
Tiger native-driver cursor operation remain unverified. Other cursor modes,
interlace and double-scan are unsupported.

## Deliberate limitations

This is a PCI-only, non-legacy-VGA model (display class 0380), not a complete
physical board replica. MEMSIZE starts at the model's fixed allocation; most
unimplemented register reset values and hardware strap behavior are absent.
Supported scratch/control registers do not enforce every reserved-bit mask.
The PCI command bus-master bit can be retained, but no DMA engine executes.
There are no AGP/PM capabilities, interrupt source, expansion ROM, NDRV, timed PLL,
DDC/EDID transport, VGA ports, overlay, gamma correction,
interlace, tiled scanout, or raster timing. Memory/system and secondary pixel
PLLs remain unsupported.

Drawing does not support mipmaps, multitexturing, border colors, paletted or
compressed textures, stencil, fog, dithering, antialiasing, points/lines,
indexed vertices, DMA/ring fetching, PM4 microcode, context save/restore,
host-data blits, color patterns, or monochrome brushes other than 8x8.
Nonzero 3D window offsets are rejected.
Context aliases and hardware rounding/coverage remain unverified; linear depth
is not a substitute for native-driver tiled depth.

Nonzero lower OFFSET_CNTL controls prevent display-state publication; offset locking alone does not.
Register-aperture endian switching remains unsupported.
Unsupported accesses must not become fake command completion merely to let a
driver run.

Remaining hardware and guest-validation work:

1. Implement and validate native-driver setup and a Mac expansion-ROM display
   path. The host direct-boot framebuffer does not provide timed PLL behavior,
   monitor discovery, interrupts, or a card NDRV. Validate the cursor with the
   intended guest driver.
2. Extend submission/rendering against traces and references, including tiled
   depth, DMA, mipmaps, and additional texture stages.
3. Boot and exercise the intended guest before claiming compatibility.
   Model-level pixel tests do not establish guest OpenGL or Quartz Extreme.

## Register and command references

ATI Technologies, *RAGE 128 PRO Register Reference Guide*, RRG-G04500-C,
revision 1.01, January 2000, is an archival reference; PDF retrieval during
this work was unsuccessful.

Earlier acceleration work used the ATI/Precision Insight Mesa 7.11 register
header and X.Org's Rage 128 driver packet emission as primary references.
For the texture increment, the downloaded NetBSD xsrc copies were inspected:
`r128_reg.h` lines 1279–1408 define texture controls, combiner selectors, and
size/offset fields. `r128_exa_render.c` lines 557–594 select disabled alpha
combination for a source with alpha and write identical primary level offsets;
lines 641–661 emit source coordinates normalized by image dimensions.
These line ranges describe the inspected local copies, not every revision.
Look for `R128_PRIM_TEX_CNTL_C`, `R128_TEX_SIZE_PITCH_C`, the primary texture
packet in `R128CCEPrepareComposite`, and `VTX_OUT` in other revisions.

The combiner increment additionally uses Mesa 7.11 `r128_texstate.c`:
`r128UpdateTextureEnv` maps GL_REPLACE to RGB bypass, and the
`COLOR_COMB_MODULATE_NTEX` / `ALPHA_COMB_MODULATE_NTEX` definitions select
complemented texture factors. These support the accepted encodings, not
hardware-exact rounding. Extended Pro blend operations remain unsupported.

The scaled-modulation increment uses `R128_COMB_MODULATE2X`,
`R128_COMB_MODULATE4X`, and their `R128_COMB_ALPHA_` counterparts in the
NetBSD xsrc `r128_reg.h`: operation values 4 and 5 in independent RGB/alpha
fields. Scaling before nearest rounding and saturation is a model policy;
hardware-exact arithmetic remains unverified.

The indexed PLL increment uses the NetBSD xsrc copy of X.Org `r128_reg.h`
(`OUTPLL`, `CLOCK_CNTL_INDEX`, `PPLL_*`, and `VCLK_ECP_CNTL`) and
`r128_crtc.c` (`R128InitPLLRegisters`, `R128RestorePLLRegisters`, and the
update polling helpers). These define the accepted fields, reserved post-divider
selector 5, and the reset/program/update/source-switch sequence. Synchronous
completion and zero reset defaults are emulator policies, not hardware timing.

The cursor increment was cross-checked against the NetBSD xsrc copy of X.Org
`r128_cursor.c`: `r128_crtc_set_cursor_position` writes locked clipping and
position followed by an unlocked image address advanced by `yorigin * 16`.
`R128CursorInit` requests 64x64 cursors, 64-bit source/mask interleaving, swapped
source/mask order, an inverted mask and MSB-first bits on little-endian hosts.
`r128_crtc_set_cursor_colors` writes background and foreground separately.
`r128_reg.h` defines enable bit 16 and lock bit 31. These driver patterns support
the ordinary cursor path; they do not verify shared-lock readback, all masks,
all four pixel combinations, timing, or Tiger compatibility.

These references support register encodings and selected driver patterns, not
exact sampling precision, hardware rasterization, or Mac-driver compatibility.

```text
https://bitsavers.computerhistory.org/components/ati/Rage_128/RRG-G04500-C_RAGE_128_PRO_Register_Reference_Guide_Rev_1.01_200001.pdf
https://raw.githubusercontent.com/notaz/mesa/mesa-7.11/src/mesa/drivers/dri/r128/server/r128_reg.h
https://raw.githubusercontent.com/NetBSD/xsrc/trunk/external/mit/xf86-video-r128/dist/src/r128_reg.h
https://raw.githubusercontent.com/NetBSD/xsrc/trunk/external/mit/xf86-video-r128/dist/src/r128_exa_render.c
https://raw.githubusercontent.com/notaz/mesa/mesa-7.11/src/mesa/drivers/dri/r128/r128_texstate.c
https://raw.githubusercontent.com/NetBSD/xsrc/trunk/external/mit/xf86-video-r128/dist/src/r128_crtc.c
https://raw.githubusercontent.com/NetBSD/xsrc/trunk/external/mit/xf86-video-r128/dist/src/r128_cursor.c
```

This is an original Swift implementation, not an imported emulator backend.

## Verification

`Tests/BeigeBoxCoreTests/Rage128CursorTests.swift` adds eight tests covering
geometry/enable/colors, shared locking, byte/halfword/mirror/indirect I/O lanes,
VRAM limits, reset and captured-frame immutability. Two Metal tests check planar
pixels and clipping at all five framebuffer depths and a captured cursor at the
VRAM boundary. On December 14, 2026, all eight passed without skips.

The cursor graphics regression command
`swift test --filter 'Rage128|ATIEngineTests|ATIDisplayTests|PCIConfigurationTests|MetalScanoutTests|MachineResetTests|DeviceClockTests|QuickDrawAccelerationTests'`
executed 135 tests, with 2 skipped and zero failures at 18:34:30;
log: `/tmp/rage128-cursor-graphics.log`.
The full suite at 18:33:43 executed 653 tests, with 38 skipped and 12 assertion
failures: two in `CoreTests.testReservationsSucceedAndInterveningWriteInvalidates`
(lines 175–176) and ten in
`DirectBootTests.testNextpropEnumeratesEveryPackageAndSupportsAliasedBuffers`
(lines 295, 299, 301). Log: `/tmp/rage128-cursor-full-suite.log`.
No baseline comparison was performed, so these are not classified as preexisting.
The full suite is not green; CPU/firmware fixes are outside this cursor increment.

Earlier PLL milestone: `Tests/BeigeBoxCoreTests/Rage128PLLTests.swift` adds six
tests for independent dividers, write-enable gating, byte/halfword lanes,
mirrored MMIO/I/O/indirect routing, synchronous update policy,
unsupported-state rejection, and reset. On December 14, 2026, the focused Rage
suites executed 55 tests with zero failures. That milestone's full `swift test`
run executed 640 tests, with 37 skipped and zero failures;
log: `/tmp/rage128-pll-full-suite.log`.

`Tests/BeigeBoxCoreTests/ATIRage128ProTests.swift` has 39 tests: PCI/aperture/
scanout, rectangles, untextured triangles, and fifteen texture tests covering
pixel colors, addressing, bilinear filtering, rectangular images, formats,
VRAM boundaries, affine/perspective differences, extreme RHW, combiners,
alpha/depth/blending order, rejection atomicity, aliases, and parser recovery.
Combiner tests cover RGB bypass with independent alpha selection,
complemented RGB/alpha modulation, constant alpha, zero/full-scale endpoints,
and unsupported selectors/operations with recovery. Three scaled-modulation
tests additionally cover independent 2x/4x scales, complements, constant alpha,
scaling before rounding, saturation, and unsupported-state rejection/recovery.

On December 14, 2026, the graphics regression command
`swift test --filter 'ATIRage128ProTests|ATIEngineTests|ATIDisplayTests|PCIConfigurationTests|MetalScanoutTests'`
executed 90 tests with 2 skipped and zero failures after the scaled-modulation additions.

These are model regressions, not hardware-oracle, guest-boot, native-driver,
or performance tests. Earlier builds reported Sendable-capture and linked-library
deployment-target warnings outside the changed files.
