// Probe for F2's memory model (docs/macos/METAL.md): can the native renderer's guest-memory
// "mirror" be Metal 4 placement sparse buffer (A), or guest memory wrapped without a copy (B)?
// Prints the device's limits, then for each: whether it is made, its GPU address, and a compute
// kernel's write through a device pointer read back on the CPU.
// Build: clang -fobjc-arc -O1 -arch arm64 (or x86_64) -framework Metal -framework Foundation \
//        scripts/macos/probe_metal_mem.m -o /tmp/probe_metal_mem
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <sys/mman.h>

static NSString *kSrc =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct A { device uint *p; uint v; };\n"
     "kernel void poke(constant A &a [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
     "  a.p[i] = a.v + i;\n"
     "}\n"
     "kernel void copyout(constant A &a [[buffer(0)]], device uint *out [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
     "  out[i] = a.p[i];\n"
     "}\n";

typedef struct { uint64_t p; uint32_t v; uint32_t pad; } Args;

static id<MTLComputePipelineState> mkpipe(id<MTLDevice> d, id<MTLLibrary> lib, NSString *name) {
    NSError *e = nil;
    id<MTLComputePipelineState> p = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&e];
    if (!p) printf("  pipeline %s: %s\n", name.UTF8String, e.localizedDescription.UTF8String);
    return p;
}

// Writes 64 words at gpuAddr through a device pointer (poke), then copies them into a shared
// buffer (copyout) and checks them. `res`: the resource the pointer is in (made resident).
static BOOL roundtrip(id<MTLDevice> d, id<MTLCommandQueue> q, id<MTLComputePipelineState> poke,
                      id<MTLComputePipelineState> copyout, id<MTLResource> res, uint64_t gpuAddr,
                      id<MTLSharedEvent> waitEv, uint64_t waitVal, const char *what) {
    const uint32_t n = 64, base = 0x5000;
    id<MTLBuffer> out = [d newBufferWithLength:n * 4 options:MTLResourceStorageModeShared];
    memset(out.contents, 0xEE, n * 4);
    Args a = {gpuAddr, base, 0};
    id<MTLCommandBuffer> cb = [q commandBuffer];
    if (waitEv) [cb encodeWaitForEvent:waitEv value:waitVal];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc useResource:res usage:MTLResourceUsageRead | MTLResourceUsageWrite];
    [enc setComputePipelineState:poke];
    [enc setBytes:&a length:sizeof a atIndex:0];
    [enc dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(n, 1, 1)];
    [enc memoryBarrierWithScope:MTLBarrierScopeBuffers];
    [enc setComputePipelineState:copyout];
    [enc setBuffer:out offset:0 atIndex:1];
    [enc dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(n, 1, 1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.error) {
        printf("  %s: command buffer error: %s\n", what, cb.error.localizedDescription.UTF8String);
        return NO;
    }
    uint32_t *o = out.contents;
    for (uint32_t i = 0; i < n; i++)
        if (o[i] != base + i) {
            printf("  %s: word %u reads %#x, wanted %#x\n", what, i, o[i], base + i);
            return NO;
        }
    printf("  %s: GPU write through a device pointer read back: ok\n", what);
    return YES;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> d = MTLCreateSystemDefaultDevice();
        if (!d) { printf("no Metal device\n"); return 1; }
#if defined(__x86_64__)
        const char *arch = "x86_64 (Rosetta)";
#else
        const char *arch = "arm64";
#endif
        printf("process %s, device %s\n", arch, d.name.UTF8String);
        printf("  Metal 4 family: %s, Apple9: %s\n", [d supportsFamily:MTLGPUFamilyMetal4] ? "yes" : "no",
               [d supportsFamily:MTLGPUFamilyApple9] ? "yes" : "no");
        printf("  maxBufferLength %.1f GiB, recommendedMaxWorkingSetSize %.1f GiB, unified memory %s\n",
               d.maxBufferLength / 1073741824.0, d.recommendedMaxWorkingSetSize / 1073741824.0, d.hasUnifiedMemory ? "yes" : "no");
        printf("  argument buffers tier %lu, sparse tile %lu bytes (16K page: %lu, 64K: %lu, 256K: %lu)\n",
               (unsigned long)d.argumentBuffersSupport + 1, (unsigned long)d.sparseTileSizeInBytes,
               (unsigned long)[d sparseTileSizeInBytesForSparsePageSize:MTLSparsePageSize16],
               (unsigned long)[d sparseTileSizeInBytesForSparsePageSize:MTLSparsePageSize64],
               (unsigned long)[d sparseTileSizeInBytesForSparsePageSize:MTLSparsePageSize256]);
        printf("  argument buffer samplers %lu\n", (unsigned long)d.maxArgumentBufferSamplerCount);
        printf("  max threadgroup memory %lu, max threads/threadgroup %lu\n", (unsigned long)d.maxThreadgroupMemoryLength,
               (unsigned long)d.maxThreadsPerThreadgroup.width);

        NSError *e = nil;
        id<MTLLibrary> lib = [d newLibraryWithSource:kSrc options:nil error:&e];
        if (!lib) { printf("library: %s\n", e.localizedDescription.UTF8String); return 1; }
        id<MTLComputePipelineState> poke = mkpipe(d, lib, @"poke"), copyout = mkpipe(d, lib, @"copyout");
        id<MTLCommandQueue> q = [d newCommandQueue];

        // (B) Guest memory wrapped without a copy: a reserved span, a few pages touched.
        printf("(B) newBufferWithBytesNoCopy over an anonymous mapping:\n");
        uint64_t sizes[] = {1ull << 30, 16ull << 30, 96ull << 30};
        for (int k = 0; k < 3; k++) {
            uint64_t len = sizes[k];
            void *p = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
            if (p == MAP_FAILED) { printf("  %llu GiB: mmap failed\n", len >> 30); continue; }
            uint64_t off = len / 2 + 0x1230000;
            memset((char *)p + off, 0, 4096);
            id<MTLBuffer> b = [d newBufferWithBytesNoCopy:p length:len options:MTLResourceStorageModeShared deallocator:nil];
            if (!b) { printf("  %llu GiB: refused\n", len >> 30); munmap(p, len); continue; }
            printf("  %llu GiB: made, cpu %p gpuAddress %#llx (%s the CPU address)\n", len >> 30, p, b.gpuAddress,
                   b.gpuAddress == (uint64_t)p ? "equal to" : "not");
            char what[64];
            snprintf(what, sizeof what, "(B) %llu GiB at +%#llx", len >> 30, off);
            if (roundtrip(d, q, poke, copyout, b, b.gpuAddress + off, nil, 0, what)) {
                uint32_t *w = (uint32_t *)((char *)p + off);
                printf("  CPU sees the GPU's words at once: %s (%#x)\n", w[3] == 0x5003 ? "yes" : "no", w[3]);
            }
            b = nil;
            munmap(p, len);
        }

        // (A) Metal 4 placement sparse buffer of 96 GiB, one 64 MiB run mapped deep inside it.
        printf("(A) placement sparse buffer (Metal 4):\n");
        uint64_t span = 96ull << 30;
        id<MTLBuffer> sb = [d newBufferWithLength:span options:MTLResourceStorageModePrivate placementSparsePageSize:MTLSparsePageSize64];
        if (!sb) { printf("  96 GiB: refused\n"); return 0; }
        printf("  96 GiB: made, gpuAddress %#llx\n", sb.gpuAddress);
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypePlacement;
        hd.storageMode = MTLStorageModePrivate;
        hd.size = 64ull << 20;
        hd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;
        id<MTLHeap> heap = [d newHeapWithDescriptor:hd];
        if (!heap) { printf("  placement heap refused\n"); return 0; }
        id<MTL4CommandQueue> q4 = [d newMTL4CommandQueue];
        if (!q4) { printf("  no MTL4CommandQueue\n"); return 0; }
        uint64_t tile = [d sparseTileSizeInBytesForSparsePageSize:MTLSparsePageSize64];
        uint64_t at = 50ull << 30;
        MTL4UpdateSparseBufferMappingOperation op = {MTLSparseTextureMappingModeMap, NSMakeRange(at / tile, (64ull << 20) / tile), 0};
        id<MTLSharedEvent> ev = [d newSharedEvent];
        NSDate *t0 = [NSDate date];
        [q4 updateBufferMappings:sb heap:heap operations:&op count:1];
        [q4 signalEvent:ev value:1];
        [ev waitUntilSignaledValue:1 timeoutMS:5000];
        printf("  mapped 64 MiB at +50 GiB in %.2f ms (tile %llu bytes)\n", -[t0 timeIntervalSinceNow] * 1000.0, tile);
        roundtrip(d, q, poke, copyout, sb, sb.gpuAddress + at + 0x4560, ev, 1, "(A) +50 GiB");
    }
    return 0;
}
