# Build inside Tiger with Xcode 2.x (gcc 4.0). Universal ppc + i386.
SDK    ?= /Developer/SDKs/MacOSX10.4u.sdk
ARCHS  ?= -arch ppc -arch i386
CFLAGS ?= -Os -Wall -mmacosx-version-min=10.4
PREFIX ?= /Library/StripMetal

StripMetal.dylib: StripMetal.c
	gcc $(ARCHS) -isysroot $(SDK) $(CFLAGS) -dynamiclib -framework Carbon \
		-install_name $(PREFIX)/StripMetal.dylib -o $@ StripMetal.c

clean:
	rm -f StripMetal.dylib

.PHONY: clean
