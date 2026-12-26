// Compiles MSL with the system's Metal device (the batch check, `msl-check`): 0 when the library
// is made, else nonzero and the compiler's message in *err (free with free()).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdlib.h>
#include <string.h>

static id<MTLDevice> device(void) {
    static id<MTLDevice> d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = MTLCreateSystemDefaultDevice(); });
    return d;
}

int ds_mtl_compile(const char *src, int v4, int fast, char **err) {
    @autoreleasepool {
        *err = NULL;
        id<MTLDevice> d = device();
        if (!d) {
            *err = strdup("no Metal device");
            return 2;
        }
        MTLCompileOptions *o = [MTLCompileOptions new];
        o.languageVersion = v4 ? MTLLanguageVersion4_0 : MTLLanguageVersion3_2;
        o.mathMode = fast ? MTLMathModeFast : MTLMathModeSafe;
        NSError *e = nil;
        id<MTLLibrary> lib = [d newLibraryWithSource:[NSString stringWithUTF8String:src] options:o error:&e];
        if (!lib) {
            *err = strdup(e ? e.localizedDescription.UTF8String : "unknown error");
            return 1;
        }
        return 0;
    }
}
