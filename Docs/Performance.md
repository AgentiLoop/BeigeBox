# Interpreter performance — December 7, 2026

## Changes

- Normal headless execution skips the per-instruction diagnostic callback when no
  trace, breakpoint, periodic snapshot, progress report, sample, ring, exception
  log, or active script is requested. Instrumented runs retain the callback.
  The automatic 32-entry recent-PC history is therefore only populated when
  instrumentation is active (or sampled in explicit `BEIGEBOX_FAST` mode).
- Inline `PowerPC750.step()` into its callers, including the machine execution
  loop. Instruction decoding, exception delivery, device slice size and guest
  clock advancement are unchanged.
- Bound the final `BEIGEBOX_FAST` chunk to the remaining requested instructions.

## Measurements

Release builds, ARM64 host, desktop G3 ROM, 64 MiB RAM, no disk, no live window.
Wall times include process startup; figures are medians of three runs. These
are bounded ROM execution workloads, not desktop responsiveness or OS boot-time
measurements, and not cross-emulator speed comparisons.

| Experiment | Instructions | Before | After | Throughput ratio |
| --- | ---: | ---: | ---: | ---: |
| Skip inactive headless callback | 100 million | 3.517 s | 1.030 s | 3.41x |
| Inline CPU step, isolated sources | 100 million | 1.065 s | 0.920 s | 1.16x |
| Inline CPU step, isolated sources | 500 million | 5.728 s | 4.924 s | 1.16x |

The first comparison used two saved binaries built with the same then-current
working-tree Ethernet implementation. All non-timing output matched at 100M.
Concurrent Ethernet edits subsequently broke the main build temporarily, so
CPU comparisons used an isolated worktree at commit `70667d0`, with and without
the inline annotation. Do not combine those two experiments into a single
end-to-end speedup claim: their hardware implementations differ.

For the isolated comparison, `BEIGEBOX_CLOCK=1796601600` and
`SWIFT_DETERMINISTIC_HASHING=1` made the guest clock and diagnostic dictionary
ordering repeatable. All non-timing stdout matched at both budgets. This checks
the emitted registers and device diagnostics, not every byte of guest memory.

To repeat: build each revision with `swift build -c release`, save each executable
separately, then alternate runs with the same ROM and `--steps 100000000` or
`--steps 500000000`, the fixed-clock/hash environment above, and no `--display`.
Unset other `BEIGEBOX_*` diagnostic overrides. Measure three or more runs and
compare medians; never attach the same writable disk to concurrent benchmarks.

## Validation

- Isolated source: 102 tests passed in debug and release.
- Integrated working tree after the concurrent Ethernet build fix: 107 debug
  tests passed.
- New tests compare hooked/unhooked execution, memory writes, register values,
  guest clocks, and per-instruction decrementer/external interrupt delivery.
- CLI smoke checks: exact fast-mode budgets of 1, 65, 399999, 400000 and 400001;
  `--trace 3` still emits exactly three instruction lines.
- No live window was launched and no user disk image was attached.

## Sibling implementation references

Read-only comparison identified small fast-path techniques rather than evidence
of equal performance across different guest architectures:

- `../MacXT/Sources/MacXT/NeXTMachine.swift:469-487`: wrapping-subtract RAM range
  test and inline long-word load.
- `../Macxine/Sources/MacClassicCore/MacintoshBus.swift:227-251`: device-specific
  word accesses avoid repeated address decode.
- `../MacMiga/Sources/MacMigaCore/AmigaMemory.swift:214-248`: mask-based chip RAM
  mirroring and RAM-first dispatch.

BeigeBox's existing RAM fast paths and fetch-page cache were retained. No 68K
bus behavior was transplanted into PowerPC device accesses, and no JIT, guest
instruction skipping, or clock-rate change was introduced.
