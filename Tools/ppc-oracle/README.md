# PowerPC instruction oracle

Differential test of the BeigeBox PowerPC 750 interpreter against QEMU's 750 model.
QEMU is used only as an installed binary (`qemu-system-ppc`); none of its source is used.

- `gen.py SEED N TAG [generators]` builds a 4 MiB ROM of N random instructions (integer,
  load/store, string, branch, CR, SPR and floating point, with random FPSCR rounding modes),
  runs it on `qemu-system-ppc -M g3beige` with one instruction per translation block and
  `-d cpu,fpu,nochain`, and writes the per-instruction register states to `/tmp/diff/TAG.q`.
- `OracleReplayTests` (run with `BB_DIFF_TAGS=TAG,...`) loads each oracle state, executes one
  instruction and writes mismatches to `/tmp/diff/TAG.res`.
- `run.sh "SEEDS" N [generators]` does both and prints a summary (`summ.py`);
  `filt.sh` lists only mismatches in defined behaviour. Copy the scripts to `/tmp/diff` first.
  `BB_CONF="-c release -Xswiftc -enable-testing"` tests the optimized build, `REUSE=1` skips QEMU.

Ignored as undefined or as oracle artefacts: divide by zero or overflow results, the upper
32 bits of fctiw/fctiwz/mffs results, FPSCR-only differences (QEMU sets FX on every inexact
result and clears FI on compares), and a state logged twice by QEMU. Not covered: FR,
fres/frsqrte estimates, enabled FP exceptions, the MMU, exceptions and supervisor state.

State on 2026-12-06: 46,000 instructions, no mismatch in defined behaviour, debug and release.
