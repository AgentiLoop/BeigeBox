Extra processors on the Beige G3 board
=======================================

Like the AGP slot (`Docs/Radeon7000.md`), the extra processors are a convenience the real
Beige G3 never offered: the machine remains a Beige G3 in every other respect.

`--cpus 1|2|3|4` gives the board 1 to 4 PowerPC 750 processors (default 1; the live window's
Machine menu has the same choice as "Processors"). They share the memory bus. The first
processor is the one the ROM and the board's clock configuration (`--cpu-speed`,
`BEIGEBOX_PLL`) describe; the others start stopped and run only once the guest's operating
system starts them, so Mac OS 8 and 9, Rhapsody and Mac OS X Server run on the first alone.

Mac OS X 10.4.11 is the system that uses them, with `--direct-boot flat` (the Tiger presets
in the live window). Its kernel is started with 2 to 4 processors in three steps:

1. Open Firmware is asked for the processors. The host's client interface answers with a
   `cpu` node for every processor (`/PowerPC,750@1` ...), each beside the first as a package
   on the PCI host bridge, with `state` "stopped" and its number as `reg`.
2. The kernel brings up its CPU driver. Tiger's platform driver for this machine
   (AppleGossamerPE's GossamerCPU) supports one processor: it makes a driver object for each
   `cpu` node but calls every one the boot processor, makes a CPU interrupt controller for
   each, and starts and signals none. The host takes part at a few entry points of the
   kernel (xnu-792.25.20, ppc) — the CPU count it is given, starting a processor, the
   inter-processor interrupt — and does what an MP-capable platform driver would. Every
   entry point is recognised by its instruction words as well as its address, so no other
   system matches and runs unchanged on the first processor.
3. The second processor runs. It starts at the reset vector in real mode, where the
   kernel's reset handler reads the block of information `PE_cpu_start`'s caller filled in
   and jumps to the address given, with its argument in r3. The first processor's clock is
   aligned with it and continues; the two take turns on one host thread, each running the
   same guest time per pass, so their time bases stay level.

The kernel calls `ml_init_max_cpus` once for each CPU interrupt controller, and panics
("Invalid call") when it is called a second time. The host lets the first call through and
returns from the rest.
