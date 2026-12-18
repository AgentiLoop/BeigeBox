One host thread per guest processor (branch smp-threads)
======================================================

Today every processor runs on the emulation thread: `Machine.run` runs a slice of the
first, then `runSecondary` runs each started extra processor up to the same guest time
(Docs/Multiprocessor.md). This file lists what two host threads would share, and the
order of the work. With `--cpus 1` nothing here changes the path the processor takes.

State shared between processors
-------------------------------

| State | Where | Today | With threads |
|---|---|---|---|
| Guest RAM | `MemoryBus.ramPointer` | plain loads/stores | plain loads/stores stay lock-free (PowerPC is weakly ordered; `sync`/`eieio` become host barriers) |
| lwarx/stwcx. reservations | `MemoryBus.reservations` | one per processor (step 2, done) | the slots and stwcx.'s check-and-store need a lock or atomics |
| Write bookkeeping | `MemoryBus.pageVersions`, `writeGeneration`, `writtenPages` | plain counters on every store | `pageVersions` must stay exact for the JIT (atomic increments); the other two are heuristics for the live window and may be per-thread |
| Devices (MMIO, DBDMA, interrupts, VIA/CUDA ticks) | `MemoryBus.slowWrite/slowRead`, `Machine.run` after each slice | first processor's thread | one lock around device access; device time stays on the first processor's thread |
| Kernel hooks, IPIs, started processors | `Multiprocessor.take`, `running`, `pending` | called from both processors | under the device lock |
| TLB shootdown (tlbie) | `addProcessors` → `onTLBInvalidate` flushes the other processors' TLBs directly | same thread | must become a request the other processor honours before its next translation |
| JIT | `PowerPC750.enableJIT`: one `JITEngine` per processor | already separate code caches; RAM stores all go through `jitStore` → `MemoryBus.write` | nothing shared but `pageVersions` |
| Clocks | `elapsedCycles`, time base, decrementer per processor; `runSecondary` runs each up to the first's `elapsedCycles` | level after every slice | each thread runs one slice, then all wait for each other (a barrier per slice) |

Steps
-----

1. This list.
2. One reservation per processor instead of one for the bus. Fixes a bug in today's
   `--cpus 2+`: an exception, rfi or stwcx. on one processor cleared the bus's only
   reservation, so a later store to the block another processor had reserved no longer
   cancelled it, and that processor's stwcx. could succeed as well (two holders of a lock).
   Tests: `ReservationTests.testOtherProcessorsExceptionDoesNotHideAStoreToTheBlock`,
   `testEachProcessorKeepsItsOwnReservation`.
3. Device lock.
4. `pageVersions` atomic; TLB shootdown by request.
5. Slice barrier for the clocks.
6. A thread per extra processor.
7. Measure `--cpus 1`, `2`, `4`.

Step 2 check: Tiger 10.4.11, `--cpus 2`, 4.5×, JIT, Radeon 7000 AGP, 10,000,000,000 steps
headless on clones of the disk. Before and after, both processors end in the kernel's idle
loop at 0x000AF534 with no panic and about 19,000 inter-processor interrupts each.
