# Host routines

A host routine is a loop of guest code that the emulator runs as a few host operations
instead of instruction by instruction. They are plug-ins: each is one value in
`GuestRoutines.catalogue` (`Sources/BeigeBoxCore/GuestRoutines.swift`), and nothing else in
the emulator knows about any of them.

Switch them on with `--host-routines all`, or name the ones wanted
(`--host-routines quickdraw-pattern-row-32`). They are off by default. `--graphics standard`
switches on `quickdraw-solid-span`, as it always has. `--help` lists the names; the end of a
run prints how often each one ran.

## Why a routine cannot break another system or a later version

A routine is recognised by its instruction words — every one of them, read from guest
memory each time it is about to run — and by nothing else: not an address, not a system
version, not a file name. Code from another version of the system either is those exact
instructions, and then it does exactly what they do, or differs somewhere, and then it is
not that routine and runs as any other code does. `GuestRoutineTests` checks that changing
one bit of one word is enough to turn a routine away.

So a routine written for Mac OS 8.5 does nothing on 8.6 unless 8.6 has the same loop, and
supporting 8.6's different loop is adding a second routine beside it. Neither needs to
know of the other.

## What a routine must guarantee

After a routine has run, nothing the guest could observe may differ from the interpreter
having executed the same instructions: registers, memory, device state, guest time, and the
counts of instructions attempted and retired. A boot must retire the same instructions and
draw the same picture with routines on as with them off.

`run(machine, budget)` is called with the pc at the routine's first word and the words
verified. It:

- returns 0, having changed nothing, whenever it is not sure (`cpu.runsUninterrupted(for:)`
  says whether an interrupt could arrive among the next instructions);
- completes whole passes only, worth at most `budget` instructions (the rest of the
  machine's 64-instruction slice), and returns how many instructions that was;
- makes the address translations the instructions would have made, in their order
  (`cpu.translate`), and leaves a pass that would fault to the interpreter;
- touches only memory that cannot read a clock or stop the emulator: RAM, ROM, and the video
  card's picture (`video.writesPictureOnly`). Anything else: stop before that pass;
- writes through `bus.write`, so the write counters devices and the live window rely on
  move as they would have;
- finishes with `cpu.skipTime(n)`, `cpu.countCompiled(n, attempted: n)` and
  `cpu.lastInstruction`.

`QuickDrawPatternRow` in `GuestRoutines.swift` does all of this in about fifty lines; copy it.

## Adding one

1. **Find the loop.** The live log's `DRAW:` lines say when the guest paints for long. To
   see which instruction does the writing, count the pc at each picture write (a few lines
   in `ATIRage.memoryWrite`, kept out of the tree) and disassemble around the top entries.
   The 8.5 desktop-pattern loop was found that way: 4.1 of 9 million picture writes of a
   boot came from one `stwu`.
2. **Write the routine**: its words, `run`, and a `fixture` that puts a test machine into
   the states worth trying (RAM and picture destinations, translation on and off, the loop
   ending inside the budget and not, an interrupt arriving in the middle).
3. **Add it to `GuestRoutines.catalogue`.** `GuestRoutineTests` then runs every fixture
   state on three machines — interpreting, using the routine, and using the routine with
   the block compiler — and compares them after every stretch of instructions. No test has
   to be written.
4. **Prove it on a boot**: the same `Retired:` line and screenshot checksum with
   `--host-routines` on and off.
5. **Measure it.** A routine that is not faster than the block compiler on its own loop is
   not worth having.

## What is in the catalogue

| Name | Code | Does |
|---|---|---|
| `quickdraw-solid-span` | Mac OS 8.5 QuickDraw's software fill, 18 instructions (`stfd` × 16) | 128 bytes of one colour into the picture |
| `quickdraw-pattern-row-32` | Mac OS 8.5 QuickDraw, 10 instructions | one row of a pattern into a 32-bit pixel map (the desktop pattern) |

## What to expect of them

A routine can only do as much as fits in the rest of a 64-instruction slice — six passes of
a ten-instruction loop — because devices are given their time between slices and an
interrupt must arrive where it would have. Measured on a loop painting 1920 × 1080 in
millions of colours (M4, 2026-12-09), per screen: interpreter 167 ms, compiled blocks
86 ms, `quickdraw-pattern-row-32` with compiled blocks 59 ms. With the interpreter alone,
having any routine on costs 3 to 5% everywhere else (measured on two boots), for the test every instruction's
first word is put to; with the block compiler that test is made once a block and costs
nothing measurable.
