# Step 4 complete: peripheral scheduling on elapsed guest time

Final subsystems of step 4 (audio, IDE, DMA), after `Docs/333MHzVIAValidation.md` and `Docs/333MHzDeviceClockValidation.md`.

## Change

Commit `eab0a1b`.

- `DBDMAChannel` paced its streaming devices with `bytesPerInstruction`, a `Double`. It now holds `bytesPerSecond` and `cyclesPerSecond` and earns credit in exact integer arithmetic: whole seconds are split off before multiplying, and the sub-byte remainder (`creditPhase`) is carried across calls, so the byte rate no longer depends on how the caller divides the elapsed time and no longer accumulates floating-point error. `reset()` clears the remainder. The 65,536-byte credit cap and the descriptor-level check are unchanged.
- `Machine` now gives the IDE completion delays, the DMA byte credit and the DMA descriptor budget the same elapsed-cycle delta it already gives the VIA, CUDA and the raster. Exception entry therefore counts as time for them as well.

Rates are unchanged: 44.1 kHz stereo is 176,400 bytes per guest second, the drives' completion delay stays 200 microseconds, and a running channel still gets one descriptor opportunity per 64 cycles of skipped time. These values are model choices, not measured hardware.

With this, every peripheral schedule in `Machine` is expressed in elapsed guest cycles. The CPU still uses its legacy 33,410,000-cycle guest second and the staged 333 MHz clock remains disabled, so the numbers above are identical to the previous cycle's by construction.

## Verification

- Release build passed: `/tmp/beigebox-step4-rest-build.log`.
- Release and debug suites each passed: 166 tests, 1 skipped, 0 failures. Logs: `/tmp/beigebox-step4-rest-tests.log`, `/tmp/beigebox-step4-rest-debug-tests.log`.
- Three new tests in `Tests/BeigeBoxCoreTests/DeviceClockTests.swift`: a hundredth of a guest second at 44.1 kHz stereo is exactly 1,764 bytes; one call and 334,100 single-cycle calls give identical credit and remainder; one cycle earns a remembered fraction of a byte, and reset clears it. The existing sound, DMA, storage and Ethernet tests were kept and still pass.
- An isolated APFS clone of `MacOS85-clean-scroll-test.img` completed 12 billion headless steps, exit 0, under a 420-second bound; the source image had no open holder in the preceding `lsof` check. Clone path: `/tmp/beigebox-step4-rest-disk-path.txt`.
- Guest log `/tmp/beigebox-step4-rest-guest.log`: retired 11,997,198,850; 133.31 s, 90.0 MIPS; guest Ticks 21,246; 101,080 sound frames played; IDE command mix as in the previous cycle. Budget exhaustion is not a successful boot, and menus, menu bar, input, audio playback and HTTP were not exercised.

## Remaining

Step 5 owns host pacing and idle accounting, including removing `skipTime`'s inflation of `cpu.retired`, which the CLI still uses for script pacing and progress output, and bounding idle skips at the next device deadline. Only after that can the CPU rate change.

The pre-existing uncommitted DBDMA WAKE change was deliberately left uncommitted: only this cycle's own hunks of `DBDMA.swift` were staged, and that edit is still present in the working tree. No parity destination was supplied, and the project's progress records state none is configured, so no mirroring was performed.
