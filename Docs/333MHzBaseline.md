# 333 MHz timing: baseline

Recorded December 7, 2026 local time (December 8 UTC). Plan step 1 only; no emulator timing behavior changed.

## Reproducible starting point

- Source revision: `dffbc649a0f0860d1cf1a816e7d078614c245dc2`.
- Working tree also includes the existing, uncommitted DBDMA WAKE change (`Sources/BeigeBoxCore/DBDMA.swift:49–50`). It was included in the build and was not modified by this audit.
- Host reported Apple M4, macOS 27.2.1 build 26B131, Apple Swift 6.4.2, target arm64-apple-macosx27.2.0.
- Release build succeeded. Suite: 145 tests, 1 skipped, 0 failures. Logs: `/tmp/beigebox-baseline-build.log`, `/tmp/beigebox-baseline-tests.log`.
- Build warning: linked gettext dylib targets a newer macOS than the package's deployment target. No runtime compatibility claim is made for older macOS.
- ROM: `1997-11 - 78F57389 - Power Mac G3 (v3).ROM`; SHA-256 `6e389f7f2621d0a8e0302a68946cb49eef4fe17a650a0b5da1c0314e53b5c55c`.
- Guest disk: APFS clone of `~/Documents/BeigeBoxDisks/MacOS85-clean-scroll-test.img`, made only after checking it had no open holder. Test-copy path recorded in `/tmp/beigebox-baseline-disk-path.txt`. Original disk was not opened by the emulator.

## Measured release baseline

Command shape (run from repository root, with the separate test image):

```sh
BEIGEBOX_FAST=1 .build/release/BeigeBox \
  --rom 'roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM' \
  --disk "$TEST_COPY" --ethernet shared --steps 12000000000
```

The actual run was bounded by a 300-second alarm and completed normally (exit 0). This was headless, unpaced, with no input script or host audio playback; it is not an interactive browsing or sustained-live-pacing benchmark. FAST calls diagnostic hooks once per 400,000-step chunk (`Sources/BeigeBox/BeigeBoxCommand.swift:521–523,580–589`).

| Measurement | Result |
| --- | ---: |
| Attempted CPU steps | 12,000,000,000 |
| Retired instructions | 11,997,205,730 |
| Measured execution wall time | 123.22 s |
| Attempted steps / wall second | 97.387 million |
| Retired instructions / wall second | 97.364 million (CLI rounds to 97.4 MIPS) |
| Nominal elapsed guest time from steps / 33,410,000 | 359.174 s |
| Nominal guest-time / wall-time ratio | 2.915 |
| Final guest Ticks at physical 0x16A | 21,579 |
| Final architectural time base | 5,936,450,501 |

Evidence: `/tmp/beigebox-baseline-guest.log:8–19,34,44`. CLI elapsed time and MIPS are calculated at `Sources/BeigeBox/BeigeBoxCommand.swift:650–653`. The ratio above is derived from the known executed step budget and current nominal clock, not from the host-synchronized desktop clock. The time-base register is guest-writable (`Sources/BeigeBoxCore/PowerPC750.swift:568–569`); its final value must not be treated as an unqualified elapsed-time counter. The final Ticks value is a single endpoint, not a measured post-boot interval.

Ethernet was attached but this workload transmitted/received zero frames (`/tmp/beigebox-baseline-guest.log:43`). No networking throughput or successful desktop boot claim follows from budget exhaustion.

At a hypothetical one-modeled-cycle-per-step 333 MHz target, this workload's measured step throughput would support about 29.2% of real time, requiring approximately 3.42x more throughput. This is a conditional estimate, not an instruction-cost decision or equivalence to real PPC750 hardware.

## Clock and scheduling audit

| Component | Current implementation and source |
| --- | --- |
| CPU time base and decrementer | Default divider 2. Every attempted step advances time before interrupt delivery; TB increments and DEC decrements every two steps. DEC sign transition latches pending interrupt. `Sources/BeigeBoxCore/PowerPC750.swift:70–73,133–170`. |
| Nominal rate | Board initialization uses TB 16,705,000 Hz and sets CUDA's nominal instruction rate to 33,410,000. No separate 333 MHz cycle counter is present in this accounting. `Sources/BeigeBoxCore/Machine.swift:51–55`. |
| Accounting mismatch | Successful instructions increment `retired`; most exception paths and external/DEC interrupt entries do not. Idle skipping nevertheless adds its count to `retired`. This counter is neither pure elapsed time nor pure executed work when idle skipping is enabled. `Sources/BeigeBoxCore/PowerPC750.swift:133–159,177–187`. |
| VIA | Integer conversion `divider * 64 / 3` becomes 42 steps/tick. At the nominal step rate this is 795,476.19 ticks/s, about 1.55% above the documented intended 783,360. Tick batching is implemented separately from single-tick advancement. `Sources/BeigeBoxCore/Machine.swift:51–52,143–144,176–178`; `Sources/BeigeBoxCore/VIA6522.swift:116–163`. |
| CUDA input and handshake | Tick argument is instruction steps. Autopoll threshold is nominal rate / 90; packet settling uses rate / 300 or rate; default handshake delay is 40 steps, with a 200-step sync delay. Poll/second timers reset to zero on crossing, rather than retaining a remainder. `Sources/BeigeBoxCore/Cuda.swift:72–75,83–130,194–199`. |
| RTC | Normally uses host wall clock and local timezone. Diagnostic fixed-clock mode advances from CUDA's accumulated steps / nominal rate. One-second packets therefore can keep desktop time correct even when other guest execution is too fast/slow. `Sources/BeigeBoxCore/Cuda.swift:107–124,264–266`. |
| Video | Clock is `cpu.retired`; instructions/frame is nominal rate / 60 = 556,833. Raster derives position modulo that frame length. Thus exceptions create a difference between raster time and step-based CPU/device time. `Sources/BeigeBoxCore/Machine.swift:53–55`; `Sources/BeigeBoxCore/ATIRage.swift:312–325`. |
| Audio | Channels 8/9 accrue bytes at sampleRate * 4 / nominal instruction rate. Credit capped at 65,536 bytes. Host playback applies queue backpressure above one block + 50 ms, with a one-second wait deadline. `Sources/BeigeBoxCore/Machine.swift:58–64`; `Sources/BeigeBoxCore/DBDMA.swift:16–24,90–93`; `Sources/BeigeBox/AudioOutput.swift:97–121`. |
| IDE | Completion delay nominal rate / 5000 = 6,682 steps (~200 us nominal). Remaining delay decremented by scheduled steps. `Sources/BeigeBoxCore/Machine.swift:80–83`; `Sources/BeigeBoxCore/ATA.swift:149–173`. |
| DMA and interrupt service | Normal execution services peripherals every at most 64 steps and gives active DMA channels one descriptor opportunity. Idle accrues time in bulk and allows max(1,count/64) descriptor opportunities before updating interrupts. `Sources/BeigeBoxCore/Machine.swift:133–163,171–207`. |
| NAT | libslirp clock and timers use host monotonic time; empty-queue socket polling is gated to at least one host millisecond. This is a separate clock domain. `Sources/BeigeBoxCore/SharedEthernetLink.swift:43–54,85–108`. |

## Live pacing and idle behavior

- Default pacing target is CUDA's nominal rate. Frame budget is rate / 60. Default deepest idle share is 1/48; `BEIGEBOX_IDLE=1` disables skipping and `BEIGEBOX_TURBO=1` disables both pacing and skipping (`Sources/BeigeBox/BeigeBoxCommand.swift:214–229,250–258`).
- Heuristic uses input, disk activity, drawing and memory-write-page locality. A quiet slice may run only part of the budget then call `Machine.idle` for the remainder (`Sources/BeigeBox/BeigeBoxCommand.swift:230–304`).
- Disk activity and audio-active windows bypass the normal deadline sleep. Audio supplies its own backpressure; disk activity has a 250 ms window. Otherwise wait is guest duration minus elapsed host work, with bounded catch-up (`Sources/BeigeBox/BeigeBoxCommand.swift:232–237,290–322`). Consequently live mode does not enforce one constant rate during all workloads.
- Idle advances TB/DEC, VIA, CUDA, IDE, DMA and video without CPU execution. The existing vertical-blank fix detects blanking edges crossed by a whole-frame skip (`Sources/BeigeBoxCore/Machine.swift:166–201`).
- No fresh interactive live pacing or long-duration freeze test was performed in this baseline. Such results must not be inferred from the headless measurement.

## ROM speed-reporting audit boundary

- Board latch default is 0x00EC. Existing source documents bus-frequency table index 6 as 66,820,000 Hz, with table locations 0xFFF03714 and 0xFFF04180 (`Sources/BeigeBoxCore/BoardRegisters.swift:1–19`). These are source-documented observations, not newly verified ROM disassembly.
- CPU PVR defaults to 0x00080202. HID1 initializes/resets to zero and is exposed as plain stored data at SPR 1009 (`Sources/BeigeBoxCore/PowerPC750.swift:52,59,108,538–539,577–578`).
- The full ROM/Mac OS path producing the user's reported 67 MHz has NOT been traced. A bus/CPU reporting mismatch remains a hypothesis. Do not patch the board bus-frequency field to 333 MHz merely to change the displayed number.

## Step-1 conclusion

The baseline has enough evidence to define the next timing contract, but not to promise real-time 333 MHz performance. Required distinctions: attempted steps, retired work, modeled CPU cycles, peripheral elapsed time, guest-writable TB, host RTC, and wall-clock throughput. Preserve this benchmark configuration and repeat comparable runs after later changes.

Step 2 (not implemented here) must specify cycle-cost approximation and clock-domain ownership before conversion code changes. ROM tracing remains step 6; interactive and long-duration validation remain step 7. Existing source and the unrelated DBDMA working-tree change were left untouched.
