#!/usr/bin/env python3
"""Apply a saved BeigeBox media patch to a new image, never in place."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import zlib


def fingerprint(stream):
    stream.seek(0)
    digest = hashlib.sha256()
    size = 0
    while block := stream.read(1024 * 1024):
        digest.update(block)
        size += len(block)
    return {"size": size, "sha256": digest.hexdigest()}


def apply(manifest_path, source_path, destination):
    manifest = json.loads(manifest_path.read_text())
    shift = manifest["copy_source_to_offset"]
    result_size = manifest["result"]["size"]
    if shift < 0 or shift + manifest["source"]["size"] > result_size:
        raise ValueError("Invalid source placement")
    payload = b""
    if "payload" in manifest:
        payload = zlib.decompress((manifest_path.parent / manifest["payload"]).read_bytes())
        if hashlib.sha256(payload).hexdigest() != manifest["payload_sha256"]:
            raise ValueError("Payload hash mismatch")
    hunks = []
    for hunk in manifest["hunks"]:
        offset = hunk["offset"]
        before = None
        if "after_hex" in hunk:
            before = bytes.fromhex(hunk["before_hex"])
            after = bytes.fromhex(hunk["after_hex"])
            if len(before) != len(after):
                raise ValueError("Hex patch must preserve length")
        else:
            start, length = hunk["payload_offset"], hunk["length"]
            if start < 0 or length < 0 or start + length > len(payload):
                raise ValueError("Invalid payload range")
            after = payload[start:start + length]
        if offset < 0 or offset + len(after) > result_size:
            raise ValueError("Patch outside result image")
        hunks.append((offset, before, after))
    with source_path.open("rb") as source:
        if fingerprint(source) != manifest["source"]:
            raise ValueError("Source size/hash mismatch; no output created")
        # Exclusive creation also refuses an existing source, destination or symlink.
        with destination.open("x+b") as output:
            try:
                output.truncate(result_size)
                output.seek(shift)
                source.seek(0)
                shutil.copyfileobj(source, output, 1024 * 1024)
                for offset, before, after in hunks:
                    output.seek(offset)
                    if before is not None:
                        if output.read(len(before)) != before:
                            raise ValueError("Original patch bytes do not match")
                        output.seek(offset)
                    output.write(after)
                output.flush()
                if fingerprint(output) != manifest["result"]:
                    raise ValueError("Result size/hash mismatch")
            except Exception:
                destination.unlink()
                raise
    return manifest["result"]["sha256"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    try:
        digest = apply(args.manifest, args.source, args.destination)
    except (OSError, ValueError, KeyError, TypeError, zlib.error) as error:
        parser.exit(1, f"Patch refused/failed: {error}\n")
    print(f"Verified {args.destination}\nSHA256 {digest}")


if __name__ == "__main__":
    main()
