# Hardware references and modeling boundaries

Primary manufacturer documents checked during development; no other emulator implementation was consulted or copied. This is an incomplete bring-up implementation, not an architectural conformance claim.

## Accessible manuals

- Motorola/Freescale **MPC750 RISC Microprocessor Family User's Manual**, MPC750UM/D, revision 1, December 2001: `https://www.nxp.com/docs/en/reference-manual/MPC750UM.pdf`. Table 2-19 documents MSR `0x00000040` and decrementer `0xFFFFFFFF` at hard reset. Chapters 2, 4 and 5 cover the programming model, exceptions and MMU. Section 2.1.5 describes L2 control; real L2 invalidation is not instantaneous.
- Motorola/Freescale **MPC106 PCI Bridge/Memory Controller User's Manual**, MPC106UM/AD, revision 2, July 2003: `https://www.nxp.com/docs/en/reference-manual/MPC106UM.pdf`. Pages 3-16/3-17 illustrate map-B configuration transfers at `0xFEC00000` and `0xFEE00000`; Table 3-10 specifies the identification/header registers. Table 3-38 documents PICR1 at `0xA8`, the current ROM stop point.
- Western Design Center **W65C22 datasheet**, September 13, 2010: `https://www.westerndesigncenter.com/wdc/documentation/w65c22.pdf`. Sections 2.1 and 2.5–2.9 describe ports and timers; section 2.14 covers interrupts. This generic chip manual does not establish the wiring or complete behavior of Apple's integrated VIA. The standalone model has not been validated against physical hardware.

## Further references to retrieve

- **Programming Environments Manual for 32-Bit Implementations of the PowerPC Architecture**, MPCFPE32B, for complete per-instruction definitions. Attempted URL `https://www.nxp.com/docs/en/reference-manual/MPCFPE32B.pdf` was inaccessible through the research browser. Source comments name the intended architectural reference; not every opcode has been checked against a retrieved copy.
- Apple's original Beige Power Macintosh G3 developer notes for actual motherboard wiring, Heathrow/CUDA/DBDMA, video, storage, interrupts, and ROM aliases. Those integrations are not implemented and must not be inferred merely from generic PCI or VIA chip documentation.

## Deliberate limits

- Zero-filled undefined reset registers are deterministic bring-up choices, not measured reset values.
- PVR and bridge revision are selected model values. No host hardware is probed.
- Cache maintenance is synchronous in a cacheless interpreter. Reservations are invalidated conservatively by any bus write. There is no multi-CPU coherence model.
- BAT-only translation stops on misses and protection faults. Page tables and architectural exception delivery are future work.
- Grackle's initial configuration header is a diagnostic subset, not a completed reset/register model. Unsupported register accesses fail rather than return fabricated success.
- VIA is neither mapped into the CLI machine nor wired to CPU interrupts. Its timer tick omits the load/reload pipeline and PHI2 edge timing; it cannot validate CUDA timing.
- Neither operating-system compatibility nor complete hardware accuracy is claimed.
