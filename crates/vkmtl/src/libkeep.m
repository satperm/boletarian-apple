// A library compiled in the process, kept for the metallib store (`metallib.m`) on a Mac without Metal's toolchain, which is
// every player's: the store was filled by the toolchain's compiler alone, so there each session compiled its libraries'
// texts again, those Metal's own cache had let go (the M5 Pro's first hour, 2026-12-26: 190 s of it in 11 minutes, frames of
// up to 1.9 s waiting for one). The library gives its own bytes, the same a metallib file has: 925 ms from the text, 0.2 ms
// from the file.
#import <Metal/Metal.h>
#import <objc/message.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "vkm.h"

// `lib`'s bytes into the file at `path`, whole or not at all. NO where this macOS does not give them.
BOOL vkm_library_write(id<MTLLibrary> lib, NSString *path) {
    SEL s = NSSelectorFromString(@"libraryDataContents");
    if (![lib respondsToSelector:s]) return NO;
    NSData *d = nil;
    @try {
        d = ((id (*)(id, SEL))objc_msgSend)(lib, s);
    } @catch (NSException *e) {
        return NO;
    }
    if (![d isKindOfClass:NSData.class] || d.length < 8 || memcmp(d.bytes, "MTLB", 4)) return NO;
    static _Atomic long seq;
    NSString *tmp = [path stringByAppendingFormat:@".%d-%ld.tmp", getpid(), ++seq];
    if ([d writeToFile:tmp atomically:NO] && rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) == 0) return YES;
    unlink(tmp.fileSystemRepresentation);
    return NO;
}

// Whether the developer tools are there to be asked for the compiler: without them `xcrun` puts up macOS's window that
// offers to install them. (`VKM_METALLIB_TOOL=0`: as if they were not, a player's Mac.)
BOOL vkm_tools_there(void) {
    const char *e = getenv("VKM_METALLIB_TOOL");
    if (e && !strcmp(e, "0")) return NO;
    return access("/var/db/xcode_select_link", F_OK) == 0 || access("/Library/Developer/CommandLineTools/usr/bin/xcrun", X_OK) == 0 || access("/Applications/Xcode.app", F_OK) == 0;
}
