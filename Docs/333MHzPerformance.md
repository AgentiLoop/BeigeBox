# Step 8: measured performance at the timing target

Commit `2d59b1f`. Apple M4, macOS 27.2.1, Swift 6.4.2, release build.

## How it is measured now

`Tests/BeigeBoxCoreTests/ExecutionThroughputTests.swift` prints steps per host second for four workloads, best of five passes after a warm-up, and skips itself in a debug build:

```sh
swift test -c release --filter ExecutionThroughputTests
```

| workload | throughput |
| --- | ---: |
| branch only (`b 0`) | 241.3 M steps/s |
| add, store, load, branch | 181.5 M steps/s |
| register-only arithmetic | 147.7 M steps/s |
| skipped guest time (`Machine.idle`) | ~200,000 guest seconds per host second |

The whole-system figure is lower, because a real guest takes exceptions, translates addresses that miss the software TLB, touches MMIO, draws, runs DMA and carries a 2 GB disk image and NAT: a 12-billion-step Mac OS 8.5 boot ran at **93.8 M steps/s** (127.84 s). Four-billion-step boots of the same image measured 93.4–95.5 M steps/s across cycles.

Idle skipping is effectively free, so a rested guest is not a throughput problem.

## What the target needs

One modelled cycle per attempted step, at the 334,100,000-cycle guest second adopted below, needs **334.1 M steps per host second** sustained on the real workload to hold real time. The boot workload reaches 93.8 M, so it is **3.56× short**. Even the interpreter core on its cheapest mix (241 M) is 1.39× short, and on a realistic mix (181 M) 1.84× short.

At the legacy 33,410,000-cycle guest second still in force, 93.8 M steps/s means guest time runs about **2.8× faster** than real time, which is why the emulator currently feels fast rather than slow. Enabling the core clock today would invert that to about 0.28× real time. That is the honest state of the "333 MHz" request: the guest now *reports* the right frequency (step 6), but *running* the modelled clock in real time needs throughput this interpreter does not have.

## Where the time goes

`/usr/bin/sample`, 20 s of a running boot, self time (`/tmp/beigebox-step8-sample.txt`, "Sort by top of stack"), emulation thread only:

| | samples |
| --- | ---: |
| `PowerPC750.execute` (decode and the operation itself) | 4923 |
| `Machine.run` (the loop, the inlined `step`, per-slice device work) | 3613 |
| `PowerPC750.load` / `group31` / `store` | 882 / 791 / 443 |
| `swift_retain` + `swift_release` (incl. stubs) | ~790 |
| `mach_absolute_time` (+ `DispatchTime.now`) | ~305 |
| `setField`, `group19`, `mask`, `rotate` | 245, 204, 135, 74 |
| `Machine.advanceVIA` | 144 |
| allocation and free | ~300 |

Dispatch and decode dominate. The incidental costs that could be removed without touching the core were the host-clock reads and the VIA division, both of which this commit fixes.

## What was done, and what was measured

Two changes, both exact-behaviour-preserving:

1. The shared-networking link is polled every 4,096 cycles (about 8,000 times a guest second) instead of once per 64-cycle slice. `SharedEthernetLink.receive` already refuses to touch its sockets more than once per host millisecond, so the old rate spent a `DispatchTime.now()` on nothing 99.9% of the time, and receive latency never depended on it: DBDMA channel 3's input closure polls the controller itself.
2. `Machine.advanceVIA` counts off the one or two ticks a slice owes instead of performing two 64-bit divisions.

Back-to-back A/B, both orders, best of five:

| mix | without | with | |
| --- | ---: | ---: | ---: |
| branch only | 211.0 / 227.9 | 224.5 / 241.3 | +6.4% / +7.1% |
| add/store/load/branch | 174.5 / 192.5 | 181.5 / 193.3 | +4.0% / +0.4% |
| register only | 137.9 / 148.8 | 140.3 / 148.9 | +1.7% / +0.1% |

The gain is largest where the per-slice overhead is the biggest share, as expected. On the 12-billion-step boot: 131.80 s before, 127.84 s after, about 3%.

A third attempt is recorded because it failed: splitting `Machine.run`'s inner loop into "with hook" and "without hook" copies, to stop testing an optional closure once per instruction, made the boot **12% slower** (41.95 s → 47.6 s), presumably because the `@inline(__always)` `step` was then inlined twice. It was reverted. The optional test is not the bottleneck.

## Decision: 334,100,000 modelled cycles per guest second

`Docs/333MHzTimingContract.md` adopted 333,000,000 from the request. Step 6 then read the real number out of the ROM: the 5:1 PLL ratio against the 66,820,000 Hz bus is **334,100,000 Hz**, which is what the guest now publishes as `clock-frequency`, and what Apple sold as "333 MHz".

Adopt 334,100,000, because it is the hardware's own ratio and because it is exactly twenty times the 16,705,000 Hz time base: a time-base tick is twenty cycles with no remainder, replacing the 3341/66600 fraction. `PowerPC750.coreCyclesPerSecond` and `cyclesPerTimeBaseTick` now say so, and the staged flag is named `usesCoreClock` rather than after a number that was never the hardware's.

It remains opt-in, and `Machine` does not select it. Switching the default is a throughput decision, not a timing one, and the figures above say the throughput is not there yet.

## JIT evaluation

The step asked for a JIT only if the interpreter remains insufficient. It is insufficient by 3.56× on the real workload, but a JIT is not the next thing to do:

- The profile puts the cost in per-instruction decode and dispatch, which is exactly what a decoded-instruction cache or basic-block threading removes, at a fraction of a JIT's risk. Those should be measured first with the harness added here.
- The remaining incidental costs are visible and cheap to attack: ~790 samples of retain/release traffic in the hot loop (array-of-class iteration per slice) and ~300 of allocation.
- A JIT would have to preserve everything steps 3–7 established: one cycle charged per attempted step including exception entry, fractional device conversion, interrupt latency within a slice, and the byte-identical screenshot. Those tests exist now, which is the precondition for attempting it — but attempting it before the cheaper work would be premature.

## Correctness evidence

- Release and debug suites: 172 tests, 1 skipped in release (5 in debug, the four throughput prints plus the pre-existing skip), 0 failures.
- The 12-billion-step boot is unchanged in every respect that can be compared: retired 11,997,193,799, guest Ticks 21,246, 2829 ATI rectangles with none unimplemented, 101,080 sound frames, and a screenshot whose SHA-256 is `1e88d370…13fd8` — identical to the cycle-7 reference and therefore to the pre-timing baseline `dffbc64`.

The pre-existing uncommitted DBDMA WAKE change was left untouched. No parity destination was supplied, and the project's progress records state none is configured, so no mirroring was performed.
