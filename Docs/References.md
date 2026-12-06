# Hardware references and modeling boundaries

Primary manufacturer documents checked during development; no other emulator implementation was consulted or copied. This is an incomplete bring-up implementation, not an architectural conformance claim.

## Accessible manuals

- Motorola/Freescale **MPC750 RISC Microprocessor Family User's Manual**, MPC750UM/D, revision 1, December 2001: `https://www.nxp.com/docs/en/reference-manual/MPC750UM.pdf`. Table 2-19 documents MSR `0x00000040` and decrementer `0xFFFFFFFF` at hard reset. Chapters 2, 4 and 5 cover the programming model, exceptions and MMU. Section 2.1.5 describes L2 control; real L2 invalidation is not instantaneous.
- Motorola/Freescale **MPC106 PCI Bridge/Memory Controller User's Manual**, MPC106UM/AD, revision 2, July 2003: `https://www.nxp.com/docs/en/reference-manual/MPC106UM.pdf`. Pages 3-16/3-17 illustrate map-B configuration transfers at `0xFEC00000` and `0xFEE00000`; Table 3-10 specifies the identification/header registers. Tables 3-38 and 3-40 (printed pages 3-57–3-66) were checked for PICR1/PICR2 reset fields, read-only fields, disabled-L2 flush and sticky flash lockout. Tables 3-16–3-18 (printed pages 3-29–3-32) were checked for PMCR1/PMCR2/ODCR reset fields, reserved bits, power enable and memory-driver encodings. Both ROMs now stop after 269 retired instructions at PCI configuration target `0x80008010`; its device identity has not yet been established from board documentation.
- Western Design Center **W65C22 datasheet**, September 13, 2010: `https://www.westerndesigncenter.com/wdc/documentation/w65c22.pdf`. Sections 2.1 and 2.5–2.9 describe ports and timers; section 2.14 covers interrupts. This generic chip manual does not establish the wiring or complete behavior of Apple's integrated VIA. The standalone model has not been validated against physical hardware.

## Further references to retrieve

Cycle 4 routing reference: MPC106UM Figure 7-8 and Table 7-4, printed pages 7-19–7-20, retrieved from NXP. CONFIG_ADDR fields select bus, device, function and register; local external IDSEL targets use device numbers 10–30. Device 10 maps to AD31; devices 11–30 map to matching AD signals. Thus `0x80008010` selects bus 0/device 16/function 0/register `0x10`. This establishes routing, not the attached chip's identity or BAR behavior.

- **Programming Environments Manual for 32-Bit Implementations of the PowerPC Architecture**, MPCFPE32B, for complete per-instruction definitions. Attempted URL `https://www.nxp.com/docs/en/reference-manual/MPCFPE32B.pdf` was inaccessible through the research browser. Source comments name the intended architectural reference; not every opcode has been checked against a retrieved copy.
- Apple's original Beige Power Macintosh G3 developer notes for actual motherboard wiring, Heathrow/CUDA/DBDMA, video, storage, interrupts, and ROM aliases. Those integrations are not implemented and must not be inferred merely from generic PCI or VIA chip documentation.

## Deliberate limits

- Zero-filled undefined reset registers are deterministic bring-up choices, not measured reset values.
- PVR and bridge revision are selected model values. No host hardware is probed.
- Cache maintenance is synchronous in a cacheless interpreter. Reservations are invalidated conservatively by any bus write. There is no multi-CPU coherence model.
- BAT-only translation stops on misses and protection faults. Page tables and architectural exception delivery are future work.
- Grackle's initial configuration header is a diagnostic subset, not a completed reset/register model. Unsupported register accesses fail rather than return fabricated success.
- Local PCI configuration endpoints can now be attached independently by device/function (`Sources/BeigeBoxCore/Grackle.swift:21`). Nonlocal, disabled and unattached cycles still stop diagnostically; master-abort status and special cycles are not modeled. The CLI has no external endpoint attached. `Tests/BeigeBoxCoreTests/PCIConfigurationTests.swift:5` is explicitly a transport fixture, not hardware emulation.
- PICR1/PICR2 model choices: map B, memory-bus ROM and processor 0; reset values `0xFF100010`/`0x000C060C`. Timing fields are retained without cycle timing. Bridge L2 enable/update, map A, little endian, local-bus slave and flash-write requests stop atomically. MCP/TEA enable bits do not yet deliver guest errors. See `Sources/BeigeBoxCore/Grackle.swift:8` and `:78`.
- PMCR1/PMCR2/ODCR at `0x70–0x73` reset to `0x0000`/`0x00`/`0xCD`. Reserved bits read zero. Power-management activation and reserved ODCR memory-driver encodings stop atomically; this rejection is a diagnostic policy, not a modeled hardware exception. Inactive mode preferences, clock-output selection, MCP sharing and drive strengths are retained without power-state, pin or electrical simulation. See `Sources/BeigeBoxCore/Grackle.swift:13` and `:55`.
- VIA is neither mapped into the CLI machine nor wired to CPU interrupts. Its timer tick omits the load/reload pipeline and PHI2 edge timing; it cannot validate CUDA timing.
- Neither operating-system compatibility nor complete hardware accuracy is claimed.
