# USB storage work in progress

Physical USB-stick access is **not available yet**. Do not pass a raw disk path to
an existing disk-image option as a substitute. No new USB option has been added
to the launcher, and this foundation is not attached to the emulated machine.

## Implemented and tested

- An isolated, internal single-LUN bulk transport engine with 64-byte packets,
  command/status wrappers, halt/reset handling, and transfer residue reporting
  (`Sources/BeigeBoxCore/USBMassStorage.swift:84–225`).
- INQUIRY, REQUEST SENSE, TEST UNIT READY, READ CAPACITY(10), READ(10),
  WRITE(10), and a whole-medium SYNCHRONIZE CACHE subset. Unsupported commands
  fail with sense data (`Sources/BeigeBoxCore/USBMassStorage.swift:227–276`).
- A separate image backend with exact I/O, bounds checks, write-error reporting,
  synchronization, and an advisory exclusive file lock. Only regular files with
  512-byte-aligned sizes are accepted; raw devices and final-component symlinks
  are rejected (`Sources/BeigeBoxCore/USBMassStorage.swift:15–82`). The advisory
  file lock is not exclusive ownership of a physical drive.
- Ten new tests cover image round trips, command read/write, synchronization,
  malformed wrappers, reset of incomplete writes, transfer mismatches, residue,
  sense errors, and injected read/write/flush failures
  (`Tests/BeigeBoxCoreTests/USBMassStorageTests.swift:48–190`).

The selected USB, ADB mouse, CUDA, device-clock, block-image, and PCI tests ran
on December 14, 2026: 38 tests, zero failures. This is unit/regression testing,
not a claim of USB compatibility with Puma or physical-stick safety.

The transport references USB-IF *Mass Storage Class — Bulk-Only Transport 1.0*,
sections 5–6. Command-layout references are USB-IF *Mass Storage Specification
for Bootability 1.0*, sections 3, 4.2, and 6.3; implementing these subsets does
not establish bootability or full command-set compliance.

## Required before enabling physical USB sticks

1. Add USB control transfers, descriptors, address/configuration state, endpoint
   status, class requests, and bus-reset behavior. Extend command coverage to
   what the Puma driver actually requests; test the complete transport matrix.
2. Implement and test a guest-compatible PCI USB controller, its DMA bounds,
   interrupts, root hub, reset, timing, and firmware discovery. Keep this opt-in
   and leave ADB input and existing disk attachment paths unchanged.
3. Provide explicit physical-drive selection with stable identity checks, reject
   host/system disks, acquire exclusive ownership, unmount all affected volumes,
   and prevent host remount while attached. A file lock alone is insufficient.
   Use a narrowly scoped privileged helper for raw writes rather than running
   the emulator as root. Handle disconnects without stale-descriptor reuse.
4. Implement guest flush/eject, detach, and ownership release. Test partial I/O,
   write-protection, disconnect, reset, and crash recovery before real data use.
5. Verify Puma boot and ADB input with USB disabled and enabled, then verify
   file copy/readback/eject on a disposable, explicitly selected stick. No
   physical drive has been selected or written during this implementation.

The feature must remain unavailable until these integration and safety gates
are complete. The existing ADB source files were not changed in this work.
