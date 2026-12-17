# StripMetal (Mac OS X 10.4 Tiger guest tool)

Removes brushed metal from Tiger's Finder windows so they draw as standard Aqua.

Tiger's Finder is a Carbon app; brushed metal is the `kWindowMetalAttribute`
window attribute. `StripMetal.dylib` is injected with `DYLD_INSERT_LIBRARIES`
and uses dyld's `__DATA,__interpose` section to wrap `CreateNewWindow`,
`CreateWindowFromNib` and `ChangeWindowAttributes`, clearing the metal bits.
It checks the main bundle identifier and does nothing outside `com.apple.finder`.

## Build and install (inside the Tiger guest, needs Xcode 2.x)

    make
    ./install.sh          # applies at next login
    ./install.sh --now    # also relaunches Finder right away

Remove with `./uninstall.sh`.

## Status

Not yet tested on Tiger. Open questions:

- Whether Tiger allows clearing `kWindowMetalAttribute` on an existing window
  (needed for nib-loaded windows). If not, only the `CreateNewWindow` path works.
- Finder's sidebar/toolbar may still draw metal-style backgrounds.
- Whether loginwindow's Finder launch picks up `~/.MacOSX/environment.plist`.
- Cocoa apps (Safari etc.) use `NSTexturedBackgroundWindowMask` and are not covered.
