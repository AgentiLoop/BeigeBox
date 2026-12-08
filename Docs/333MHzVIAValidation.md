# Step 4: VIA scheduling migration

This is the first subsystem of step 4, not completion of the whole device migration.

## Change

Implementation commit `bda90a9` replaces the integer instruction divider with fractional conversion from elapsed CPU cycles to 783,360 VIA ticks per guest second. Both execution and idle use the same conversion and preserve fractional credit between batches. Reset clears that credit. Large tick counts are split to fit the VIA bulk API's existing UInt32 limit.

The CPU remains on its legacy 33,410,000-cycle-per-second model. This change corrects the old rounded VIA divider; it does not activate the staged 333 MHz clock or migrate CUDA, raster, audio, IDE, DMA or host pacing. Timer register semantics and drawing code are unchanged.

Implementation: `Sources/BeigeBoxCore/Machine.swift`, `advanceVIA`, `run`, `idle`, and `reset`. Regression coverage: `Tests/BeigeBoxCoreTests/VIATimingTests.swift` (commit `d79f538`).

## Verification

- Release build passed: `/tmp/beigebox-step4-via-build.log`.
- Full release and debug suites each passed: 159 tests, 1 skipped, 0 failures. Logs: `/tmp/beigebox-step4-via-tests.log` and `/tmp/beigebox-step4-via-debug-tests.log`.
- Five new tests cover the 42/43-cycle boundary, exactly 783,360 ticks over a legacy guest second, retained fractional phase, partition/execution/idle equivalence, exception time without retirement, and reset.
- An isolated APFS clone of `MacOS85-clean-scroll-test.img` completed 12 billion headless steps under a 300-second bound, exit 0. The source disk had no open holder in the preceding lsof check. Clone path: `/tmp/beigebox-step4-via.EfnPOQ/Clean85.img`; path record: `/tmp/beigebox-step4-via-disk-path.txt`.
- Guest log: `/tmp/beigebox-step4-via-guest.log`. Retired: 11,997,198,287; final guest Ticks: 21,246. Budget exhaustion is not proof of successful boot or interactive correctness. No menu, HTTP or audio-playback validation is claimed.

## Remaining boundaries

Continue step 4 with CUDA before proceeding to the other device clocks. The faster CPU clock must remain disabled until dependent device schedules and pacing are migrated. Preserve the separate idle-deadline work in step 5.

The pre-existing DBDMA working-tree edit was neither changed nor committed. No parity destination was supplied; prior project progress records no configured mirror, so no mirroring was assumed.