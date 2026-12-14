# Rage 128 Pro: device foundation

## Status

`ATIRage128Pro` is an experimental, standalone `BeigeBoxCore` device. It is
not yet connected to `Machine`, firmware boot, the command line, or the live
window. This increment does not replace the existing `ATIRage` mach64 card.
There is no user-selectable Rage 128 Pro option yet, and no Tiger boot or
native ATI driver compatibility has been demonstrated.

## Implemented subset

- PCI identity 1002:5046, configuration byte lanes, command decode gates,
  BAR probing/alignment, and read-only identification fields.
- Fixed 32 MiB VRAM and a 64 MiB framebuffer BAR containing two views of it.
  Each view independently selects no swapping, 16-bit swapping, or 32-bit
  swapping through CONFIG_CNTL. No mach64 register overlay occupies VRAM.
- A 16 KiB register BAR with mirrored 8 KiB register windows; a 256-byte I/O
  BAR; MM_INDEX/MM_DATA indirect register access; PCI configuration readback.
- Linear CRTC display state for indexed 8-bit, RGB555, RGB565, 24-bit, and
  32-bit pixels, including pitch, offset, palette, and display-disable checks.
- Palette data word transfers with read/write auto-increment and six/eight-bit
  component access. Partial palette-data transfers are explicitly unsupported.
- Checked access widths, aperture boundaries, and indirect recursion. Unknown
  registers, including drawing-engine registers, throw an explicit error.
- Reset clears configuration and scanout state while preserving VRAM.

The implementation is in `Sources/BeigeBoxCore/ATIRage128Pro.swift`.
It produces `DisplayState` plus VRAM, not a rendered image or a timed display.

## Deliberate limitations

This is a PCI-only, non-legacy-VGA model (display class 0380), not a complete
physical board replica. MEMSIZE starts at the model's fixed allocation; most
unimplemented register reset values and hardware strap behavior are absent.
Supported scratch/control registers do not yet enforce every reserved-bit mask.
The PCI command bus-master bit can be retained, but no DMA engine executes.
There are no AGP/PM capabilities, interrupt source, expansion ROM, NDRV, PLL,
DDC/EDID transport, VGA ports, hardware cursor, overlay, gamma correction,
interlace, tiled scanout, raster timing, 2D acceleration, or 3D acceleration.
Offset locking and nonzero OFFSET_CNTL prevent display-state publication rather
than pretending those modes work. Register-aperture endian switching and indirect
VRAM transfers also fail explicitly. Unsupported register access must not be
replaced with fake FIFO-ready or command-complete responses to make a driver run.

Remaining integration work:

1. Connect an opt-in card to machine PCI routing, display ownership, reset,
   firmware, and renderer allocation without changing the existing default.
2. Implement and validate a Mac firmware display/ROM path and native driver
   initialization, including PLL, monitor discovery, cursor, and interrupts.
3. Implement Rage 128's own 2D commands with pixel-reference tests and guest
   driver traces; do not route them through the incompatible mach64 registers.
4. Treat 3D command processing and rendering as a separate implementation.
   PCI identification or host Metal scanout alone does not provide guest OpenGL.
5. Boot and exercise the intended guest OS before claiming compatibility.

## Register reference

ATI Technologies, *RAGE 128 PRO Register Reference Guide*,
P/N RRG-G04500-C, revision 1.01, January 2000, chapters 2–3.
An archival copy is available at:

```text
https://bitsavers.computerhistory.org/components/ati/Rage_128/RRG-G04500-C_RAGE_128_PRO_Register_Reference_Guide_Rev_1.01_200001.pdf
```

This is an original Swift implementation, not an imported emulator backend.

## Verification

`Tests/BeigeBoxCoreTests/ATIRage128ProTests.swift` contains nine tests covering
PCI lanes and BARs, decoding, indirect/mirrored registers, both framebuffer
endian views, full VRAM access, CRTC guards, palette access, reset, and failures.
These test the implemented model; they are not hardware-oracle or guest-boot tests.

On December 14, 2026:

- `swift build` succeeded.
- `swift test --filter ATIRage128ProTests`: 9 tests, zero failures.
- `swift test --filter 'ATI|PCIConfigurationTests|MetalScanoutTests'`:
  64 tests, 3 skipped, zero failures.

The debug build also reported existing Sendable-capture, unreachable benchmark
code, and linked-library deployment-target warnings outside the new files.
