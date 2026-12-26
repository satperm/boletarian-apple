// The Metal 4 back end's device layer (docs/macos/METAL.md, F2c step 1), a C ABI for
// `crates/metal4`: the device, one MTL4 command queue with its event, a residency set, and the
// guest-memory mirror as a placement sparse buffer whose pages are mapped to placement heaps on
// demand (the Vulkan path's sparse buffer, `native::gpu::Mirror`). Copies in and out of the mirror
// go through shared staging buffers on the queue.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct DsGpu {
    id<MTLDevice> dev;
    id<MTL4CommandQueue> queue;
    id<MTL4CommandAllocator> alloc;
    id<MTLSharedEvent> event;
    uint64_t value;
    id<MTLResidencySet> residency;
} DsGpu;

typedef struct DsMirror {
    DsGpu *gpu;
    id<MTLBuffer> buf;
    uint64_t span;
    uint64_t tile;
    NSMutableDictionary<NSNumber *, id<MTLHeap>> *heaps; // mapped run start -> its heap
} DsMirror;

static char *err_dup(NSString *s) { return strdup(s.UTF8String); }

DsGpu *ds_gpu_new(char **err) {
    @autoreleasepool {
        DsGpu *g = calloc(1, sizeof *g);
        g->dev = MTLCreateSystemDefaultDevice();
        if (!g->dev || ![g->dev supportsFamily:MTLGPUFamilyMetal4]) {
            *err = err_dup(@"no Metal 4 device");
            free(g);
            return NULL;
        }
        g->queue = [g->dev newMTL4CommandQueue];
        g->alloc = [g->dev newCommandAllocator];
        g->event = [g->dev newSharedEvent];
        MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
        rd.label = @"ds";
        NSError *e = nil;
        g->residency = [g->dev newResidencySetWithDescriptor:rd error:&e];
        if (!g->queue || !g->alloc || !g->event || !g->residency) {
            *err = err_dup(e ? e.localizedDescription : @"queue, allocator, event or residency set not made");
            free(g);
            return NULL;
        }
        [g->queue addResidencySet:g->residency];
        return g;
    }
}

void ds_gpu_free(DsGpu *g) {
    if (!g) return;
    @autoreleasepool {
        g->queue = nil;
        g->alloc = nil;
        g->event = nil;
        g->residency = nil;
        g->dev = nil;
    }
    free(g);
}

// The device's name and limits: name into `name` (cap bytes), [maxBufferLength,
// recommendedMaxWorkingSetSize, currentAllocatedSize].
void ds_gpu_info(DsGpu *g, char *name, size_t cap, uint64_t out[3]) {
    @autoreleasepool {
        snprintf(name, cap, "%s", g->dev.name.UTF8String);
        out[0] = g->dev.maxBufferLength;
        out[1] = g->dev.recommendedMaxWorkingSetSize;
        out[2] = g->dev.currentAllocatedSize;
    }
}

// Signals the queue's event after its work so far and waits for it (ms; 0 forever). 0 when done.
static int sync_queue(DsGpu *g, uint64_t ms) {
    uint64_t v = ++g->value;
    [g->queue signalEvent:g->event value:v];
    return [g->event waitUntilSignaledValue:v timeoutMS:ms ? ms : UINT64_MAX] ? 0 : 1;
}

int ds_gpu_wait_idle(DsGpu *g, uint64_t ms) {
    @autoreleasepool { return sync_queue(g, ms); }
}

DsMirror *ds_mirror_new(DsGpu *g, uint64_t span, char **err) {
    @autoreleasepool {
        id<MTLBuffer> b = [g->dev newBufferWithLength:span options:MTLResourceStorageModePrivate placementSparsePageSize:MTLSparsePageSize64];
        if (!b) {
            *err = err_dup([NSString stringWithFormat:@"placement sparse buffer of %llu bytes refused", span]);
            return NULL;
        }
        b.label = @"mirror";
        DsMirror *m = calloc(1, sizeof *m);
        m->gpu = g;
        m->buf = b;
        m->span = span;
        m->tile = [g->dev sparseTileSizeInBytesForSparsePageSize:MTLSparsePageSize64];
        m->heaps = [NSMutableDictionary new];
        [g->residency addAllocation:b];
        [g->residency commit];
        return m;
    }
}

void ds_mirror_free(DsMirror *m) {
    if (!m) return;
    @autoreleasepool {
        [m->gpu->residency removeAllocation:m->buf];
        for (id<MTLHeap> h in m->heaps.allValues) [m->gpu->residency removeAllocation:h];
        [m->gpu->residency commit];
        m->heaps = nil;
        m->buf = nil;
    }
    free(m);
}

uint64_t ds_mirror_address(DsMirror *m) { return m->buf.gpuAddress; }
uint64_t ds_mirror_tile(DsMirror *m) { return m->tile; }

// Maps [off, off + len) (tile aligned) to a heap of its own. Waits for the mapping. 0 when done.
int ds_mirror_map(DsMirror *m, uint64_t off, uint64_t len, char **err) {
    @autoreleasepool {
        if (off % m->tile || len % m->tile || off + len > m->span || len == 0) {
            *err = err_dup(@"map: range not tile aligned or past the mirror");
            return 1;
        }
        if (m->heaps[@(off)]) {
            *err = err_dup(@"map: run already mapped");
            return 1;
        }
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypePlacement;
        hd.storageMode = MTLStorageModePrivate;
        hd.size = len;
        hd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;
        id<MTLHeap> h = [m->gpu->dev newHeapWithDescriptor:hd];
        if (!h) {
            *err = err_dup([NSString stringWithFormat:@"map: heap of %llu bytes refused", len]);
            return 2;
        }
        MTL4UpdateSparseBufferMappingOperation op = {MTLSparseTextureMappingModeMap, NSMakeRange(off / m->tile, len / m->tile), 0};
        [m->gpu->queue updateBufferMappings:m->buf heap:h operations:&op count:1];
        m->heaps[@(off)] = h;
        [m->gpu->residency addAllocation:h];
        [m->gpu->residency commit];
        return sync_queue(m->gpu, 10000);
    }
}

// Unmaps the run mapped at `off` and frees its heap. 0 when done.
int ds_mirror_unmap(DsMirror *m, uint64_t off, char **err) {
    @autoreleasepool {
        id<MTLHeap> h = m->heaps[@(off)];
        if (!h) {
            *err = err_dup(@"unmap: no run mapped there");
            return 1;
        }
        MTL4UpdateSparseBufferMappingOperation op = {MTLSparseTextureMappingModeUnmap, NSMakeRange(off / m->tile, h.size / m->tile), 0};
        [m->gpu->queue updateBufferMappings:m->buf heap:nil operations:&op count:1];
        int r = sync_queue(m->gpu, 10000);
        [m->heaps removeObjectForKey:@(off)];
        [m->gpu->residency removeAllocation:h];
        [m->gpu->residency commit];
        return r;
    }
}

// One copy between a shared staging buffer and the mirror, run and waited for.
static int copy(DsMirror *m, id<MTLBuffer> staging, uint64_t off, uint64_t len, int to_mirror, char **err) {
    DsGpu *g = m->gpu;
    [g->alloc reset];
    id<MTL4CommandBuffer> cb = [g->dev newCommandBuffer];
    [cb beginCommandBufferWithAllocator:g->alloc];
    [cb useResidencySet:g->residency];
    id<MTL4ComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (to_mirror)
        [enc copyFromBuffer:staging sourceOffset:0 toBuffer:m->buf destinationOffset:off size:len];
    else
        [enc copyFromBuffer:m->buf sourceOffset:off toBuffer:staging destinationOffset:0 size:len];
    [enc endEncoding];
    [cb endCommandBuffer];
    id<MTL4CommandBuffer> cbs[1] = {cb};
    [g->queue commit:cbs count:1];
    if (sync_queue(g, 10000)) {
        *err = err_dup(@"copy: the queue did not finish in 10 s");
        return 2;
    }
    return 0;
}

int ds_mirror_upload(DsMirror *m, uint64_t off, const void *bytes, uint64_t len, char **err) {
    @autoreleasepool {
        id<MTLBuffer> s = [m->gpu->dev newBufferWithBytes:bytes length:len options:MTLResourceStorageModeShared];
        if (!s) {
            *err = err_dup(@"upload: staging buffer refused");
            return 1;
        }
        [m->gpu->residency addAllocation:s];
        [m->gpu->residency commit];
        int r = copy(m, s, off, len, 1, err);
        [m->gpu->residency removeAllocation:s];
        [m->gpu->residency commit];
        return r;
    }
}

int ds_mirror_read(DsMirror *m, uint64_t off, void *bytes, uint64_t len, char **err) {
    @autoreleasepool {
        id<MTLBuffer> s = [m->gpu->dev newBufferWithLength:len options:MTLResourceStorageModeShared];
        if (!s) {
            *err = err_dup(@"read: staging buffer refused");
            return 1;
        }
        [m->gpu->residency addAllocation:s];
        [m->gpu->residency commit];
        int r = copy(m, s, off, len, 0, err);
        if (r == 0) memcpy(bytes, s.contents, len);
        [m->gpu->residency removeAllocation:s];
        [m->gpu->residency commit];
        return r;
    }
}

// ---------------------------------------------------------------------------------------------
// Step 2: compute pipelines from the programs' MSL (`crates/msl`) and dispatches with the binding
// model's buffer indices given as addresses through an MTL4 argument table.

typedef struct DsCompute {
    id<MTLComputePipelineState> pipe;
} DsCompute;

typedef struct DsShared {
    id<MTLBuffer> buf;
} DsShared;

static id<MTL4Compiler> compiler(DsGpu *g) {
    static id<MTL4Compiler> c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        MTL4CompilerDescriptor *d = [MTL4CompilerDescriptor new];
        d.label = @"ds";
        NSError *e = nil;
        c = [g->dev newCompilerWithDescriptor:d error:&e];
    });
    return c;
}

// A compute pipeline from MSL source (MSL 4.0), entry point `entry`.
DsCompute *ds_compute_new(DsGpu *g, const char *src, const char *entry, int fast, char **err) {
    @autoreleasepool {
        id<MTL4Compiler> c = compiler(g);
        if (!c) {
            *err = err_dup(@"no MTL4 compiler");
            return NULL;
        }
        MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
        ld.source = [NSString stringWithUTF8String:src];
        MTLCompileOptions *o = [MTLCompileOptions new];
        o.languageVersion = MTLLanguageVersion4_0;
        o.mathMode = fast ? MTLMathModeFast : MTLMathModeSafe;
        ld.options = o;
        NSError *e = nil;
        id<MTLLibrary> lib = [c newLibraryWithDescriptor:ld error:&e];
        if (!lib) {
            *err = err_dup(e ? e.localizedDescription : @"library not made");
            return NULL;
        }
        MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
        fd.library = lib;
        fd.name = [NSString stringWithUTF8String:entry];
        MTL4ComputePipelineDescriptor *pd = [MTL4ComputePipelineDescriptor new];
        pd.computeFunctionDescriptor = fd;
        id<MTLComputePipelineState> p = [c newComputePipelineStateWithDescriptor:pd compilerTaskOptions:nil error:&e];
        if (!p) {
            *err = err_dup(e ? e.localizedDescription : @"pipeline not made");
            return NULL;
        }
        DsCompute *k = calloc(1, sizeof *k);
        k->pipe = p;
        return k;
    }
}

void ds_compute_free(DsCompute *k) {
    if (!k) return;
    @autoreleasepool { k->pipe = nil; }
    free(k);
}

// A shared (CPU-visible) buffer, resident: its contents pointer and GPU address.
DsShared *ds_shared_new(DsGpu *g, uint64_t len, void **cpu, uint64_t *gpu) {
    @autoreleasepool {
        id<MTLBuffer> b = [g->dev newBufferWithLength:len options:MTLResourceStorageModeShared];
        if (!b) return NULL;
        [g->residency addAllocation:b];
        [g->residency commit];
        DsShared *s = calloc(1, sizeof *s);
        s->buf = b;
        *cpu = b.contents;
        *gpu = b.gpuAddress;
        return s;
    }
}

void ds_shared_free(DsGpu *g, DsShared *s) {
    if (!s) return;
    @autoreleasepool {
        [g->residency removeAllocation:s->buf];
        [g->residency commit];
        s->buf = nil;
    }
    free(s);
}

// One dispatch: `addrs[i]` (0: unset) bound at buffer index i (31 slots, the binding model's
// `msl::*` indices), `groups` threadgroups of `local` threads. Run and waited for.
int ds_dispatch(DsGpu *g, DsCompute *k, const uint64_t addrs[31], const uint32_t groups[3], const uint32_t local[3], char **err) {
    @autoreleasepool {
        MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
        td.maxBufferBindCount = 31;
        NSError *e = nil;
        id<MTL4ArgumentTable> t = [g->dev newArgumentTableWithDescriptor:td error:&e];
        if (!t) {
            *err = err_dup(e ? e.localizedDescription : @"argument table not made");
            return 1;
        }
        for (int i = 0; i < 31; i++)
            if (addrs[i]) [t setAddress:addrs[i] atIndex:i];
        [g->alloc reset];
        id<MTL4CommandBuffer> cb = [g->dev newCommandBuffer];
        [cb beginCommandBufferWithAllocator:g->alloc];
        [cb useResidencySet:g->residency];
        id<MTL4ComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:k->pipe];
        [enc setArgumentTable:t];
        [enc dispatchThreadgroups:MTLSizeMake(groups[0], groups[1], groups[2]) threadsPerThreadgroup:MTLSizeMake(local[0], local[1], local[2])];
        [enc endEncoding];
        [cb endCommandBuffer];
        id<MTL4CommandBuffer> cbs[1] = {cb};
        [g->queue commit:cbs count:1];
        if (sync_queue(g, 10000)) {
            *err = err_dup(@"dispatch: the queue did not finish in 10 s");
            return 2;
        }
        return 0;
    }
}

// ---------------------------------------------------------------------------------------------
// The heap's entries: textures whose resource ids the executor writes into the heap's argument
// buffers (8 bytes each, `msl::HEAP_*_BUFFER`).

typedef struct DsTexture {
    id<MTLTexture> tex;
} DsTexture;

// An RGBA8 2D texture filled from `bytes` (w*h*4), resident: its resource id in *rid.
DsTexture *ds_texture_new_rgba8(DsGpu *g, uint32_t w, uint32_t h, const void *bytes, uint64_t *rid) {
    @autoreleasepool {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> t = [g->dev newTextureWithDescriptor:d];
        if (!t) return NULL;
        [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:bytes bytesPerRow:w * 4];
        [g->residency addAllocation:t];
        [g->residency commit];
        MTLResourceID id_ = t.gpuResourceID;
        memcpy(rid, &id_, 8);
        DsTexture *x = calloc(1, sizeof *x);
        x->tex = t;
        return x;
    }
}

void ds_texture_free(DsGpu *g, DsTexture *x) {
    if (!x) return;
    @autoreleasepool {
        [g->residency removeAllocation:x->tex];
        [g->residency commit];
        x->tex = nil;
    }
    free(x);
}

// ---------------------------------------------------------------------------------------------
// Batches: the executor's recording unit (a Vulkan command buffer and its timeline signal). A
// batch is one MTL4 command buffer with one compute encoder; copies and dispatches are encoded in
// order with a conservative barrier between them (every dispatch and blit stage, device
// visibility: Metal 4 tracks no hazards, docs/macos/METAL.md R1); its commit signals the queue's
// event with the batch's value. Command allocators come from a ring of `DS_ALLOCATORS`, each
// reused only after the batch that last used it finished.

#define DS_ALLOCATORS 4

typedef struct DsBatch {
    DsGpu *g;
    id<MTL4CommandBuffer> cb;
    id<MTL4ComputeCommandEncoder> enc;
    id<MTL4ArgumentTable> table;
    int slot;
    int commands;
} DsBatch;

static id<MTL4CommandAllocator> ring_alloc[DS_ALLOCATORS];
static uint64_t ring_done[DS_ALLOCATORS];
static int ring_next;

DsBatch *ds_batch_begin(DsGpu *g, char **err) {
    @autoreleasepool {
        int slot = ring_next;
        ring_next = (ring_next + 1) % DS_ALLOCATORS;
        if (!ring_alloc[slot]) ring_alloc[slot] = [g->dev newCommandAllocator];
        // (The allocator's last batch must be done before its memory is reused.)
        if (ring_done[slot] && g->event.signaledValue < ring_done[slot]) [g->event waitUntilSignaledValue:ring_done[slot] timeoutMS:10000];
        [ring_alloc[slot] reset];
        MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
        td.maxBufferBindCount = 31;
        NSError *e = nil;
        id<MTL4ArgumentTable> t = [g->dev newArgumentTableWithDescriptor:td error:&e];
        if (!t) {
            *err = err_dup(e ? e.localizedDescription : @"argument table not made");
            return NULL;
        }
        DsBatch *b = calloc(1, sizeof *b);
        b->g = g;
        b->slot = slot;
        b->table = t;
        b->cb = [g->dev newCommandBuffer];
        [b->cb beginCommandBufferWithAllocator:ring_alloc[slot]];
        [b->cb useResidencySet:g->residency];
        b->enc = [b->cb computeCommandEncoder];
        [b->enc setArgumentTable:t];
        return b;
    }
}

static void batch_barrier(DsBatch *b) {
    if (b->commands++)
        [b->enc barrierAfterEncoderStages:MTLStageDispatch | MTLStageBlit beforeEncoderStages:MTLStageDispatch | MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
}

// Copies [src_off, +len) of a shared buffer into the mirror at `off`.
void ds_batch_upload(DsBatch *b, DsMirror *m, uint64_t off, DsShared *src, uint64_t src_off, uint64_t len) {
    batch_barrier(b);
    [b->enc copyFromBuffer:src->buf sourceOffset:src_off toBuffer:m->buf destinationOffset:off size:len];
}

// Copies the mirror's [off, +len) into a shared buffer at `dst_off`.
void ds_batch_download(DsBatch *b, DsMirror *m, uint64_t off, DsShared *dst, uint64_t dst_off, uint64_t len) {
    batch_barrier(b);
    [b->enc copyFromBuffer:m->buf sourceOffset:off toBuffer:dst->buf destinationOffset:dst_off size:len];
}

// A dispatch with the binding model's addresses (0: unchanged since the batch's last dispatch).
void ds_batch_dispatch(DsBatch *b, DsCompute *k, const uint64_t addrs[31], const uint32_t groups[3], const uint32_t local[3]) {
    batch_barrier(b);
    for (int i = 0; i < 31; i++)
        if (addrs[i]) [b->table setAddress:addrs[i] atIndex:i];
    [b->enc setComputePipelineState:k->pipe];
    [b->enc dispatchThreadgroups:MTLSizeMake(groups[0], groups[1], groups[2]) threadsPerThreadgroup:MTLSizeMake(local[0], local[1], local[2])];
}

// Ends and commits the batch; returns the event value its completion signals.
uint64_t ds_batch_commit(DsBatch *b) {
    uint64_t v;
    @autoreleasepool {
        [b->enc endEncoding];
        [b->cb endCommandBuffer];
        id<MTL4CommandBuffer> cbs[1] = {b->cb};
        [b->g->queue commit:cbs count:1];
        v = ++b->g->value;
        [b->g->queue signalEvent:b->g->event value:v];
        ring_done[b->slot] = v;
        b->enc = nil;
        b->cb = nil;
        b->table = nil;
    }
    free(b);
    return v;
}

// Waits until the event reaches `value` (ms; 0 forever). 0 when reached.
int ds_gpu_wait(DsGpu *g, uint64_t value, uint64_t ms) {
    return [g->event waitUntilSignaledValue:value timeoutMS:ms ? ms : UINT64_MAX] ? 0 : 1;
}

uint64_t ds_gpu_completed(DsGpu *g) { return g->event.signaledValue; }
