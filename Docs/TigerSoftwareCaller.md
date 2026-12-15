# Tiger software recovery: drawing caller and Safe Boot

## Verified result

The normal software-mode boot still invokes the guest ATI accelerator. A separate
Safe Boot reaches a login screen without triggering the drawing guard. This is not
yet a verified desktop, input-response test, or color-correctness test.

## Fault diagnostic

Commit b6313a2 adds the exact stopped instruction, sixteen translated code words,
and at most sixteen stack-frame links to headless emulation-stop output
(Sources/BeigeBox/BeigeBoxCommand.swift:1151–1166). It does not suppress the error,
change device behavior, or claim success for unsupported drawing.

Release build passed: /tmp/tiger-fault-site-build.log. All 222 focused
DirectBootTests|Rage128 tests passed: /tmp/tiger-fault-site-tests.log.

## Exact guest-code match

Fresh APFS clones /tmp/tiger-fault-site.img and .nvram came from
/tmp/tiger-origin-trace.img and .nvram. The prior direct-mode recipe was unchanged.

/tmp/tiger-fault-site.log:
- 1184: software-mode Mach64 drawing guard rejected the guest request.
- 1185: PC 0x1FADFDC0, instruction 0x7C5F4D2C.
- 1186: sixteen code words, beginning 7C5F4D2C 7C0006AC 3B9C0002 7F9CD040.
- 1188–1190: caller links 0x1FAE3518, 0x1FAD9968, 0x1FAD8880.
- 1230: 4,880,648,706 retired instructions.

Read directly from that clone:
/System/Library/Extensions/ATIRagePro.kext/Contents/MacOS/ATIRagePro.
The full 64-byte code sequence occurs exactly once at file offset 0x130FC.
The Mach-O segment has file offset 828 (0x33C), virtual address zero, yielding
image virtual address 0x12DC0 and runtime relocation base 0x1FACD000.
The guest symbol table resolves the stopped address and caller links to:

- ATIRagePro::submit_buffer +0x100 (symbol value 0x12CC0).
- ATIR3Surface::submit_swap_buffer +0x1E4 (symbol value 0x16334).
- IOATIRProSurface::flush_surface +0xD4 (symbol value 0xC894).
- IOATIRProSurface::surface_flush +0x54 (symbol value 0xB82C).

Its Info.plist selects IOProviderClass IOPCIDevice, IOMatchCategory IOAccelerator,
and includes 0x47501002 in IOPCIMatch. Thus a generic firmware name does not remove
this PCI match. This evidence identifies an accelerator submission, not just
firmware framebuffer initialization.

## Safe Boot comparison

Fresh clone pair: /tmp/tiger-software-safe-long.img and .nvram, from the same origin.
Same release binary, ROM, RAM512, speed4.5, JIT on, mach64 card, graphics direct,
host-routines none, ethernet off, survey and BEIGEBOX_FAST=1.
Only the boot-flag change from the normal recipe is adding -x:

    /boot-disk:3,\mach_kernel -v -f -x rd=disk0s3 debug=0x144

The initial 12-billion-attempt run was still checking the disk. A fresh run with a
48-billion-attempt budget reached login. Do not equate attempted budget with
retired instructions.

/tmp/tiger-software-safe-long.log:
- 1184: budget exhausted, no emulation-stop error.
- 1185: 15,299,814,410 retired instructions.
- 1196: zero software INIT patches, host QuickDraw spans, and Mach64 rectangles.
- 1234–1235: 1024x768 depth code 6 screenshot saved.

Vision OCR of /tmp/tiger-software-safe-long.png returned:
Mac OS X; Safe Boot; Ink Pen; Password:; Back; Log In.
This supports reaching the login UI, not its responsiveness or correct colors.
No password was entered. The bounded run ended; no VM remains running from it.

## Normal-boot recovery — cycle 3

Commit 873913b adds `patches/tiger-disable-ragepro.py`. Run it only against a
mounted disposable clone, never the original installation. It replaces the one
`0x47501002` Rage Pro accelerator PCI match with `0xffffffff` in both the kext
Info.plist and the gzip-compressed Extensions.kextcache, preserving timestamps
and backing up each original. It leaves Extensions.mkext and other personalities
unchanged. The script validates both inputs before writing either file.

Three bounded comparisons used direct graphics, mach64, RAM512, speed4.5, JIT,
BEIGEBOX_FAST=1 and the normal boot arguments above **without -x**:

1. Changing only Info.plist on /tmp/tiger-no-accelerator.img still hit the drawing
   guard at PC 0x1FADFDC0, 4,914,137,391 retired instructions
   (/tmp/tiger-no-accelerator.log:1184–1186,1230).
2. Renaming Extensions.kextcache and Extensions.mkext on that clone avoided the
   guard but did not recover graphics. WindowServer's new 18:00:48 entry says
   it cannot open a framebuffer and selects VirtualDisplay. Screenshot OCR
   contains console text and shutdown messages, not a desktop
   (/tmp/tiger-no-accelerator-uncached.png). This is not a clean single-variable
   comparison: it reused the first boot's clone and removed both caches.
3. Fresh /tmp/tiger-no-accelerator-cache.img and .nvram clones of tiger-origin-trace
   were patched with the script, retaining the existing caches. The normal boot
   reached a Finder desktop. OCR of /tmp/tiger-no-accelerator-cache.png includes
   Finder, File, Edit, View, Go, Window, Help, Desktop, Documents, Applications,
   and a home-folder window reporting 9 items. No password was entered and no
   account configuration was changed. WindowServer's new 18:06:37 entry selects
   MappedDisplay, 1024x768, base address 0xb0015000.

The third run exhausted a 48-billion-attempt budget with 9,887,479,706 retired
instructions and zero Mach64 rectangles (/tmp/tiger-no-accelerator-cache.log:
1184–1185,1196,1234–1235). It exited; no live VM from this experiment remains.
The screenshot establishes desktop appearance, not input responsiveness or color
correctness. No pixel rotation or accelerator implementation was changed.

Release build passed (/tmp/tiger-no-accelerator-build.log); all 222 focused tests
passed (/tmp/tiger-no-accelerator-tests.log). Temporary-directory script checks
passed for exact replacement, gzip roundtrip, original backups, timestamp
preservation, repeat refusal, and invalid-cache rejection before modification.

## Next

Use the recovered normal-boot clone to verify input and compare known guest
framebuffer pixels with scanout before any channel-order change. Only then
re-enable native acceleration independently. The installer and earlier off-color
launch recipes remain unreproduced. Rage128 and unrelated working-tree files
were untouched. No parity folder is configured in the supplied task; assumed
unconfigured, so no mirroring was performed.
