# Graphics-mode verification — December 8, 2026

## Implemented behavior

- `direct`: software QuickDraw; the verified ATI Graphics Accelerator 3.4 INIT is bypassed in RAM.
- `standard`: the same software path plus guarded host execution of the observed 128-byte native QuickDraw solid-span loop. Unsupported drawing runs normally in the interpreter.
- `mach`: existing Mach64 engine, still the default.
- No guest extension is moved or edited on disk. Unknown accelerated drivers that issue drawing commands in software modes stop explicitly instead of silently losing those commands.

Implementation: `Sources/BeigeBox/BeigeBoxCommand.swift:114–143`, `Sources/BeigeBoxCore/QuickDrawAcceleration.swift:18–54`, `Sources/BeigeBoxCore/ATIRage.swift:282–298`. Tests: `Tests/BeigeBoxCoreTests/QuickDrawAccelerationTests.swift`.

The continuation corrected bus write accounting in the fast path, added register/ROM overlay rejection, wired both software modes into the CLI, and added explicit unsupported-driver stops. This does **not** establish that the bus-accounting omission caused the originally reported visual corruption.

## Automated checks

- Release build succeeded.
- Debug suite: 183 tests, 5 skipped, 0 failures.
- Release suite: 183 tests, 1 skipped (physical optical media), 0 failures.
- QuickDraw tests cover interpreter equivalence, registers/time, write accounting, aperture byte ordering at 8/15/16/32-bit depths, untranslated data, machine dispatch, tracing fallback, register/ROM overlays, and unsupported-driver rejection.
- CLI checks passed for all three names, default `mach`, both legacy `--mach64` values, invalid mode rejection, and conflicting-option rejection.

Logs: `/tmp/bb-final-suite.log`, `/tmp/bb-final-release-suite.log`, `/tmp/bb-final-release.log`.

## Guest run

Headless Mac OS 8.5 on separate copy-on-write clones of `/tmp/beigebox-mach64-on.img`; 64 MiB RAM; ROM `1997-11 - 78F57389 - Power Mac G3 (v3).ROM`; 1600×1200, 32-bit display; Ethernet disconnected; fixed clock 1796600000; 15 billion attempted instructions per run. No host windows or mouse automation were used. Guest input was delivered by the existing headless script mechanism.

| Mode | In-memory INIT patches | Host spans | Mach64 rectangles | Host seconds |
|---|---:|---:|---:|---:|
| direct | 1 | 0 | 0 | 199.04 |
| standard (final code) | 1 | 38,835 | 0 | 235.97 |
| mach | 0 | 0 | 2,944 | 194.62 |

These runs overlapped on the host, so the timings are not an isolated benchmark. `standard` was slower overall here; the implementation is a limited host fast path, not an established end-to-end speedup.

Artifacts use `/tmp/bb-final-direct`, `/tmp/bb-final-verified-standard`, and `/tmp/bb-final-mach` prefixes (`.log`, `.img`, `.script`, and screenshot suffixes below). The `verified-standard` run uses the final bus-accounting fix.

Screenshots: `-before.png`, `-file-open.png`, `-file-closed.png`, `-apple-open.png`, `-apple-closed.png`, `-file-reopen.png`, `-restored.png`, `-end.png`.

- All eight final standard screenshots equal the corresponding direct screenshots pixel-for-pixel.
- Direct and Mach desktop, open File menu, and open Apple menu screenshots also match exactly.
- Closing the first File menu restores the entire initial frame exactly in both direct and Mach runs.
- Later restoration/reopening differs by 38 pixels outside the checked upper-left 300×300 menu region; OCR records the clock advancing from 11:39 PM to 11:40 PM. The menu region has zero differences.
- Cropped menu-bar OCR reads `File Edit View Special Help` and `Finder` before/after menu use. Open-menu OCR reads File actions (New Folder, Open, Print, Move To Trash, etc.) and Apple-menu entries (About This Computer, Apple System Profiler, Control Panels, etc.).

Whole-desktop OCR initially returned gibberish from the repeating desktop background. Cropped menu-bar OCR and open-menu OCR were used instead; the whole-desktop output was not evidence of a corrupted menu bar.

## Scope and limitations

These are repeatable headless checks of File and Apple menus on one Mac OS 8.5 image at one guest display depth. Unit tests cover additional depths, but live host-window pacing, every menu/application, display-mode switching, other ATI INIT versions, and other OS versions are not certified. No new Mach64 rendering fix was needed to pass this specific comparison. The original reported visual symptom was not independently reproduced in the final test runs.

Restart BeigeBox itself after rebuilding; restarting only the guest does not load the updated host executable.
