# USB storage

BeigeBox can give the guest a USB mass-storage device, either a disk image or a
physical USB stick of the host Mac, read and write. ADB keyboard and mouse are
unchanged: USB is an extra PCI card, present only when USB storage is chosen.

## Using it

- Command line: `--usb-storage PATH` (a disk image) or `--usb-storage /dev/diskN`
  (a stick; `--list-usb` lists the ones that qualify).
- Live window: Drives > USB Disk Image…, Use USB Stick, No USB Storage. Like the
  other drive connections, the choice applies at the next Start: Open Firmware
  finds PCI cards only when it boots, so USB storage cannot be hot-plugged yet.

A stick is unmounted from macOS and held by BeigeBox until it quits; the guest
then reads and writes the whole stick. **Back it up first.** Opening the raw
device asks for an administrator (macOS `authopen`); nothing runs as root.

## What is emulated

- `OHCIController` (Sources/BeigeBoxCore/OHCIController.swift): an OpenHCI 1.0a
  host controller on a PCI card in slot device 13 (identity 1033:0035, an NEC
  uPD720100-style OHCI function, presented single-function), with a two-port root
  hub, HCCA frame number and done queue, control, bulk and interrupt EDs and
  general TDs (including buffers that cross a page), bus mastering only into guest
  RAM (anything else is an UnrecoverableError), and INTA#. Model choices:
  full-speed only; isochronous EDs are skipped; each 1 ms frame services the
  lists once, control before bulk, up to 19 64-byte packets (about USB 1.1's
  1.2 MB/s), instead of bit-time accounting.
- Interrupt: the ROM leaves the card's interrupt-line register at 0. Mac OS X 10.1
  with the card in device 13 enables Heathrow source 23 besides its usual ones
  (enables 0x00D4700C against 0x0054700C without the card), so INTA# drives
  source 23. This is measured, not documented.
- `USBStorageDevice`: the USB 1.1 chapter 9 requests, descriptors (vendor 0x1209 /
  product 0x0001, the pid.codes test identifier — not a real product), and the
  Bulk-Only class requests (reset, Get Max LUN).
- `USBMassStorage`: the Bulk-Only Transport with INQUIRY, REQUEST SENSE, TEST UNIT
  READY, READ CAPACITY(10), READ(10), WRITE(10), SYNCHRONIZE CACHE, MODE SENSE(6/10)
  (header with write protect only), START STOP UNIT and PREVENT ALLOW MEDIUM REMOVAL
  (both accepted, no effect). Others fail with ILLEGAL REQUEST.
- `USBPhysicalMedium`: only a whole, external, writable USB disk with 512-byte
  blocks that does not hold the startup volume; all its volumes unmounted through
  Disk Arbitration (a busy volume fails the attach, nothing is forced); the disk
  claimed and every mount of it refused while held; the raw device opened with an
  exclusive lock. A stick pulled out is reported to the guest as gone (NOT READY,
  medium not present) and is not written again. Released when BeigeBox quits.

## Verified (December 14, 2026)

- Unit tests: `OHCIControllerTests` drives the controller through registers and
  ED/TD lists in RAM (root hub reset, enumeration, SET_ADDRESS/SET_CONFIGURATION,
  INQUIRY, a write and a page-crossing read back, NAK, DeviceNotResponding,
  DMA outside RAM); `USBMassStorageTests`; `USBPhysicalMediumTests` with an
  attached disk image in place of a stick (unmounted, mount refused while held,
  read/write, released and mountable again) and the refusal rules. Full suite:
  543 tests, 0 failures.
- Mac OS X 10.1 (Puma), headless, on a clone of the Puma disk with a 32 MB
  HFS+ (Apple partition map) image as USB storage: the OHCI driver enumerated the
  device (address 2, configuration 1), issued INQUIRY, READ CAPACITY, MODE SENSE,
  29 READs and 11 WRITEs, and the Finder showed the USBTEST volume. Mounted on the
  host afterwards, the image was intact: the file written on the host was still
  there, next to the Desktop DB/DF and .Trashes Puma had written.
- Without `--usb-storage` there is no card; the machine is as before.

## Not verified / not done

- A real physical USB stick has not been tried in Puma here (none was attached
  to the test Mac), and the authopen administrator prompt has not been exercised.
  The stick path was tested only with an attached disk image standing in for it.
- The Drives menu items were built but not clicked in a live window (headless
  testing only).
- Mac OS 9, Rhapsody DR2 and Mac OS X Server 1.2 with the card: not tried.
- No hot-plug, no low-speed devices, no isochronous transfers, no USB keyboard or
  mouse (ADB remains the input path), sticks with 4096-byte blocks are refused.
