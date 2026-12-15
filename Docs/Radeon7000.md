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

## Next stages

1. Name and model the remaining init registers from primary sources (cache/sync
   controls, MC/AGP locations) until the kext and NDRV finish starting.
2. Command processor: ring buffer fetch from guest RAM (PCI GART), PM4 type-0/2/3
   packets, scratch write-back, RPTR update.
3. 2D engine (shares most of the Rage 128 GUI register set).
4. 3D (SE_/PP_/RB3D_ state, TCL off on RV100) translated to Metal — needed for
   OpenGL and Quartz Extreme.
