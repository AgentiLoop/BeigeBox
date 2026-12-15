# Tiger software-framebuffer recovery

## Scope

Recover the unaccelerated desktop before changing pixel channels or enabling native
Rage Pro drawing. Preserve experimental Rage 128 support and the original guest disks.
This cycle establishes a selectable firmware-identity experiment, not a working desktop.

## Historical configuration difference

`git show 1cae264 -- Sources/BeigeBoxCore/OpenFirmwareClient.swift` shows that the
native-driver identity change replaced node 6's `name = display` with
`ATY,mach64_3DUPro` and added that same `compatible` string.
`git show 059b931 -- Sources/BeigeBoxCore/OpenFirmwareClient.swift` shows that the
framebuffer address had separately moved from 0x81000000 to the big-endian aperture
at 0x81800000. These are separate changes, not evidence that a channel rotation is needed.
The exact recipes for the two earlier off-color desktops and installer GUI have not
been recovered or reproduced in this cycle.

## Implemented experiment

Commit 7b746f8 uses `display` for the firmware node's name and compatibility string
when `machine.softwareDrawing` is true. Native mach64 mode retains its identity;
Rage 128's separate identity override is unchanged
(Sources/BeigeBoxCore/OpenFirmwareClient.swift:224–238,281–287).
The CLI already selects softwareDrawing with `--graphics direct` or `standard`
(Sources/BeigeBox/BeigeBoxCommand.swift:303–307).
PCI vendor/device properties remain published. A generic name therefore must NOT
be treated as a guarantee that native guest PCI drivers cannot match.

Commit 8cbdfb4 tests software identity, the screen handle, framebuffer properties,
and a known big-endian word: writing 0x00123456 at 0x81800000 produces VRAM bytes
56 34 12 00 and reads back unchanged
(Tests/BeigeBoxCoreTests/DirectBootTests.swift:174–198).
This establishes bus byte mapping only, not the format selected by WindowServer or
correct desktop scanout colors. No channel-rotation change was made.

## Disposable installed-system boot

Source: /tmp/tiger-origin-trace.img and matching .nvram, copied with APFS cloning to
/tmp/tiger-software-baseline.img and .nvram. Original installed media was not booted.

- ROM: roms/1997-11 - 78F57389 - Power Mac G3 (v3).ROM
- direct-boot: flat
- boot arguments: /boot-disk:3,\mach_kernel -v -f rd=disk0s3 debug=0x144
- RAM: 512 MiB; CPU speed: 4.5; JIT: on
- video-card: mach64; graphics: direct; host-routines: none
- ethernet: off; survey enabled; budget: 12,000,000,000 instructions
- environment: BEIGEBOX_FAST=1, BEIGEBOX_RAM=/tmp/tiger-software-baseline.ram
- requested screenshot: /tmp/tiger-software-baseline.png

The run exited 2 on the software-mode drawing guard:
`Guest requested Mach64 drawing in a software graphics mode`.
Evidence: /tmp/tiger-software-baseline.log:1184.
Retired 4,833,818,927 instructions, PC 0x1F92DDC0 (line 1218).
This is a reproducible rejected native drawing request, NOT a recovered software GUI.
No screenshot or responsive desktop is claimed. RAM was saved for the next diagnosis.

## Verification and next step

Release build passed (/tmp/tiger-software-baseline-build-fixed.log).
All 222 DirectBootTests|Rage128 tests passed, zero failures
(/tmp/tiger-software-baseline-tests-fixed.log).
Build retains the existing deployment-target warnings from Homebrew libraries.

Next: identify the guest caller of the rejected drawing request and compare native
matching against the installer/earlier desktop configuration. Isolate the native
driver on a disposable guest clone if necessary; do not silence the drawing guard,
fake acceleration, or rotate pixels before the actual framebuffer format is known.
No parity destination was provided or identified; assumed unconfigured.
