# BeigeBox

An original Swift emulator project targeting the **Beige Power Macintosh G3** and eventually **Mac OS 8, Mac OS 9, and Mac OS X 10.0**.

**Status: initial CPU/ROM bring-up, not an OS-capable emulator.** No operating system boots yet. There is no graphical frontend, framebuffer, storage controller, audio, or keyboard/mouse path. The executable is a bounded diagnostic runner, not a finished virtual Macintosh.

## Build and run

Requires Swift 6 and macOS 13 or later. No third-party package dependencies.

```sh
swift build -c release
swift test
swift test -c release

swift run -c release BeigeBox \
  --rom '/path/to/1997-11 - 78F57389 - Power Mac G3 (v3).ROM' \
  --steps 100000 --trace 20

swift run -c release BeigeBox \
  --rom '/path/to/1997-11 - 79D68D63 - Power Mac G3 desktop.ROM' \
  --steps 100000
```

Open `Package.swift` in Xcode to browse the package. The command-line build and test routes above were exercised; an Xcode application project is not included.

Options: `--rom PATH` (required), `--steps N` (default 1,000,000), `--ram-mib N` (default 64), `--trace N` (default 0). Run with `--help` for bounds. Exit 0 means the instruction budget expired, **not** that an OS booted. Exit 1 is an input error; exit 2 is an explicit emulation stop.

## Implemented foundation

- Original instruction-at-a-time 32-bit PowerPC interpreter: integer arithmetic, carry/overflow, comparisons, condition registers, branches, rotates/masks, shifts, scalar and multiple loads/stores, byte-reversed accesses, reservations, selected SPRs, and segment/BAT register storage (`Sources/BeigeBoxCore/PowerPC750.swift:6`).
- Separate instruction/data BAT translation, validity and protection checks. Translation misses stop; there is no silent identity-map fallback (`Sources/BeigeBoxCore/PowerPC750.swift:340`).
- Checked big-endian RAM, read-only 4 MiB ROM at `0xFFC00000`, and non-overlapping MMIO mappings (`Sources/BeigeBoxCore/MemoryBus.swift:29`). Reset execution begins at `0xFFF00100` (`Sources/BeigeBoxCore/PowerPC750.swift:8`).
- MPC106/Grackle map-B PCI configuration transport, host identification and PICR1/PICR2 subset: byte-lane access, read-only straps, sticky flash lockout and disabled-L2 flush requests. Unsupported modes stop before changing register state (`Sources/BeigeBoxCore/Grackle.swift:8`, `Sources/BeigeBoxCore/Grackle.swift:42`). Timing fields are retained, not cycle-simulated.
- Standalone VIA port direction, timer, IFR/IER and IRQ model. **Not connected to the machine**; timers use abstract decrement ticks, not accurate PHI2 timing (`Sources/BeigeBoxCore/VIA6522.swift:1`).
- ROM size checking, SHA-256 reporting, bounded execution, recent-instruction history, register dumps (`Sources/BeigeBox/BeigeBoxCommand.swift:48`).

The interpreter is cacheless: ordering instructions are synchronous and cache maintenance does not simulate cache lines. L1 flash/L2 invalidation complete immediately. Time base increments once per retired instruction, **not at real hardware frequency**. The decrementer does not run and guest exceptions/interrupts are not delivered. Processor version `0x00080000` and Grackle revision `0x40` are selected initial model identities, not measurements of a particular physical machine. RAM is zero-filled independently of Grackle memory-controller programming. Those shortcuts are bring-up limitations, not claims of hardware fidelity.

## Verified milestone — December 6, 2026

On Apple Silicon with Apple Swift 6.4.2:

- Debug and release builds succeeded.
- 33 XCTest cases passed in both debug and release: 19 CPU/bus tests and 14 chip/MMIO tests. The six new PICR tests cover reset values, byte lanes, read-only straps, rejected writes, sticky lockout and CPU/bus initialization sequences. Tests are an initial regression suite, not architectural certification.
- Both supplied ROMs executed **252 instructions** from reset with a 1,000,000-instruction budget in both debug and release.
- Both stop at **PC `0xFFF031B0`**, instruction **`0x7C608C2C`**, attempting to read unimplemented Grackle configuration register **`0x70`**. PICR1/PICR2 initialization now proceeds past the previous 215-instruction stop; this is not a boot screen or OS boot.
- Both ROMs were SHA-256 checked before and after execution and remained unchanged. Neither ROM is copied into the repository.
- CLI help, missing file, invalid/unknown options, and a one-instruction budget were exercised.

| Supplied ROM header | Size | SHA-256 |
| --- | --- | --- |
| `78F57389` | 4,194,304 bytes | `6e389f7f2621d0a8e0302a68946cb49eef4fe17a650a0b5da1c0314e53b5c55c` |
| `79D68D63` | 4,194,304 bytes | `024a58cbd78d2f019b36cf7c043e4e0c9a493935fed5b8b835279d8496b4aedb` |

These are observed file hashes, not an authenticity certification. Supply your own legally obtained ROM and OS media; neither is distributed here.

## Roadmap toward the requested operating systems

1. Continue Grackle configuration at register `0x70` and implement memory-controller reset/programming behavior from the manual; extend ROM traces one documented device interaction at a time.
2. Finish PowerPC privileged/exception behavior, page-table MMU, protection, interrupt delivery, decrementer/time-base scheduling, remaining integer/string instructions and FPU/FPSCR. Add independent instruction conformance vectors.
3. Implement Heathrow PCI configuration and BARs, interrupt controller and DBDMA; establish documented reset mappings. Wire VIA to CUDA/ADB/RTC with real clock domains and protocol state machines.
4. Bring up a Metal display frontend early, clearly separating host test patterns from guest-generated video; implement the selected onboard video adapter, input devices and boot storage controllers with read-only disk-image support first. Add serial/debug output and firmware diagnostics.
5. Reach ROM/Open Firmware operation, then validate separately with user-supplied Mac OS 8, 9 and X 10.0 install media. Record exact release compatibility, boot evidence and failures rather than assuming one OS validates another.

No emulator source was copied or consulted in this implementation. See `Docs/References.md` for primary hardware manuals and explicit modeling boundaries.
