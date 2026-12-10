# Rhapsody DR2 on BeigeBox: the secondary loader runs, and what it asks for (2026-12-10)

Measured with `roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM`
(SHA-256 6e389f7f2621d0a8e0302a68946cb49eef4fe17a650a0b5da1c0314e53b5c55c),
256 MiB RAM, `--jit off`, CD `cds/rhapsody_dr2_ppc-desktop-fixed.iso` on the MESH bus
at SCSI ID 3. The companion document for the Server 1.2 CD is `MacOSXServer12Boot.md`.

## The CD

`cds/rhapsody_dr2_ppc-desktop-fixed.iso` (678,135,808 bytes) is Apple-partitioned,
512-byte map blocks, 11 partitions:

| # | Name | Type | Start | Blocks | Boot code |
|---|------|------|-------|--------|-----------|
| 1 | Apple | Apple_partition_map | 1 | 63 | — |
| 2,3 | Macintosh | Apple_Driver43 | 64,120 | 56,76 | 9,216 / 16,384 bytes, 68000 |
| 4 | Macintosh | Apple_Driver43_CD | 49 | 25 | 47,104 bytes, 68000 |
| 5,6 | Macintosh | Apple_Driver_ATAPI | 296,352 | 56,100 | 9,728 / 46,592 bytes, 68000 |
| 7 | Patch Partition | Apple_Patches | 452 | 512 | — |
| 8 | Rhapsody DR2 | Apple_HFS | 964 | 294,912 | — |
| 9 | SecondaryLoader | Apple_Rhapsody_Loader | 295,876 | 512 | **282,624 bytes at 0x00500000, entry 0x00502738, powerpc** |
| 10 | RhapsodyDR2 | Apple_Rhapsody_UFS | 296,388 | 1,028,096 | — |
| 11 | Extra 1 | Apple_Free | 1,324,484 | 1,179,388 | — |

There is no `MOSX_OF3_Booter` partition, unlike the Server 1.2 CD: one boot path, not two.

Partition 9's boot code is a PowerPC Mach-O executable (`0xFEEDFACE`, cputype 18,
MH_EXECUTE): `__PAGEZERO` 0x10, `__TEXT` 0x00500000 (file 0–0x11480), `__DATA` 0x00520000
(file 0x11480–0x285A0), `__LINKEDIT` 0x00544FD0, and an LC_UNIXTHREAD whose pc is
0x00509708. The partition map's own entry, 0x00502738, is *not* that pc.

## What the emulator now does: `--direct-boot`

`--direct-boot flat|macho` (`OpenFirmwareClient.boot`) does the firmware's partition boot
on the host: it reads the partition map, loads the Apple_Rhapsody_Loader partition's boot
code, enters it in real mode with r5 = a client interface handler the host answers
(IEEE 1275-1994 section 6.3.1: r5 = handler, r6/r7 = the boot argument string and its
length, the handler's argument array at r3), and runs interpreted (compiled blocks stand
aside while a host call is installed). `--boot-args TEXT` supplies r6/r7.

| Mode | What is loaded | Entry | Result |
|---|---|---|---|
| `macho` | each segment at its vmaddr | 0x00509708 (LC_UNIXTHREAD) | program exception immediately, **0 instructions retired**, pc 0x700 |
| `flat` | 282,624 bytes at 0x00500000 | 0x00502738 (pmBootEntry) | real code runs: 47 instructions to the first client call |

So the partition map's figures are the ones that work, and the Mach-O's own entry point is
not usable this way. (The 0x…9708 offset is also where the Server 1.2 black-screen run
piled up 9.3 M illegal-instruction exceptions — `MacOSXServer12Boot.md`.)

The first 47 instructions: save r5 (the handler) at 0x00544874, build an argument array on
the stack, and call the handler with `interpret` and the text `value gKeyMap`. Immediately
after **every** client call the loader stores 0 to **0xFF80801C** (`lis r9,0xFF80;
ori r9,r9,0x801C; li r0,0; stw r0,0(r9)` at 0x00500410–0x0050041C). BeigeBox maps the ROM
at 0xFFC00000 only, so that write stops the emulator; `--survey` tolerates it (writes
dropped) and the run continues. Ninety-two of them happened in the run below and nothing
else was unmapped.

## What the loader asks the firmware for

With `--survey` and `BEIGEBOX_OF_PRETEND_INTERPRET=1` — which answers `interpret` with
"it ran, without error" while running nothing, purely so the next call can be seen:

```
BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=1 ./.build/release/BeigeBox \
  --rom "roms/…G3 (v3).ROM" --ram-mib 256 --jit off --ethernet off --survey \
  --scsi-cdrom cds/rhapsody_dr2_ppc-desktop-fixed.iso --direct-boot flat \
  --boot-args '-v' --steps 20000000
```

33,024 instructions retired; client interface calls: **interpret ×88, open ×2, peer ×1,
exit ×1**. The loader defines its whole working vocabulary in Forth through `interpret`,
in this order (abridged; the run prints all of them):

* `value gKeyMap`, then `: update-key-map " get-key-map" " kbd" open-dev $call-method …`
* `' u. to . cr ." Rhapsody Kernel Loader <16:33:44 980413> " cr hex` — its banner, printed
  by the firmware's own Forth, not through `write`
* `: D2NIP decode-int nip nip ;`, `: GPP$ get-package-property 0= ;`, `: $CM $call-method ;`
* `" /chosen" find-package … " memory" … " mmu" …` → `value mmu# value mem#`
* `: $clm … " claim" ^mmu … " claim" ^mem … " map" ^mmu …` and then `$clm 0 0x80000 0xF00000`
* `" /openprom" find-package if " model" rot GPP$ if drop " Open Firmware, 1.0.5"(00)" comp 0= …`
* `0 value DIH … " draw-rectangle" rot $CM …`, `drawImage`, `2ldr-spin` (the boot spinner)
* `dev /packages/obp-tftp`, `device-end`, `boot-command`, `setenv boot-command 0 bootr`,
  `boot-file`, `open-dev`, `500 ms` — five times, then
  `9999 decode-string type cr 2drop` and `exit`.

`open` was called with the strings `/AAPL,boot-display` and `/AAPL,ROM`; `peer` with 0.

## What that means

The Rhapsody secondary loader is a **Forth client**: it does its device-tree work, its
memory claiming, its display and its boot-device opening by sending Forth text to the
firmware's own interpreter. A client interface with a device tree would not be enough —
`interpret` is 88 of its 92 calls, and the text includes colon definitions, locals
(`{ _v _s _a ; _av _p }`), `find-package`, `get-package-property`, `$call-method`,
`encode-int`/`property`, `new-device`/`finish-device` and `open-dev`.

Two routes follow from that, and nothing in between:

1. **Let the ROM's own Open Firmware do it.** The beige ROM already is a complete Open
   Firmware 2.0f1 with a Forth interpreter and a device tree, so every one of those 88
   snippets would be answered by the real thing. The blocker is the one measured in
   `MacOSXServer12Boot.md`: the ROM firmware's SCSI driver cannot transfer data in this
   MESH model (3 CDBs, 174,630 `fifo_count` polls, a five-second timeout, abort and retry),
   so the firmware never reads a block of the CD and never loads partition 9. That is a
   bounded bug in a device model, and fixing it serves both CDs.
2. **Supply a Forth engine** (as QEMU's g3beige does with OpenBIOS, which is why it boots
   Server 1.2 — see `References.md`), with the device tree the snippets above walk. That is
   a second firmware, not a small addition.

What `--direct-boot` is good for today: it loads and runs the real loader, and it prints
exactly what the loader wants, which is how the list above was obtained rather than guessed.
It does not boot Rhapsody.
