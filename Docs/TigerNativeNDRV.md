# Tiger native ATI NDRV on the emulated Gossamer

## Accelerator-enabled boot panics in IONDRVSupport, not in the emulator

Unpatched clone of `/tmp/tiger-origin-trace.img` (Rage Pro accelerator match left
enabled), `--graphics mach`, direct-boot flat, RAM 512, speed 4.5, JIT on,
`/boot-disk:3,\mach_kernel -v -f rd=disk0s3 debug=0x144`.

- After loginwindow starts, the CPU parks at PC 0x268B0, the tail of `panic`
  (0x2665C) in the 10.4 kernel, with EE off (/tmp/tiger-accel-mach.log).
- A watch on `panic` gives the message `copyin/out has no recovery point`, called
  from `trap` (0xA8184) via `thandler` (/tmp/tiger-accel-watch.log).
- The kernel savearea in the RAM dump (/tmp/tiger-accel-mach.ram, physical 0x44EE520)
  holds SRR0 0x1CDF774C, DAR 0xFF000004, DSISR 0x40000000 (no translation), LR
  0x0929E630.
- 0x1CDF774C is IONDRVSupport text 0xD74C, inside `_ATIIsAllInOne`:
  `lis r2,0xFF00; ori r2,r2,4; lhz r0,0(r2)`. The caller at 0x0929E62C is the ATI
  NDRV (ATIDriver PEF container at file offset 0x4A340), reached from
  `IONDRVFramebuffer::enableController` → `checkDriver` → `doDriverIO`.

The three ATIUtils functions Tiger's IONDRVSupport exports to ATI NDRVs read and
write physical Gossamer/Heathrow addresses as kernel virtual addresses:
`_ATISetMBRES` (0xF3000038), `_ATISetMonitorTermination` (0xF3000034) and
`_ATIIsAllInOne` (0xFF000004, then 0xF3000032/33). Tiger's shadow BATs are all zero
in the dump and no page maps 0xFF000000, so the same fault would occur on real
hardware. XPostFacto's `GossamerNDRVSupport` (OpenDarwin XPostFacto,
Extensions/GossamerNDRVSupport/GossamerNDRVSupport.cpp) replaces exactly these
three `ATIUtils` entries, and its release notes warn of a kernel panic if it does not
load. The installed guest has no GossamerNDRVSupport.kext.

The emulator is therefore behaving like the hardware; the fix belongs on the guest.

## Guest patch

`patches/tiger-gossamer-ndrv.py` (mounted disposable clone only) changes only the
IONDRVSupport executable, which is not in Extensions.mkext and is loaded from disk:

| text   | function                  | original              | patched         |
|--------|---------------------------|-----------------------|-----------------|
| 0xD6D0 | _ATISetMBRES              | `or. r3,r3,r3`        | `blr`           |
| 0xD70C | _ATISetMonitorTermination | `lis r2,0xF300`       | `blr`           |
| 0xD744 | _ATIIsAllInOne            | `lis r2,0xFF00; ori`  | `li r3,0; blr`  |

None of these addresses carries a relocation. It is the desktop-G3 equivalent of
GossamerNDRVSupport except that the MBRES and monitor-termination Heathrow writes
are skipped (XPostFacto performs them through Heathrow's safe-write platform
functions). It backs up the original and preserves file and kext-folder timestamps.
Temporary-directory checks: exact 14 changed bytes, disassembly of the result,
timestamp preservation, refusal to patch twice.

## Result after the patch

Clone `/tmp/tiger-inspect.img` (from tiger-origin-trace, patched), same recipe,
48-billion attempt budget (/tmp/tiger-ndrv.log):

- No panic: budget exhausted with 11,036,265,257 retired instructions, CPU idle in
  the kernel (MSR POW set), RAM in /tmp/tiger-ndrv.ram.
- The kernel log now ends with
  `Get interrupt function error`, `Interanl start error`,
  `ATY,mach64_3DUPro: Not usable`. The first two strings are the ATI NDRV's own
  (same PEF container); the last is IONDRVSupport's `%s: Not usable`.
- The screenshot still shows the verbose console after loginwindow started; no GUI.
- Zero Mach64 rectangles. The NDRV wrote only a few engine registers (0xA0, 0x1B4,
  0x1FC, 0x310, 0x338) before failing.

So the panic is gone but the native NDRV does not yet open.

## AAPL,slot-name — the NDRV opens and the Finder comes up accelerated

The live NDRV (data section at 0x0922B004 in /tmp/tiger-ndrv2.ram) prints
"Get interrupt function error" (`addi r3,r2,0x67a` at 0x09296D08) whenever the
routine at 0x092A1CAC fails. That routine reads, in order, AAPL,address,
AAPL,interrupts, AAPL,slot-name (0x2F-byte buffer), vendor-id and driver-ist, and
returns the first RegistryPropertyGet error. The direct-boot display node had no
AAPL,slot-name. A real Beige G3's firmware dump (macrumors.com thread 2303689,
page 3) shows `/pci@80000000/ATY,mach64_3DUPro@12` with `AAPL,interrupts 16` and
`AAPL,slot-name F1`, and a card at @E with `B1`.

Commit f8dcc15 publishes F1 (B1 for the Rage 128 Pro at @E). Same patched clone,
same recipe (/tmp/tiger-slot.log, /tmp/tiger-slot.ram, /tmp/tiger-slot.ati):

- Kernel log: `ATY,mach64_3DUPro: vram [81800000:01000000]`; no NDRV error.
- Screenshot /tmp/tiger-slot.png is 1152x870 (the NDRV's mode, not the firmware's
  1024x768); OCR reads the Finder menu bar, sidebar (Network, Untitled 1/2,
  Desktop, Documents, Pictures) and Send Registration. Commonest colours: white,
  (239,239,239), (28,56,129).
- 100 Mach64 engine rectangles, `not implemented:` empty; 35,349 engine register
  writes, 33,919 of them CRTC_INT_CNTL (0x18) from the NDRV's interrupt path.
- The Rage Pro accelerator PCI match was NOT disabled on this clone
  (tiger-disable-ragepro.py not applied). Budget exhausted at 11,457,056,118
  retired instructions, CPU idle.

Not yet verified: input, colour correctness against known guest pixels, whether
ATIRagePro's IOAccelerator/OpenGL path draws (all logged engine writes came from
the NDRV's address range), and Quartz behaviour beyond the Finder.

## Display identity and Quartz Extreme (user report 2026-12-15)

Live session: System Profiler no longer crashes; it lists ATY,mach64_3DUPro, slot F1,
16 MB, device 0x4750, 1152x870 @ 75 Hz, 16-bit, Quartz Extreme Not Supported; the
Displays pane was titled "Multiple Scan Display". Direct boot never runs the card's
FCode, which is what publishes "EDID", so the NDRV used the 0x623 sense code.
The next commit adds "EDID" to the direct-boot node: a headless boot of the same
disk then starts at 1280x1024 and guest RAM contains "BeigeBox 21" (8 UTF-16
copies, none before). The Displays pane title itself was not OCR-checked.

Quartz Extreme "Not Supported" is expected for this card: Tiger's Quartz Extreme
needs an AGP Radeon/GeForce-class GPU with OpenGL texture-rectangle support; a PCI
Rage Pro does not qualify on real hardware either. It is not an emulator defect.
