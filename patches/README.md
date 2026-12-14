# Media patches

Saved media transformations for BeigeBox. These are local, version-specific patches,
not replacements for the original installation media. Keep original images unchanged.
Existing emulator source changes remain in Git; this catalog preserves the two Tiger
media transformations from the installer investigation.

## Catalog and order

1. **tiger-direct-boot.json** — reconstructs the experimental direct-boot image from
   the original Tiger retail DVD image. Copies the original 2,832,531,456 bytes to
   offset 475,136, then restores the captured prefix and suffix from
   `tiger-direct-boot.payload.zlib`. There are no changes within that shifted source.
   The compressed payload is 201,743 bytes (884,736 bytes decompressed).
   The preparation is preserved as a combined transformation, not independently
   validated individual boot changes. The prepared media reached the installer GUI.
2. **tiger-legacy-size-check.json** — applies the installer destination-check fix to
   that exact prepared image. At ISO offset 291,896,080, replaces instruction bytes
   `419e00e8` with `419e0054`; only one byte changes. The captured installer analysis
   located the instruction at binary offset 334,608, virtual address `0x98b80b10` in
   `Install.framework/Versions/A/Install`. It redirects the legacy-machine rejection
   to the partition start-plus-size check at `0x98b80b64`, retaining the
   8,589,934,592-byte boundary rather than changing machine identity.
   The user confirmed the first partition is accepted. Installation completion and
   hard-disk boot remain unverified.

The manifests contain exact source/result sizes and SHA-256 hashes. They are not
compatible with arbitrary Tiger discs, other OS releases, or an already patched image.

## Apply (Python 3.8 or newer)

Run from the repository root, using new destination filenames:

```sh
python3 patches/apply.py patches/tiger-direct-boot.json \
  '/Users/toddbruss/Downloads/Mac OS X 10.4 Tiger Retail DVD.iso' \
  '/tmp/Tiger-direct-rebuilt.iso'
python3 patches/apply.py patches/tiger-legacy-size-check.json \
  '/tmp/Tiger-direct-rebuilt.iso' \
  '/tmp/Tiger-legacy-size-check-rebuilt.iso'
```

Replace paths as needed. Allow approximately 5.7 GB for both output files. Only use
trusted local manifests and payloads. The applicator verifies source size/hash before
creating an output, checks payload hash and expected instruction bytes, and verifies
result size/hash before reporting success. It refuses existing destinations and
in-place application. On a handled failure after creation, it removes its incomplete
output. An interrupted/killed process can leave an incomplete output; use a new path
or remove that incomplete output manually before retrying. Revert by using the original
image, not by modifying a patched image in place.

## Verification recorded

Both stages were reconstructed into temporary images and matched the saved outputs:

- Direct boot: `070b9e8167e4d41647c050a99bd63c63a73ac14a9f990cd6565b9f312a130a05`
- Legacy size check: `b18355dfedd74f6b2ca009d2657c5a1ab7f3a0ed057bc57b6fe90178281236e9`

Wrong-source, existing-destination, and in-place application refusal checks passed.
Temporary verification images were removed. This is byte-for-byte reconstruction
validation, not a claim that OS installation or subsequent hard-disk boot completed.

## App: Media Patches

The **Media Patches** menu lists the saved catalog entries. Choose a patch to see its
validation status, required source hash, and any prerequisite patch. Apply the direct-boot
preparation first, then select its output for the legacy destination-check fix.

Choose a source image and a new output filename. The native Swift applicator runs in the
background, showing verification/copy progress. It validates the source, payload, expected
instruction bytes, and final output hash; existing destinations (including symlinks) and
in-place changes are refused. Handled failures remove the incomplete output.

After successful verification, choose Done, Show in Finder, or explicitly Insert CD/DVD.
Nothing is attached automatically. Quit/termination during application can leave an
incomplete output; do not use it. Restart with a new output filename.

The packaged app includes its catalog in Contents/Resources/patches. Development builds
read the repository's patches directory. Add future manifests and payloads here and rebuild
the app to update the packaged menu. The app does not require Python.

Native verification: all seven MediaPatchTests passed, including exact reconstruction of
both Tiger stages, unchanged source bytes, wrong-source refusal, existing/in-place/symlink
refusal, invalid ranges, corrupt payload hash, and cleanup after expected-byte/result-hash
failure.

Do not add full ISO/disk images to this catalog. The captured direct-boot payload is
binary media data; preserving it locally does not establish permission to redistribute
it. Review its provenance before publishing it.
