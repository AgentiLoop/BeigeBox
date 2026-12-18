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

# JIT benchmarks — December 17, 2026

Interpreter (`--jit off`), the JIT before b912b90 ("old JIT", 96–97% of instructions
compiled) and the JIT with every instruction allowed in a block ("new JIT", 99.8–99.9%).
Headless release builds on an M4, `BEIGEBOX_FAST=1`, `--ethernet off`, 10,000,000,000
attempted steps from power-on, each run on a fresh APFS clone of the disk. The three
configurations of a round ran side by side, so compare within a round only (the Mac
was also running a live BeigeBox; during Mac OS 9 round 2 its load rose to 11–14).

Tiger 10.4.11 (`Tiger-10.4.11-latest-20261217.img`, radeon7000-agp, flat direct boot,
512 MiB, `--cpu-speed 4.5`):

| Round | Interpreter | Old JIT | New JIT |
|---|---|---|---|
| 1 | 118.2 s, 75.4 M instr/s | 55.4 s, 161.4 M/s | 51.9 s, 172.2 M/s |
| 2 | 118.8 s, 75.9 M/s | 55.4 s, 161.1 M/s | 51.2 s, 174.3 M/s |

Old and new JIT end each run at the same retired count, PC, MSR and CR (8,941,163,274 /
0x907C6D60 in round 1), so the new JIT gives the same output and only the speed changed:
about 7–8% faster than the old JIT and 2.3x the interpreter. CUDA ended idle with
autopoll on and 49 packets in every run.

Mac OS 9.2.1 (`disks/MacOS921.img`, 256 MiB):

| Round | Interpreter | Old JIT | New JIT |
|---|---|---|---|
| 1 | 163.7 s, 52.3 M/s | 64.2 s, 132.1 M/s | 63.7 s, 134.6 M/s |
| 2 (busy host) | 153.9 s, 55.4 M/s | 95.0 s, 90.3 M/s | 91.5 s, 92.7 M/s |

All Mac OS 9 runs reach the Finder and finish idle at PC 0x001BD1D4. Retired counts
differ by about 1% between runs because idle time is skipped, so instructions per second
is the measure here: the new JIT is 2–4% faster than the old one and 2.5x the interpreter.
Classic Mac OS gains less than Tiger because its 68K emulator code at 0x68xxxxxx and the
ROM run with 64-instruction device slices (see Machine.run).
