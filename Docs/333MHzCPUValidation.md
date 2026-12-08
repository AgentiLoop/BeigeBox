# Step 3: staged CPU timing validation

Recorded December 7, 2026 local time. CPU implementation commit `9d53af0`; regression commit `bf049da`.

## Implemented boundary

`PowerPC750(bus:uses333MHzClock: true)` selects the staged CPU-only timing path. It charges one modeled cycle per attempted step, retains fractional TB/DEC phase at 3341/66600 ticks per cycle, and advances idle time without fabricating retirement or attempted steps. Checked elapsed-cycle arithmetic traps instead of wrapping. Architectural TB and DEC still wrap at their register widths. Bulk countdown detects zero crossings even with negative starting values and multiple complete wraps.

The default remains the existing legacy clock. `Machine` does not enable the new option: its video, peripheral scheduling and pacing must be migrated before activation. Legacy idle retirement remains intentionally unchanged because the current raster uses it. This is not an end-to-end 333 MHz guest or cycle-accurate processor.

CPU reset starts a new elapsed-cycle/fractional-phase epoch and preserves cumulative work diagnostics, consistent with the existing retained retirement count. Machine reset already invokes CPU reset. Guest TB/DEC writes preserve elapsed cycles and phase; existing DEC-write behavior is unchanged.

Low-level `skipTime` advances the entire requested interval and latches crossed interrupts; it is not a scheduler. Bounding idle skips at interrupt-capable deadlines remains part of the device/pacing migration before enabling this path in Machine.

## Manual check

Retrieved NXP MPC750UM/D revision 1 (December 2001), `https://www.nxp.com/docs/en/reference-manual/MPC750UM.pdf`. Section 2.1.1, printed page 2-7, specifies bus/4 for TB and DEC. Section 4.5.9, printed page 4-19, specifies EE-gated decrementer exception delivery. No physical pipeline, cache, sleep-mode or PLL accuracy is claimed. DEC-write semantics were preserved rather than newly reinterpreted; the general architecture reference remains a follow-up for conformance review.

## Headless verification

- Release build passed: `/tmp/beigebox-step3-build.log`.
- Release suite: 154 tests, 1 skipped, 0 failures: `/tmp/beigebox-step3-tests.log`.
- Debug suite: 154 tests, 1 skipped, 0 failures: `/tmp/beigebox-step3-debug-tests.log`.
- Nine new CPU timing tests cover 19/20-cycle and exact-second boundaries, irregular partitions, execution/idle equivalence, interrupt and synchronous-exception accounting, masked delivery, negative DEC starts, multiple wraps, guest writes, reset, Int.max idle conversion, TB wrap and legacy Machine selection.
- Existing ATI, idle vertical-blank, sound, storage and networking tests are included in both suites. This does not establish interactive menu correctness.
- A separate APFS clone of `MacOS85-clean-scroll-test.img` was created after an `lsof` check found no open holder. Clone: `/tmp/beigebox-step3.E3JCfS/Clean85.img`; path also recorded in `/tmp/beigebox-step3-disk-path.txt`.
- Release headless guest completed a 12,000,000,000-step budget under a 300-second bound with exit 0; log `/tmp/beigebox-step3-guest.log`. Retired 11,997,209,841; final TB 5,936,450,501; guest Ticks 21,579. This exercises the preserved default legacy clock, not the staged CPU clock. Budget exhaustion is not successful-boot, menu, HTTP or long-duration interactive validation.
- Existing build warnings about Sendable pointer captures and newer linked dylib deployment targets remain.

## Remaining work

Step 4: migrate devices one subsystem at a time and test each before proceeding. Step 5: unify pacing/idle deadlines and remove the legacy retirement-as-time dependency before activating the clock. Steps 6–9 retain reporting, integration, performance and final verification gates.

The pre-existing uncommitted DBDMA change was included in the builds but not edited or committed. No parity folder was supplied; the project metadata search returned only historical notes saying none was configured, so no mirror was assumed.
