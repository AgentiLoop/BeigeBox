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

So the panic is gone but the native NDRV does not yet open. Next: find which call
returns the error before `Get interrupt function error` (driver-ist,
GetInterruptFunctions, InstallInterruptFunctions, VSLNewInterruptService are the
candidates named by the adjacent strings).
