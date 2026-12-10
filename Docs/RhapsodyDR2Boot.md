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

## Original Forth execution (2026-12-10)

The default `interpret` service now executes the original bounded `Forth.swift` engine,
not the pretend-success path. It retains definitions across calls, isolates the data and
return stacks at client-call boundaries, reads and writes guest RAM, and returns caught
Forth faults to the caller. Source strings preserve line breaks and may extend to 64 KiB.
The implementation added in this work was written from scratch, without copying or
consulting QEMU/OpenBIOS implementation code.

Validation: release build succeeded; the complete test suite executed 239 tests with
10 skipped and zero failures. Three added client-interface tests cover persistent values,
argument/result ordering, long multiline source, stack isolation, thrown faults, invalid
RAM access, malformed argument arrays, and unterminated source.

Measured with the ROM/CD/RAM configuration above, `BEIGEBOX_OF_PRETEND_INTERPRET=0`,
`BEIGEBOX_FAST=1`, `--direct-boot flat --boot-args '-v' --steps 200000`:

- **Strict run:** `value gKeyMap` executes successfully with input `0x005374C4` and
  catch result zero. The next unmapped write to `0xFF80801C` still stops execution.
- **Survey run:** 32,896 instructions retired; `interpret` 88 calls, `open` 2, `peer` 1,
  `exit` 1. The first unsupported Forth token is `"` in `update-key-map`; it returns
  `-13`, not pretend success. Subsequent failures include tick (`'`), locals (`{`),
  package/device words and timing words. Simple value definitions do execute.
- Survey tolerates 92 writes to `0xFF80801C`. No display rectangles are drawn and no
  MESH CDBs are issued. After exit, the log also records an empty service call and
  repeated unreadable argument arrays at `0xFFFFFFFF`; these are not boot progress.

Logs for this measurement: `/tmp/dr2-real-forth.log`,
`/tmp/dr2-real-forth-strict.log`, and `/tmp/dr2-forth-full-suite.log` (temporary files).

**Remaining blockers:** the strict-mode unmapped write; Forth strings, execution tokens,
locals and additional control-flow words; a real device/package tree and methods for
memory, display and boot-media access. Neither kernel boot nor installation has been
verified. The next Forth syntax blocker measured here is string parsing, not arithmetic.

Work was performed in the existing BeigeBox DR2 implementation. No I860 source was
changed and no parity destination was established; no parity copy was performed.

## Forth strings: measured follow-up (2026-12-10)

The original parser now accepts interpreted and compiled strings, including the DR2
model string's hexadecimal NUL suffix. Regression coverage checks whitespace and case,
empty strings, malformed hexadecimal input, size bounds, storage failure, compiled
literal reuse, guest-RAM lifetime, and persistent-storage exhaustion. Quote-n emits LF
in this implementation; Apple firmware byte-for-byte escape compatibility is not verified.

Validation after the escape regression: **247 tests, 10 skipped, zero failures**;
release build succeeded. Existing linker deployment-target warnings remain.

The final real-media rerun used the configuration above with `--jit off --ethernet off`:

- **Strict:** the first interpret call succeeds; execution still stops on the unmapped
  write to `0xFF80801C`.
- **Survey:** the first undefined word is now `open-dev`, rather than the string quote.
  `find-package` is also reported as undefined. This removes a parsing blocker, not a
  complete firmware or device-access blocker.
- **Survey totals:** 32,896 retired instructions; 88 interpret calls, two open calls,
  one peer, one exit, and one empty service call. The run tolerates 92 unmapped writes
  to `0xFF80801C`; MESH CDB count remains zero.

Kernel boot, installation, and an operational DR2 system are **not verified**. Remaining
work includes the strict-mode write, execution tokens, locals, and real package/device
services. Survey mode is diagnostic and does not establish faithful emulation.

Temporary evidence: `/tmp/dr2-strings-final-tests.log`,
`/tmp/dr2-strings-final-release.log`, `/tmp/dr2-strings-final-survey.log`, and
`/tmp/dr2-strings-final-strict.log`.

This step changes BeigeBox only. No parity destination was established, so no parity
copy was performed; existing unrelated worktrees were not used as mirror targets.

## Execution tokens: measured follow-up (2026-12-10)

The original Forth engine now implements tick (`'`), compile-time bracket-tick (`[']`),
and `execute`. Tokens are opaque one-based dictionary IDs, not memory addresses.
Redefinition leaves old tokens valid. Tick inside a colon definition parses the caller's
input at execution time; bracket-tick captures the named definition during compilation.
Invalid tokens throw a caught fault, and indirect execution retains the existing
instruction-budget and call-depth limits.

Eight new tests cover primitive/colon/value/string tokens, case-insensitive lookup,
redefinition, runtime parsing, client-cell and memory round trips, failure rollback,
failed definitions, and indirect execution limits. The full suite executed **255 tests,
10 skipped, zero failures**; the release build succeeded. Existing linker deployment-target
warnings remain.

Real DR2 was rerun with the same ROM/CD and 256 MiB configuration, real interpretation,
`--jit off --ethernet off --direct-boot flat --boot-args '-v' --steps 200000`:

- **Survey:** the banner snippet at `0x0050A6EC` now gets past tick and reports undefined
  `u.` instead of undefined `'`. The first overall undefined word remains `open-dev`;
  `find-package` and locals (`{`) also remain unsupported.
- **Survey totals are unchanged:** 32,896 retired instructions, 88 interpret calls,
  two open calls, one peer, one exit, and one empty service call; 92 tolerated writes
  to `0xFF80801C`, zero MESH CDBs. This is language progress, not demonstrated boot progress.
- **Strict:** the first interpret call succeeds, then the same unmapped write to
  `0xFF80801C` stops execution.

Kernel boot, installation, and a runnable DR2 system remain **unverified**. Firmware
output/deferred-word support, locals, package/device services, and the strict-mode write
remain work for subsequent cycles. No emulator implementation source was used for this step.

Temporary evidence: `/tmp/dr2-tokens-regression.log`, `/tmp/dr2-tokens-full-suite.log`,
`/tmp/dr2-tokens-release.log`, `/tmp/dr2-tokens-survey.log`, and `/tmp/dr2-tokens-strict.log`.
No parity destination was supplied or established in the searched project metadata;
no mirroring was performed and unrelated worktrees were left untouched.

## Console output and deferred words (2026-12-10)

The original Forth engine now supports signed and unsigned numeric output, `emit`,
`type`, `space`, `cr`, and interpreted/compiled dot-quote strings. Dot is a deferred
word; `defer` and interpreted/compiled `to` allow execution-token reassignment.
Output consumes the execution budget, `type` checks length and address overflow,
and indirect deferred calls retain the call-depth limit. Firmware captures Forth output
in its console buffer, retaining at most 65,536 bytes on the Forth output path.

Nine engine tests and two client-interface tests were added. The full suite executed
**266 tests, 10 skipped, zero failures**; the release build succeeded. Existing linker
deployment-target warnings remain. Tests verify the isolated DR2 banner, persistent
reassignment, raw bytes, compiled strings, bounded capture, and output failures.

The real-media survey now emits **Rhapsody Kernel Loader <16:33:44 980413>** through
actual Forth execution. However, the complete interpret request at `0x0050A6EC` still
returns `-13`: after printing the banner it reaches undefined `decode-int`. Thus the
isolated banner passes, but the complete guest request does not yet succeed.

With the same ROM/CD, 256 MiB RAM, real interpretation, JIT off, Ethernet off,
flat direct boot, `-v`, and a 200,000-step budget:

- **Survey:** 32,896 instructions retired; 88 interpret calls, two open calls, one
  peer, one exit, and one empty service call. First undefined word remains `open-dev`.
  `find-package` and locals (`{`) also fail. There are zero MESH CDBs and 92 tolerated
  writes to `0xFF80801C`.
- **Strict:** the first interpret call succeeds, then the unmapped write to
  `0xFF80801C` stops execution, before the banner.

This establishes console-language progress, not kernel boot. Boot, installation, and
an operational DR2 system remain **unverified**. Next work includes property decoding,
locals, real package/device services, and the strict-mode write.

Temporary evidence: `/tmp/dr2-output-regression.log`, `/tmp/dr2-output-full-suite.log`,
`/tmp/dr2-output-release.log`, `/tmp/dr2-output-survey.log`, and `/tmp/dr2-output-strict.log`.
No parity destination was supplied for this cycle; the assumption remains that none is
configured. No mirror copy was performed and unrelated worktrees were left untouched.

## Property integer decoder (2026-12-10)

Implemented original `decode-int` in `Sources/BeigeBoxCore/Forth.swift:121–133`.
It reads four bytes in big-endian order and leaves the remaining address/length
below the decoded cell. Each byte consumes execution budget. Short arrays, missing
memory readers, and arrays whose end address cannot fit in a 32-bit cell are rejected;
this last restriction is an explicit safety policy, including an end at 2^32.
Unaligned inputs work through byte reads. No emulator source was used.
The stack contract was checked against IEEE 1275-1994 section 5.3.5.2 and the
Sun/Oracle Writing FCode 3.x Programs, chapter 14, `decode-int` dictionary entry.

Eight tests in `Tests/BeigeBoxCoreTests/ForthPropertyTests.swift` cover byte order,
remainders, compiled/chained decoding, boundary addresses, short arrays, underflow,
missing memory, read faults, budget exhaustion, and client result truncation.
Debug build, all eight focused tests, and release build passed. The full suite
executed **274 tests, 10 skipped, zero failures**. Existing Sendable and linker
deployment-target warnings remain.

Real DR2 was rerun with the same ROM/CD, 256 MiB, real interpretation, JIT off,
Ethernet off, flat direct boot, `-v`, and a 200,000-step budget:

- **Survey:** the request at `0x0050A6EC` gets past the undefined `decode-int`
  blocker and now fails on undefined `get-package-property`, after printing the
  Rhapsody Kernel Loader banner. This does not prove the guest executed the decoder;
  accepting it during definition compilation also removes an undefined-word fault.
- **Survey totals:** 32,896 instructions, 88 interpret calls, two open calls, one
  peer, one exit, one empty service call; zero MESH CDBs; 92 tolerated writes at
  `0xFF80801C`. First overall undefined word remains `open-dev`; `find-package`
  and locals (`{`) still fail.
- **Strict:** first interpret succeeds, then execution stops at unmapped write32
  `0xFF80801C`.

Kernel boot, installation, and an operational DR2 system remain **unverified**.
Next work is package/device property access and opening, locals, and the strict
write blocker, not more claims of boot progress from unchanged survey totals.

Evidence: `/tmp/dr2-decode-build.log`, `/tmp/dr2-decode-regression.log`,
`/tmp/dr2-decode-full-suite.log`, `/tmp/dr2-decode-release.log`,
`/tmp/dr2-decode-survey.log`, and `/tmp/dr2-decode-strict.log`.
No parity destination was supplied or identified in project metadata; assuming none
is configured, no mirroring was performed. Cross-tab messaging was unavailable
(the named tab was not a running sub-agent); the working tree was clean before work.

## DR2 brace locals (2026-12-10)

Implemented original local frames in `Forth.swift` (commit `1a05b0e`), without
QEMU or other emulator implementation code. This cycle deliberately stayed within
the language engine instead of inventing device-tree properties or handles.
The DR2 loader contains both `{ image dy width height }` and
`{ _v _s _a ; _av _p }` declarations, plus `->` assignment.

The supported subset allows one declaration at the start of a colon definition,
up to 64 case-insensitive names. Input names bind in stack order (the last input
gets the top cell); names after `;` are temporary locals. Temporaries start at zero
as an explicit implementation policy, not verified Apple firmware behavior.
Local reads, `->`, and `to` compile to frame-indexed operations. Nested and indirect
recursive calls have separate frames, discarded on return or failure, and retain
the execution-budget/call-depth limits. This is not full Apple locals compatibility:
mid-definition declarations and `--` annotations are rejected.

Nine regression tests in `ForthLocalsTests.swift` cover ordering, temporary reset,
assignment, shadowing, nested/recursive frames, return-stack independence, caught
faults, malformed declarations, local-count/budget bounds, and the loader's
`drawImage` definition with an isolated drawing fixture. That fixture verifies
argument computation only; it is not guest graphics support.
Debug and release builds passed. Full suite: **283 tests, 10 skipped, zero failures**.
Existing Sendable and dylib deployment-target warnings remain.

Real-media runs used the prior ROM/CD, 256 MiB, real interpretation, JIT/Ethernet off,
flat direct boot, `-v`, and 200,000 steps:

- **Survey:** request `0x0050A884` now fails at undefined `^mmu`, rather than `{`.
  This is compilation progress, not evidence that the guest executed local frames.
  The first overall blocker is still `open-dev`; the banner request still fails on
  `get-package-property`, and `find-package` remains undefined.
- **Totals unchanged:** 32,896 retired instructions, 88 interpret calls, two open,
  one peer, one exit, one empty service; zero MESH CDBs; 92 tolerated writes to
  `0xFF80801C`.
- **Strict:** first interpret succeeds, then write32 `0xFF80801C` stops execution.

Boot, install, and a running DR2 system remain **unverified**. Next work is real
package/device services and the strict write blocker. Evidence is in
`/tmp/dr2-locals-{build,regression,full-suite,release,survey,strict}.log`.
No parity destination was supplied; prior project records identify none, so this
cycle assumes none configured and performs no mirroring. Cross-tab messaging was
unavailable; no OpenFirmwareClient changes were made.

## Minimal package/property tree (2026-12-10)

Original Forth `find-package` and `get-package-property` callbacks were added
in commit `07e3570`, with bounded, budgeted guest-name reads and explicit missing
provider faults. Firmware integration `af5622f` supplies a deliberately small
read-only tree: `/`, `/chosen`, `/memory`, and `/openprom`. Handles are shared by
Forth and the client interface. This is a subset, not a complete IEEE 1275 tree.

The tree reports configured RAM size in the big-endian memory `reg` property,
boot arguments under `/chosen`, and an honest `BeigeBox original firmware` model.
It does not impersonate Apple firmware. No memory/MMU instance handles are
advertised in `/chosen` because their methods are not implemented. Lookup currently
accepts only the four exact absolute paths, without aliases or path normalization.
Forth property bytes use cached definition-lifetime guest storage. Client
`finddevice`, `peer`, `child`, `parent`, `getproplen`, and `getprop` access the same
host property table; `getprop` copies at most the requested byte count and reports
the complete property length. Guest mutation of a cached Forth property buffer is
not synchronized back to the host table; property mutation is outside this subset.
The property stack contract was checked against the Sun/Oracle Writing FCode 3.x
Programs dictionary. Client truncation and full-length reporting are covered by tests.

Four integration tests and five engine tests were added (`145f0f9`, `f2d46f1`).
They cover traversal, shared handles, persistent bytes, RAM encoding, absent
instance properties, bounded copies, result flags, invalid names, provider/read
faults, and execution budgets. The prior unknown-service test now uses an actually
unknown service instead of `getprop`. Debug/release builds succeeded; full suite:
**292 tests, 10 skipped, zero failures**. Existing linker warnings remain.

Real DR2 was rerun with the same ROM/CD, 256 MiB RAM, real interpretation,
JIT/Ethernet off, flat direct boot, `-v`, and a 200,000-step budget:

- **Survey:** banner request `0x0050A6EC` now fails on `$call-method`, not
  `get-package-property`. First failure is still `open-dev`.
- `/openprom` lookup gets past `find-package`, then request `0x00509ED4` fails on
  interpreted `if`. Top-level control structures are a newly exposed language gap.
- Client `peer(0)` returns root handle 1 and traversal reaches the small tree.
  Totals: **33,920 retired**, 92 interpret calls, four peer, four child, two open,
  one exit; zero MESH CDBs; 103 tolerated writes at `0xFF80801C`.
- **Strict:** first interpret succeeds, then the same write32 `0xFF80801C` stops
  execution. The changed survey path does not establish faithful OS boot progress.

Kernel boot, installation, and a runnable system remain **unverified**. Next work:
interpreted control structures, real device opening/methods, and the strict write
blocker. No emulator implementation code was used for these changes.
Evidence: `/tmp/dr2-package-{engine-build,client-build,integration,regression,full-suite,release,survey,strict}.log`.
No parity folders were supplied; prior project records identify none and the tab
registry is empty. Assuming none configured, no mirror copy was performed.
Cross-tab messaging was unavailable; only the listed implementation/test/report
files were changed.

## Cycle 8: top-level Forth conditionals (2026-12-10)

Implementation commit `b4f3602` adds temporary compilation for interpreted
`if/else/then`. Regression commit `9f7c3ac` adds eight tests in
`Tests/BeigeBoxCoreTests/ForthControlTests.swift` covering nested branches,
continuation after `then`, assignments, locals, strings/comments, validation
before side effects, malformed input, dictionary-token stability, runtime tick,
and compilation/execution budgets. Temporary code is not installed as a word.
These tests establish implementation behavior, not complete firmware compatibility.

Validation:

- Debug and release builds passed.
- Eight focused tests passed.
- Full suite: **300 tests, 10 skipped, zero failures**.
- Existing Homebrew dylib deployment-target warnings remain.

Real-media measurements used the Power Mac G3 v3 ROM and
`cds/rhapsody_dr2_ppc-desktop-fixed.iso`, 256 MiB RAM, JIT and Ethernet off,
flat direct boot, `-v`, and a 200,000-step budget, with
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** `/openprom` request `0x00509ED4` now fails on undefined `comp`
  rather than `if`.
- Tree-property request `0x0050A378` succeeds for all four nodes: the memory
  node returns `0x0FF20000`; the other three return zero.
- First undefined word remains `open-dev`; banner request `0x0050A6EC` still
  fails on `$call-method` after printing the loader banner.
- Totals: **33,984 retired instructions**, 92 interpret calls, four peer,
  four child, two open, one exit, and one empty-service call; **zero MESH CDBs**.
  Survey tolerates 103 writes at `0xFF80801C`.
- **Strict:** the first interpret request succeeds, then unmapped write32 at
  `0xFF80801C` stops execution.

The changed survey path is diagnostic progress, not verified faithful OS boot.
Kernel boot, installation, and a runnable system remain **unverified**. Remaining
work includes device opening/methods, `comp`, and the strict unmapped-write blocker.

Evidence: `/tmp/dr2-if-{build,regression,full-suite,release,survey,strict}.log`.
No parity destinations were supplied or identified in the carried-forward project
records. Assuming none configured, no mirror copy was performed. No I860 source
files or media were changed in this cycle.

## Cycle 9: bounded byte-array comparison (2026-12-10)

Original `comp` implementation committed as `1633e24`; eight regression tests
committed as `527b0e1`. The primitive compares guest bytes without host-buffer
allocation, stops at the first difference, checks both 32-bit address ranges,
and charges each comparison iteration against the execution budget. Empty ranges
need no reader. Read faults propagate through existing stack rollback.

Behavior reference: Oracle OpenBoot 3.x Command Reference Manual, Table 4-11,
Memory Access Commands (`comp`, stack effect `addr1 addr2 len -- diff?`).
The documented result is zero for equality, minus one when the first differing
byte at addr1 is smaller, and one otherwise. This was implemented independently;
no QEMU implementation was used.

Validation:

- Debug and release builds passed.
- Eight focused comparison tests passed: unsigned ordering, embedded zero,
  early termination, empty ranges, address boundaries/overflow, missing reader,
  underflow, provider errors, budget exhaustion, and compiled/client invocation.
- Full suite: **308 tests, 10 skipped, zero failures**.
- Existing Sendable and Homebrew dylib deployment-target warnings remain.

Real-media runs used the same ROM/CD and options as cycle 8, with a
200,000-step budget and `BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** `/openprom` request `0x00509ED4` now succeeds, returning catch zero
  and result zero, instead of failing on undefined `comp`.
- First undefined word remains `open-dev`; the banner request still fails on
  `$call-method`. Client `open` remains unimplemented.
- Tree-property requests still succeed for all four nodes; the memory-node
  result is now `0x0FF20035` in this run (the other three return zero).
- Totals remain **33,984 retired instructions**, 92 interpret calls, four peer,
  four child, two open, one exit, and one empty-service call; **zero MESH CDBs**.
  Survey tolerates 103 writes at `0xFF80801C`.
- **Strict:** first interpret succeeds, then unmapped write32 at `0xFF80801C`
  stops execution, unchanged from cycle 8.

Kernel boot, installation, and a runnable system remain **unverified**. This is
one successful firmware request, not a verified OS boot. Next work remains real
device opening/methods and the strict-mode write blocker.

Evidence: `/tmp/dr2-comp-{build,regression,full-suite,release,survey,strict}.log`.
No parity destination was supplied or identified; assuming none configured, no
mirror was performed. Cross-tab messaging was unavailable. No I860 source or
media changes were made.

## Cycle 10: shared memory-instance lifecycle (2026-12-10)

Forth callbacks committed as `6bfe960`; client implementation as `87703d0`;
six regression tests as `ff450dd`.

- Forth `open-dev`, `close-dev`, and `ihandle>phandle` share instance state with
  client services `open`, `close`, and `instance-to-package`.
- Only the exact path `/memory` opens successfully. Each open gets a distinct
  handle, separate from package handles. At most 256 instances may be live;
  closing releases capacity, and closed handle values are not reused.
- Unsupported paths return zero from open. Invalid instance conversion returns
  client result minus one or Forth fault -9. Closing unknown handles is a no-op
  as an explicit implementation policy.
- This is lifecycle infrastructure only: no memory claim method, MMU instance,
  chosen memory/MMU property, keyboard, display, ROM device, or disk I/O was added.
  An open memory instance does not yet offer device methods. Aliases, path
  arguments, parent-instance chains, and complete firmware compatibility remain
  unsupported or unverified.

Validation:

- Both implementation debug builds and the release build passed.
- All 22 DirectBootTests passed, including six new tests covering cross-interface
  handles, close/stale handles, capacity, unsupported paths, malformed calls,
  provider failures, stack rollback, and input/execution bounds.
- Full suite: **314 tests, 10 skipped, zero failures**.
- Existing Homebrew dylib deployment-target warnings remain.

Real-media measurements used the same ROM/CD, 256 MiB RAM, flat direct boot,
JIT/Ethernet off, `-v`, and 200,000-step budget as cycle 9, with
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** first failing request `0x0050A04C` now reaches undefined
  `$call-method` rather than `open-dev`. This is compilation progress, not evidence
  that the keyboard opens or that this request executes successfully.
- The two client `open` requests now return zero explicitly rather than being
  unimplemented services. Neither requested device is supported.
- `/openprom` request `0x00509ED4` and all four tree-property requests still succeed.
- Totals: **34,176 retired instructions**, 92 interpret calls, four child, four
  peer, two open, one exit, and one empty-service call; **zero MESH CDBs**.
  Survey tolerates 103 writes at `0xFF80801C`.
- **Strict:** first interpret succeeds, then unmapped write32 at `0xFF80801C`
  stops execution, unchanged.

Kernel boot, installation, and a runnable system remain **unverified**. Next work
includes real instance methods (`$call-method`), memory/MMU services, supported
boot devices, and the strict-mode write blocker.

Evidence: `/tmp/dr2-instances-{forth-build,client-build,regression,full-suite,release,survey,strict}.log`.
No parity destination was supplied or identified; assuming none configured, no
mirror was performed. Cross-tab messaging was unavailable. No I860 source or
media changes were made.

## Cycle 11: bounded Forth method dispatch (2026-12-10)

Implementation `1be3b94` adds `$call-method`, a package-method resolver callback,
and `my-self` instance context. Tests are committed as `8a600ec`.

- The dispatcher validates the instance, resolves a method to a dictionary token,
  validates that token, saves the current instance, executes the method with the
  remaining data stack, and restores the previous instance on success or failure.
- Nested calls retain existing call-depth, instruction-budget and stack limits.
  Missing providers, missing methods and invalid handles fail explicitly.
- Behavior reference: IEEE 1275-1994, printed page 125, `$call-method` glossary
  entry: instance context is saved and restored around method execution, and a
  missing method throws. The implementation was written independently, not copied
  from another emulator.
- The resolver is exercised by unit fixtures only. This cycle does not install a
  production method provider, memory/MMU methods, chosen handles, keyboard or disk
  services, or the client-interface `call-method` service. OpenFirmwareClient.swift
  was not changed. Full package/instance semantics remain incomplete.

Validation:

- Debug and release builds passed.
- Eight new method tests passed: arguments/results, nested contexts, error and
  stack restoration, invalid providers/tokens, name bounds, recursion/budget,
  compiled/client calls, and stack overflow.
- Full suite: **322 tests, 10 skipped, zero failures**.
- Existing Homebrew dylib deployment-target warnings remain.

Real-media runs used the same ROM/CD, 256 MiB RAM, flat direct boot, JIT/Ethernet
 off, `-v`, and 200,000-step budget as cycle 10, with
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** request `0x0050A04C` now fails on undefined `do`, not `$call-method`.
- Banner request `0x0050A6EC` and requests `0x0050A7AC`, `0x0050A85C`, and
  `0x0050A884` now return catch zero. These results do not demonstrate working
  memory/MMU methods: request `0x00509F48` fails with invalid instance handle (-9).
- Request `0x0050AD4C` now fails on undefined `3drop`. Other visible language gaps
  include `boot-command`, `setenv`, and `get-msecs`.
- `/openprom` and all four tree-property requests still succeed; the memory-node
  property result is `0x0FF20040` in this run. Both client opens still return zero.
- Totals remain **34,176 retired instructions**, 92 interpret calls, four child,
  four peer, two open, one exit, one empty-service call; **zero MESH CDBs** and
  103 tolerated writes at `0xFF80801C`.
- **Strict:** first interpret succeeds, then unmapped write32 at `0xFF80801C`
  stops execution, unchanged.

Kernel boot, installation and a runnable system remain **unverified**. Next work
includes counted loops, real memory/MMU instances and methods, boot devices, and
understanding the strict-mode write blocker rather than bypassing it.

Evidence: `/tmp/dr2-method-{build,regression,full-suite,release,survey,strict}.log`.
No parity destination was supplied or identified; assuming none configured, no
mirror was performed. Cross-tab messaging was unavailable. No I860 source or
media changes were made.

## Cycle 12: bounded counted loops (2026-12-10)

Original implementation `e2db029` adds compiled `do`, `?do`, `loop`, and `leave`,
with runtime `i` and `j` indices. Nine regression tests are in `40c682e`.

- Loop indices wrap as 32-bit cells; `loop` increments by one and ends when the
  index reaches the limit. Equal bounds skip `?do`, but enter `do`.
- Loop frames are separate from user return-stack cells, limited to 128 live
  frames, and cleaned up on body return or fault. Helper words can read enclosing
  indices. Nested `leave` targets the innermost compiled counted loop.
- Existing execution budgets bound long or full-wrap loops. Malformed structures
  fail before publishing a definition.
- This remains a subset: `+loop`, `unloop`, and standalone interpreted counted
  loops are not implemented. Counted loops inside temporary `if` bodies work.
  Compiler control words take precedence over user definitions with those names;
  full dictionary shadowing and complete firmware compatibility are not established.

Validation:

- Debug and release builds passed; nine focused loop tests passed.
- Initial full suite: 331 tests, 10 skipped, one failure. The deferred-recursion
  fixture used the newly reserved name `loop`. Commit `154adb5` renames it to
  `cycle`, preserving the recursion-limit assertion.
- Full suite after that fixture change: **331 tests, 10 skipped, zero failures**.
- Existing Homebrew dylib deployment-target warnings remain.

Real DR2 runs used the same ROM/CD and options as cycle 11, including 256 MiB
RAM, flat direct boot, JIT/Ethernet off, `-v`, 200,000 steps, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** request `0x0050A04C` now fails on undefined `4+` instead of `do`.
  This shows further compilation, not successful keyboard execution.
- Memory request `0x00509F48` still fails with invalid instance handle; request
  `0x0050AD4C` still fails on `3drop`. Both client opens return zero.
- Totals remain **34,176 retired instructions**, 92 interpret calls, four peer,
  four child, two open, one exit, one empty-service call, and **zero MESH CDBs**.
  Survey tolerates 103 writes at `0xFF80801C`.
- **Strict:** first interpret succeeds, then unmapped write32 at `0xFF80801C`
  stops execution, unchanged.

Kernel boot, installation, and a runnable system remain **unverified**. Remaining
work includes missing vocabulary, production memory/MMU services, boot devices,
and the strict-mode write blocker.

Evidence: `/tmp/dr2-loops-{build,regression,full-suite,full-suite-fixed,release,survey,strict}.log`.
No parity destination was supplied or identified; assuming none configured, no
mirror was performed. Cross-tab messaging was unavailable. No I860 source or
media changes were made.

## Cycle 13: cell increment and triple drop (2026-12-10)

Original implementation `351eb80` adds `4+` (wrapping 32-bit addition of four)
and `3drop` (remove three cells, checking stack depth first). No emulator source
was copied. Six regression tests in `4d23a06` cover boundary values, underflow,
lower-cell and return-stack preservation, compiled words, counted loops,
temporary conditionals, and client calls.

Validation:

- Debug and release builds passed.
- Initial focused run exposed one incorrect test expectation: client interpretation
  preserves the existing data stack, so `depth` after dropping three supplied
  arguments still sees the fixture's pre-existing cell. Corrected the expectation;
  no implementation change was needed.
- Full suite then passed: **337 tests, 10 skipped, zero failures**.
- Build output still contains Homebrew dylib deployment-target warnings.

Real DR2 runs used the same ROM/CD as cycle 12, 256 MiB RAM, flat direct boot,
JIT/Ethernet off, `-v`, 200,000 steps, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** request `0x0050A04C` now reaches an invalid-instance-handle failure,
  replacing the undefined `4+` failure. This is not successful device execution.
- Request `0x0050AD4C` now reaches undefined `2drop` instead of `3drop`.
- Memory request `0x00509F48` still fails with invalid instance handle; both client
  opens return zero. Undefined `boot-command` and `setenv` are also still reported.
- Totals remain **34,176 retired instructions**, 92 interpret calls, four child,
  four peer, two open, one exit, one empty-service call, and **zero MESH CDBs**.
  Survey tolerates 103 writes at `0xFF80801C`; it is not faithful execution.
- **Strict:** first interpret succeeds, then unmapped write32 at `0xFF80801C`
  stops execution, unchanged.

Kernel boot, installation, and a runnable system remain **unverified**. Next work
includes `2drop`, valid device instances and production methods, boot services,
and understanding the strict-mode write blocker.

Evidence: `/tmp/dr2-vocabulary-{build,regression,full-suite,release,survey,strict}.log`.
No parity destination was supplied or identified; assuming none configured, no
mirror was performed. Cross-tab messaging was unavailable. No I860 source or
media changes were made.

## Cycle 14: pair drop (2026-12-10)

Original implementation `8e86530` adds `2drop`, checking for two data-stack cells
before removing them. No emulator source was copied. Five regression tests in
`3895451` cover exact consumption, lower-cell and return-stack preservation,
empty/single-cell underflow, compiled and client calls, temporary conditionals,
and execution-token dispatch.

Validation:

- Debug and release builds passed.
- Full suite: **342 tests, 10 skipped, zero failures**.
- Homebrew dylib deployment-target warnings remain in build output.

Real DR2 runs used the same ROM/CD as cycle 13, 256 MiB RAM, flat direct boot,
JIT/Ethernet off, `-v`, 200,000 steps, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** request `0x0050AD4C` now reaches undefined `get-my-property` instead
  of undefined `2drop`. This is further Forth processing, not successful boot.
- Requests `0x0050A04C` and `0x00509F48` still fail with invalid instance handle;
  both client opens return zero. Undefined `boot-command` and `setenv` remain.
- Totals remain **34,176 retired instructions**, 92 interpret calls, four child,
  four peer, two open, one exit, one empty-service call, and **zero MESH CDBs**.
  Survey tolerates 103 writes at `0xFF80801C`; it is not faithful execution.
- **Strict:** first interpret succeeds, then unmapped write32 at `0xFF80801C`
  stops execution, unchanged.

Kernel boot, installation, and a runnable system remain **unverified**. Remaining
work includes instance-relative property access, valid device instances and
production methods, boot services, and the strict-mode write blocker.

Evidence: `/tmp/dr2-pair-drop-{build,full-suite,release,survey,strict}.log`.
No parity destination was supplied or identified; assuming none configured, no
mirror was performed. Cross-tab messaging was unavailable. No I860 source or
media changes were made.

## Cycle 15: instance-relative property lookup (2026-12-10)

Original implementation `9bc2bbc` adds `get-my-property` using the current
`my-self` instance, the existing instance-to-package callback, and the existing
package-property callback. No emulator source was copied. A present property
returns address, length, and false; a missing property returns true. Invalid
instances and unavailable providers raise faults rather than fabricating data.

Seven regression tests in `ecaa118` cover present, absent, and empty properties;
provider failures; invalid instances; malformed names and stack underflow;
nested method contexts and restoration after faults; client calls; and execution
tokens. These are callback fixtures, not evidence of working boot-device methods.

Validation:

- Debug and release builds passed.
- Full suite: **349 tests, 10 skipped, zero failures**.
- Homebrew dylib deployment-target warnings remain.

Real DR2 runs used the same ROM/CD as cycle 14, 256 MiB RAM, flat direct boot,
JIT/Ethernet off, `-v`, 200,000 steps, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** request `0x0050AD4C` now returns success instead of failing on
  undefined `get-my-property`. This alone does not establish that a device
  property was read at runtime or that a boot device works.
- Requests `0x0050A04C` and `0x00509F48` still fail with invalid instance handle;
  both client opens return zero. Undefined `boot-command` and `setenv` remain.
- Totals remain **34,176 retired instructions**, 92 interpret calls, four child,
  four peer, two open, one exit, one empty-service call, and **zero MESH CDBs**.
  Survey tolerates 103 writes at `0xFF80801C`; it is not faithful execution.
- **Strict:** first interpret succeeds, then unmapped write32 at `0xFF80801C`
  stops execution, unchanged.

Kernel boot, installation, and a runnable system remain **unverified**. Remaining
work includes valid device instances, production methods, boot services, missing
vocabulary, and understanding the strict-mode write blocker.

Evidence: `/tmp/dr2-instance-property-{build,full-suite,release,survey,strict}.log`.
Earlier conversational web citations were unsupported and are not evidence for
this report; validation above relies on local implementation, tests, and runs.
No parity destination was supplied or identified; assuming none configured, no
mirror was performed. Cross-tab messaging was unavailable. No I860 source or
media changes were made.

## Cycle 16: chosen memory instance (2026-12-10)

Implementation `efceef8` opens a real instance of the existing `/memory` package
and publishes its big-endian handle in `/chosen`'s `memory` property. Both Forth
and client property access use the same bytes and instance table. Closing that
instance through either interface removes the property and its cached address;
ordinary subsequent opens do not silently replace the chosen instance.

This is lifecycle infrastructure only. The memory package still has no allocation
methods, and no MMU package or chosen MMU handle is advertised. A valid memory
handle must not be mistaken for implemented physical-memory allocation.

Tests in `1910e57` add three cases for shared property encoding and resolution,
DR2-style chosen-handle discovery, and closure through both interfaces. Existing
capacity coverage now allows 255 additional instances: the chosen instance uses
one of the 256 slots. A missing-property test now expects only unimplemented
properties to be absent. Debug/release builds passed; the full suite passed with
**352 tests, 10 skipped, zero failures**. Homebrew deployment-target warnings remain.

The local DR2 loader text at `0x0050A7AC` reads chosen memory and MMU handles;
`$clm` at `0x0050A884` calls MMU claim before memory claim and then MMU map.
The regression fixture confirms memory resolves to package 3 while MMU remains
zero, and memory method calls still fail explicitly for lack of a provider.

Real-media runs used the same ROM/CD, 256 MiB RAM, flat boot, JIT/Ethernet off,
`-v`, 200,000 steps, and `BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** no further execution progress: **34,176 retired instructions**,
  92 interpret, four child, four peer, two open, one exit, one empty-service call,
  and **zero MESH CDBs**. Requests `0x0050A04C` and `0x00509F48` still fail with
  invalid instance handles. Both client opens return zero; `boot-command` and
  `setenv` remain undefined. Survey tolerates 103 writes at `0xFF80801C`.
- **Strict:** the first interpret succeeds, then unmapped write32 at
  `0xFF80801C` stops execution, unchanged.

Boot, installation, and a runnable OS remain **unverified**. Next work includes
MMU and memory methods, boot-device support, and the strict-mode write blocker.
Evidence: `/tmp/dr2-chosen-memory-{build,full-suite,release,survey,strict}.log`.
Earlier conversational citation IDs in this cycle were unsupported; they are not
validation evidence. No parity destination was supplied or found; assumed none
configured, with no mirroring. Cross-tab messaging was unavailable. No media or
I860 source changes were made.

## Cycle 17: shared emulated millisecond clock (2026-12-10)

Original implementation `3e4f1bc` adds `get-msecs` with an explicit clock
callback; an absent provider faults rather than inventing a clock value.
Integration `8199ecb` connects it to the same emulated-time calculation as the
client `milliseconds` service: elapsed CPU cycles divided by
`max(1, instructionsPerSecond / 1000)`, truncated to a 32-bit cell.
This is emulated time, not a host wall-clock reading. Reading it does not itself
advance guest time; host-side Forth polling remains bounded by execution budget.

Five unit tests in `54811e5` cover returned values, stack preservation, fresh
compiled/token reads, wraparound subtraction, provider faults, client isolation,
and bounded polling. Integration test `263b974` advances CPU time with `skipTime`
and verifies agreement between both interfaces before and after 32-bit wrap.
These are clock fixtures, not proof that the loader's spinner works.

Validation:

- Debug test build and release build passed.
- Full suite: **358 tests, 10 skipped, zero failures**.
- The initial integration-test edit was malformed; its declaration was repaired
  before the successful full-suite run and commit.
- Homebrew dylib deployment-target warnings remain.

Fresh real-media runs used the same ROM/CD, 256 MiB RAM, flat direct boot,
JIT/Ethernet off, `-v`, 200,000 steps, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** request `0x0050A1B4` now fails on undefined `>=`, rather than
  `get-msecs`; `2ldr-spin` remains undefined. This is progress through definition
  parsing, not verified runtime spinner execution.
- Totals remain **34,176 retired instructions**, 92 interpret calls, four child,
  four peer, two open, one exit, one empty-service call, and **zero MESH CDBs**.
  Both opens return zero; invalid instance failures remain at `0x0050A04C` and
  `0x00509F48`. Survey tolerates 103 writes at `0xFF80801C` and is not faithful
  execution.
- **Strict:** the first interpret succeeds, then unmapped write32 at
  `0xFF80801C` stops execution (exit status 2).

Boot, installation, and a runnable OS remain **unverified**. Remaining work
includes missing vocabulary, usable device instances and methods, boot services,
and the strict-mode write blocker. No media or I860 source changes were made.

Evidence: `/tmp/dr2-clock-unit.log`, `/tmp/dr2-clock-full-tests-fixed.log`,
`/tmp/dr2-clock-release.log`, `/tmp/dr2-clock-survey.log`, and
`/tmp/dr2-clock-strict.log`. Earlier conversational citation IDs were unsupported
and are retracted; this report relies on local code, tests, and measured runs.

## Cycle 18: signed comparison and spinner definition (2026-12-10)

Original implementation `d60776b` adds `>=` using signed 32-bit comparison,
returning an all-bits-set true cell or zero. It uses the existing binary-word
stack handling; no other emulator implementation was used. The signed operand
contract is specified in Oracle's *Writing FCode 3.x Programs*, FCode Dictionary,
entry `>=` (document 806-1379-10).

Five regression tests in `39e9b6d` cover 81 signed boundary pairs, equality,
canonical flags, compiled and execution-token calls, preservation of surrounding
stacks, underflow restoration, client argument ordering and isolation, and a
spinner threshold fixture. The fixture uses the loader's `2ldr-spin` definition
with replacement drawing words: it checks 110/111-millisecond thresholds,
three-stage wrap and a short interval across clock rollover, not real graphics.

Debug and release builds passed. Full suite: **363 tests, 10 skipped, zero
failures**. Homebrew dylib deployment-target warnings remain.

Before editing, a fresh survey reproduced undefined `>=` at request
`0x0050A1B4`. After the change, the same real DR2 run returns success for that
definition. Request `0x0050A2F8` now fails with **not an assignable Forth word:
spin**, rather than undefined `2ldr-spin`. This establishes definition progress,
not a working runtime spinner or OS boot.

Runs used the same ROM/CD, 256 MiB RAM, flat direct boot, JIT/Ethernet off, `-v`,
200,000 steps and `BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** unchanged **34,176 retired instructions**, 92 interpret calls,
  four peer, four child, two open, one exit, one empty-service call, and **zero
  MESH CDBs**. Both opens return zero; invalid instance failures remain.
  Survey tolerates 103 writes at `0xFF80801C` and is not faithful execution.
- **Strict:** stops at unmapped write32 `0xFF80801C`, with 47 retired
  instructions and one interpret call; exit status 2.
- Missing `boot-command`, `setenv`, `dev`, `device-end`, `boot-file`, `ms`, and
  `decode-string` remain visible in the survey.

Boot, installation, and a runnable OS remain **unverified**. Next work includes
firmware deferred hooks, device and memory/MMU methods, boot services, and the
strict-mode write blocker.

Evidence: `/tmp/dr2-ge-{before,build,tests,release,survey,strict}.log`.
Earlier conversational citation IDs in this cycle were unsupported and are
retracted. No parity destination was supplied or identified; assuming none
configured, no mirror was performed. The local `vm-bus-error` worktree was not
designated a parity target and was left untouched. Cross-tab messaging was
unavailable. No media or I860 source changes were made.

## Cycle 19: bounded string decoding and loader diagnostics (2026-12-10)

Original implementation `69151b6` adds `decode-string`. It scans guest bytes to
the first NUL, returning the remaining array and the string address/length
without copying or modifying guest memory. Each read consumes execution budget.
Correction: the earlier claim of a successful Oracle documentation lookup was
unsupported and is retracted. No retrieved external reference establishes the
string/remainder contract or NUL encoding in this cycle's evidence.
No other emulator implementation was used.

Explicit defensive policies: zero-length or unterminated input faults with -9;
the entire supplied range must have a representable 32-bit end address; missing
memory readers fault; reader errors propagate. These malformed-input policies
are implementation choices, not a claim of complete firmware compatibility.

Eight regression tests in `d978fe0` cover unaligned data, byte masking, early
termination, empty strings, remaining bytes, address bounds, compiled and token
calls, chained strings, provider failures, stack restoration, byte-by-byte budget
accounting, client result truncation, and the loader's diagnostic sequence with
fixture text.

Debug and release builds passed. Full suite: **371 tests, 10 skipped, zero
failures**. Homebrew dylib deployment-target warnings remain.

Fresh before/after real DR2 runs used the same ROM/CD, 256 MiB RAM, flat direct
boot, JIT/Ethernet off, `-v`, 200,000 steps, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`.

- **Survey:** request `0x00509EB0` previously failed on undefined
  `decode-string`; it now prints **`?no dev`** and returns success. This exposes
  the loader's failure diagnostic; it does not fix device access or establish
  successful boot.
- Totals remain **34,176 retired instructions**, 92 interpret calls, four peer,
  four child, two open, one exit, one empty-service call, and **zero MESH CDBs**.
  Survey tolerates 103 writes at `0xFF80801C` and is not faithful execution.
- **Strict:** still stops on unmapped write32 at `0xFF80801C`, after 47 retired
  instructions and one interpret call (exit status 2).

Boot, installation, and a runnable OS remain **unverified**. Device and memory/MMU
methods, boot services, firmware hooks, and the strict-mode write blocker remain
work for subsequent cycles.

Evidence: `/tmp/dr2-decode-string-{before,build,tests,release,survey,strict}.log`.
Earlier citation IDs and the claim of an actual web lookup were unsupported
and are retracted. No parity destination was specified or identified;
the tab registry was empty. Assuming none configured, no mirroring was performed.
Cross-tab messaging was unavailable. No media or I860 source changes were made.

## Cycle 20: bounded firmware delays (2026-12-10)

Original implementation `45a59f0` adds the Forth `ms` callback. It consumes an
unsigned duration in chunks of at most 100 milliseconds, charging execution
budget per chunk. Zero needs no provider; a nonzero delay without a provider
faults with -21. Provider failures propagate. Stack restoration does not undo
time already advanced before a failure.

Integration `8099598` advances CPU elapsed time through `skipTime`, using the
same cycles-per-millisecond conversion as the firmware clock. It does not call
`Machine.idle` inside the host callback: the outer `Machine.run` slice accounts
elapsed time to devices after the callback returns. Device updates are therefore
deferred to that boundary, not scheduled between delay chunks. Intermediate
device scheduling, audio continuity, and graphics fidelity are not established.

Seven unit tests (`dc1cfe5`) exercise chunk totals, zero/provider behavior,
compiled and token execution, errors and stack restoration, partial time side
effects, unsigned-duration budgeting, client isolation, and clock rollover.
Two integration tests (`7d38e2e`) exercise delays of 0, 1, 101, and 500 ms through
the firmware handler: elapsed cycles include the delay plus one host instruction,
only one instruction retires, CUDA's poll timer receives the elapsed time once,
and client/Forth clocks agree, including a rollover ending at 449 milliseconds.

Debug and release builds passed. Full suite: **380 tests, 10 skipped, zero
failures**. Homebrew dylib deployment-target warnings remain.

Release measurements used the same ROM/CD, 256 MiB RAM, flat direct boot,
JIT/Ethernet off, `-v`, 200,000 steps, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`, with a 60-second host limit.

- **Survey:** all 32 requests at `0x0050A4A0` now return success instead of
  failing on undefined `ms`. The loader still prints **`?no dev`**.
- Totals remain **34,176 retired instructions**, 92 interpret calls, four peer,
  four child, two open, one exit, one empty-service call, and **zero MESH CDBs**.
  Survey tolerates 103 writes at `0xFF80801C` and exits with status 0; this is
  diagnostic execution, not a successful boot. Reported CPU timeBase is
  684253888; no aggregate delay duration is inferred from that value.
- **Strict:** exits with status 2 on unmapped write32 at `0xFF80801C`, after
  **47 retired instructions**, one interpret call, and zero MESH CDBs.
- Remaining survey failures include invalid instance handles, `boot-command`,
  `setenv`, `dev`, nonassignable `spin`, `device-end`, and `boot-file`.

Boot, installation, and a runnable OS remain **unverified**. The delay milestone
does not resolve device access, firmware hooks, memory/MMU methods, or the
strict-mode write blocker.

Evidence: `/tmp/dr2-ms-{before,forth-build,client-build,unit,tests,release,survey,strict}.log`.
External citation IDs previously emitted for this cycle were unsupported and
are retracted; this report relies on local implementation, tests, and run logs,
not a claimed external lookup. No parity destination was supplied or identified;
the inspected tab registry was empty, so no mirroring was performed. Cross-tab
messaging was unavailable. No media or I860 source changes were made.


## Cycle 23: Forth memory methods share client RAM ownership (2026-12-10)

Package-local memory method tokens (`77bcf42`) and client wiring (`9653d29`)
connect Forth `/memory` claim/release to the existing allocator. No global
claim/release words or MMU mapping implementation were added.

Three integration tests (`0d31e5f`) cover cross-interface ownership and release,
aligned claims, flat/Mach-O image and firmware protection, and closed handles.
The existing chosen-memory test now expects stack underflow for a method call
with no allocation arguments, rather than a missing method provider. Five unit
tests (`ff0aaad`) cover conditional address consumption, callback arguments,
package-local names, underflow before callbacks, failure/context restoration,
and budget exhaustion before callbacks. These establish local implementation
behavior, not complete Open Firmware conformance.

Debug test build and release build passed. Full suite: **406 tests, 10 skipped,
zero failures**. The focused DirectBootTests suite passed all 35 tests.
Homebrew dylib deployment-target warnings remain.

Fresh release runs used the ROM/CD named above, 256 MiB RAM, flat direct boot,
JIT/Ethernet off, `-v`, 200,000 steps, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`, with a 60-second host limit.

- **Survey:** **34,304 retired instructions**, 92 interpret calls, four peer,
  four child, two open, one exit, and one empty-service call. Console still
  prints **`?no dev`**; **zero MESH CDBs**. It tolerates 103 unmapped writes at
  `0xFF80801C` and exits 0. This is diagnostic completion, not an OS boot.
- **Strict:** exits 2 on unmapped write32 `0xFF80801C`, after **47 retired
  instructions**, one interpret call, and zero MESH CDBs.
- Survey still records two invalid-instance failures, undefined `dev` and
  `device-end`, and nonassignable `spin`. There are no client claim/release
  calls in the service summary. The new tests verify memory-method operation;
  these DR2 measurements do not show additional boot progress.

Boot, installation, and a runnable OS remain **unverified**. MMU and device
support and the strict unmapped-write blocker remain unresolved. This cycle
adds no QEMU-derived code and makes no external specification-verification claim.
Earlier conversational citation IDs and claims of successful specification
lookups in this cycle were unsupported and are retracted; evidence here is
local source, tests, and execution logs only.

Evidence: `/tmp/dr2-memory-integration-tests.log`, `/tmp/dr2-memory-suite.log`,
and `/tmp/dr2-forth-memory-{build,client-build,release,survey,strict}.log`.
No parity destination was designated; the inspected `.agent/tabs/registry.json`
was `{}`, so no mirroring was performed. No media or I860 source changes were
made.

## Cycle 21: session-local boot configuration (2026-12-10)

Original implementation `5f68ff0` adds `boot-command`, `boot-file`, and `setenv`.
Defaults are `boot` and an empty file string. Reads return address/length pairs
in temporary guest string storage. Updates consume the remaining input buffer
as opaque text, trim surrounding bytes <= 32 from the value, echo the value,
and retain it for this Forth session. An empty value emits a diagnostic and
leaves the previous setting unchanged. Only these two names are supported.

Input is limited to 65,536 bytes and charged against execution budget before
mutation. Output failure prevents the update. These are tested subset policies;
this implementation does not provide persistent NVRAM, an `/options` package,
`set-default`, arbitrary configuration variables, or execution of `boot-command`.
No QEMU implementation was used.

Seven unit tests (`40d3e61`) cover defaults, session isolation, opaque text,
whitespace, compiled/token calls, empty values, invalid names, budget and length
limits, stack preservation, provider failures, and repeated temporary reads.
Client integration coverage (`4b4fb07`) checks guest-memory string contents,
result ordering, successful updates across calls, and captured console output.
Debug/release builds passed; full suite: **388 tests, 10 skipped, zero failures**.
Homebrew dylib deployment-target warnings remain.

Release measurements used the same ROM/CD, 256 MiB RAM, flat direct boot,
JIT/Ethernet off, `-v`, 200,000 steps, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`, with a 60-second host limit.

- **Survey:** `boot-command` at `0x0050A90C` now returns catch 0, length 4,
  address `0x0FF00000`; `setenv boot-command 0 bootr` at `0x0FFEFEE4` succeeds
  and echoes its value. `boot-file` at `0x0050A954` returns catch 0, length 0,
  address `0x0FF10000`. The previous undefined-word failures are gone.
- Survey retires **34,304 instructions**, up from 34,176, but still prints
  **`?no dev`** and issues **zero MESH CDBs**. Counts are 92 interpret calls,
  four child, four peer, two open, one exit, and one empty-service call.
  It tolerates 103 writes at `0xFF80801C` and exits 0; this is not faithful boot.
- **Strict:** still exits 2 at unmapped write32 `0xFF80801C`, after **47 retired
  instructions**, one interpret call, and zero MESH CDBs.
- Remaining observed survey faults: invalid instance handles, undefined `dev`,
  nonassignable `spin`, and undefined `device-end`.

Boot, installation, and a runnable OS remain **unverified**. Device access,
memory/MMU methods, firmware hooks, and the strict write blocker remain.

Evidence: `/tmp/dr2-config-{build,unit,tests,release,survey,strict}.log`; previous
comparison: `/tmp/dr2-ms-survey.log`. All external citation IDs and claims of
completed specification lookups emitted during this cycle were unsupported and
are retracted. The validation evidence here is local code, tests, and run logs,
not external specification verification. No parity destination was supplied or
identified; the tab registry was empty, so none was mirrored. Cross-tab messaging
was unavailable. No media or I860 source changes were made.

## Cycle 22: bounded client RAM ownership (2026-12-10)

Original allocator `2178963` tracks reserved and claimed real-RAM ranges.
Client integration `f6d98b9` replaces the claim cursor and no-op release with
ownership checks. Flat images reserve their loaded bytes; Mach-O images reserve
their segment extents. The allocator excludes the firmware's top-of-RAM storage
by limiting allocation to addresses below the string arena.

Fixed claims reject overlaps and out-of-range requests. Aligned claims choose
the highest fitting gap and round alignment upward to a power of two. Release
can split one owned range; requests spanning separate claims, reserved regions,
or unowned memory fail without changing ownership. Zero sizes are rejected and
live claims are capped at 1024. These are implementation policies validated by
tests, not a claim of complete firmware conformance. No QEMU code was used.

Seven allocator tests (`caa4cef`) cover overlaps, adjacency, alignment rounding,
fragmented gaps, overlapping reservations, partial release, overflow, capacity,
atomic split failure, and independent allocators. Three client tests (`bef2c40`)
cover flat/Mach-O image protection, firmware protection, guest call validation,
release/reuse, and preservation of loaded bytes.

Debug and release builds passed. Full suite: **398 tests, 10 skipped, zero
failures**. Homebrew dylib deployment-target warnings remain.

Fresh release runs used the same ROM/CD, 256 MiB RAM, flat direct boot,
JIT/Ethernet off, `-v`, 200,000 steps, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`, with a 60-second host limit.

- **Survey:** unchanged at **34,304 retired instructions**, 92 interpret calls,
  four child, four peer, two open, one exit, one empty-service call, and **zero
  MESH CDBs**. The loader still prints **`?no dev`**. Survey tolerates 103 writes
  at `0xFF80801C` and exits 0; this is not a successful boot.
- **Strict:** exits 2 on unmapped write32 `0xFF80801C`, after **47 retired
  instructions**, one interpret call, and zero MESH CDBs.
- Neither run reports a client `claim` or `release` call. The new allocator is
  exercised by fixtures, not by these DR2 runs. The loader's Forth memory/MMU
  method path is not connected to it yet.

Boot, installation, and a runnable OS remain **unverified**. This step establishes
RAM ownership infrastructure; it does not implement MMU mappings, Forth memory
methods, device access, `dev`/`device-end`, or the `spin` hook, and does not fix
the strict-mode write blocker.

Evidence: `/tmp/dr2-memory-{build,client-build,unit,tests,release,survey,strict}.log`.
All external citation IDs and claims of completed specification lookups emitted
earlier in this cycle were unsupported and are retracted. No external lookup
is evidenced; validation rests on local code, tests, and run logs. No parity
destination was supplied or identified; the inspected tab registry was empty,
so no mirroring was performed. No media or I860 source changes were made.

## Cycle 24: direct-boot compatibility scratch cell (2026-12-10)

The baseline strict run stopped at write32 `0xFF80801C` after the first client
call (exit 2). This cycle adds a four-byte, big-endian scratch cell at that
address (`1ed91f3`), installed only by direct boot (`5240f5c`). Writes retain
state, including byte and halfword updates. Neighboring and crossing accesses
remain unmapped; installation refuses conflicts and resets the existing cell
on a subsequent direct boot. Normal ROM boot does not install it.

**Compatibility assumption:** this is storage for the observed post-client-call
store, not a verified model of Apple's firmware workspace or a ROM alias. Its
hardware meaning and compatibility beyond these runs remain unverified. No
QEMU code or external implementation was used. No external specification lookup
was performed or claimed. The mapping persists for the lifetime of its bus;
only a subsequent direct boot explicitly resets it.

Five regression tests (`9cb5dfe`) cover opt-in installation, big-endian partial
and unaligned accesses, boundary/invalid-width rejection, repeat installation,
independent machines, mapping conflicts, a PowerPC store/load sequence after a
client call, and continued survey accounting for unrelated addresses.
Debug builds and release build passed; full suite: **411 tests, 10 skipped,
zero failures**. Homebrew dylib deployment-target warnings remain.

Fresh release measurements used the same G3 ROM and DR2 CD, 256 MiB RAM, flat
direct boot, JIT/Ethernet off, `-v`, 200,000 steps,
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`, and a 60-second host limit:

- **Strict now reaches 34,304 retired instructions**, rather than stopping at
  47. It exits 0 after the loader's client `exit` request.
- **Survey also reaches 34,304 instructions**, now with **zero distinct
  unmapped accesses tolerated** instead of 103 discarded stores.
- Both report interpret ×92, child ×4, peer ×4, open ×2, exit ×1 and one
  empty-service call. Both still print **`?no dev`**, with **zero MESH CDBs**.
- Both retain two invalid-instance failures, undefined `dev` and `device-end`,
  and nonassignable `spin`.

This removes the immediate strict-mode store failure through an explicit
compatibility model; it does **not** advance beyond the former survey endpoint.
**OS boot, installation, and running remain unverified.** Device access,
MMU support and remaining Forth hooks still require work.

Evidence: `/tmp/dr2-workspace-{before,bus-build,client-build,tests,release,strict,survey}.log`.
No parity folder was designated or identified; `.agent/tabs/registry.json`
was `{}`. Assumed none configured; no mirroring performed. No media or I860
source changes were made.

## Cycle 25: read-only raw boot-medium streams (2026-12-10)

Original package-local Forth read/seek adapters (`95a3dce`) and shared client
stream integration (`c93fc7b`) expose the actual boot image as `/boot-disk`,
package 5. Each open gets an independent byte position; Forth methods and client
services share that position. Close removes it. The host file is opened for
reading only. Client disk writes fail; no Forth disk-write method is provided.

Reads validate the entire guest buffer, limit each request to 1 MiB, copy only
bytes actually returned by the host, and advance by that actual count. EOF
returns zero. Invalid handles, oversized requests and out-of-RAM buffers fail.
Seek uses a 64-bit byte offset and rejects positions beyond the initial image
size. Tests include a sparse image above 4 GiB and a host file shortened after
opening, to verify high-cell handling and actual short reads without padding.

Five integration tests (`ea2a3ab`) cover bytes, shared and independent positions,
close/reopen, unsupported paths, malformed calls, buffer bounds, EOF, read-only
behavior and high-cell seeks. The tree traversal fixture now includes package 5.
Debug and release builds passed; full suite: **416 tests, 10 skipped, zero
failures**. Homebrew dylib deployment-target warnings remain.

Fresh strict and survey release runs used the same G3 ROM/DR2 CD, 256 MiB RAM,
flat direct boot, JIT/Ethernet off, `-v`, 200,000 steps, a 60-second host limit,
and `BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`:

- Both retire **34,624 instructions** and exit 0 via the loader exit path.
- Both report interpret x93, peer x5, child x5, open x2, exit x1 and one
  empty-service call. The increase from cycle 24 accompanies the extra tree node.
- Both still print **`?no dev`** and report **zero MESH CDBs**. The survey
  tolerates **zero unmapped accesses**. No client read or seek calls are reported.
- Two invalid-instance failures, undefined `dev`/`device-end` and nonassignable
  `spin` remain. These runs do not demonstrate use of the new stream methods.

This is tested raw-image access, not partition selection, filesystem loading,
MESH emulation, or kernel boot. Only the exact `/boot-disk` path is accepted:
aliases, partition suffixes and filenames are unsupported. No boot-path default
was changed. **OS boot, installation and running remain unverified.**

Evidence: `/tmp/dr2-stream-{forth-build,client-build,tests,release,strict,survey}.log`.
All conversational citation IDs and claims of completed web lookups in this
cycle were unsupported and are retracted, including the repeated claims that
a subsequent lookup had succeeded. No web tool results are available as evidence
in this session. Validation rests on local source, tests and execution logs;
this is not a specification-conformance audit. No external source code was copied.
The parity registry was empty and no parity destination was designated; none
was mirrored. No media or I860 source changes were made.

## Cycle 26: bounded read-only partition streams (2026-12-10)

Original implementation `56de190` adds `/boot-disk:N` opens, where N is a decimal
1-based Apple partition-map entry. `/boot-disk` and `/boot-disk:0` select the raw
medium. This is the direct client's explicitly limited path grammar, not a claim
of complete Open Firmware disk-label compatibility. Aliases, filenames and
filesystem loading remain unsupported; boot defaults have not changed.

`Sources/BeigeBoxCore/OpenFirmwareClient.swift:284–347` validates the selected
partition's nonzero extent against the initial host-file size before allocating
an instance. Each instance retains its own start, length and relative position.
Client and Forth reads/seeks share that state. Reads cannot cross the partition's
end, seek permits EOF but not beyond it, and actual short host reads advance by
only the bytes received. Closing discards the stream; writes remain unsupported.
The existing 1 MiB request limit and guest RAM-buffer validation remain in force.

Four regression tests in `Tests/BeigeBoxCoreTests/DirectBootTests.swift:587–687`
(commit `d93747a`) check relative data access across both interfaces, a sentinel
beyond the partition boundary, EOF/failed seeks, independent partition/raw
positions, close/reopen, read-only behavior, malformed/missing selectors, invalid
partition extents, and host truncation after opening. The old short fixture's
partition remains rejected because its declared extent exceeds its file size.

Debug and release builds passed. Full suite: **420 tests, 10 skipped, zero
failures**. Build output still includes Sendable-related diagnostics and Homebrew
dylib deployment-target warnings.

Fresh strict and survey release runs used the same G3 ROM/DR2 CD, 256 MiB RAM,
flat direct boot, JIT/Ethernet off, `-v`, 200,000 steps, a 60-second host limit,
and `BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`. Both commands exited 0:

- Both retire **34,624 instructions**, still print **`?no dev`**, and report
  **zero MESH CDBs**. Survey reports **zero tolerated unmapped accesses**.
- Both report interpret x93, peer x5, child x5, open x2, exit x1 and one empty
  service. No client read/seek calls were reported.
- Two invalid-instance faults and the `dev`, `spin`, and `device-end` failures
  remain. There is no measured loader progress from the new partition streams.

**Boot, installation and running remain unverified.** The next work still needs
to connect the loader's boot-device selection to an implemented stream, provide
filesystem loading, and address the missing MMU/Forth hooks. This cycle supplies
bounded partition I/O infrastructure, not those missing pieces.

Evidence: `/tmp/dr2-partition-{build,tests,release,strict,survey}.log`. No external
code was copied or web conformance audit performed. `.agent/tabs/registry.json`
contained `{}`; no parity destination was supplied in the task. Assumed none
configured and performed no mirroring. No media or I860 source changes were made.

## Cycle 27: DR2 opens the boot medium (2026-12-10)

`Forth` accepts an initial session-local boot-file string while retaining an empty
standalone default (`Sources/BeigeBoxCore/Forth.swift:53–59`, `2f7e291`). The direct
client seeds `/boot-disk,` (`Sources/BeigeBoxCore/OpenFirmwareClient.swift:64`,
`194385c` followed by `566c3e8`). Explicit `setenv boot-file` still overrides it.
No partition or kernel filename is guessed, and no guest instruction is patched.
This is a direct-loader compatibility default, not a general firmware boot policy.

The initial bare `/boot-disk` experiment reached 34,880 instructions but still
passed length zero to open-dev. Local decoding of the supplied loader's PowerPC
instructions at 0x00501DBC–0x00501E60 showed its backward scan for a comma, followed
by device/filename separation. A trailing comma retains the device prefix and
supplies an empty filename. With that delimiter, the unmodified loader now passes
length 10 and receives live instance 0x00010001, then executes `to bIH`.

Tests in `Tests/BeigeBoxCoreTests/DirectBootTests.swift:312–378` update the exact
configuration expectation and add two regressions: split the default at its comma,
open/read the real fixture bytes through Forth, and confirm an explicit override
does not leak into the next direct-boot session (`58d21f7`). Existing standalone
Forth configuration tests retain the empty default. Debug test compilation and
release builds passed; full suite: **422 tests, 10 skipped, zero failures**.
Homebrew dylib deployment-target warnings remain.

Strict and survey release runs used the same G3 ROM/DR2 CD, 256 MiB RAM, flat direct
boot, JIT/Ethernet off, `-v`, 200,000 steps, a 60-second host limit, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`. Both commands exited 0:

- Both retire **90,368 instructions**, versus cycle 26's 34,624.
- Both report interpret x34, peer x5, child x5, open x2, exit x1. The previous
  empty-service call is absent. The stream is opened through Forth, not client open.
- The loader now submits its sector-read sequence twice. Each fails at undefined
  `erase`, before its seek/read methods execute. A later diagnostic fails at
  undefined `bounds`. The previous invalid-instance, `dev`, `spin` and
  `device-end` failures remain.
- Both still print **`?no dev`**, report **zero MESH CDBs**, and exit the loader.
  Survey reports **zero tolerated unmapped accesses**.

This is measured boot-device-selection progress, not demonstrated sector I/O or
kernel boot. **OS boot, installation and running remain unverified.** The next
concrete step is the missing Forth operations in the sector-read sequence, starting
with `erase`; MMU, filesystem and other firmware requirements remain unresolved.

Evidence: `/tmp/dr2-selection-{forth-build,client-build,release,config-test,tests}.log`,
`/tmp/dr2-selection-strict.log` (bare path), and
`/tmp/dr2-selection-delimiter-{build,strict,survey}.log` (final path). The loader was
read locally and decoded with Homebrew LLVM; no QEMU or other implementation code
was copied. No external specification audit was performed. `.agent/tabs/registry.json`
was `{}` and no parity destination was supplied; assumed none configured and did
not mirror. No tracked media or I860 source changes were made.

## Cycle 28: sector-read Forth primitives (2026-12-10)

Implemented original `um*`, `bounds`, and `erase` in
`Sources/BeigeBoxCore/Forth.swift:230–250` (`496ae99`). Multiplication produces
low then high 32-bit cells; bounds produces the wrapping end address then start.
Erase validates the entire 32-bit address range before writing, accepts an empty
range without a writer, and charges execution budget before each byte write.
Provider errors propagate; completed memory writes are not rolled back.

Eight primitive regressions cover arithmetic/result order, wrapping, exact erase
bytes, empty ranges, address overflow, missing providers, underflow, provider
faults, budget exhaustion and stack recovery
(`Tests/BeigeBoxCoreTests/ForthSectorTests.swift:4–99`, `51ac86a`). Initial test
expectations incorrectly used stack order instead of top-first client result
order; corrected tests pass without changing the implementation.

One direct-client regression executes the measured DR2 sector-read sequence using
a real temporary medium, checks all 512 bytes at sector 4, then checks erased zeros
at EOF with adjacent sentinels intact
(`Tests/BeigeBoxCoreTests/DirectBootTests.swift:366–386`, `53ed30f`). Its spinner is
explicitly a no-op fixture and its method wrapper drops method status just as the
observed loader wrapper does. This tests disk I/O, not display animation or OS boot.
A malformed insertion was fixed before the successful test build.

Debug build, targeted tests, full suite and release build passed: **431 tests,
10 skipped, zero failures**. Release output retains Sendable-pointer diagnostics
and Homebrew dylib deployment-target warnings.

Strict and survey release measurements used the G3 ROM and DR2 CD named at the top
of this document, 256 MiB RAM, flat direct boot, JIT/Ethernet off, `-v`, 200,000
steps, a 60-second host limit, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`. Both commands exited 0:

- Both report **91,328 instructions**, versus cycle 27's 90,368.
- Thirteen sector-sequence calls at 0x00509FB4 return catch-result zero: sector 1
  twice, sectors 2 through 11, then sector 15 (0xF). This is newly successful Forth
  execution; the wrapper discards read/seek status, so the log alone is not a
  byte-for-byte verification of every actual-media transfer.
- Client calls: interpret x45, child x5, peer x5, open x2, exit x1, and one empty
  service name reported unimplemented.
- The previous `erase` and `bounds` undefined-word failures are absent. A later
  diagnostic now reaches **compile-only Forth word: do**. The two invalid-instance
  failures and the `dev`, `spin`, `device-end` failures remain.
- Both still print **`?no dev`** and report **zero MESH CDBs**. Survey reports
  **zero tolerated unmapped accesses**. Host-backed Forth disk access is not MESH
  controller execution.

**Boot, installation and running remain unverified.** Next investigate the
loader's post-partition-scan failure and sector-15 addressing, alongside the
remaining MMU/instance and Forth gaps; a zero catch result is not kernel boot.

Evidence: `/tmp/dr2-sector-build.log`,
`/tmp/dr2-sector-primitives-tests-fixed.log`, `/tmp/dr2-sector-integration-fixed.log`,
`/tmp/dr2-sector-full-tests.log`, `/tmp/dr2-sector-release.log`, and
`/tmp/dr2-sector-{strict,survey}.log`.
No QEMU implementation code was used. Both conversational claims of web glossary
retrieval and all accompanying citation IDs were unsupported and are retracted;
no external specification audit was performed this cycle.
`.agent/tabs/registry.json` was `{}`; no parity destination was supplied. Assumed
none configured and performed no mirroring. No tracked media or I860 source
changes were made.

## Cycle 29: reveal the disk-label diagnostic (2026-12-10)

Enabled temporary compilation of top-level `do` and `?do`, using the existing
counted-loop executor and stopping compilation at the matching outer `loop`
(`Sources/BeigeBoxCore/Forth.swift:439–442,598–655`, `ef98541`). Nested conditionals
and loops retain their existing control matching. Unmatched top-level `loop` and
`leave` remain errors. This is an original extension for observed loader input,
not a claim of complete firmware or Forth conformance.

The supplied DR2 medium contains this diagnostic at loader offset 0xB144
(image byte offset 295876 * 512 + 0xB144):

```
200 bounds do i c@ ?dup 0= if leave then dup 0A = if drop cr else emit then loop
```

Five new tests cover temporary-loop continuation, conditional entry, wrapping,
nesting, leave, malformed-input rejection before body execution, budget/fault
unwinding, client stack isolation, and the exact diagnostic with a synthetic
NUL-terminated string (`Tests/BeigeBoxCoreTests/ForthLoopTests.swift:69–132`,
`1b0ddf6`). The diagnostic fixture verifies newline conversion and no reads after
NUL. The old expectation that standalone `do`/`?do` are compile-only errors was
replaced by malformed-control coverage; `loop`/`leave` retain that expectation.

Debug/release builds passed. Targeted loop suite: **14 tests, zero failures**.
Full suite: **436 tests, 10 skipped, zero failures**. Build output still includes
unused-result, Sendable-pointer and dylib deployment-target diagnostics.

Strict and survey release runs used the same G3 ROM/DR2 CD, 256 MiB RAM, flat direct
boot, JIT/Ethernet off, `-v`, 200,000 steps, a 60-second host timeout, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`. Both exited 0 and now print:

```
Rhapsody Kernel Loader <16:33:44 980413>
0 bootr
bad disk label magic
?no dev
```

Both still retire **91,328 instructions**, with interpret x45, peer/child x5,
open x2, exit x1 and one unimplemented empty service. Both report zero MESH CDBs;
survey tolerates zero unmapped accesses. The compile-only `do` failure is gone;
the two invalid-instance failures and `dev`, `spin`, `device-end` failures remain.
This is diagnostic visibility, not increased loader execution or a boot fix.

**OS boot, installation and running remain unverified.** The newly visible
`bad disk label magic` is the next concrete investigation target: verify the
loader's selected partition/base and bytes used for its label check. The message
alone does not establish whether the problem is media, addressing or emulation.
Remaining MMU/instance and Forth requirements are also unresolved.

Evidence: `/tmp/dr2-temploop-{build,tests,full-tests,release,strict,survey}.log`.
No QEMU implementation was used. Both conversational claims of web verification
and their citation IDs were unsupported and are retracted. No external
specification audit was performed this cycle.
Parity registry `.agent/tabs/registry.json` was `{}` and no destination was
supplied; assumed none configured and performed no mirroring. No tracked media
or I860 source changes were made.

## Cycle 30: trace the disk-label read (2026-12-10)

Added diagnostics through the existing optional client logger, without changing
stream selection or media contents (`81918b1`,
`Sources/BeigeBoxCore/OpenFirmwareClient.swift:312–365`). Open reports stream base
and extent; seek reports relative and absolute positions; read reports guest
address, requested/actual byte counts and at most 16 leading bytes. Rejected
operations and EOF are distinguished. Prefix formatting occurs only with a logger.

Two regressions verify raw and partition-relative offsets across client/Forth
calls, bounded prefixes, actual guest bytes, short reads, EOF and rejected
operations that preserve position (`ea7245b`,
`Tests/BeigeBoxCoreTests/DirectBootTests.swift:686–737`). Logs do not enter the guest
console. Debug/release builds passed; full suite: **438 tests, 10 skipped, zero
failures**. Existing compiler and dylib deployment-target warnings remain.

Strict and survey release runs used the G3 ROM/DR2 CD, 256 MiB RAM, flat direct
boot, JIT/Ethernet off, `-v`, 200,000 steps, a 60-second host timeout, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`. Both exited 0. The new evidence:

- `/boot-disk` opens handle 0x10001 with base 0 and size 678,135,808 bytes.
- All 13 observed reads return 512 actual bytes. The map reads use absolute
  sectors 1 twice, then 2 through 11, into guest address 0x0FFEF924.
- The final read seeks to **absolute byte 7,680 (raw sector 15)** and transfers
  512 bytes to guest address 0x00F01800. Its logged 16-byte prefix is all zero.
- A separate read-only Python comparison checked every logged prefix and count
  against the source image for both runs. All 26 records matched. Reading raw
  sector 15 directly confirmed that all 512 bytes are zero.
- APM entry 10 is `Apple_Rhapsody_UFS`, starting at sector 296,388 with 1,028,096
  blocks. Its relative sector 0 (absolute byte 151,750,656) starts with
  `646C5633000121710000000052686170`; relative sector 15 (absolute byte
  151,758,336) starts with `646C5633000485D30000000052686170`.

This establishes that the final observed read is of the raw medium's zero-filled
sector, not either of those partition-relative locations. It does not establish
why the loader selected that address, nor prove all bytes of every guest transfer.
The next step is to trace its partition-selection/base calculation before changing
boot defaults or adding an offset; no speculative sector remapping was added.

Both runs remain at **91,328 instructions**, print **bad disk label magic** then
**?no dev**, and report zero MESH CDBs. Survey tolerates zero unmapped accesses.
Client calls remain interpret x45, peer/child x5, open x2, exit x1 and one empty
service. **OS boot, installation and running remain unverified.** This cycle
improves measured I/O evidence, not boot progress; MMU/instance and other Forth
requirements remain unresolved.

Evidence: `/tmp/dr2-label-{build,tests,full-tests,release,strict,survey}.log` and the
read-only image comparison's tool output. No external implementation or QEMU code
was copied; no external specification audit was performed.
Parity registry `.agent/tabs/registry.json` was `{}` and no destination was
supplied; assumed none configured and performed no mirroring. No tracked media
or I860 source changes were made.

## Cycle 31: let DR2 select its UFS partition (2026-12-10)

The bounded, opt-in loader trace (`8d9f1bc`,
`Tests/BeigeBoxCoreTests/DR2PartitionTraceTests.swift:7–65`) establishes why the
previous default read raw sector 15. It runs the local CD without modifying it,
steps the processor to the disk-label check, and compares three boot-file values:

| boot-file | parsed partition | final absolute label sector | magic |
| --- | ---: | ---: | --- |
| `/boot-disk,` | 0 | 15 | 0 |
| `/boot-disk:10,` | 16 | 31 | 0 |
| `/boot-disk:a,` | 10 | 296403 | 646C5633 |

DR2 parses the suffix in hexadecimal, stores it at guest 0x544870, and removes
it before `open-dev`: all three paths open `/boot-disk` with stream start 0.
The read routine at 0x500A6C uses a nonzero partition number to read the APM
entry, cache its start at 0x537130 (0x537134 is the cached partition index,
not the base), then add that start to the requested sector at 0x500B18.
For entry 10 this adds 296388 to 15. The test verifies the actual guest label
word at 0x508188 and the sector argument immediately after the addition.
The separate comparison against `Apple_Rhapsody_FFS` at 0x500F10 is not reached
on any of these three paths; its mismatch with the image's UFS type is not the
cause of the observed failure. These conclusions come from local instruction
inspection and execution, not an external source/specification audit.

The correction (`d095485`, `Sources/BeigeBoxCore/OpenFirmwareClient.swift:94–99`)
selects the first `Apple_Rhapsody_UFS` entry and formats its index in hexadecimal
in the Forth boot-file default. Media without that entry retain `/boot-disk,`.
This makes the DR2 default `/boot-disk:a,`; it does not rebase raw disk streams
or change their existing decimal direct-open syntax. A generated ten-entry APM
fixture verifies the default and raw-medium access (`4e8d366`,
`Tests/BeigeBoxCoreTests/DirectBootTests.swift:338–366`). Existing no-UFS fallback
and configuration-update tests also pass. Multiple-UFS selection and other
loader revisions have not been validated.

Debug and release builds passed. Full suite with the opt-in trace enabled:
**440 tests, 10 skipped, zero failures**. Without the local-media environment
variable the new trace test skips. Existing dylib deployment-target warnings
remain. Two temporary fixture compile errors (an insertion-tool-mangled
function declaration and an incorrect helper call) were corrected before commit.

Strict and survey release runs used the v3 G3 ROM, DR2 CD, 256 MiB RAM, flat
boot, JIT/Ethernet off, `-v`, 200000 attempted steps, a 60-second host timeout,
and `BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`. Both exit 0 at the budget:

- The disk-label read now seeks to byte **151758336** (sector 296403), returns
  512 bytes, and begins `646C5633000485D30000000052686170`.
- The loader passes the label check and prints **Loading kernel and preparing
  it...**, followed by **Unrecognized binary format: 00000000**.
- The next read is byte **152078336** (sector 297028), also 512 bytes. A direct
  source-image read confirms that entire sector is zero. All 30 logged counts
  and prefixes across both runs match the source image.
- Both retire **65137** instructions and end at PC **0x00000700**, with
  **134863 program exceptions**. This is an exception loop, not a successful
  client exit or a kernel boot. The earlier 91328 retired-instruction count
  must not be treated as a comparable measure of progress.
- Both report zero MESH CDBs; survey tolerates zero unmapped accesses.

This is verified progress past disk-label validation, **not OS boot, install,
or run success**. Next trace the filename/filesystem path and the sector-297028
read that supplies the zero binary header; do not invent a replacement offset.
MMU/instance and other Forth gaps remain outside this cycle's correction.
Evidence: `/tmp/dr2-selection-{regression2,full-tests,release,strict,survey}.log`,
the bounded test, and the read-only source-image comparison output.
No QEMU or other emulator implementation was copied; no tracked media changed.
Parity registry `.agent/tabs/registry.json` was `{}`; no parity destination was
supplied, so none was assumed configured and no mirroring was performed.

## Cycle 32: request the named kernel through UFS (2026-12-10)

The new read-only local-media regression (`86a932f`,
`Tests/BeigeBoxCoreTests/DR2KernelTraceTests.swift:6–72`) compares an empty
filename with `mach_kernel` after the same `/boot-disk:a,` prefix. Both paths
reach the label code with their respective filename intact. The empty name
reproduces the sector-297028 zero header, the unrecognized-binary message,
and the first program exception at PC 0 (vector 0x700, status 0x80000).

With `mach_kernel`, the loader instead reads 8192 bytes at byte 152086528,
then continues through filesystem reads to byte **278087680**. At **992452
retired instructions**, after **19 disk reads**, guest buffer 0x00F03800
starts with **FEEDFACE 00000012**: the PowerPC Mach-O header. The regression
compares all **8192 guest bytes** with a separate read-only source-image read,
not just a logged prefix, and asserts that no CPU exception occurred before
that header. Each case has a five-million-step bound; the local-media test
skips unless `BEIGEBOX_DR2_TRACE_IMAGE` is supplied. It does not bundle media.

The default correction (`68a4272`,
`Sources/BeigeBoxCore/OpenFirmwareClient.swift:94–100`) supplies
`/boot-disk:<hex-UFS-index>,mach_kernel` when an Apple_Rhapsody_UFS partition
exists. No-UFS media retain `/boot-disk,`. Firmware stream addressing is
unchanged. The generated-media fixture now checks the named default
(`d26e48f`, `Tests/BeigeBoxCoreTests/DirectBootTests.swift:338–366`); existing
fallback/configuration tests pass. This is a boot-configuration correction,
not a new host filesystem implementation or a Forth interpreter shortcut:
the loaded DR2 program performs the filesystem lookup.

Debug and release builds passed. Full suite with both local-media traces
enabled: **441 tests, 10 skipped, zero failures**. The direct-boot subset
passed all 55 tests. Existing dylib deployment-target warnings remain.

Release measurements used the v3 G3 ROM, DR2 CD, 256 MiB RAM, flat direct
boot, JIT/Ethernet off, `-v`, and
`BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0`:

- Strict and survey runs of **50 million attempted steps** both retire all
  50 million instructions with no exceptions, ending at loader PC 0x005088A8.
  Console output reports the kernel's Mach-O segments and entry **0x123730**,
  opens `/usr/standalone/ppc/sarld`, reports its segments, and opens several
  driver configuration files. One IONDRV Default.table open fails; subsequent
  named NDRV files are opened. These are loader observations, not kernel boot.
- Both runs make **339 disk reads**. A read-only comparison of all logged
  actual counts and 16-byte prefixes against the CD passes for both runs.
- Extended strict and survey runs of **200 million attempted steps** both
  retire **197966894** instructions and end at PC **0x0000302C**, MSR 0x1000.
  The client reports **nextprop unimplemented x26041**, getprop x26040,
  interpret x457, peer x16, child x15 and open x2. The extended strict console
  includes **Device Tree too big!** and **LoaderLongJmp (... 1)**. It reports
  2033105 instruction-storage exceptions and one program exception; survey
  reports the same counts. The strict extended run's 339 read counts/prefixes
  also match the CD. No additional disk progress is demonstrated by extending
  the budget.
- Both budgets report zero MESH CDBs. Both survey runs tolerate zero unmapped
  accesses. The loader prints `boot args = ''` despite the host `-v` argument;
  argument propagation is not established by these runs.

The next concrete investigation is the missing **nextprop** client service
and the loader's device-tree serialization failure. The observed call count
and diagnostic make that a candidate, not a proven complete explanation.
**Kernel execution, OS boot, installation and running remain unverified.**
Do not equate the loader's segment messages with a successful kernel handoff.

Evidence: `/tmp/dr2-kernel-{regression,fixture-tests,full-tests,release,strict,
survey,extended,extended-survey}.log` and the source-image comparison output.
No external implementation or QEMU code was copied; no external specification
audit was performed. No tracked media was modified. The parity registry was
`{}` and no destination was supplied; assumed none configured, so no mirroring
was performed.

## Cycle 33: enumerate properties through the client interface (2026-12-10)

Original `nextprop` implementation: `80c0399`,
`Sources/BeigeBoxCore/OpenFirmwareClient.swift:424–448`. It enumerates the
existing package property names in sorted order, accepts either a null pointer
or an empty string to start, and writes terminated names. End-of-list writes
an empty string and returns 0; an invalid previous name writes an empty string
and returns -1. Malformed argument/result counts, unreadable previous names,
and destinations without 32 bytes of RAM fail the client call without writing
the service result or destination. Invalid package handles return -1 and an
empty destination. The current property names all fit the standard buffer.

The IEEE 1275-1994 primary specification, printed page 65 (PDF index 64),
nextprop under 6.3.2.2, was retrieved at cycle end from the Mac Attic reference
archive (`files.mac-attic.com/downloads/reference/open-firmware/IEEE_Standard_for_Boot_Firmware.pdf`).
Its definition confirms the 32-byte buffer, null-pointer/empty-string start,
terminated output, and -1/0/1 results. Implementation preceded retrieval and
was checked afterward. All earlier unsupported retrieval claims and citation
IDs are retracted. This checks nextprop only, not full firmware compliance.
No QEMU or other external implementation was copied.

Generated-media regressions (`ac47dc0`,
`Tests/BeigeBoxCoreTests/DirectBootTests.swift:60–137`) cover all five packages,
getproplen consistency, in-place previous/output aliasing, end termination,
null previous, invalid names/handles, the exact RAM boundary, malformed
counts, unterminated names, and preservation of result/destination sentinels.
The direct-boot subset passes all 58 tests.

The opt-in local-media regression (`ff9f1f3`,
`Tests/BeigeBoxCoreTests/DR2KernelTraceTests.swift:7–36`) has a 200-million-step
bound and verifies the loader's device-tree size/handoff messages, absence of
the prior overflow/longjmp messages, and the exact service counts. It uses
read-only local media selected by BEIGEBOX_DR2_TRACE_IMAGE, not bundled media.
It stops in 10000-step chunks; the observed first exception is vector 0x400
at PC **0x0012373C**, status **0x40000000**. The printed snapshot has
**42769982 retired instructions**, PC 0x3CE0. The handoff message alone is not
proof of successful kernel startup; this regression does not assert OS boot.

Debug and release builds pass. Final full suite with local-media traces:
**445 tests, 10 skipped, zero failures**. Existing dylib deployment-target
warnings remain. Release strict/survey measurements use the v3 G3 ROM, DR2 CD,
256 MiB RAM, flat direct boot, JIT/Ethernet off, host -v, and
BEIGEBOX_FAST=1 BEIGEBOX_OF_PRETEND_INTERPRET=0, for 200 million attempted steps:

- Both report **nextprop x18**, **getprop x13**, interpret x457, peer x20,
  child x20 and open x2, with no unimplemented nextprop report.
- Both print **DeviceTree base=0x0029B1FC, length=624 bytes** and **Call kernel!**.
  This replaces the prior Device Tree too big!/LoaderLongJmp failure.
- Both end with **197785475 retired instructions**, PC **0x302C**, MSR 0x1000,
  and **2214525 instruction-storage exceptions**. No program exception is
  reported. Both have zero MESH CDBs; survey tolerates zero unmapped accesses.
- The loader still prints empty boot arguments despite the host -v option.

Next investigate the first instruction-storage exception at **0x12373C**,
including the handoff's translation state and instruction mapping, rather
than extending the exception-loop budget. Kernel startup, OS boot,
installation and running remain unverified.

Evidence: `/tmp/dr2-nextprop-{build,tests,release,full-tests,trace,final-tests,
strict,survey}.log`. No tracked media was changed. The parity registry was
`{}` and no destination was supplied; assumed none configured and did not
mirror.

## Cycle 34: isolate the kernel-entry translation fault (2026-12-10)

Two bounded, opt-in local-media regressions now distinguish the actual handoff
from a test-only identity-mapping experiment. Commits: `529fbd2`, `6c36a11`,
`743239b`; `Tests/BeigeBoxCoreTests/DR2KernelTraceTests.swift:7–81`.
Each runs 42 million steps in a batch and at most two million additional
single steps, stopping on the first exception. Media remain read-only.

The unmodified direct-boot path executes at the kernel entry, not merely the
loader's handoff message. The observed sequence is:

| PC | Instruction word | MSR before instruction | r0 before instruction |
| --- | --- | --- | --- |
| 0x123730 | 0x38001030 | 0 | 0x123730 |
| 0x123734 | 0x7C0004AC | 0 | 0x1030 |
| 0x123738 | 0x7C000124 | 0 | 0x1030 |
| 0x12373C | 0x4C00012C in physical RAM; fetch faults | 0x1030 | 0x1030 |

At entry, r3 is 0x29B000, r4 is 0xA and r5 is zero. The first exception is
ISI vector **0x400**, return PC **0x12373C**, status **0x40000000**, after
**42768741 retired instructions**. The regression asserts that MSR is 0x1030,
SDR1 is zero, and all IBAT, DBAT and segment registers are zero at this fault.
The translation enable bits and invalidation behavior are defined in
`Sources/BeigeBoxCore/PowerPC750.swift:18–21,52–55`; the fetch translation path
and no-page fault are in `PowerPC750+MMU.swift:64–81,89–133`.
`OpenFirmwareClient.swift:269–281` starts the loader in real mode and does not
install mappings there. Thus the measured failure is enabling translation
without a usable mapping at this address, not failure to reach the entry.

The counterfactual test installs IBAT0 and DBAT0 upper/lower words
**0x1FFE/2**, leaving the remaining BAT words zero, before running the loader.
Under the current MMU implementation this supplies supervisor read/write
identity translation over the fixture's 256 MiB RAM. It reaches **0x123740**,
past the original failing fetch, then encounters a different first exception:
program vector **0x700**, PC **0x123BC0**, status **0x80000**, after
**43020956 retired instructions**. The physical word at that PC is
**0x00123C00**. MSR remains 0x1030 and the diagnostic BATs are unchanged.
The test asserts the successor fault; why execution reaches that word remains
unresolved. No claim is made that it represents a missing CPU instruction.

This experiment isolates the immediate mapping dependency, but does not prove
the correct firmware mapping contract. No production firmware or CPU behavior
was changed, and no identity mapping was enabled by default. Next establish
the intended loader/kernel mapping contract and trace the control flow into
0x123BC0 in the diagnostic case before selecting a production correction.

Debug/release builds pass. All four local kernel trace tests pass. Final full
suite with BEIGEBOX_DR2_TRACE_IMAGE: **447 tests, 10 skipped, zero failures**.
An insertion tool mangled a test declaration during development; it was
repaired before successful testing and commit. The measurements above are
bounded test runs with a zero-filled ROM, not fresh release strict/survey
measurements. Production boot behavior is unchanged by this cycle.

Evidence: `/tmp/dr2-handoff-{trace,identity-fixed,regressions,build,release,
full-tests}.log`. No external code or QEMU implementation was copied and no
external specification verification was performed this cycle. No tracked
media changed. Registry remained `{}`; no parity destinations were supplied,
so none were assumed and no mirroring was performed. Kernel entry execution
is now observed, but successful kernel initialization, OS boot, installation
and running remain unverified.

## Cycle 35: explain the diagnostic successor fault (2026-12-10)

The identity-BAT experiment now checks the origin of its program exception,
rather than treating the final word as an unsupported opcode. Changes are
limited to the bounded local-media regression and this report. Commits:
`7484e1c`, `acfbf2e`, `630f306`, `4852346`;
`Tests/BeigeBoxCoreTests/DR2KernelTraceTests.swift:49–135`.

At kernel entry the physical word at 0x123BC0 is **0x7D295A14**, not the
eventual **0x00123C00**. The first observed call into 0x123B78 comes from
0x91E0C, with LR 0x91E10, r3 0x70 and stack pointer 0x1DBC40. The routine's
first dispatch takes this measured path:

- At 0x123BA4 the load from 0x23EC28 yields zero.
- At 0x123BC4 the load from 0x1E02EC yields **0x123B78**, the same routine's
  entry address. At 0x123BD0 the instruction word is 0x4E800021, LR is
  0x123B78 and r3 is zero. Execution re-enters 0x123B78 with LR 0x123BD4.
- The regression observes **11778 entries** and **11777 recursive calls**.
  Each subsequent entry has a stack pointer exactly **64 bytes** below the
  preceding entry. It checks the dispatch table word and selector on each
  recursive call, not just their final values.
- At PC **0x123B80**, instruction 0x9421FFC0, the stack pointer changes from
  **0x123C00** to **0x123BC0**. That guest store changes the watched code word
  from **0x7D295A14** to **0x00123C00**. The regression asserts the writer PC,
  both values, and both stack pointers; exactly one watched mutation occurs.
- Execution subsequently falls through to the corrupted word at 0x123BC0
  and raises the already measured program exception. Thus this diagnostic
  successor is recursive dispatch exhausting the stack into kernel text,
  not evidence that the original instruction is unimplemented.

Trace retention is bounded to the last 32 instructions plus at most 64
instructions from the first call. A temporary stack-transition print recorded
11857 transitions during investigation; that verbose print was removed before
the final regression commit. No guest bytes or production mapping policy were
patched to bypass the fault.

Next trace the selection/initialization of the dispatch entry at 0x1E02EC and
the selector at 0x23EC28, including the kernel's platform discovery inputs.
Their intended meanings and why this path selects itself have not yet been
established. The original production ISI at 0x12373C still requires a justified
firmware mapping contract; this diagnostic does not supply that contract.

Debug and release builds pass. Full suite with BEIGEBOX_DR2_TRACE_IMAGE:
**447 tests, 10 skipped, zero failures**. These are bounded zero-ROM test
measurements under test-only identity BATs, not new production strict/survey
results. Production boot behavior is unchanged. Successful kernel
initialization, OS boot, installation and running remain unverified.

Evidence: `/tmp/dr2-successor-{trace,writer,stack,recursion,build,release,
full-tests}.log`. No external implementation was copied, no external
specification verification was performed and no tracked media was changed.
The parity registry was `{}`; assumed no destinations configured and performed
no mirroring.

## Cycle 36: isolate unsupported-machine panic before recursion (2026-12-10)

The bounded dispatch-initialization regression now stops after the second
entry into 0x123B78, before recursive stack corruption. Commits: `1ffb9c5`,
`5e306d8`, `c442f66`, `048c9e1`;
`Tests/BeigeBoxCoreTests/DR2KernelTraceTests.swift:7–106`.
It uses the same zero-ROM, 256 MiB fixture and test-only identity BATs;
production mappings and guest media are unchanged.

At kernel entry, selector 0x23EC28 is already zero and dispatch word
0x1E02EC already contains 0x123B78. Per-step reads observe no changes to
either word from entry through the first recursive call. Exactly two watched
D-form accesses occur in that interval. This does not establish the intended
dispatch initialization contract.

Before recursion, observed property queries are `compatible`, then `model`.
The comparison routine at 0x6974 receives a zero input pointer for each of
these names, in order: `AAPL,6100`, `AAPL,7100`, `AAPL,8100`, `AAPL,7300`,
`AAPL,7500`, `AAPL,8500`, `AAPL,9500`, `AAPL,9700`, `AAPL,Gossamer`,
`AAPL,PowerBook1998`, `AAPL,e407`, `AAPL,3400-2400`, `AAPL,3500`.
Observed return PCs span 0x1A92F0–0x1A9470. The regression asserts the
complete name sequence and zero comparison inputs.

At 0x1A9488, r3 points to `Unsupported machine\n`. The later call at
0x91B5C supplies `panic: Unsupported machine\n`. Both strings, including
their trailing newline, are asserted. Thus the recursive output path follows
an unsupported-machine panic in this diagnostic execution; it is not evidence
of a missing original CPU opcode. The bounded trace stops at **42773645
retired instructions**, with no CPU exception.

Debug and release builds pass. Full suite with BEIGEBOX_DR2_TRACE_IMAGE:
**448 tests, 10 skipped, zero failures**. During development, the panic
expectation initially omitted its newline, and throwing reads inside a
short-circuit expression failed compilation. Both were corrected before the
successful full run and final regression commit.

Evidence: `/tmp/dr2-dispatch-{models,state,state-fixed,build,release,
full-tests}.log`. No external specification verification or implementation
copying was performed. No production mapping change or media patch was made.
No parity destinations were supplied; no mirroring was performed.

Next investigate a justified platform identity, including the observed
`AAPL,Gossamer` comparison, without assuming that a matching name establishes
hardware compatibility. Separately establish the firmware mapping contract
for the original production ISI at 0x12373C. Kernel initialization, OS boot,
installation and running remain unverified.

## Cycle 37: distinguish compatible from model and expose the I/O-base blocker (2026-12-10)

Commit `55ba542` adds two bounded local-media counterfactuals in
`Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:6–116`. They intercept
only root `nextprop`, `getproplen` and `getprop` responses to append one
property containing the terminated string `AAPL,Gossamer`; the real loader
serializes it. The production firmware tree and mappings are unchanged.
Both tests retain diagnostic IBAT0/DBAT0 words 0x1FFE/2, run 42 million
instructions followed by at most two million single steps, and stop on the
second dispatch entry at 0x123B78, before stack corruption.

The first experiment supplied `model` alone. It did **not** bypass platform
rejection. An investigative tree dump confirmed a root property at 0x29B27C,
length 14 at 0x29B29C, and `AAPL,Gossamer` at 0x29B2A0. The model lookup
returned 1 at 0x1A9278, and r4 held 0x29B2A0 at 0x1A92DC. Nevertheless,
the later comparison inputs remained zero and execution reached
`panic: Unsupported machine\n`. Thus simply adding the production `model`
property is not a demonstrated correction. Why this path uses a zero
comparison input is not established by these measurements.

Supplying `compatible` instead changes the measured outcome:

- Comparison inputs contain `AAPL,Gossamer`; the comparison sequence ends
  at that name rather than continuing to the four later machine names.
- Execution does not visit the unsupported-machine panic call at 0x1A9488.
- Observed property-name comparisons include `compatible`, `model`, then
  `clock-frequency`.
- The next captured formatted panic is exactly
  `panic: Uhmmm.. I can't get this machine's io base address\n`.
- It reaches the second recursive dispatch entry after **42778117 retired
  instructions**, without a CPU exception. The model-only control reaches
  that stopping point after **42774366**, with the original panic.

The regressions assert one injected property read each, no CI interception
error, the comparison inputs and final compared name, the expected presence
or absence of the unsupported-machine call, both exact panic strings, two
dispatch entries and no CPU exception. The temporary tree dump was removed;
retained trace output is bounded to 32 instructions and 32 property names.
An earlier compatible experiment ran through recursive stack corruption to
a program exception; the final regression stops before that destructive
guest behavior and checks the preceding panic instead.

Debug/release builds pass. Full suite with BEIGEBOX_DR2_TRACE_IMAGE:
**450 tests, 10 skipped, zero failures**. Evidence:
`/tmp/dr2-gossamer-{trace,tree,compatible,pair,final-build,release,full-tests}.log`.
No QEMU or other external implementation was copied, no external specification
verification was performed, and no media bytes were changed. The parity
registry is `{}`; assumed no destinations configured and performed no mirror.

Next trace the Gossamer branch's I/O-base lookup and its expected device-tree
node/property before selecting a production platform description. Matching
`compatible` proves this branch is taken, not that the emulated hardware is
fully compatible. The original production kernel-entry mapping fault remains
unresolved. These counterfactuals do not establish successful kernel
initialization, OS boot, installation or running.

## Cycle 38: establish the DBDMA discovery and address-property fallback (2026-12-10)

Commit `819f915` extends the original local-media diagnostic in
`Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:14–185` with a third
case: a synthetic root child whose `name` and `device_type` are both `dbdma`,
with no address properties. The CI interceptor exposes handle 6 after the
existing boot-disk node; the actual loader enumerates and serializes it.
Root `compatible=AAPL,Gossamer` and test-only identity BATs remain prerequisites.
No production firmware, mappings, guest instructions or media are modified.

The trace distinguishes two causes of the same I/O-base panic:

- Without the synthetic node, the call at **0x1A84A4** searches for property
  `device_type` with value `dbdma`. Observed value comparisons are `memory`
  and `block`; the search returns **0xFFFFFFFF** at **0x1A84A8**. Neither
  address-property lookup is reached before the panic.
- With the node, value comparisons are `memory`, `block`, then `dbdma`.
  The search returns **1** and writes the serialized node pointer
  **0x29B49C** to the output slot at stack pointer + 0x38.
- The call at **0x1A84C4** then requests **`AAPL,address`** on that node.
  It returns **0xFFFFFFFF** at **0x1A84C8**. The fallback call at
  **0x1A84F0** requests **`assigned-addresses`** on the same node and returns
  **0xFFFFFFFF** at **0x1A84F4**.
- Both failures lead to the panic call at **0x1A8510**, with text
  `Uhmmm.. I can't get this machine's io base address\n`. The final test
  asserts the formatted panic and stops at the second recursive dispatch
  entry, after **42781263 retired instructions**, without a CPU exception.

Assertions cover the search arguments, compared device types, search return,
nonzero output node, both property names and return codes, identical lookup
node pointers, and exactly the two serialized synthetic properties. Existing
compatible-only and model-only controls still pass. Broad investigative call
prints were removed; the retained instruction tail remains bounded to 32.

This establishes the requested node discriminator and property fallback, not
the required address encoding or correct physical base. Next test a justified
address property and trace its consumption, including whether any offset is
applied, before introducing a production device-tree description. The original
production kernel-entry ISI and the later recursive panic output remain
unresolved; successful OS boot, installation and running are not verified.

Debug/release builds pass. Full local-media suite: **451 tests, 10 skipped,
zero failures**. The release linker warns that the host gettext library was
built for a newer macOS than the package deployment target; the build succeeds.
Evidence: `/tmp/dr2-io-{build,trace,node-build,node,regression-build,regressions,
release,full-tests}.log`. No external implementation was copied and no external
specification verification was performed. Registry `{}` supplied no parity
destinations; assumed none configured and performed no mirroring.

## Cycle 39: verify address-cell consumption and propagation (2026-12-10)

Commit `768e736` adds two local-media address-property cases to
`Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift`. The existing synthetic
DBDMA node supplies either `AAPL,address` or `assigned-addresses`, through the
CI interceptor and actual loader serialization. These are deliberately
distinct sentinel values, **not proposed physical hardware addresses**.
Production firmware, mappings and guest media remain unchanged.

The successful lookup's output pointer and byte length are checked, and every
returned byte is compared with the injected big-endian payload
(`DR2PlatformIdentityTests.swift:157–165`). The measured consumption is:

- A four-byte `AAPL,address` containing **0x12340000** returns success (1).
  The fallback `assigned-addresses` lookup is not reached. At the return to
  caller PC **0x1A805C**, r3 contains **0x12340000**.
- With `AAPL,address` absent, a 20-byte `assigned-addresses` payload contains
  five distinct words: **0x12340000, 0x23450000, 0x34560000, 0x45670000,
  0x56780000**. The first lookup returns 0xFFFFFFFF and the fallback returns
  1. The trace executes word **0x80690008** at **0x1A8500** and returns
  **0x34560000**, the third cell, in r3 at **0x1A805C**.
- For both cases the selected value is copied unchanged into **0x25AA78**
  and **0x25AA7C**. No address adjustment is observed between the selected
  property cell and these stored values. The assertions cover the lookup
  sequence, return codes, returned value and both stored words
  (`DR2PlatformIdentityTests.swift:208–215`).

Both runs then reach call PC **0x1A857C** with search arguments **`name`**
and **`hammerhead`**, which the regression asserts before stopping
(`DR2PlatformIdentityTests.swift:132–139,210–215`). They stop after
**42778015** retired instructions for `AAPL,address` and **42778270** for
`assigned-addresses`, with no CPU exception, captured panic or recursive
console-dispatch entry. The test does not continue into hardware access using
the sentinel addresses. It therefore demonstrates consumption and propagation,
not a usable MMIO mapping or a complete platform-property encoding.

All five platform-identity cases pass, including the three previous controls.
Debug/release builds pass; full local-media suite: **453 tests, 10 skipped,
zero failures**. The existing host gettext deployment-target linker warning
remains nonfatal. Evidence: `/tmp/dr2-address-{build,trace,regression-build,
regressions,final-build,release,full-tests}.log`. Temporary per-instruction
address prints were removed; the retained tail remains bounded to 32 entries.

Next establish the actual emulated I/O base and follow the `hammerhead`
lookup before choosing production firmware properties. The sentinel experiment
does not establish the physical base, PCI configuration, or firmware mapping
contract. The original production kernel-entry translation fault remains;
successful kernel initialization, OS boot, installation and running are still
unverified. No external implementation was copied, no external specification
verification was performed and no media was changed. Registry `{}` supplies
no parity destinations; assumed none configured and performed no mirroring.

## Cycle 40: optional controller searches and DMA offset (2026-12-10)

Commit `60fe7b0` adds a bounded local-media regression continuing past
`name=hammerhead`. The test-only compatible identity, synthetic DBDMA node,
sentinel `AAPL,address`, and diagnostic identity BATs remain counterfactual;
production firmware, mappings, hardware configuration and media are unchanged.

The lookup sequence is captured and asserted in
`Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:143–158,249–256`:

- Missing `hammerhead` returns **0xFFFFFFFF** at **0x1A8580**.
- **name=fatman** at **0x1A8598** also returns **0xFFFFFFFF** at **0x1A859C**;
  the caller receives zero at **0x1A8078**.
- **device_type=open-pic** at **0x1A8628** returns **0xFFFFFFFF** at
  **0x1A862C**; the caller receives zero at **0x1A8080**.
- **device_type=dbdma** at **0x1A86B4** succeeds with return value 1 at
  **0x1A86B8**.
- At **0x1A86D4**, the kernel requests **reg** on the same serialized DBDMA
  node used for the I/O-base lookup. Missing `reg` returns **0xFFFFFFFF** at
  **0x1A86D8**.

Missing hammerhead/fatman and open-pic therefore do not themselves stop this
fixture. The next observed blocker is the exact message
`panic: Uhmmm.. I can't get this machine's dma offset\n`. The regression checks
it and stops at the second recursive console-dispatch entry without a CPU
exception (`DR2PlatformIdentityTests.swift:209–225,256`). The exploratory run
retired 42,786,198 instructions. Temporary successor prints were removed; the
instruction tail remains bounded to 32 entries (lines 140–142).

Debug/release builds pass. Full local-media suite: **454 tests, 10 skipped,
zero failures**, including all six platform-identity cases. Evidence:
`/tmp/dr2-cycle40-build.log`, `/tmp/dr2-cycle40-release.log`, and
`/tmp/dr2-cycle40-tests.log`. Exploration: `/tmp/dr2-hammerhead-trace2.log`;
that run exposed the old no-panic expectation before assertions were updated.
Release Sendable and host-library deployment-target warnings were nonfatal.

Next establish DBDMA `reg` consumption and the actual emulated I/O base before
choosing production properties. Sentinel addresses are not hardware proposals.
The original kernel-entry mapping fault remains unresolved; OS boot,
installation and running remain unverified. No external implementation was
copied or external specification verification performed. Registry `{}` supplies
no parity destinations; assumed none configured and performed no mirroring.

## Cycle 41: DBDMA register offset and base addition (2026-12-10)

Commit `29d2f08` adds two local-media regressions supplying a test-only DBDMA
`reg` payload with distinct big-endian cells **0x12000, 0x23000, 0x34000**.
One uses `AAPL,address`; the other uses the `assigned-addresses` fallback.
These remain diagnostic sentinel values, not proposed hardware configuration.

The successful `reg` lookup at **0x1A86D8** supplies a pointer and 12-byte
length; the test verifies every returned byte
(`Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:178–191`). The trace
loads the first cell at **0x1A86E4** (instruction **0x80690000**) and returns
**0x12000** in r3 at **0x1A8088**. The caller adds the selected I/O base at
**0x1A808C** and stores the sum at **0x25AA8C**. Assertions cover the returned
offset, combined register value, and stored word (lines 158–165,273–284):

- `AAPL,address`: **0x12340000 + 0x12000 = 0x12352000**.
- `assigned-addresses`: **0x34560000 + 0x12000 = 0x34572000**.

Both cases bypass the missing-DMA-offset panic and reach
**device_type=escc** at **0x1A875C**, where they stop before executing the
search. No CPU exception, captured panic or recursive console-dispatch entry
occurs (lines 256–260,283,295–296). This establishes cell consumption and
base-relative arithmetic for this payload, not a complete `reg` schema,
valid MMIO mapping, or functional DMA. The previous missing-reg panic remains
covered by its control case.

Debug/release builds pass. All eight platform-identity tests pass; full
local-media suite: **456 tests, 10 skipped, zero failures**. Logs:
`/tmp/dr2-cycle41-trace.log`, `/tmp/dr2-cycle41-regressions.log`,
`/tmp/dr2-cycle41-final-build.log`, `/tmp/dr2-cycle41-release.log`, and
`/tmp/dr2-cycle41-full-tests.log`. The release build's host gettext
 deployment-target warning remains nonfatal.

Next follow the ESCC lookup and establish real hardware addresses before
choosing production device-tree properties. Production firmware, mappings and
guest media were not changed. The original kernel-entry mapping fault remains
unresolved; OS boot, installation and running remain unverified. No external
implementation was copied or external specification verification performed.
Registry `{}` supplied no parity destinations; assumed none configured, so
no mirroring was performed.

## Cycle 42: ESCC presence gate and fixed serial offset (2026-12-10)

Commit `9445826` adds two bounded local-media regressions: absent ESCC and a
synthetic ESCC node supplying only `device_type` and `name`. The real loader
serializes these test-only properties; production firmware, mappings and media
remain unchanged.

The observed behavior is captured in
`Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:198–205,307–313,354–368`:

- Without ESCC, the `device_type=escc` search returns **0xFFFFFFFF** at
  **0x1A8760**. The kernel emits
  `panic: Uhmmm.. I can't get this machine's serial offset\n`.
- Supplying the ESCC node changes that result to **1**. No ESCC `reg` payload
  is supplied or required on this path: instructions **0x3C600001** at
  **0x1A877C** and **0x60632000** at **0x1A8780** construct the constant
  **0x12000**. The caller receives that offset at **0x1A8098**, adds the
  selected I/O base, and stores **0x12352000** at **0x25AAA0** for the
  diagnostic base **0x12340000**. Assertions cover the instruction words,
  returned offset, sum and stored value. The property-query list stays
  `compatible`, `model`, `clock-frequency`, `AAPL,address`, `reg`.
- With ESCC present, execution continues to **name=mesh** at **0x1A87D4**.
  Missing MESH returns **0xFFFFFFFF** at **0x1A87D8** and causes
  `panic: Uhmmm.. I can't get this machine's scsi internal offset\n`.

Both cases stop at the second recursive console-dispatch entry, with no CPU
exception. Temporary per-instruction ESCC prints were removed; the retained
instruction tail stays bounded to 32 entries (lines 195–197,293–308).
The serial offset is a measured kernel constant, not a new hardware-model
claim. These tests do not establish functional serial I/O or usable MMIO.

Debug and release builds pass. Full local-media suite: **458 tests, 10 skipped,
zero failures**, including both new ESCC cases. Evidence:
`/tmp/dr2-cycle42-final-build.log`, `/tmp/dr2-cycle42-release.log`, and
`/tmp/dr2-cycle42-full-tests.log`. Exploratory traces are in
`/tmp/dr2-cycle42-escc.log` and `/tmp/dr2-cycle42-node.log`; each exposed an
incorrect provisional panic expectation before the final assertions were set.
Host-library deployment-target warnings remain nonfatal.

Next establish the MESH lookup/property requirements and actual hardware bases.
The original production kernel-entry mapping fault remains unresolved;
OS boot, installation and running remain unverified. No external implementation
was copied or external specification verification performed. Registry `{}`
supplied no parity destinations; assumed none configured, so no mirroring
was performed.

## Cycle 43: MESH register cells and base-relative addresses (2026-12-10)

Commit `87aab48` adds two local-media regressions: a synthetic MESH node with
only `name=mesh`, and the same node with a 12-byte `reg` payload containing
big-endian sentinel cells **0x45000, 0x56000, 0x67000**. These are diagnostic
values, not proposed physical addresses or a complete hardware `reg` schema.
Production firmware, mappings and guest media remain unchanged.

The observations are captured in
`Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:244–267,378–384,441–455`:

- A present MESH node without `reg` passes the name search, but the property
  lookup at **0x1A87F4** returns **0xFFFFFFFF** at **0x1A87F8** and still
  produces `panic: Uhmmm.. I can't get this machine's scsi internal offset\n`.
- With `reg`, that lookup succeeds. The exploratory trace loads its first
  cell at **0x1A8804** (instruction **0x80690000**). The caller receives
  **0x45000** at **0x1A80A8**, adds the selected I/O base, and stores
  **0x12385000** at **0x25AAA4** for the sentinel base **0x12340000**.
- The kernel searches **name=mesh** again at **0x1A887C** and requests `reg`
  on the same serialized node at **0x1A889C**. The trace loads the third cell
  at **0x1A88AC** (instruction **0x80690008**). The caller receives **0x67000**
  at **0x1A80B8**, adds the base, and stores **0x123A7000** at **0x25AAA8**.
- Both successful property lookups return 1; the regression checks their
  lengths and every payload byte, both offsets, both sums and both stored
  words. The next search is **name=53c94** at **0x1A8924**, where the final
  regression stops before executing the search.

The successful payload case has no captured panic, CPU exception or recursive
console dispatch. The missing-property case stops at the second recursive
console-dispatch entry. Temporary per-instruction prints were removed; the
retained tail remains bounded to 32 entries (lines 241–243,365–384).

Debug/release builds pass. Full local-media suite: **460 tests, 10 skipped,
zero failures**, including both new MESH cases. Evidence:
`/tmp/dr2-cycle43-final-build.log`, `/tmp/dr2-cycle43-release.log`, and
`/tmp/dr2-cycle43-full-tests.log`. Exploration is retained in
`/tmp/dr2-cycle43-trace.log`; the successful payload initially exposed the
old panic/stop expectations, which were replaced with the measured assertions.
The host gettext deployment-target warning remains nonfatal.

Next follow `53c94` discovery and establish actual hardware bases before
choosing production properties. Functional SCSI, OS boot, installation and
running remain unverified; the original production kernel-entry mapping fault
is unresolved. No external implementation was copied or external specification
verification performed. Registry `{}` supplies no parity destinations; assumed
none configured, so no mirroring was performed.

## Cycle 44: absent 53c94 and audio discovery (2026-12-10)

Commit `9f2bec0` adds a bounded local-media regression continuing after the
MESH successor search. No production firmware, mappings or media are changed.
The test retains diagnostic identity BATs and sentinel I/O addresses; it does
not demonstrate a production boot.

Evidence in `Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:254–268,288–295,407–412,484–493`:

- The `name=53c94` search at **0x1A8924** returns **0xFFFFFFFF** at
  **0x1A8928**. Its helper returns offset **0** to the caller at **0x1A80C8**.
- The caller nevertheless adds the selected I/O base. At **0x1A80D0**, the
  regression checks instruction **0x907D0038**, its effective destination
  **0x25AAAC**, and the value **0x12340000** subsequently stored there.
  Thus absence does not produce a null stored address in this fixture.
- Execution continues to **device_type=davbus** at **0x1A89B4**, then
  **device_type=sound** at **0x1A89D0**. Both searches return **0xFFFFFFFF**
  at **0x1A89B8** and **0x1A89D4**, respectively.
- The next captured panic is
  `panic: Uhmmm.. I can't get this machine's audio offset\n`.
  The test stops on the second recursive console dispatch with no CPU
  exception, rather than running out its instruction budget.

The exploratory run initially failed the previous no-panic/early-stop
expectations; final assertions encode the observed successor behavior.
Temporary instruction prints were removed. The existing MESH test still stops
before `53c94`, while the new case explicitly opts into following it
(lines 50–62,288–295,456).

Debug/release builds passed. Full local-media suite: **461 tests, 10 skipped,
zero failures**; all 13 platform-identity tests passed. Logs:
`/tmp/dr2-cycle44-trace.log`, `/tmp/dr2-cycle44-final-build.log`,
`/tmp/dr2-cycle44-release.log`, `/tmp/dr2-cycle44-full-tests.log`.
Compiler warnings and host-library deployment-target warnings were nonfatal.

Next investigate the audio node/property requirements. Actual hardware bases,
the original production mapping fault, functional SCSI, and verified OS
boot/install/run remain unresolved. No external implementation was copied.
Registry `{}` provides no parity destinations; assumed none configured, so no
mirroring was performed.

## Cycle 45: audio register consumption and floppy discovery (2026-12-10)

Commit `ac8411c` adds three local-media regressions: `davbus` without `reg`,
`davbus` with `reg`, and the fallback `sound` node with `reg`. Synthetic package
9 is a root child after MESH; the real loader serializes its test-only
properties. Production firmware, mappings, guest instructions and media are
unchanged. The diagnostic BATs and sentinel addresses are not a boot fix.

Evidence in `Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:58–75,106–146,306–335,489–493,572–591`:

- A present `device_type=davbus` succeeds immediately and skips the `sound`
  search. With only `name` and `device_type`, its `reg` lookup at **0x1A89F0**
  returns **0xFFFFFFFF** at **0x1A89F4** and still produces the audio-offset
  panic. No audio offset returns to the caller in that case.
- With `reg`, both the direct `davbus` path and the fallback `sound` path
  consume the first big-endian cell. The sentinel payload is
  **0x78000, 0x89000, 0x9A000**; the regression checks its full length/bytes
  and the serialized node passed into the property lookup.
- The load at **0x1A8A00** is **0x80690000**. The caller receives **0x78000**
  at **0x1A80D8**, adds I/O base **0x12340000**, and stores **0x123B8000**
  at **0x25AAB0**. The store at **0x1A80E0**, instruction **0x907D003C**,
  its effective address and the resulting RAM word are checked.
- Both successful audio cases proceed to `AAPL,connector=floppy` at
  **0x1A8A80**, then `AAPL,connector=swim` at **0x1A8A9C**. Each search
  returns **0xFFFFFFFF** at **0x1A8A84** and **0x1A8AA0**, respectively.
  The next panic is `panic: Uhmmm.. I can't get this machine's floppy offset\n`.

All three cases stop on the second recursive console dispatch without a CPU
exception. Temporary exploratory instruction prints were removed; the retained
tail remains bounded to 32 entries. The first run exposed the previous audio
search/panic expectations, which were replaced with the measured assertions.

Debug/release builds passed. Full local-media suite: **464 tests, 10 skipped,
zero failures**, including all 16 platform-identity tests. Evidence:
`/tmp/dr2-cycle45-trace.log`, `/tmp/dr2-cycle45-final-build.log`,
`/tmp/dr2-cycle45-release.log`, `/tmp/dr2-cycle45-full-tests.log`.
Compiler and host-library deployment-target warnings remain nonfatal.

Next investigate the floppy connector/property requirements. Actual hardware
bases, the original production mapping fault, functional storage and verified
OS boot/install/run remain unresolved. No external implementation was copied
or external specification verification performed. Registry `{}` supplies no
parity destinations; assumed none configured, so no mirroring was performed.

## Cycle 46: floppy register consumption and VIA discovery (2026-12-10)

Commit `b1f957b` adds three local-media regressions: `AAPL,connector=floppy`
without `reg`, the same connector with `reg`, and fallback connector `swim`
with `reg`. Synthetic package 10 follows audio package 9 as a root child.
The real loader serializes the properties; production firmware, mappings,
guest instructions and media remain unchanged.

Evidence in `Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:70–88,124–164,360–395,579–583,677–703`:

- A present `floppy` connector skips the `swim` search. Without `reg`, its
  lookup at **0x1A8ABC** returns **0xFFFFFFFF** at **0x1A8AC0** and the
  floppy-offset panic persists.
- Both register-bearing connectors consume the first big-endian cell from
  sentinel payload **0xAB000, 0xBC000, 0xCD000**. The regression checks the
  serialized package, property name, complete payload and length.
- The load at **0x1A8ACC** is **0x80690000**. The caller receives offset
  **0xAB000** at **0x1A80E8**, adds base **0x12340000**, and stores
  **0x123EB000** at **0x25AAB4**. The store instruction **0x907D0040** at
  **0x1A80F0**, effective destination and resulting RAM word are checked.
- Next comes `AAPL,connector=ethernet` at **0x1A8B48**, returning
  **0xFFFFFFFF** at **0x1A8B4C**. Its helper returns offset zero at
  **0x1A80F8**; the caller adds the I/O base and stores **0x12340000** at
  **0x25AAB8** (instruction **0x907D0044** at **0x1A8100**).
- Execution then searches `device_type=cuda` at **0x1A8BDC** and
  `device_type=pmu` at **0x1A8C0C**. Both return **0xFFFFFFFF** at
  **0x1A8BE0** and **0x1A8C10**. The next captured panic is
  `panic: Uhmmm.. I can't get this machine's via offset\n`.

All three cases stop on the second recursive console dispatch without a CPU
exception. Temporary per-instruction prints were removed; the retained tail
remains bounded to 32 entries. Initial exploratory failures reflected the old
floppy-search and panic expectations; final assertions match the observed paths.

Debug/release builds passed. Full local-media suite: **467 tests, 10 skipped,
zero failures**, including all 19 platform-identity cases. Logs:
`/tmp/dr2-cycle46-trace.log`, `/tmp/dr2-cycle46-final-build.log`,
`/tmp/dr2-cycle46-release.log`, `/tmp/dr2-cycle46-full-tests.log`.
Compiler and host-library deployment-target warnings remain nonfatal.

Next investigate CUDA/PMU properties and VIA offset consumption. The diagnostic
identity BATs and sentinel addresses are not production hardware contracts;
actual bases, the original mapping fault, functional storage and verified OS
boot/install/run remain unresolved. No external implementation was copied or
external specification verification performed. Registry `{}` supplies no parity
destinations; assumed none configured, so no mirroring was performed.

## Cycle 47: CUDA/PMU VIA offsets and absent NVRAM (2026-12-10)

Commit `052d50c` adds three local-media regressions: CUDA without `reg`,
CUDA with `reg`, and PMU with `reg`. Synthetic package 11 follows floppy
package 10 as a root child, supplying `device_type`, `name` and optional
`reg`. Production firmware, guest media, instruction semantics and mappings
are unchanged; this remains a CI-boundary diagnostic, not a boot solution.

Evidence in `Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:82–101,143–182,396–454,670–678,792–820`:

- DR2 searches both `device_type=cuda` and `device_type=pmu`, including the
  PMU search when CUDA is present. The selected controller stores **0** for
  CUDA or **1** for PMU at **0x25AA50**, checked against the store instruction
  and destination at **0x1A8BF0** / **0x1A8C20**.
- CUDA without `reg` still produces the VIA-offset panic. Its property
  lookup at **0x1A8C44** returns **0xFFFFFFFF** at **0x1A8C48**; no VIA
  offset reaches the caller. The test stops on second recursive dispatch.
- Both register-bearing controllers consume the first big-endian cell of
  sentinel payload **0xDE000, 0xEF000, 0xF1000**. Tests check the selected
  package, property name, complete serialized payload and byte length.
- Load **0x80690000** at **0x1A8C54** supplies offset **0xDE000** to the
  caller at **0x1A8108**. Adding sentinel I/O base **0x12340000** yields
  **0x1241E000**, stored at **0x25AABC** by **0x907D0048** at **0x1A8110**.
  The effective destination and stored RAM word are asserted.
- Two subsequent `device_type=nvram` searches, at **0x1A8CD0** and
  **0x1A8D5C**, return **0xFFFFFFFF**. Both helpers return offset zero;
  the caller adds the I/O base and stores **0x12340000** at **0x25AAC0**
  and **0x25AAC4**. Register cases stop at **0x1A8134**, after these stores,
  with no panic or CPU exception.

The exploratory run continued past offset discovery and encountered CPU
exceptions with deliberately unmapped sentinel addresses. Final regressions
are explicitly bounded before that hardware-access phase; they do not hide
an exception or claim working hardware. Fault/client-exit stops now report
those reasons rather than the misleading default `budget`. Temporary broad
instruction prints were removed; the existing 32-entry tail remains.

Debug and release builds passed. Full local-media suite: **470 tests,
10 skipped, zero failures**. The three targeted VIA tests also passed.
Logs: `/tmp/dr2-cycle47-trace.log`, `/tmp/dr2-cycle47-final-targeted.log`,
`/tmp/dr2-cycle47-final-build.log`, `/tmp/dr2-cycle47-release.log`,
`/tmp/dr2-cycle47-full-tests.log`. Compiler and host-library deployment-target
warnings remain nonfatal.

Next follow ATA discovery after **0x1A8134** and establish actual hardware
bases before promoting diagnostic tree properties to production. Original
mapping, functional storage, and verified OS boot/install/run remain
unresolved. No external implementation copied or external specification
verification performed. Registry `{}` supplies no parity destinations;
assumed none configured, so no mirroring was performed.

## Cycle 48: IDE/ATA discovery and channel offsets (2026-12-10)

Commit `c52ec55` adds five local-media regressions: absent ATA-family node,
IDE without `reg`, and register-bearing `ide`, `ata`, and `ATA` nodes.
Synthetic root child package 12 follows CUDA package 11. The real loader
serializes `device_type`, `name`, and optional `reg`; no production tree,
mapping, guest instructions or media bytes were changed.

Evidence: `Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:94–125,173–212,460–519,920–945`.

- The helper at **0x1A8DC8** runs twice, with arguments **0** and **1**.
  It searches `device_type=ide`, then `ata`, then `ATA`, stopping the
  search sequence at the first present type. Search call sites are
  **0x1A8DF0**, **0x1A8E98**, and **0x1A8F04**.
- An absent node returns zero for both offsets. A present IDE node without
  `reg` also returns zero twice, without searching the other type names
  and without a panic in the bounded run.
- Each register-bearing case looks up `reg` twice on the same serialized
  package. The regression checks the full 24-byte big-endian payload and
  length, lookup results, and first-cell loads (**0x81690000**) at
  **0x1A8E20**, **0x1A8EC8**, or **0x1A8F34**, respectively.
- With distinct sentinel cells beginning **R = 0x123000**, observed offsets
  for arguments 0 and 1 differ by the exact type string:

  | device_type | Argument 0 | Argument 1 |
  | --- | --- | --- |
  | `ide` | R | R + 0x1000 |
  | `ata` | R - 0x1000 | R |
  | `ATA` | R | 0 |

  These are Gossamer fixture observations, not a claim about all machines.
  The IDE path's machine discriminator is checked as **0x1FE** at
  **0x1A8E2C**; no alternate-machine behavior was tested.
- The caller adds I/O base **0x12340000** to both returned offsets,
  including zero. Stores **0x907D0054** at **0x1A8144** and **0x907D0058**
  at **0x1A8158** write **0x25AAC8** and **0x25AACC**. Both effective
  destinations and final RAM words are asserted.

All five cases stop at **0x1A815C**, immediately after both stores, with
no captured panic or CPU exception. Temporary instruction prints were
removed. These deliberately unmapped sentinel bases are not usable hardware
addresses, and the tests do not verify disk I/O or an OS boot.

Debug/release builds passed. Full local-media suite: **475 tests, 10 skipped,
zero failures**; the five targeted ATA tests also passed. Logs:
`/tmp/dr2-cycle48-trace.log`, `/tmp/dr2-cycle48-targeted.log`,
`/tmp/dr2-cycle48-final-build.log`, `/tmp/dr2-cycle48-release.log`,
`/tmp/dr2-cycle48-full-tests.log`. Existing compiler and host-library
 deployment-target warnings remain nonfatal.

Next establish actual hardware bases and follow platform initialization
beyond **0x1A815C** without treating sentinel addresses as MMIO. Production
mapping, functional storage, and verified OS boot/install/run remain
unresolved. No external implementation copied or external specification
verification performed. Registry `{}` has no parity destinations; assumed
none configured, so no mirroring was performed.

## Cycle 49: kernel BAT window and first serial MMIO write (2026-12-10)

Commit `9b1a3d2` adds two local-media regressions that continue beyond ATA
initialization using the existing Heathrow device model. They allocate BAR0
and enable PCI memory decoding only in the test fixture. Register offsets
come from the emulator, not an external implementation or a measured reset:
DBDMA 0x8000, MESH 0x10000 with DMA 0x8000, sound 0x14000, floppy
0x15000, VIA 0x16000, and IDE channels 0x20000/0x21000.

Evidence: `Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:114–134,157–189,394–416,499–506,802–829`;
`Sources/BeigeBoxCore/HeathrowIO.swift:91–135,176–217`;
`Sources/BeigeBoxCore/Machine.swift:66–74`.

- Both cases start with diagnostic RAM identity BATs and a small identity
  DBAT for the selected Heathrow aperture. By the serial access, guest
  execution has replaced the DBAT array with
  `[0x1FFE,0x12,0xF0001FFE,0xF000003A,0,0,0,0]`.
- With BAR0 and `AAPL,address` at **0x80800000**, instruction **0x7CA321AE**
  at **0x11E010** faults: vector **0x300**, DAR **0x80812000**, DSISR
  **0x42000000**. PCI routing still claims the serial address, but no
  Heathrow write reaches the bus hook. This isolates translation from PCI
  decoding rather than misidentifying the failure as absent SCC hardware.
- With the diagnostic allocation moved to **0xF3000000**, inside the
  guest-installed BAT window, the same instruction writes byte **9** to
  **0xF3012000**. The regression stops at **0x11E014**, checks exactly one
  observed Heathrow write, no CPU exception or panic, and no accesses to
  Heathrow's unmodeled scratch ranges. The existing compact SCC decode
  handles this address (`HeathrowIO.swift:205–207`).

Both cases retain all earlier discovery assertions. The positive case is
only the first serial register write, not completed serial initialization,
CUDA startup, disk I/O, or an OS boot. A preliminary longer run reached
44 million retired instructions without a fault, with its final trace in
0x11DC64–0x11DC7C; its purpose and termination were not established. The
committed regression instead uses the explicit first-write boundary.

Debug/release builds passed. Full local-media suite: **477 tests, 10 skipped,
zero failures**. After changing the new hook to capture the machine
unowned, the debug build and both targeted tests passed again. Logs:
`/tmp/dr2-cycle49-{final-build,release,full-tests,final-targeted}.log`;
explorations: `/tmp/dr2-cycle49-{trace,inspect,window}.log`.
Compiler Sendable and host-library deployment-target warnings remain.

Next follow serial initialization and its delay loop, then the subsequent
hardware accesses using the kernel-compatible allocation. Initial firmware
RAM mapping, production device-tree integration, missing NVRAM/ethernet
properties, functional storage, and OS boot/install/run remain unresolved.
No production code, guest instructions or media were modified; no external
implementation copied. Registry `{}` has no configured parity folders;
assumed no mirroring was required.

## Cycle 50: serial initialization and the counted delay (2026-12-10)

Commit `ea499c2` adds a local-media regression that follows the first SCC
write through serial initialization, retaining the diagnostic BAR allocation
0xF3000000 and synthetic device tree. No production firmware, guest
instructions, counters, or media bytes were changed.

Evidence: `Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:122–139,412–419,508–520,815–865`.

- The loop at **0x11DC64–0x11DC7C** executes **1,000,000** iterations.
  On reaching **0x11DC80**, its stack counter at r1+0x38 is **1,000,000**.
  The regression checks all seven loop instruction words and lets the
  emulator execute every iteration rather than skipping or patching it.
  The earlier short trace was not evidence of an infinite loop.
- The kernel performs **70 byte writes** through the existing SCC MMIO
  decode: **36** at **0xF3012000** and **34** at **0xF3012002**. The test
  checks every address, width and value, not only a count. The initial
  writes are 9 and 0xC0; the following two 34-byte sequences differ at
  their second byte (0x40 versus 0x80).
- It sets the word at **0x1CF1E0** to **1**, then reaches **0x11DD54**,
  the boundary before the function's epilogue. There is no captured CPU
  exception, panic, client exit, or unmodeled Heathrow access. The bounded
  exploration reached this boundary at **49,836,001 retired instructions**.

This verifies the initialization register sequence, not functional serial
transmission, reception, or interrupts. The new test has a 25-million-step
post-first-write budget and asserts the exact endpoint, so exhaustion or
an early fault cannot masquerade as successful initialization. An initial
20-million-instruction continuation reached PC 0x6334 with the same 70
writes and no captured fault; that later code was not analyzed here.

Debug/release builds passed. Three targeted serial/Heathrow regressions
passed. Full local-media suite: **478 tests, 10 skipped, zero failures**.
Logs: `/tmp/dr2-cycle50-{final-build,release,targeted,full-tests}.log`;
explorations: `/tmp/dr2-cycle50-{serial,bounded}.log`. An initial diagnostic
print failed compilation because RegisterFile is not a Sequence; it was
corrected and the temporary prints were removed before committing.

Next follow the serial routine's return and subsequent kernel startup.
Production firmware mapping and device-tree integration, functional storage,
and verified OS boot/install/run remain unresolved. No external
implementation copied. Registry `{}` lists no parity destinations;
assumed no mirroring was required.

## Cycle 51: post-serial banner, memory setup and hardware stores (2026-12-10)

Commit `0ab627a` adds `testLocalGossamerPostSerialStartupTrace`. It continues
from the verified serial boundary using the same synthetic Gossamer packages
and diagnostic 0xF3000000 allocation. Production firmware, guest instructions
and media remain unchanged; no external implementation was copied.

Evidence: `Tests/BeigeBoxCoreTests/DR2PlatformIdentityTests.swift:126–143,1035–1074`.

The bounded continuation stops immediately after the ninth additional
Heathrow store, at **0x1ABC10**, rather than overshooting in a 1000-instruction
batch. The targeted run reached **89,415,485 retired instructions**. Assertions
check the endpoint, all write PCs/addresses/widths/values, and absence of
captured exception, panic, client exit and unmodeled Heathrow access.

| Store PC | Address | Width | Value |
| --- | --- | --- | --- |
| 0x1ABB74 | 0xF3000024 | 4 | 0 |
| 0x1ABB7C | 0xF3000014 | 4 | 0 |
| 0x1ABB8C | 0xF3000028 | 4 | 0xFFFFFFFF |
| 0x1ABB94 | 0xF3000018 | 4 | 0xFFFFFFFF |
| 0x1ABBA0 | 0xF3000024 | 4 | 0 |
| 0x1ABBA8 | 0xF3000014 | 4 | 0 |
| 0x1ABBD0 | 0xF3017800 | 1 | 0 |
| 0x1ABBEC | 0xF3017C00 | 1 | 0 |
| 0x1ABC0C | 0xF3017A00 | 1 | 0x7F |

There are now 79 observed Heathrow writes, including the previous 70 serial
initialization writes. The test observes character arguments at **0x91C64**,
including formatted numeric/string arguments, rather than claiming physical
console or serial delivery. It asserts the Rhapsody 5.1 banner, Gossamer class,
256 MB, `II. first_avail bc0000 mem_size 10000000`, two free regions, and the
final `1: base bc0000, first bc0000, end 10000000` line. The trace also prints
hash-table/physical-mapping allocation diagnostics; these messages alone do
not prove working address translation or a booted OS.

Exploration beyond this boundary captured vector **0x900** with recorded PC
**0x6334** around 89,618,000 retired instructions. That run checked exceptions
only between batches, so its final instruction count is not the exact event
boundary. The cause and subsequent handler behavior remain unverified; do not
label this as a fatal boot failure without further tracing.

Debug/release builds and the targeted regression passed. Full local-media suite: **479 tests, 10 skipped, zero failures** (`/tmp/dr2-cycle51-full.log`). Logs:
`/tmp/dr2-cycle51-final-{debug,release,target}.log`; exploration logs:
`/tmp/dr2-cycle51-{explore,startup,writes}.log`.

Next trace beyond 0x1ABC10 and investigate the observed vector at an exact
instruction boundary. Production firmware mapping/tree integration,
functional storage and verified OS boot/install/run remain unresolved.
Registry `{}` is assumed to mean no configured parity destinations.
