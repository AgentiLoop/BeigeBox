#!/usr/bin/env python3
"""Reproduce Tiger's Network assistance sheet on disposable APFS disk clones.

Run from the worktree after `swift build -c release`. Requires macOS cp -c.
Supply --rom, --disk, --nvram and a NEW --output directory. Source disks must
not be in use. This records observed rendering, not a hardware-correct oracle.
The tested source is the cycle-4 Tiger desktop disk, with full keyboard access
initially off. Verify sheet.png visually or with OCR; filenames are not proof.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import time


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('rom', 'disk', 'nvram', 'output'):
        parser.add_argument('--' + name, required=True, type=Path)
    args = parser.parse_args()
    binary = Path('.build/release/BeigeBox').resolve(strict=True)
    rom, disk, nvram = (p.resolve(strict=True) for p in (args.rom, args.disk, args.nvram))
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=False)  # Never reuse stale screenshots or guest state.
    for source, name in ((disk, 'tiger.img'), (nvram, 'tiger.nvram')):
        subprocess.run(['cp', '-c', str(source), str(out / name)], check=True)

    lines = []
    keys = dict(zip('abcdefghijklmnopqrstuvwxyz',
                    [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35,
                     12, 15, 1, 17, 32, 9, 13, 7, 16, 6]))
    keys['/'] = 44

    def key(code):
        lines.extend([f'keydown {code:02x}', f'keyup {code:02x}', 'wait 20'])

    # Finder Go to Folder; a preference-pane bundle is not itself a folder target.
    lines.extend(['keydown 37', 'keydown 38', 'keydown 05', 'keyup 05',
                  'keyup 38', 'keyup 37', 'wait 500'])
    for character in '/System/Library/PreferencePanes':
        if character.isupper():
            lines.append('keydown 38')
        key(keys[character.lower()])
        if character.isupper():
            lines.append('keyup 38')
    key(36)
    lines.extend(['wait 6000', f'snap {out}/folder.png'])
    # One N selects Network. Spelling the name selected a different pane in cycle 5.
    key(keys['n'])
    lines.extend(['wait 500', f'snap {out}/selected.png', 'keydown 37',
                  'keydown 1f', 'keyup 1f', 'keyup 37', 'wait 6000',
                  f'snap {out}/pane.png', 'wait 500'])
    # Control-F7 enables full keyboard access on the tested clean disk.
    lines.extend(['keydown 36', 'keydown 62', 'keyup 62', 'keyup 36', 'wait 200'])
    for _ in range(5):
        key(48)
    key(49)
    lines.extend(['wait 3000', f'snap {out}/sheet.png'])
    script = out / 'input.txt'
    script.write_text('\n'.join(lines) + '\n')
    prefix = out / 'draw'
    env = dict(os.environ, BEIGEBOX_FAST='1', BEIGEBOX_OF_LOG_LINES='0',
               BEIGEBOX_SCRIPT=str(script), BEIGEBOX_SCRIPT_AT='30000000000',
               BEIGEBOX_SCRIPT_CLOCK='elapsed', BEIGEBOX_RADEON_CAPTURE=str(prefix))
    command = [str(binary), '--rom', str(rom), '--disk', str(out / 'tiger.img'),
               '--nvram', str(out / 'tiger.nvram'), '--direct-boot', 'flat',
               '--boot-args', '/boot-disk:3,\\mach_kernel -v -f rd=disk0s3 debug=0x144',
               '--ram-mib', '512', '--cpu-speed', '4.5', '--jit', 'on',
               '--video-card', 'radeon7000-agp', '--ethernet', 'off',
               '--steps', '55000000000', '--screenshot', str(out / 'final.png')]
    # The tested 1600x900 CRTC starts at 0x8000 with a 6400-byte pitch.
    watch = 0x8000 + 100 * 6400 + 800 * 4
    captures = []
    armed = False

    def arm():
        temporary = out / 'request.tmp'
        temporary.write_text(json.dumps({'watchStart': watch, 'watchLength': 4}))
        temporary.replace(prefix)

    with (out / 'boot.log').open('w') as log:
        process = subprocess.Popen(command, env=env, stdout=log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 480
        try:
            while True:
                running = process.poll() is None
                if armed and not prefix.exists():
                    state = json.loads(Path(str(prefix) + '.json').read_text())
                    pixels = []
                    for suffix in ('.vram', '.after.vram'):
                        with Path(str(prefix) + suffix).open('rb') as capture:
                            capture.seek(watch)
                            pixels.append(capture.read(4).hex())
                    target = out / f'pixel-{len(captures):03d}'
                    for suffix in ('.json', '.vram', '.after.json', '.after.vram'):
                        Path(str(prefix) + suffix).rename(str(target) + suffix)
                    item = dict(prefix=target.name, before=pixels[0], after=pixels[1],
                                command={k: v for k, v in state.items() if k != 'registers'})
                    captures.append(item)
                    print(json.dumps(item), flush=True)
                    armed = False
                if not running:
                    break
                if not armed and len(captures) < 24 and (out / 'pane.png').exists():
                    arm()
                    armed = True
                if time.monotonic() >= deadline:
                    raise TimeoutError('Diagnostic guest exceeded 480 seconds')
                time.sleep(0.005)
            if process.returncode:
                raise RuntimeError(f'Guest exited with status {process.returncode}; see boot.log')
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            prefix.unlink(missing_ok=True)
            (out / 'captures.json').write_text(json.dumps(captures, indent=2) + '\n')
    if not (out / 'sheet.png').exists():
        raise RuntimeError('Script did not reach sheet snapshot; see boot.log')
    print(f'{len(captures)} watched captures; verify {out / "sheet.png"} before interpreting them')


if __name__ == '__main__':
    main()
