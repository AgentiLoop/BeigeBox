#!/bin/sh
# Install StripMetal on Tiger. Run as the logged-in user (asks for admin
# password to copy into /Library). Use --now to relaunch Finder immediately;
# otherwise it takes effect at the next login.
set -e
cd "$(dirname "$0")"
DEST=/Library/StripMetal
LIB=$DEST/StripMetal.dylib

[ -f StripMetal.dylib ] || make
sudo mkdir -p "$DEST"
sudo cp StripMetal.dylib "$LIB"
sudo chmod 755 "$LIB"

mkdir -p "$HOME/.MacOSX"
defaults write "$HOME/.MacOSX/environment" DYLD_INSERT_LIBRARIES "$LIB"
echo "Installed $LIB; DYLD_INSERT_LIBRARIES set in ~/.MacOSX/environment.plist."

if [ "$1" = "--now" ]; then
    killall Finder || true
    sleep 1
    DYLD_INSERT_LIBRARIES="$LIB" \
        /System/Library/CoreServices/Finder.app/Contents/MacOS/Finder >/dev/null 2>&1 &
    echo "Finder relaunched with StripMetal."
else
    echo "Log out and back in to apply (or rerun with --now)."
fi
