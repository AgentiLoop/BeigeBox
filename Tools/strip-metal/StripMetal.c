/*
 * StripMetal - brushed metal remover for the Mac OS X 10.4 (Tiger) Finder.
 *
 * Tiger's Finder is a Carbon app. Brushed metal is the kWindowMetalAttribute
 * window attribute. This dylib is loaded with DYLD_INSERT_LIBRARIES and uses
 * dyld's __DATA,__interpose section (supported since 10.4) to replace the
 * window-creation calls, clearing the metal attributes so Finder windows come
 * up as standard Aqua. It does nothing in any process other than Finder.
 */
#include <Carbon/Carbon.h>

#ifndef kWindowMetalNoContentSeparatorAttribute
#define kWindowMetalNoContentSeparatorAttribute (1L << 11)
#endif

#define METAL_BITS ((WindowAttributes)(kWindowMetalAttribute | kWindowMetalNoContentSeparatorAttribute))

static int isFinder(void)
{
    static int cached = -1;
    if (cached < 0) {
        CFBundleRef bundle = CFBundleGetMainBundle();
        CFStringRef ident = bundle ? CFBundleGetIdentifier(bundle) : NULL;
        cached = (ident && CFEqual(ident, CFSTR("com.apple.finder"))) ? 1 : 0;
    }
    return cached;
}

static OSStatus my_CreateNewWindow(WindowClass windowClass, WindowAttributes attributes,
                                   const Rect *contentBounds, WindowRef *outWindow)
{
    if (isFinder())
        attributes &= ~METAL_BITS;
    return CreateNewWindow(windowClass, attributes, contentBounds, outWindow);
}

static OSStatus my_CreateWindowFromNib(IBNibRef nibRef, CFStringRef name, WindowRef *outWindow)
{
    OSStatus err = CreateWindowFromNib(nibRef, name, outWindow);
    if (err == noErr && outWindow && *outWindow && isFinder())
        ChangeWindowAttributes(*outWindow, kWindowNoAttributes, METAL_BITS);
    return err;
}

static OSStatus my_ChangeWindowAttributes(WindowRef window, WindowAttributes setTheseAttributes,
                                          WindowAttributes clearTheseAttributes)
{
    if (isFinder())
        setTheseAttributes &= ~METAL_BITS;
    return ChangeWindowAttributes(window, setTheseAttributes, clearTheseAttributes);
}

typedef struct {
    const void *replacement;
    const void *original;
} interpose_t;

__attribute__((used)) static const interpose_t interposers[]
    __attribute__((section("__DATA,__interpose"))) = {
    { (const void *)my_CreateNewWindow,        (const void *)CreateNewWindow },
    { (const void *)my_CreateWindowFromNib,    (const void *)CreateWindowFromNib },
    { (const void *)my_ChangeWindowAttributes, (const void *)ChangeWindowAttributes },
};
