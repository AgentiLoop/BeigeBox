# Performance increments — December 7, 2026

## Validation

The integrated working tree built in release mode and passed 128 XCTest tests in both debug and release. Logs: `/tmp/beigebox-buffer-final-build.log`, `/tmp/beigebox-buffer-final-release.log`, `/tmp/beigebox-buffer-final-debug.log`.

Concurrent, uncommitted display and network work was present during these runs. The test results describe that working tree, not a clean checkout of these commits. No guest desktop or live audio verification was performed in this pass.

## Retained changes

- `e4ad210`: branch-condition helper inlining. The earlier five-run ROM benchmark reported median 5.041447 → 4.936653 seconds for 500 million instructions, with matching diagnostics. Rotate/mask inlining was rejected after regression.
- `6ad22f2`, tested by `129247f`: guarded ATI rectangle fills/copies. Earlier release HD workload: 20 fills 219.035792 → 27.640041 ms; 20 scroll copies 332.088042 → 2.935417 ms. These are engine-only workloads.
- `f57a454`, tested by `891aa02`: positional disk I/O. Earlier cached temporary-image workload: 10,000 writes 17.257458 → 13.186875 ms; reads 12.364208 → 3.359 ms. No durability or boot-speed claim.
- `ed2ae9f`: audio consumption signals replace 1 ms producer polling; sample-array compaction moved to the producer. Live pacing, underruns, device changes and audible output remain unverified. This is not a lock-free ring buffer.
- `9556136`, `0acc89a`, `242dfb2`: whole-RAM DMA copies with bytewise fallback. Tests compare payloads, write generation, written-page masks, MMIO access order/hooks, ROM-write accounting and address wrapping. Latest release workload: 200 × 65,535-byte writes, scalar 23.556083 ms versus bulk 0.175750 ms. Only the DMA hunks were staged from the concurrently modified DBDMA file.
- `d11b2ea`, `ea4a921`: reuse disk read buffers between ATA blocks and retain write-buffer capacity. Tests cover reused-buffer EOF zero filling, resizing and empty reads. Latest release workload: 10,000 cached sector reads with fresh buffers 3.392334 ms versus reused buffers 2.746459 ms.

All timings above are isolated measurements, not additive or whole-emulator speedup estimates.

## Deferred work

- Scheduling/network polling (plan step 2): not changed. Scheduler/network integration has concurrent uncommitted changes. `Sources/BeigeBox/EthernetBridge.swift:118-128` currently attempts a nonblocking read when its pending queue is empty. A readiness-based replacement still needs controlled ownership and packet-order/latency tests.
- Display invalidation/coalescing (plan step 7): not changed. Concurrent display and Metal work remains outside this pass; no claim that its invalidation behavior was audited or fixed.
- Data-pointer cache: evaluated but not implemented or benchmarked. `Sources/BeigeBoxCore/PowerPC750+MMU.swift:28-49` handles page-crossing accesses and pretranslates crossing stores before writes; `:55-73` already has separate read/write/fetch translation caches with privilege tags. Any new pointer cache needs full invalidation/protection and write-accounting coverage before retention.
- FPU optimization: evaluated but not implemented or benchmarked. `Sources/BeigeBoxCore/PowerPC750+FPU.swift:101-141` deliberately disables optimization around host arithmetic and rounding/exception state. It implements round-to-odd handling for single precision and restores host rounding. Do not remove those barriers merely for a microbenchmark improvement.

The plan is not fully finished: scheduling/network and display invalidation remain pending, and live audio validation remains outstanding.
