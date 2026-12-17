#!/bin/zsh
# Build .build/BeigeBox.app for this Mac's architecture, with its icon. Opened from the Finder it
# shows its window with the toolbar and the Machine, Drives, Boot, View, Debug and Window menus, the last ROM, disks
# and settings chosen there, and Start runs them; run as
# .build/BeigeBox.app/Contents/MacOS/BeigeBox it takes the usual command-line options.
# libslirp and the GLib libraries it needs are copied into Contents/Frameworks.
# SIGN_ID may name a code-signing identity; the default is this Mac's first Apple Development
# identity, or ad-hoc (SIGN_ID=-) when there is none.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product BeigeBox
bin="$(swift build -c release --show-bin-path)/BeigeBox"
app=.build/BeigeBox.app
work=.build/icon
rm -rf "$app" "$work"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks" "$work/AppIcon.iconset"

swift Bundle/MakeIcon.swift "$work/AppIcon.png"
for s in 16 32 128 256 512; do
    sips -z $s $s "$work/AppIcon.png" --out "$work/AppIcon.iconset/icon_${s}x${s}.png" > /dev/null
    sips -z $((s * 2)) $((s * 2)) "$work/AppIcon.png" --out "$work/AppIcon.iconset/icon_${s}x${s}@2x.png" > /dev/null
done
iconutil -c icns "$work/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"

exe="$app/Contents/MacOS/BeigeBox"
cp "$bin" "$exe"
cp Bundle/Info.plist "$app/Contents/Info.plist"
cp LICENSE "$app/Contents/Resources/LICENSE"
mkdir -p "$app/Contents/Resources/patches"
cp patches/*.json patches/*.zlib patches/README.md "$app/Contents/Resources/patches/"

# Copy every Homebrew library the executable needs (recursively) and point it at the copies.
typeset -A seen
queue=("$exe")
while (( ${#queue} )); do
    file="${queue[1]}"; queue=("${(@)queue[2,-1]}")
    for dep in $(otool -L "$file" | awk 'NR > 1 { print $1 }' | grep -E '^(/opt/homebrew|/usr/local)/'); do
        name="${dep:t}"
        if [[ -z "${seen[$name]:-}" ]]; then
            seen[$name]=1
            cp -L "$dep" "$app/Contents/Frameworks/$name"
            chmod u+w "$app/Contents/Frameworks/$name"
            install_name_tool -id "@rpath/$name" "$app/Contents/Frameworks/$name"
            queue+=("$app/Contents/Frameworks/$name")
        fi
        install_name_tool -change "$dep" "@rpath/$name" "$file"
    done
done
install_name_tool -add_rpath "@executable_path/../Frameworks" "$exe" 2>/dev/null || true

# macOS remembers privacy permissions (Documents folder access) per signing identity. An
# ad-hoc signature changes with every build, so each new build asked again; sign with this
# Mac's first Apple Development identity when there is one, so permission is asked once.
sign_id="${SIGN_ID:-$(security find-identity -v -p codesigning | awk '/Apple Development/ { print $2; exit }')}"
sign_id="${sign_id:--}"
for lib in "$app"/Contents/Frameworks/*(N); do codesign --force --sign "$sign_id" "$lib"; done
codesign --force --sign "$sign_id" "$app"
codesign --verify --deep --strict "$app"
if otool -L "$exe" "$app"/Contents/Frameworks/*(N) | grep -qE '^\s+(/opt/homebrew|/usr/local)/'; then
    echo "A Homebrew library path is still referenced" >&2
    exit 1
fi
echo "Built $app"
