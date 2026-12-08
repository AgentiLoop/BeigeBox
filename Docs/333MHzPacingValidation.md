# Step 5: host pacing and idle accounting on the guest clock

Commit `e289f86`.

## Change

- `PowerPC750.skipTime` no longer adds the skipped interval to `retired`. Skipped time is elapsed time, not completed work; every device schedule now reads `elapsedCycles`, so nothing in the model needed the old inflation. `retired` is again a count of completed instructions, which is what the CLI's MIPS figure, progress lines and script pacing report.
- `Machine.idle` lets at most one frame of guest time pass per pass. This fixed a real defect rather than only tidying units: a single bulk advance granted a paced DMA channel its 65,536-byte credit cap once, so a guest second of skipped time played 13,230 of the 44,100 frames it owes. Reverting the chunking makes the new test fail with exactly that number; with it, the full second plays. Blanking edges and ADB polls inside a long skip are likewise no longer swallowed.
- The live window computes its host deadline from the guest cycles that actually elapsed in each pass, rather than from the amount of work it intended to run. A pass that stops early, takes exceptions or rests now paces by what the guest clock really did.
- The host now measures what it achieves: the health log carries `guest/wall`, and the end-of-budget line reports guest seconds, host seconds and the ratio. `BEIGEBOX_TURBO=1` is logged as `UNTHROTTLED: no real-time target`, so an unpaced run cannot be mistaken for a real-time result.

The CPU still uses its legacy 33,410,000-cycle guest second and the staged 333 MHz clock remains disabled; this step changes how time is measured and paced, not how fast the guest clock runs.

## Verification

- Release build passed: `/tmp/beigebox-step5-build.log`.
- Release and debug suites each passed: 167 tests, 1 skipped, 0 failures. Logs: `/tmp/beigebox-step5-tests.log`, `/tmp/beigebox-step5-debug-tests.log`.
- New test `testASecondOfSkippedTimePlaysASecondOfAudio` runs a ten-block, one-guest-second DBDMA sound program through `idle` and requires all 44,100 frames. It was confirmed to fail (13,230 frames) with the chunking removed, so it tests the fix and not just the code path.
- `testMachineKeepsLegacyClockAndIdleRetiresNothing` replaces the earlier assertion that idle inflated `retired`; it now requires `retired == 0` and `elapsedCycles == 20`.
- An isolated APFS clone of `MacOS85-clean-scroll-test.img` completed 12 billion headless steps, exit 0, under a 420-second bound after an `lsof` check found no holder. Clone path: `/tmp/beigebox-step5-disk-path.txt`. Log `/tmp/beigebox-step5-guest.log`: retired 11,997,198,845; 132.25 s, 90.7 MIPS; guest Ticks 21,246; 101,080 sound frames. The headless runner never calls `idle`, so this run confirms the unchanged execution path rather than the new pacing.

## Limits

The new `guest/wall` figure and the unthrottled label are only emitted by the live window, which needs a Metal display and was therefore not exercised in this headless cycle. The ratio itself is still unmeasured: step 7 must run the live window on a separate disk copy and record it, and step 8 owns the throughput needed for a sustained real-time target.

The pre-existing uncommitted DBDMA WAKE change was left uncommitted and untouched. No parity destination was supplied, and the project's progress records state none is configured, so no mirroring was performed.
