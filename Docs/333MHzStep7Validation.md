# Step 7: validation of a separate Clean85 copy

Every run below used an APFS `cp -c` clone of `~/Documents/BeigeBoxDisks/MacOS85-clean-scroll-test.img`, made after an `lsof` check found no open holder. The original image was never opened.

## The timing work changed nothing on screen

The decisive check first. The same boot was run on this session's HEAD (`635c347`) and on the pre-timing baseline (`dffbc64`, a detached worktree at `/tmp/bb-baseline`), with the same ROM, the same fixed clock (`BEIGEBOX_CLOCK=1796600000`), the same 12,000,000,000-step budget and the same screenshot:

| | HEAD `635c347` | baseline `dffbc64` |
| --- | --- | --- |
| screenshot SHA-256 | `1e88d370…13fd8` | `1e88d370…13fd8` |
| ATI engine rectangles | 2829 | 2829 |
| unimplemented draws | none | none |
| sound frames played | 101,080 | — |
| guest Ticks (0x16A) | 21,246 | 21,579 |

The two screenshots are **byte-identical**. The guest Ticks differ by 1.5%, which is the VIA rate correction from `bda90a9` (795,476 ticks/s rounded down to the intended 783,360), not a drawing change.

## Boot, menu bar and clock

`Video: enabled true 1600x1200 8 bpp`. OCR of the top 20 rows of the 12-billion-step screenshot reads:

> `@ File Edit View Special Help 11:39PM [Finder`

so the menu bar is at the top, full width, carries the Finder's menus, a running clock and the application menu. The bar at the bottom left of the screen is the Control Strip. Guest Ticks reached 21,246 at 12 billion steps and 24,845 at 14 billion, so the 60 Hz tick never stopped.

## Menus open, highlight and erase cleanly

A scripted session (`BEIGEBOX_SCRIPT`, starting at 11,500,000,000) pressed the Apple menu, released, clicked the desktop, then did the same with the Special menu, taking six screenshots. Log: `/tmp/beigebox-step7-menus.log`; images in `/tmp/s7`.

- The Apple menu drew a clean panel at x 9–207, y 20–404 with twenty item rows, item icons, separators and a one-pixel border, nothing outside it. Pressing the Special title inverted that title and drew its smaller panel.
- Comparison of the pixels **under** each menu, before opening and after closing (`Tools/screenshot/inspect.py diff`):

| region | before vs after | control: menu open |
| --- | ---: | ---: |
| Apple menu, x 0–215, y 20–406 | 70 differing pixels, all of them the mouse pointer at x 14–21 | 76,407 |
| Special menu, x 160–340, y 20–210 | **0** | 12,539 |
| whole screen below the menu bar | 1,109 differing pixels | — |

Every one of those 1,109 pixels is accounted for: the arrow pointer left x 14–21, y 15–30 and arrived at x 768–830, y 576–614, and the hard-disk icon at x 1504–1573, y 32–95 went from selected to deselected because the script clicked the empty desktop to dismiss each menu (confirmed by cropping that icon in both images). The two "after" screenshots are identical to each other.

So menus and the menu bar paint, highlight and erase correctly at 1600×1200×8 on this build. No corruption was reproduced.

## Covered by the long run

- Disk: IDE channel 0 served 8,269 `C4` (READ MULTIPLE) commands plus `20`, `91`, `C5`, `C6`, `EC`, `EF`, with no stop.
- Audio: 101,080 frames at 44,100 Hz, peak 32,768 (the ROM chime), codec registers as Mac OS 8.5 leaves them.
- Freeze check: 14 billion steps, exit 0, Ticks still advancing, no emulator stop and no `LOOP?` condition.
- Regression suite: release and debug each 168 tests, 1 skipped, 0 failures (`/tmp/beigebox-step7-tests.log`, `/tmp/beigebox-step7-debug-tests.log`).

## Not covered, and why

- **Idle/wake and the guest/wall ratio.** The headless runner never calls `Machine.idle`; only the live window rests the guest, and it needs a Metal display, which an unattended headless session has no way to drive. The `guest/wall` figure added in step 5 therefore remains unmeasured on a real desktop.
- **HTTP networking.** NAT was attached in every run, but nothing in the guest was driven to fetch a page, so no request was made. Earlier sessions observed ARP, DNS and TCP working; that is not evidence from this run.
- **Real mouse and keyboard through the window.** Scripted input enters through CUDA exactly as the live window's does, but the `GuestView` path itself is untested here. This is the one path the 2026-12-06 Apple-menu report implicated, and it is still unexercised.
- The screenshots are the emulator's own scanout, not a photograph of the host window.

## Tool added

`Tools/screenshot/inspect.py` (`map`, `crop`, `diff`, `row`) is the measuring instrument used above. Its header records the trap that nearly produced a false bug report here: `sips -s format bmp` writes a **negative-height, top-down** BMP, and reading it bottom-up flips the picture, which makes the Control Strip at the bottom of the screen look like a quarter-width corrupted menu bar at the top.

The pre-existing uncommitted DBDMA WAKE change was left untouched. No parity destination was supplied, and the project's progress records state none is configured, so no mirroring was performed.
