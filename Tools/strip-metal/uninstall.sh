#!/bin/sh
# Remove StripMetal from Tiger. Takes effect at the next login.
defaults delete "$HOME/.MacOSX/environment" DYLD_INSERT_LIBRARIES 2>/dev/null || true
sudo rm -rf /Library/StripMetal
echo "StripMetal removed. Log out and back in to restore brushed metal."
