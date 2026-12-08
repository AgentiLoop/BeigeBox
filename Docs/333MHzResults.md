# 333 MHz timing: verified results and remaining limits

Step 9, the last step of the plan. Every number here was measured on this machine during steps 1–9 and is traceable to a named log; nothing is estimated. Host: Apple M4, macOS 27.2.1 (26B131), Swift 6.4.2, release builds. ROM `1997-11 - 78F57389 - Power Mac G3 (v3).ROM`, SHA-256 `6e389f7f…c55c`. Guest: Mac OS 8.5 on APFS clones of `MacOS85-clean-scroll-test.img`, each made after an `lsof` check; the original image was never opened.

## The four figures the plan asked for

| | value | where it comes from |
| --- | --- | --- |
| **Reported MHz** | 334,100,000 Hz, with bus 66,820,000 and time base 16,705,000 | the guest's own `clock-frequency`, `bus-frequency` and `timebase-frequency` properties, read out of guest RAM (`Docs/333MHzSpeedReporting.md`) |
| **Modelled cycles per guest second** | 334,100,000 available and tested, **33,410,000 in force** | `PowerPC750.coreCyclesPerSecond`; the faster clock is opt-in and `Machine` does not select it |
| **Actual execution throughput** | 93.8–95.5 M steps/s on a Mac OS 8.5 boot; 148–241 M steps/s on single instruction mixes | `ExecutionThroughputTests`, boot logs (`Docs/333MHzPerformance.md`) |
| **Guest-to-wall ratio** | **1.000 when paced**; about 2.8 unpaced at the clock in force | `BEIGEBOX_PACE` runs below |

**Was sustained real-time operation achieved? Yes at the clock in force, no at the 334.1 MHz clock.** Paced, the emulator holds guest time to host time exactly (1.000) while a Mac OS 8.5 desktop runs. But that is a 33,410,000-cycle guest second. Holding real time with 334,100,000 modelled cycles per guest second needs 334.1 M steps per host second, and the boot workload reaches 93.8 M — **3.56× short**. The guest now *reports* 334 MHz truthfully; it cannot yet *run* at that modelled rate in real time.

## Pacing and idle skipping, measured

`BEIGEBOX_PACE=<share> BEIGEBOX_PACE_FROM=12000000000`, each run booting to the desktop first and then pacing about 30 guest seconds (`/tmp/beigebox-step9-share{1,4,48}.log`):

| executed share of each frame | guest/wall | guest Ticks per guest second (60 expected) | host cost |
| ---: | ---: | ---: | ---: |
| 1/1 | 1.000 | 60.13 | 33.4 M steps/s |
| 1/4 | 1.000 | 59.90 | 8.3 M steps/s |
| 1/48 | 1.000 | 51.29 | 0.7 M steps/s |

Two conclusions, and the second is a limit rather than a success:

1. The real-time target of step 5 is met and now verifiable without a display: the deadline, taken from the guest cycles that actually elapsed, held the ratio at 1.000 in every case.
2. **Resting the guest at a forty-eighth of each frame costs it 15% of its 60 Hz ticks.** The guest must execute to service its periodic interrupts; given 11,600 cycles per frame it often has not cleared the VIA timer flag before the next period latches, and the two coalesce. At a quarter of each frame the loss is 0.4%, and with nothing skipped the rate is correct. The desktop clock is not affected — it comes from CUDA one-second packets carrying host time — but tick-based timing inside the guest runs slow while it is deeply rested.

This measurement is new, so the default deepest share (1/48, reached only after 60 consecutive idle frames) has deliberately **not** been changed: the trade is 15% of tick rate against twelve times the host CPU, the live window's heuristic cannot be exercised headlessly, and `BEIGEBOX_IDLE=1` already disables skipping. It is a policy choice for the user, now with numbers attached.

## What was wrong before, and is now fixed

Four defects were found and corrected, each with evidence:

- **The guest reported 67 MHz.** The ROM routine at `0xFFF03714` reads HID1's top four bits and indexes a sixteen-entry ratio table; HID1 was zero, which is the 1:1 entry, so the machine published its bus frequency as its processor frequency. PLL_CFG is now a host-selected, guest-read-only field defaulting to the 5:1 entry (`cee642c`).
- **The display stopped advancing during exception-heavy execution.** The raster clock was `cpu.retired`, a count of completed instructions; a 12-billion-step boot takes about 2.6 million program exceptions, which retire nothing. It now reads elapsed cycles (`bf89202`).
- **A rested guest played a fifth of the audio it owed.** One bulk idle advance granted a paced DMA channel its 65,536-byte credit cap once, so a guest second produced 13,230 of 44,100 frames. `Machine.idle` now passes at most one frame of guest time at a time; removing the chunking makes the regression test fail with exactly 13,230 (`e289f86`).
- **The VIA ran 1.55% fast.** An integer 42-cycle divider gave 795,476 ticks/s instead of 783,360; the conversion is now exact with the remainder retained (`bda90a9`).

## What is modelled, and what is not claimed

- One modelled cycle per attempted CPU step, including interrupt and exception entry. This is **not** cycle-accurate PPC750 execution: no pipeline, cache, instruction-dependent latency or bus stall is modelled, and the contract says so.
- Every peripheral schedule is expressed in elapsed guest cycles with exact integer conversion and retained remainders: VIA 783,360 ticks, video 60 frames, audio the codec's sample rate in bytes, CUDA 90 autopolls and one clock check 64 times, IDE a 200 µs completion delay — all per guest second. The rates themselves are model choices, not measurements of hardware.
- `retired` counts completed instructions only; elapsed cycles are the clock. The architectural time base stays guest-writable and must not be read as elapsed time.
- The real-time clock and the NAT stack remain on host clocks by design, so a correct desktop clock is not evidence of correct guest timing.
- 334,100,000 is the hardware's 5:1 ratio against its own bus; Apple's label for that machine was 333 MHz. The emulator reports what the ratio gives and does not round it to the marketing number.

## Remaining limits

1. **The 3.56× throughput gap.** Closing it means attacking decode and dispatch — a decoded-instruction cache or basic-block threading first, then the retain/release and allocation traffic the profile shows. A JIT is deferred with reasons in `Docs/333MHzPerformance.md`; the timing tests that would protect one now exist.
2. **Tick loss at the deepest idle share**, quantified above and left as a policy decision.
3. **Four things still need a hands-on run** and are the whole of what keeps step 7 open: the Metal window itself, real mouse and keyboard through `GuestView` (the path the one unreproduced Apple-menu report implicated), an HTTP fetch driven from inside the guest, and sleep/wake. Scripted input reaches CUDA by the same route the window uses, and the paced runs above exercise idle and wake, but neither is the same as a person using it.
4. **Breadth of guest testing.** Everything here is one Mac OS 8.5 image at 1600×1200×8. No other system, resolution or depth was timed.

## Evidence that nothing regressed

The 12-billion-step boot has produced a screenshot with SHA-256 `1e88d3701f689bf10b1c6bbab3dcaa4c6cc2d54c149adff3b320d55106613fd8` at every check since cycle 7, including at `dffbc64` — the commit before any of this work — and again after the last change in this step, with the same retired count (11,997,193,799), guest Ticks (21,246), 2829 ATI rectangles with none unimplemented and 101,080 sound frames. Menus were opened and closed and the pixels underneath came back identical (`Docs/333MHzStep7Validation.md`). The suite grew from 145 tests to 172 and passes in both configurations with no failures.

## Reproducing the measurements

```sh
swift test -c release                                   # 172 tests
swift test -c release --filter ExecutionThroughputTests  # M steps/s per instruction mix
# boot to the desktop, then pace 30 guest seconds and print the ratio and tick rate
BEIGEBOX_CLOCK=1796600000 BEIGEBOX_FAST=1 BEIGEBOX_PACE=4 BEIGEBOX_PACE_FROM=12000000000 \
  .build/release/BeigeBox --rom roms/'1997-11 - 78F57389 - Power Mac G3 (v3).ROM' \
  --disk "$CLONE" --ethernet shared --steps 12250000000
# read the frequencies the guest published
BEIGEBOX_RAM=/tmp/ram.bin ... ; python3 - <<'P'
import struct; ram=open('/tmp/ram.bin','rb').read()
for n in (b'clock-frequency\0', b'bus-frequency\0', b'timebase-frequency\0'):
    i=ram.find(n); print(n, struct.unpack('>I', ram[i+0x38:i+0x3C])[0])
P
```

Supporting documents: `333MHzBaseline.md`, `333MHzTimingContract.md`, `333MHzCPUValidation.md`, `333MHzVIAValidation.md`, `333MHzDeviceClockValidation.md`, `333MHzPeripheralClockValidation.md`, `333MHzPacingValidation.md`, `333MHzSpeedReporting.md`, `333MHzStep7Validation.md`, `333MHzPerformance.md`.

The pre-existing uncommitted DBDMA WAKE change in the working tree was built with every run and was never modified or committed. No parity destination was supplied, and the project's own progress records state none is configured, so no mirroring was performed.
