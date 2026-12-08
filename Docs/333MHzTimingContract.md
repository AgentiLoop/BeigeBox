# 333 MHz timing contract

Plan step 2: design only. No runtime behavior is changed by this document.

## Acceptance and scope

This step is complete when the clock rates, instruction-cost approximation, counter ownership, conversion rules and regression gates below are explicit and their arithmetic is checked. Implementing them belongs to steps 3–5; ROM reporting belongs to step 6. Do not enable a partially migrated clock model in the normal guest path.

The historical implementation and measurements are recorded in `Docs/333MHzBaseline.md:45–73`. That audit is the source for existing behavior below, not a claim that new behavior has already shipped.

## Manufacturer evidence

Reference: Motorola/Freescale **MPC750 RISC Microprocessor Family User's Manual**, MPC750UM/D, revision 1, December 2001, retrieved from `https://www.nxp.com/docs/en/reference-manual/MPC750UM.pdf`.

- Section 1.2.9, printed pages 1-18–1-19 (PDF page 59 contains its continuation): the core clock is derived from SYSCLK through a PLL; core and bus frequency are distinct. HID1 exposes the clock configuration.
- Section 2.1.1, printed page 2-7 (PDF page 85): TB increments and DEC decrements at one quarter of the bus clock. TB is software-writable and therefore cannot serve as an immutable elapsed-time counter.
- Section 1.9, printed page 1-33 (PDF page 73): the processor is pipelined and superscalar. A fixed serial instruction cost is an emulator approximation, not hardware cycle accuracy.
- Section 2.1.2.3, Table 2-6 (PDF page 92): HID1's four PLL configuration bits are read-only; the remaining bits are reserved. Section 7.2.11.3 refers multiplier encodings to the hardware specifications. This manual alone does not select an encoding for the target below.

> **Superseded in part (step 8, `Docs/333MHzPerformance.md`).** The modelled CPU rate is now
> 334,100,000 cycles per guest second, not 333,000,000: that is the 5:1 PLL ratio the ROM
> reports against the 66,820,000 Hz bus (`Docs/333MHzSpeedReporting.md`) and exactly twenty
> times the time base, so a time-base tick is twenty cycles with no remainder and the
> 3341/66600 fraction below no longer applies. Everything else in this contract stands.

## Clock domains

| Domain | Contract | Basis |
| --- | --- | --- |
| Modeled CPU | Exactly 333,000,000 cycles per guest second | Explicit emulator target, not measured execution speed |
| Board bus | Preserve 66,820,000 Hz | Existing source-documented board value, baseline lines 69–73; not newly measured hardware |
| TB and DEC | 16,705,000 ticks per guest second | Bus / 4 |
| VIA | 783,360 ticks per guest second | Intended model rate recorded in baseline line 52; not established by the MPC750 manual |
| Video | Preserve current nominal 60 frames per guest second | Model rate recorded in baseline line 55; mode-specific hardware timing remains separate work |
| Audio | Configured sample rate, with byte credit derived from guest duration | Preserve device format/rate, baseline line 56 |
| IDE | Preserve nominal 200 microsecond completion delay | Model choice recorded in baseline line 57 |
| CUDA | Preserve nominal 90 Hz autopoll and one-second timer intervals | Model choices recorded in baseline lines 53–54 |
| Host services | Host RTC and NAT retain explicitly separate host clocks | Existing boundaries recorded in baseline lines 54 and 59 |

The exact CPU/bus ratio is 333,000,000 / 66,820,000, not exactly 5. A 5x ratio would yield 334,100,000 Hz. Keep the requested exact modeled target rather than silently changing the board bus or claiming a physical PLL setting. Resolve accurate ROM reporting against hardware specifications and traced guest behavior in step 6; do not spoof HID1 or the bus latch in this step.

## Instruction-cost approximation

Adopt **one modeled cycle per attempted CPU step**, independent of opcode, as the initial deterministic approximation. An ordinary completed instruction costs one cycle. A step delivering an external/decrementer interrupt or a synchronous guest exception also costs one cycle, even when no instruction retires. Charge time once at the beginning of the step, before pending-interrupt evaluation, and do not charge again on exception dispatch. Host diagnostic failures terminate the run; they do not manufacture completed instructions.

This choice deliberately does not model pipeline overlap, cache misses, instruction-dependent latency, bus stalls or exception-entry latency. Do not inflate costs to make host throughput appear to satisfy a 333 MHz target. A different cost model requires a separately documented change and new comparisons, not a hidden pacing adjustment.

Maintain separate counters:

- **Attempted steps:** actual calls into CPU stepping; no increment for skipped idle time.
- **Retired instructions:** completed guest instructions only; no fabricated retirement during idle or interrupt entry. Audit exception-return paths when implementing the counter.
- **Elapsed modeled cycles:** monotonic within a machine timing epoch, including CPU execution and explicitly skipped idle duration.
- **Architectural TB/DEC:** guest-visible writable register state, driven by converted elapsed cycles but never used as the machine's elapsed-time source.
- **Host duration:** monotonic wall-clock measurement for pacing and throughput, not guest instruction accounting.

An idle advance of N modeled cycles advances elapsed time without executing or retiring instructions. Artificial host idle skipping is a scheduler approximation, not a claim to implement every hardware sleep mode. Before enabling it under the new clock, bound skips at the next interrupt-capable device deadline and return control for interrupt arbitration. An already pending enabled interrupt must prevent another skip.

## Fractional conversion

For any periodic rate F, denominator C = 333,000,000, previous remainder r and elapsed cycle delta d:

- ticks = floor((r + d * F) / C)
- next remainder = (r + d * F) modulo C
- invariant: 0 <= remainder < C

Use exact integer arithmetic. Preserve the remainder across batches; resetting it on each callback causes drift. Avoid overflow by splitting d into whole seconds and remaining cycles, using checked/wide arithmetic or bounded chunks for large requests. Accumulating counters must also have an explicit overflow policy; silent overflow must not become a negative duration or lost interrupt.

TB and DEC share a tick stream for this initial continuously enabled timer model. For TB/DEC the reduced rate is 3341 / 66600 ticks per CPU cycle. With initial remainder zero, 19 cycles produce no tick, the 20th produces one, and 66,600 cycles produce exactly 3,341 ticks. Exactly 333,000,000 cycles produce 16,705,000 ticks with zero remainder. No integer CPU-divider approximation is acceptable.

TB advances modulo 2^64; DEC subtracts ticks modulo 2^32. Latch any DEC nonnegative-to-negative transition crossed within a batch, not just a difference between endpoint signs. Starting at unsigned DEC value D, the first countdown crossing of zero occurs after D + 1 ticks, computed without 32-bit overflow. Preserve an already pending exception while MSR[EE] masks delivery. Verify guest DEC-write exception semantics independently against the architecture reference during implementation; countdown logic must not silently replace write semantics.

Guest writes to TB or DEC do not rewind elapsed machine time or reset the fractional clock phase. A full machine reset starts a new elapsed-time epoch, clears conversion remainders and scheduler deadlines, and initializes architectural state through the reset path. CPU-only reset behavior must be distinguished from full-machine reset before changing existing callers.

## Device migration and pacing boundaries

All guest device schedules ultimately consume elapsed modeled cycles or an exact duration derived from them, not retired instruction count. Migrate one subsystem at a time with tests, keeping the new path unselected until its dependent clocks agree.

- Preserve raster/blanking edge detection across batches and idle skips, including complete frames; do not modify drawing, pixel formats, VRAM or menu rendering as part of clock conversion.
- VIA, video and audio retain fractional credit. Repeated periodic CUDA deadlines retain overshoot instead of resetting to zero.
- Translate existing instruction-count CUDA handshake delays into explicit duration-based model choices before migration. Do not reuse the old literal step counts at the faster CPU clock without review.
- Preserve nominal DMA service opportunities in guest time while auditing each channel. Descriptor budget is service policy, not retired work; do not multiply DMA or disk throughput merely by raising CPU frequency.
- Use one guest-time-to-host-deadline mapping in paced mode. Disk activity and audio must not silently bypass that mapping. Keep unthrottled mode explicit; never report it as real-time validation.
- If the host cannot keep up, report guest/wall slowdown. Do not compensate by increasing idle skips during runnable guest work or dropping device events.
- Host-synchronized RTC and host-clock networking remain named exceptions, so a correct desktop clock alone is not timing validation.

## Required regression gates for implementation

1. Ordinary execution and guest exception/interrupt paths: one charged cycle per attempted step, correct retirement, no double charge.
2. Fractional boundaries: 19/20 cycles, 66,600 cycles, one second, and irregular partitions all yield identical final ticks and remainder.
3. Long intervals: partition invariance, checked overflow boundaries, TB wrap, DEC wrap and multiple-wrap batches. Detect a crossing even when starting and ending DEC signs match.
4. Interrupt masking: a DEC crossing latches while EE is clear and delivers when enabled; an idle skip stops at an eligible wake deadline. Test starting DEC values 0, 1, 0x7FFFFFFF, 0x80000000 and 0xFFFFFFFF.
5. Writable registers/reset: TB/DEC writes leave elapsed time and phase intact; full reset starts a clean epoch with no stale scheduled event.
6. Idle equivalence: bulk elapsed-time advancement and equivalent small increments produce identical clocks/device events without increasing retired or attempted counters.
7. Rates over one guest second: TB/DEC 16,705,000 ticks, VIA 783,360 ticks, video 60 frame periods and audio the configured number of samples. Include frame/blanking crossings and nonzero starting phase.
8. Integration before default activation: release build and regression suite; isolated writable disk copy; menus/menu bar, input, audio, disk, networking and long-duration idle/wake checks. Never use a concurrently mounted guest disk.

## Reporting and limits

Report modeled cycles per guest second, retired instructions per host second, elapsed guest seconds per host second, and guest-reported MHz separately. The conditional throughput estimate in `Docs/333MHzBaseline.md:27–43` is not a new benchmark or a promise of real-time operation. Setting this clock target does not speed up the interpreter or establish real PPC750 performance equivalence.

This document completes the design milestone only. Runtime conversion, hardware-accurate reporting and interactive validation remain pending.
