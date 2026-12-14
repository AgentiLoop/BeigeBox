# Rage 128 Pro: experimental 2D and 3D device

## Status

`ATIRage128Pro` is an experimental, standalone `BeigeBoxCore` device. It is
not yet connected to `Machine`, firmware boot, the command line, or the live
window. This increment does not replace the existing `ATIRage` mach64 card.
There is no user-selectable Rage 128 Pro option yet, and no Tiger boot or
native ATI driver compatibility has been demonstrated.

The device now executes a synchronous subset of Rage 128 drawing commands into
VRAM, including untextured 3D triangles. This is software emulation of the guest
engine, not host-GPU acceleration, complete OpenGL support, or Quartz Extreme.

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
- Reset clears configuration, scanout, engine registers, and incomplete PM4
  packets while preserving VRAM.

### 2D rectangle engine

Register-driven solid fills and VRAM-to-VRAM copies support indexed 8-bit,
RGB555, RGB565, and 32-bit pixels. The engine implements ternary raster operations,
write masks, destination scissoring, surface offsets/pitches, coordinate aliases,
and directional overlapping copies. Source-dependent operations require a color
VRAM source; brush-dependent operations require a solid brush. Width writes at
DST_WIDTH, DST_HEIGHT_WIDTH, or DST_WIDTH_HEIGHT trigger drawing.

Surface bounds are checked before drawing. Unsupported brush/source modes,
tiled surfaces, auxiliary clipping, and color comparison fail explicitly.
Accepted operations finish synchronously; GUI_STAT reports 64 free FIFO slots.

### PM4 and untextured 3D

PM4_BUFFER_CNTL accepts disabled mode or 192-word PIO mode (0x10000000).
32-bit writes to PM4_FIFO_DATA_EVEN/ODD feed a bounded command parser:

- Packet 0 sequential or repeated writes to supported engine/context registers.
- Packet 1 writes to two supported registers.
- Packet 2 padding and packet 3 NOP.
- Packet 3 3D_RNDR_GEN_PRIM (0x2500), with inline vertex formats 8/9:
  float X/Y/Z, optional RHW, packed ARGB diffuse color.

Triangle lists, fans, and strips use flat or Gouraud shading, face culling,
scissoring, and a top-left pixel-coverage rule. Color targets support RGB555,
RGB565, and 32-bit pixels with a plane mask. Linear 16-bit and 24-bit depth
buffers support comparisons and optional writes; the unused high byte of a
24-bit depth pixel is preserved. Alpha testing precedes depth writes. Additive
clamped blending supports factor encodings 0 through 10.

The model accepts finite screen coordinates within +/-8192 and normalized Z
in [0, 1]. Optional RHW must be finite and positive; no texturing is performed.
A complete primitive packet's vertices and affected surface bounds are validated
before any of its triangles alter VRAM. Rejected complete packets are discarded
so the next command can proceed; reset or mode changes discard partial packets.
Register packets are validated for allowed destinations before execution, but
are not transactions that roll back earlier drawing triggers if a later write
fails. Packets are capped at 4096 total words. Status tracks incomplete packets;
accepted complete drawing commands execute immediately.

Implementation: `Sources/BeigeBoxCore/ATIRage128Pro.swift`.
It produces VRAM pixels and `DisplayState`, not a timed display.

## Deliberate limitations

This is a PCI-only, non-legacy-VGA model (display class 0380), not a complete
physical board replica. MEMSIZE starts at the model's fixed allocation; most
unimplemented register reset values and hardware strap behavior are absent.
Supported scratch/control registers do not enforce every reserved-bit mask.
The PCI command bus-master bit can be retained, but no DMA engine executes.
There are no AGP/PM capabilities, interrupt source, expansion ROM, NDRV, PLL,
DDC/EDID transport, VGA ports, hardware cursor, overlay, gamma correction,
interlace, tiled scanout, or raster timing.

The drawing subset does not implement textures, stencil operations, fog,
dithering, antialiasing, points/lines, indexed vertices, DMA/ring-buffer fetching,
PM4 microcode execution, context save/restore, host-data blits, or patterned
brushes. Nonzero 3D window offsets are rejected. Context-register alias behavior
and exact hardware rounding/coverage remain unverified. The linear depth model
is not a substitute for tiled depth support used by native drivers.

Offset locking and nonzero OFFSET_CNTL prevent display-state publication rather
than pretending those modes work. Register-aperture endian switching and indirect
VRAM transfers fail explicitly. Unsupported accesses must not be replaced with
fake command completion just to make a driver run.

Remaining integration work:

1. Connect an opt-in card to machine PCI routing, display ownership, reset,
   firmware, and renderer allocation without changing the existing default.
2. Implement and validate a Mac firmware display/ROM path and native driver
   initialization, including PLL, monitor discovery, cursor, and interrupts.
3. Extend drawing and command submission against guest driver traces and hardware
   references, including textures, tiled depth, and DMA.
4. Boot and exercise the intended guest OS before claiming compatibility.
   PCI identification, model-level triangle tests, and host Metal scanout do not
   establish working guest OpenGL or Quartz Extreme.

## Register and command references

ATI Technologies, *RAGE 128 PRO Register Reference Guide*,
P/N RRG-G04500-C, revision 1.01, January 2000, chapters 2–3 (archival reference;
retrieval of this PDF during the acceleration work was unsuccessful).

The acceleration work used the ATI/Precision Insight Mesa 7.11 register header
and X.Org's Rage 128 driver packet emission as primary source references.
X.Org emits vertex format, primitive control, then inline vertices for packet
0x2500 (`r128_exa_render.c`, lines 670–702). Depth normalization, pitch units,
and exact hardware rasterization still require independent validation.

```text
https://bitsavers.computerhistory.org/components/ati/Rage_128/RRG-G04500-C_RAGE_128_PRO_Register_Reference_Guide_Rev_1.01_200001.pdf
https://raw.githubusercontent.com/notaz/mesa/mesa-7.11/src/mesa/drivers/dri/r128/server/r128_reg.h
https://raw.githubusercontent.com/freedesktop-unofficial-mirror/xorg__driver__xf86-video-r128/master/src/r128_exa_render.c
```

This is an original Swift implementation, not an imported emulator backend.

## Verification

`Tests/BeigeBoxCoreTests/ATIRage128ProTests.swift` contains 24 tests covering
PCI/aperture/scanout behavior, rectangle pixels and overlap, and MMIO-submitted
PM4 triangles. The ten PM4 tests check flat/Gouraud pixels, color formats,
plane masks, depth occlusion/read-only depth, alpha/blending order, culling,
scissoring, fans/strips/shared edges, register packet formats, partial packets,
malformed commands, surface bounds, and reset/recovery.

On December 14, 2026:

- `swift test --filter ATIRage128ProTests` built successfully and executed
  24 tests with zero failures.
- `swift test --filter 'ATI|PCIConfigurationTests|MetalScanoutTests'` executed
  79 tests with 3 skipped and zero failures.

These are model-level regression tests, not hardware-oracle, guest-boot,
native-driver, or performance tests.

Builds reported Sendable-capture and linked-library deployment-target warnings
outside the changed files.
