# Physical CD/DVD access on macOS (step 1)

BeigeBox exposes physical data discs as a read-only SCSI CD-ROM at ID 3. Burning remains deferred to step 2.

## Use

Insert a data disc and run `.build/debug/BeigeBox --list-optical`. Add `--physical-cdrom DEVICE` to your normal launch command using the listed whole-disc path, such as `/dev/disk4`, not `/dev/disk4s1`. Both `/dev/disk…` and `/dev/rdisk…` spellings are accepted.

`--physical-cdrom` cannot be combined with `--scsi-cdrom`, since both occupy ID 3. `--cdrom` remains the separate IDE image option.

## Whole-disc access

Following `../MacXT/Sources/MacXT/Media.swift`, BeigeBox opens the raw whole-disc device read-only and queries its geometry. For 2352-byte sectors, it validates Mode 1 sync/header bytes and extracts each 2048-byte payload. Devices with 2048-byte sectors are read directly with sector alignment, including for 512-byte guest reads.

On the tested host, the whole-disc node was owned by the logged-in user while the data-track slice was owned by root:operator and denied access. BeigeBox does not change permissions, elevate privileges, unmount host volumes, or write to the optical device.

## Limitations

* Whole IOCDMedia, IODVDMedia and IOBDMedia devices with 2048- or 2352-byte sectors are listed. Empty drives and ordinary disks are not attachable. Listing does not prove that every sector contains supported data.
* Audio and Mode 2 sectors return read errors. The guest sees a single synthetic data track starting at whole-disc LBA zero. Full mixed-mode/multisession layouts, CD audio, DVD-video playback/decryption, native drive identity and MMC passthrough are not implemented. Guest filesystem support is required.
* Host errors and short reads become SCSI errors, not successful zero-filled reads. Transfers above 32 MiB are rejected.
* Removing the selected medium makes it unavailable. Inserting another disc requires restarting with its newly listed path; automatic hot-swap is not implemented.
* Guest eject is logical only; PREVENT/ALLOW controls logical eject. Guest load can re-expose the same still-present medium.
* Reads are synchronous and can pause emulation while the drive seeks or retries. There is no application-level read timeout.
* Burner hardware is read-only. Guest WRITE commands are rejected; no burn/erase commands are forwarded.

## Validation

`swift test --filter PhysicalOpticalTests` covers capacity, 512/2048-byte reads, aligned host reads, raw Mode 1 extraction, invalid headers, short/error reads, absent media, write protection, logical eject/reload, DVD-sized TOC bounds, invalid CDBs, and image compatibility.

Set `BEIGEBOX_TEST_OPTICAL` to a listed device path to enable the physical-read test; otherwise it is skipped. On December 7, 2026, `BEIGEBOX_TEST_OPTICAL=/dev/disk22 swift test` passed all 141 tests, including reading the inserted disc's first 4096 data bytes and a cross-sector 1024-byte range without elevated permissions. The device reported 688283648 data bytes. Guest mounting/booting and physical DVD reads remain unverified.
