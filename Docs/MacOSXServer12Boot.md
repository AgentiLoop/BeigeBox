# Mac OS X Server 1.2 install CD: what boots and what does not (2026-12-09)

Measured on commit ea9e56a with `roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM`
(SHA-256 6e389f7f2621d0a8e0302a68946cb49eef4fe17a650a0b5da1c0314e53b5c55c),
256 MiB RAM, `--jit on`, `BEIGEBOX_FAST=1`, CD on the MESH bus at SCSI ID 3.

## The CD

`cds/MacOSXServer12.iso` is an Apple-partitioned CD (block0 `ER` 512-byte blocks,
11 partitions):

| # | Name | Type | Start | Blocks | Status |
|---|------|------|-------|--------|--------|
| 1 | Apple | Apple_partition_map | 1 | 63 | 0x0 |
| 2,3 | Macintosh | Apple_Driver43 | 64,120 | 56,76 | 0x77F,0x37F |
| 4 | Macintosh | Apple_Driver43_CD | 49 | 30 | 0x37F |
| 5,6 | Macintosh | Apple_Driver_ATAPI | 316,372 | 56,120 | 0x77F,0x37F |
| 7 | Patch Partition | Apple_Patches | 492 | 512 | 0x0 |
| 8 | Mac OS X Server 1.2 | Apple_HFS | 1004 | 180224 | 0x4000035F |
| 9 | MOSX_OF3_Booter | Apple_HFS | 181228 | 16384 | 0x8000035F |
| 10 | SecondaryLoader | Apple_Rhapsody_Loader | 197612 | 512 | 0x7F, boot code 524288 bytes at 0x1C00000 |
| 11 | Mac_OS_X_Server_1.2 | Apple_Rhapsody_UFS | 198124 | 1132544 | 0x0 |

Partition 9 is named for Open Firmware **3** — the New World booter. The beige G3
ROM is Open Firmware 2.0f1.

## Route 1: the CD's Mac OS side — works

```
BEIGEBOX_FAST=1 ./.build/release/BeigeBox --rom "roms/…G3 (v3).ROM" --ram-mib 256 \
  --jit on --scsi-cdrom cds/MacOSXServer12.iso --steps 5000000000 --ethernet off \
  --screenshot /tmp/ctl.png
```

Result: `Video: enabled true 1280x1024 8 bpp`, 1488 SCSI CDBs, and the screenshot
OCRs to a Finder desktop (`File Edit View Special Help`, `Trash`, clock). The
Mac OS volume in partition 8 boots; this is the side the installer runs on.

## Route 2: an explicit firmware boot target — black screen

`--boot-device` writes the Open Firmware variables into NVRAM (`Heathrow.configureFirmwareBoot`).

| `--boot-device` | Result at 0.6–3.0 G instructions |
|---|---|
| `/AAPL,ROM` | `Video: enabled true 640x480 8 bpp` — boots as usual |
| `scsi-int/sd@3:9` | `Video: enabled false`, CRTC disabled |
| `scsi-int/sd@3:9,\\:tbxi` with `--boot-file '-v rd=sd0'` | same |
| `scsi/sd@3:9,\\:tbxi` | same |
| `scsi-int/sd@3:10` | same |

In every non-`/AAPL,ROM` run the guest never leaves the ROM's own firmware: no
68k code runs (`68k PC 0x00000000`), `Ticks(0x16A)` never advances, the ATI CRTC
is never programmed — **that is the black screen** — and by 3 G instructions the
run has collapsed into 9,319,168 program exceptions on illegal instruction word
`0x00000010` at pc 0x00409708.

## Why it stalls: the ROM firmware's own SCSI driver cannot read the CD here

Register trace (`BEIGEBOX_IO_LOG`, `BEIGEBOX_MMIO_TRACE` with prefix `f3010000`;
reads come from pc 0xFF80B650, writes from pc 0xFF80B714):

1. `SEQ_RESETMESH`, `SEQ_FLUSHFIFO`, `SEQ_BUSFREE`, `SEQ_DISPARITY`, `SEQ_DISRESEL`.
2. `dest_id = 3`, `SEQ_ARBITRATE`, `SEQ_SELECT` (no ATN), `count = 6`,
   `SEQ_COMMAND`, CDB `1B 01 00 00 01 00` (START STOP UNIT, start + immediate) →
   CMDDONE, bus in STATUS phase.
3. One read of `bus_status0`, one of `bus_status1`, then **174,630 reads of
   `fifo_count`** spanning 167 M instructions (≈5 guest seconds).
4. `SEQ_BUSFREE` while the target is still selected → phase-mismatch exception →
   `SEQ_RESETMESH` → the whole probe is retried.
5. Second attempt: CDB `25 00 00 00 00 00 00 00 00 00` (READ CAPACITY) → same
   5-second wait → same abort. The loop repeats for the rest of the run.

The firmware issues **no data-in sequence command and never programs DBDMA
channel 0** (0 DMA lines in `BEIGEBOX_IO_LOG`), so not one block of the CD is
read: the firmware never sees the partition map, let alone partition 9's booter.
Total SCSI commands in a 3 G-instruction run: 3.

### Lead for the next attempt (measured, then reverted)

Reporting REQ from the target's state instead of the two-reads-low window in
`MESH.read(4)` makes the firmware advance: it reads `bus_status0 = 0x21`
(REQ|IO), issues `SEQ_STATUS`/`SEQ_MSGIN` with `count = 0` and completes the
status and message phases, reaching READ CAPACITY at 198 M instead of 365 M
instructions. Two further facts from the same experiment:

* A transfer that ends because the target changed phase must report CMDDONE
  *and* the phase-mismatch exception: the firmware waits for CMDDONE and
  otherwise burns its 5-second timeout. Linux's driver clears both bits together
  in `handle_exception` (`drivers/scsi/mesh.c`: `out_8(&mr->interrupt,
  INT_EXCEPTION | INT_CMDDONE)`), so the chip can raise them together.
* With REQ reported that way the **Mac OS driver breaks**: after its INQUIRY it
  issues `SEQ_BUSFREE` in the DATA IN phase and then stops (1 CDB, no Finder,
  640x480) instead of following with `SEQ_DATAIN|SEQ_DMA_MODE`. The two-reads-low
  window is what that driver relies on, so REQ needs a model that satisfies both
  drivers before any of this can be committed.

Unexplained, and the next thing to establish: in the DATA IN phase after READ
CAPACITY the firmware issues `SEQ_STATUS` (4), not `SEQ_DATAIN` (6), and retries
it indefinitely; it decodes STATUS (0x23 → 4) and MSG IN (0x27 → 8) correctly in
the same routine.

## Route 3: a CD with the Mac OS side removed — flashing question mark

`cds/MacOSXServer12-OSX-only.iso` (classic HFS replaced by free space,
partitions 9/10/11 byte-identical, `boot_verified: false`) boots to the Old World
gray 50 % dither desktop with the small blinking disk icon in the middle
(640x480 screenshot, 153,246 black and 153,060 white pixels, icon at the centre),
69 SCSI CDBs. The ROM finds no Mac OS System Folder and never looks at the
Rhapsody loader or the OF3 booter.

## Conclusion

BeigeBox boots the Mac OS side of the Mac OS X Server 1.2 CD and nothing else.
No code path in the emulator has yet loaded `SecondaryLoader` (partition 10) or
the OF3 booter (partition 9), and the ROM firmware route that `--boot-device`
selects cannot read a single block of the CD. `--boot-device` with anything other
than `/AAPL,ROM` therefore leaves the display switched off: the black screen is
the firmware stalling in its SCSI probe, not a video fault.
