# Radeon 7000 Mac Edition (RV100, PCI) — emulation status

Goal: an RV100 that Tiger's own Radeon drivers can use for 2D, OpenGL and Quartz
Extreme. Select with `--video-card radeon7000` or View ▸ Video Card.

## Identity (evidence)

- A real card's System Profiler report (Apple Community thread 1263298): Chipset
  Model ATY,RV100, PCI, VRAM 32 MB, vendor 0x1002, device 0x5159, revision 0x0000,
  ROM 113-85501-119.
- Real Open Firmware tree (OWC XPostFacto forum, 2003): `/ATY,RV100Parent@D` with
  display child `/ATY,RV100ad_A@0,0`.
- Tiger 10.4.11 drivers on the installed disk:
  - ATIRadeon.kext (IOAccelerator) IOPCIMatch includes `0x51591002`. No AGP
    requirement in the personality; `ATIRadeon::configureAGP` and friends are 16-byte
    overrides of the IOATIR6Accelerator AGP methods.
  - ATIRuntimeDriver (AppleNDRV) carries an NDRV container whose DriverDescription
    names `ATY,RV100ad` (`.Display_DualHead`).
  - IONDRVFramebuffer matches device_type/name `display` on IOPCIDevice or
    IOPlatformDevice.

## Stage 1 (commits 2fffca0, ffc4ebf)

`Sources/BeigeBoxCore/ATIRadeon7000.swift`, slot 15 (@F, slot name C1):
PCI config, 128 MiB prefetchable BAR0 as two 64 MiB views over 32 MiB VRAM with
SURFACE_CNTL non-surface byte swaps, 64 KiB register BAR2, I/O BAR1, CRTC scanout
(CRTC_GEN_CNTL/EXT_CNTL, H/V_TOTAL_DISP, OFFSET, PITCH), palette, PLL index/data,
2-bpp cursor, MM_INDEX/DATA, CONFIG_* registers, RBBM_STATUS idle, CP ring/CSQ
registers latched, ME RAM storage. A CP submission (WPTR ahead of RPTR with a queue
enabled) stops. Engine set-up registers accept only zero. Anything else stops with
offset, width and value.

Direct boot publishes one node, `/pci/ATY,RV100ad@F` (name/compatible ATY,RV100ad,
model ATY,RV100, PCI identity, assigned-addresses, AAPL,slot-name C1, AAPL,interrupts
0x19 — inferred from @D 0x17 / @E 0x18 on a real Beige G3, not observed — and EDID).
The real two-level RV100Parent/RV100ad_A tree is not reproduced yet.

## Tiger boot result

Disposable clone of the patched Tiger disk, `--video-card radeon7000`, direct boot
flat, 512 MiB, 4.5x, JIT (/tmp/tiger-radeon.log):

- ATIRadeon.kext matched and started; the first Radeon access came from
  `ATIRadeon::stop_promo4_engine` (kext text 0x18A24): RBBM_STATUS/WAIT_UNTIL idle
  poll, CP stop (SCRATCH_UMSK, CP_RB_CNTL, CP_CSQ_CNTL, CP_RB_RPTR/WPTR), then
  256-entry CP microcode load through CP_ME_RAM_ADDR/DATAH/DATAL.
- Next it clears 3D/2D engine set-up registers (accepted as zero), polls idle, and
  stops at the first configured value: 0x2140 ← 0x100 (kext text ~0x18C30).
- Remaining init sequence seen in the disassembly before the boot can continue:
  0x2084 ← 0x180, 0x3268 |= 0x10, 0x1724 |= 3, 0x3258 = (x & ~0xF) | 0x300, 0x1710,
  CP_CSQ_CNTL 0x740 ← 0, 0x170, MC_FB_LOCATION 0x148 ← 0xFFFF0000-based value,
  CONFIG_APER_SIZE read, DISPLAY_BASE_ADDR 0x23C ← 0, 0x33C …

No GUI on this card yet; Quartz Extreme not yet testable.

## Stages 1–3 reached: Finder on the Radeon (December 15, 2026)

Commits 801a78c, 8b60d35, 89a5a26 and the diagnostics commit after them. Strict mode
(no survey) on a disposable clone of the patched Tiger disk, `--video-card radeon7000`,
direct boot flat, 512 MiB, 4.5x, JIT, 40 billion attempted steps:

- No emulation stop. Kernel log: `ATY,RV100ad: vram [94000000:02000000]`.
- The NDRV read the EDID over DDC (`DDC VGA starts 2 acks 2 bytes 128`) and programmed
  1600x900, 32 bpp. Screenshot /tmp/tiger-radeon-finder.png (1600x900): OCR reads the
  Finder menu bar, sidebar (Untitled 1/2, Documents, Pictures) and Send Registration.
- `DIAG Radeon 7000: 113 2D rectangles, 286 indirect buffers`.

What made it work, in order of discovery:
1. CP_CSQ_CNTL & 0xFF is the free PIO count submit_buffer polls (it logged
   "Overflowed block waiting for FIFO space. Have 0, need 6" and an ASIC hang log).
   Submissions are PIO packets that start indirect buffers in PCI GART memory (AIC page
   table at AIC_PT_BASE, little-endian physical page entries, verified in guest RAM).
2. The NDRV powers the DAC down and leaves CRTC_EN clear unless it finds a monitor:
   DDC on GPIO_VGA_DDC with clock on pin 1 and data on pin 0 (Linux radeon_combios.c),
   answered by an E-DDC EEPROM model holding the display EDID; DAC_CMP_OUTPUT reports
   a load while DAC_CMP_EN is set.
3. WindowServer draws through a SURFACE0 macro-tiled back buffer and blits it to the
   screen with a macro-tiled source pitch/offset. The CPU surface path and the blitter
   share one modelled tiling function, so they agree; the real tile geometry is not
   established (matters only for tiled scanout and 3D).

## Quartz Extreme on this machine: blocked by the missing AGP bus

ATIRadeon::getAccelCapsBits (kext text 0x1A610) returns bit 1 of the accelerator's
flags word (+0x98). That bit is set only in IOATIR6Accelerator::configureAGP
(0x4530–0x473C), after `OSDynamicCast(IOAGPDevice, provider)` succeeds and an AGP
space is created (vtable 0x5DC). ATIRadeon::configureAGP (0x168A8) just jumps to that
base method. On the Beige G3 the card is an IOPCIDevice under AppleGracklePCI, so the
cast fails, AccelCaps stays 0 and WindowServer never enables Quartz Extreme. The boot
confirms it: no 3D register write or PACKET3 3D packet reached the card.

Options (none done): emulate an AGP host bridge and IOAGPDevice nub (a Beige G3 never
had one; Tiger's AGP support is AppleMacRiscAGP on UniNorth), or a guest patch of the
kext's capability check, which would then need AGP texture memory that does not exist.

## Next stages

1. Done (strict boot to Finder). Remaining: interrupts (GEN_INT_CNTL enables vblank,
   bits 0x02000011; no interrupt is raised yet), real raster timing for CRTC_STATUS.
2. Done for PIO + indirect buffers. Ring-buffer (bus-master primary) mode and
   PACKET3 opcodes are still unimplemented and stop by number.
3. Done for the subset Tiger used to reach the Finder; other brushes, colour compare,
   micro tiling stop explicitly.
4. 3D (SE_/PP_/RB3D_ state, RV100 has no TCL) to Metal — not started. Useful for
   OpenGL applications; Quartz Extreme additionally needs AGP (above).
