# Step 4: raster and CUDA scheduling migration

Second and third subsystems of step 4, after the VIA migration in `Docs/333MHzVIAValidation.md`. Step 4 is still not complete.

## Change

Commit `bf89202`.

- The ATI raster clock was `cpu.retired`, a count of completed instructions. Exception entry retires nothing, so the modelled display stopped advancing whenever the guest was taking exceptions; the headless run below records 2.6 million program exceptions, so this was not a rare case. The raster now reads `cpu.elapsedCycles`, which advances once per attempted step. `Machine.idle` computes its frame boundaries from the same counter.
- `Machine` now passes CUDA the elapsed-cycle delta of each slice rather than the slice length, so both paths measure the same guest time.
- CUDA's autopoll and one-second deadlines keep the remainder past the deadline (`pollTimer %= period`) instead of resetting to zero, so a batch longer than the period no longer pushes the next deadline a whole period away. Only one poll is taken per crossing, as before.

Rates are unchanged: 60 frames and 90 autopolls per guest second, one clock check 64 times per guest second. The CPU keeps its legacy 33,410,000-cycle guest second, and the staged 333 MHz path remains disabled.

`cpu.retired` is still inflated by `skipTime` during idle. Nothing in the device model depends on it now, but the CLI uses it as a progress and script-pacing counter, so removing that inflation belongs with the pacing work in step 5.

## Verification

- Release build passed: `/tmp/beigebox-step4-video-build.log`.
- Release and debug suites each passed: 163 tests, 1 skipped, 0 failures. Logs: `/tmp/beigebox-step4-video-tests.log`, `/tmp/beigebox-step4-video-debug-tests.log`.
- Four new tests in `Tests/BeigeBoxCoreTests/DeviceClockTests.swift`: the raster advances through exception-only execution; executed and skipped time leave the raster in the same place; one blanking edge per frame of guest time on both paths; the autopoll deadline keeps its overshoot.
- An isolated APFS clone of `MacOS85-clean-scroll-test.img` completed 12 billion headless steps, exit 0, under a 420-second bound. The source image had no open holder in the preceding `lsof` check. Clone path recorded in `/tmp/beigebox-step4-dev-disk-path.txt`.
- Guest log `/tmp/beigebox-step4-dev-guest.log`: retired 11,997,199,228; 137.04 s, 87.5 MIPS; guest Ticks 21,246; CRTC_INT_CNTL 0x2 with CUDA autopoll and one-second mode 3 active. Budget exhaustion is not a successful boot, and no menu, menu-bar, input, audio or HTTP behaviour was exercised.

## Remaining in step 4

Audio byte credit, IDE completion delay and the DBDMA descriptor budget still use instruction counts supplied by `Machine`. They are numerically identical today because the CPU rate is unchanged, but each needs converting and testing before the CPU clock can move.

The pre-existing uncommitted DBDMA change was included in the builds and was not modified. No parity destination was supplied, and the project's own progress records state none is configured, so no mirroring was performed.
