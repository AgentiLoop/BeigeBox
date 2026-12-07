# Physical CD/DVD access on macOS (step 1)

BeigeBox has a read-only physical data-disc backend intended for macOS optical drives, including Apple USB SuperDrive and USB CD/DVD burners. The guest sees the existing Apple-compatible SCSI CD-ROM at ID 3, not a USB controller or the drive's native MMC command interface. Burning is deferred to step 2.

## Use

Insert a data disc, then list eligible media:

```sh
.build/debug/BeigeBox --list-optical
```

Use an exact path printed by that command. CD data tracks are slices such as `/dev/disk4s1`; DVDs use their whole optical-media device. Do not substitute an ordinary disk or assume that a whole CD device has 2048-byte sectors. Both `/dev/disk…` and `/dev/rdisk…` spellings are accepted for an eligible path.

```sh
.build/debug/BeigeBox --rom /path/to/rom.bin \
  --disk /path/to/system.img --physical-cdrom /dev/disk4s1 \
  --display --steps 100000000000
```

The device above is only an example: use your listing. `--physical-cdrom` cannot be combined with `--scsi-cdrom`, since both occupy ID 3. `--cdrom` remains the separate IDE image option.

The process needs read permission for the raw device. If macOS refuses access because volumes are mounted, unmount the optical disc's volumes in Disk Utility without ejecting the disc, then retry. BeigeBox does not change device permissions, elevate privileges, automatically unmount host volumes, or write to the optical device.

## Scope and limitations

- Only macOS-published 2048-byte data tracks/media are eligible. Empty drives, blank discs, audio-only CDs and ordinary disks are not attachable.
- CD tracks are exposed individually as a single synthetic data track, starting at guest LBA zero. Full mixed-mode and multisession layouts, raw sectors, CD audio, DVD-video playback/decryption, native drive identity and MMC passthrough are not implemented. Guest filesystem support is still required.
- Reads are sector-aligned on the host, including when the guest requests 512-byte blocks. Host read failures/short reads become SCSI errors, not successful zero-filled reads. Transfers above 32 MiB are rejected.
- Removing the selected medium makes it unavailable to the guest. Inserting another disc requires restarting with its newly listed path; automatic hot-swap is not implemented.
- Guest eject is logical only. It does not eject the physical disc. PREVENT/ALLOW controls this logical eject; guest load can re-expose the same still-present medium.
- Read operations are synchronous and can pause emulation while a physical drive seeks or retries. There is no application-level read timeout.
- Burner hardware is read-only in step 1. Guest WRITE commands are rejected as write-protected; no burn/erase commands are forwarded.

## Validation

`swift test --filter PhysicalOpticalTests` covers capacity, 512/2048-byte reads, aligned host reads, short/error reads, absent media, write protection, logical eject/reload, DVD-sized TOC bounds, invalid CDBs, and image compatibility. These use temporary files and an injected media object, not a physical drive.

The development host's `--list-optical` returned no eligible media. Physical SuperDrive reads and guest boot from a real disc therefore remain unverified. Hardware smoke test: insert a known-readable data CD, list/select its path, boot or mount it in the guest, compare a copied file to the original, then repeat with a data DVD and confirm removal reports no medium.

Implementation reference: Apple's IOCDStorageFamily `IOCDPartitionScheme.cpp` publishes data-track IOMedia children under IOCDPartitionScheme; `IOCDMedia.cpp` uses a 2352-byte whole-CD view. The backend selects cooked data-track children instead of reading that raw whole-CD view as ISO sectors.
