# Step 6: the ROM's CPU-speed reporting path, traced and corrected

Commit `cee642c`. The guest's "67 MHz" is explained, and it was a defect in this emulator, not a display quirk.

## The path, read out of the supplied ROM

All addresses are from `roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM` (SHA-256 `6e389f7f…c55c`), disassembled directly for this trace.

1. `0xFFF033B0` calls `0xFFF03714` with `bl`, so the routine recovers the address of the data that follows the call site from LR (`mflr r3`). The tables therefore start at `0xFFF033B4`.
2. The routine reads PCI configuration register 8 of the host bridge (`0x80000008` written to CONFIG_ADDR, read back through CONFIG_DATA) and keeps the low byte, the bridge revision. Revision `>= 0x40` selects the second table set at `+0x120`.
3. The board latch value (`0xFF000004`, read at `0xFFF033A4`) supplies the table index: `(latch >> 1) & 7` for the newer set. With this machine's `0x00EC` that is index 6, and the entry stride is 72 bytes, so the entry is at `0xFFF03684`.
4. Entry word 0 is the bus frequency (66,820,000) and word 1 the time-base frequency (16,705,000, exactly bus / 4).
5. `0xFFF03760` reads **HID1** and takes its top four bits as an index into the sixteen words that follow the entry's first two: `rlwinm r5,r5,4,28,31` then `lwzx r25,r5,r3`. That word is the core frequency.

The sixteen ratios for this entry, read from the ROM:

| PLL_CFG | core frequency | ratio |
| --- | ---: | ---: |
| 0 | 66,820,000 | 1.0 |
| 1 | 501,150,000 | 7.5 |
| 2 | 467,740,000 | 7.0 |
| 3 | 66,820,000 | 1.0 |
| 4 | 133,640,000 | 2.0 |
| 5 | 434,330,000 | 6.5 |
| 6 | 167,050,000 | 2.5 |
| 7 | 300,690,000 | 4.5 |
| 8 | 200,460,000 | 3.0 |
| 9 | 367,510,000 | 5.5 |
| 10 | 267,280,000 | 4.0 |
| 11 | 334,100,000 | 5.0 |
| 12 | 534,560,000 | 8.0 |
| 13 | 400,920,000 | 6.0 |
| 14 | 233,870,000 | 3.5 |
| 15 | 0 | — |

`HID1` initialised to zero and was plain writable storage, so PLL_CFG read 0, the ROM picked the 1:1 entry, and the machine published its bus frequency as its processor frequency. 66,820,000 Hz displays as 67 MHz.

## The correction

`PowerPC750.pllConfiguration` is HID1[0:3] as a host-selected field that the guest can read but not write; the rest of HID1 remains plain storage. MPC750UM/D revision 1, Table 2-6 (PDF page 92) records those four bits as read-only, which matches the hardware reality that they reflect how the PLL pins were strapped. A reset does not clear them, because strapping is not state. The default is `0xB`, the 5:1 entry: Apple's 333 MHz Beige G3 ran a 66.82 MHz bus at a 5:1 core ratio, which is 334.1 MHz.

`BEIGEBOX_PLL=<hex nibble>` overrides the field and `BEIGEBOX_RAM=<path>` writes guest RAM at the end of a run; both exist so this claim can be rechecked.

## Measured guest observation

Two 4,000,000,000-step headless runs on separate APFS clones of `MacOS85-clean-scroll-test.img` (`lsof`-checked first), then a search of guest RAM for the Name Registry properties. Each property's value sits 0x38 bytes after its name:

| Run | `clock-frequency` (CPU node, RAM 0x2E428) | `bus-frequency` (0x2E4A8) | `timebase-frequency` (0x2E518) |
| --- | ---: | ---: | ---: |
| `BEIGEBOX_PLL=0` (previous behaviour) | 66,820,000 | 66,820,000 | 16,705,000 |
| default, PLL_CFG `0xB` | **334,100,000** | 66,820,000 | 16,705,000 |

The three clock domains stay distinct, which is what this step required. Other device nodes keep their own `clock-frequency` values (66,820,000 at 0xE9A8, 33,333,333 at 0x28378, 50,000,000 at 0x29C28) and were not disturbed.

Logs: `/tmp/beigebox-step6-guest.log`, `/tmp/beigebox-step6-guest-pll0.log`; RAM images `/tmp/beigebox-step6-ram.bin`, `/tmp/beigebox-step6-ram-pll0.bin`; clone path `/tmp/beigebox-step6-disk-path.txt`.

This is a device-tree property read out of guest memory, not a screenshot of a Mac OS window. "About This Computer" was not read, and no interactive check was made; that belongs to step 7.

## Consequence for the timing target

The hardware ratio gives **334,100,000** Hz, not the 333,000,000 the contract in `Docs/333MHzTimingContract.md` adopted from the request. Apple's own label was 333 MHz. 334,100,000 is also exactly 20 time-base ticks' worth of core cycles (16,705,000 × 20) and exactly 5 × the bus, so adopting it as the modelled rate would make the TB/DEC conversion exact at one tick per twenty cycles instead of the present 3341/66600 fraction.

Changing the modelled target is not part of this step and was not done. It should be decided in step 8 or 9, and whichever is chosen, the reported frequency must keep coming from the PLL table rather than being written to match.

## Verification

- Release build passed: `/tmp/beigebox-step6-build.log`.
- Release and debug suites each passed: 168 tests, 1 skipped, 0 failures. Logs: `/tmp/beigebox-step6-tests.log`, `/tmp/beigebox-step6-debug-tests.log`.
- New test `testPLLConfigurationIsReadOnlyToTheGuest`: HID1 reads `0xB0000000`, a guest `mtspr` of `0xFFFFFFFF` leaves `0xBFFFFFFF`, reset keeps the field, and the host can still select another configuration.

The pre-existing uncommitted DBDMA WAKE change was left untouched. No parity destination was supplied, and the project's progress records state none is configured, so no mirroring was performed.
