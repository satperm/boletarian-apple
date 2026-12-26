// `VKM_VIS=<file>` (diagnosis): how many of one frame's draws nobody sees. `touch <file>.go` while the game runs: the next
// whole frame's passes with a depth buffer count each draw's samples that pass, and <file> gets a line a draw:
// pass, its colours, width, height, draw, vertices, instances, indirect, samples, the pipeline's label. tools/vis.py sums it.
// What leaving them out would give (`vkm_ab`, a measurement with a camera that stands): `vg` the G-buffer's draws that
// showed nothing in the frame counted last, `vp` the full depth passes', `vs` the shadow maps'.
#import <os/lock.h>
#import "vkm.h"
#import "cmd.h"

extern _Atomic unsigned long long vkm_presents;
BOOL vkm_vis(VkmCmd *c, id<MTL4RenderCommandEncoder> e, int what, const VkmRec *r, id<MTLRenderPipelineState> p);
extern _Atomic int vkm_phase;
BOOL vkm_ab(const char *w);

typedef struct { int pass, colours, w, h, draw; uint32_t verts, inst; int indirect; uint64_t key; } Row;
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static _Atomic unsigned long long at; // the frame counted
static NSMutableArray *bufs, *argb, *rows, *names; // a pass each
static int passes;
static uint64_t *_Atomic gone; // the keys of the draws that showed nothing: how many, then sorted

static int by_key(const void *x, const void *y) {
    uint64_t a = *(const uint64_t *)x, b = *(const uint64_t *)y;
    return a < b ? -1 : a > b;
}

static uint64_t key_of(int class, const VkmRec *r, const void *p) {
    uint64_t h = 0xcbf29ce484222325ull ^ (uint64_t)class;
    BOOL ind = r->kind == REC_DRAW_INDIRECT || r->kind == REC_DRAW_INDEXED_INDIRECT, ix = r->kind == REC_DRAW_INDEXED || r->kind == REC_DRAW_INDEXED_INDIRECT;
    uint64_t w[4] = {(uint64_t)(uintptr_t)p, !ix ? 0 : ind ? r->a64[1] : r->a64[0], !ix ? 0 : ind ? r->a64[2] : r->a64[1], ind ? 0 : r->a32[0] | (uint64_t)r->a32[2] << 32};
    for (int i = 0; i < 4; i++) h = (h ^ w[i]) * 0x100000001b3ull, h ^= h >> 29;
    return h & ~1ull;
}

static int class_of(int nc, uint32_t w) { return nc >= 5 ? 1 : nc ? 0 : w >= 1280 ? 2 : 3; }

static void dump(const char *path) {
    FILE *f = fopen(path, "w");
    for (NSUInteger k = 0; f && k < rows.count; k++) {
        const Row *r = ((NSData *)rows[k]).bytes;
        NSUInteger n = ((NSData *)rows[k]).length / sizeof(Row);
        const uint64_t *v = ((id<MTLBuffer>)bufs[k]).contents;
        const uint32_t *a = (const uint32_t *)((char *)((id<MTLBuffer>)argb[k]).contents + ((id<MTLBuffer>)argb[k]).length / 2);
        for (NSUInteger i = 0; i < n; i++)
            fprintf(f, "%d\t%d\t%d\t%d\t%d\t%u\t%u\t%d\t%llu\t%s\n", r[i].pass, r[i].colours, r[i].w, r[i].h, r[i].draw, r[i].indirect == 1 ? a[i * 2] : r[i].verts, r[i].indirect == 1 ? a[i * 2 + 1] : r[i].inst, r[i].indirect, v[i],
                    [names[k][i] UTF8String]);
    }
    if (f) fclose(f);
    // The keys: bit 0 set where the draw showed something; one key's draws all unseen, or it stays.
    size_t all = 0, m = 0, k = 0;
    for (NSData *d in rows) all += d.length / sizeof(Row);
    uint64_t *a = calloc(all + 1, 8);
    for (NSUInteger q = 0; q < rows.count; q++) {
        const Row *r = ((NSData *)rows[q]).bytes;
        const uint64_t *v = ((id<MTLBuffer>)bufs[q]).contents;
        for (NSUInteger i = 0; i < ((NSData *)rows[q]).length / sizeof(Row); i++) a[1 + m++] = r[i].key | (v[i] != 0);
    }
    qsort(a + 1, m, 8, by_key);
    for (size_t i = 0; i < m;) {
        size_t j = i;
        BOOL seen = NO;
        uint64_t x = a[1 + i] & ~1ull;
        for (; j < m && (a[1 + j] & ~1ull) == x; j++) seen |= a[1 + j] & 1;
        if (!seen) a[1 + k++] = x;
        i = j;
    }
    a[0] = k;
    gone = a; // (the one before is left: a draw may be looking at it)
    vkm_log("vkmtl: vis: %zu draws, %zu kinds of them show nothing", m, k);
    vkm_log("vkmtl: vis: %lu passes written to %s", (unsigned long)rows.count, path);
}

// what: 0 before the encoder is made, 1 before a draw, 2 after the encoder's end.
BOOL vkm_vis(VkmCmd *c, id<MTL4RenderCommandEncoder> e, int what, const VkmRec *r, id<MTLRenderPipelineState> p) {
    static const char *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ path = getenv("VKM_VIS"); });
    if (!path) return NO;
    // (Held by the lists above until the frame is written.)
    static _Thread_local id<MTLBuffer> __unsafe_unretained vb, ab;
    static _Thread_local NSMutableData *__unsafe_unretained rs;
    static _Thread_local NSMutableArray *__unsafe_unretained ns;
    static _Thread_local int me, k, nc, out;
    unsigned long long now = vkm_presents, t = at;
    if (what == 0) {
        vb = nil;
        nc = 0;
        for (int i = 0; i < 8; i++) nc += c->pass.colorAttachments[i].texture != nil;
        int cl = c->pass.depthAttachment.texture ? class_of(nc, c->passW) : 0;
        out = vkm_phase && cl && vkm_ab(cl == 1 ? "vg" : cl == 2 ? "vp" : "vs") ? cl : 0;
        os_unfair_lock_lock(&lock);
        t = at;
        static unsigned long long looked;
        if (!t && looked != now) {
            looked = now;
            char go[1024];
            snprintf(go, sizeof go, "%s.go", path);
            if (!access(go, F_OK)) {
                unlink(go);
                bufs = [NSMutableArray new], argb = [NSMutableArray new], rows = [NSMutableArray new], names = [NSMutableArray new];
                passes = 0;
                at = now + 1;
            }
        } else if (t && now > t + 12) {
            dump(path);
            bufs = argb = rows = names = nil;
            at = 0;
        }
        NSUInteger n = c->recs.length / sizeof(VkmRec);
        if (t && now == t && n && c->pass.depthAttachment.texture) {
            [bufs addObject:[c.device.dev newBufferWithLength:n * 8 options:MTLResourceStorageModeShared]];
            [argb addObject:[c.device.dev newBufferWithLength:n * 16 options:MTLResourceStorageModeShared]];
            [rows addObject:[NSMutableData new]], [names addObject:[NSMutableArray new]];
            vb = bufs.lastObject, ab = argb.lastObject, rs = rows.lastObject, ns = names.lastObject;
            me = passes++, k = 0, out = 0;
        }
        os_unfair_lock_unlock(&lock);
        if (vb) {
            vkm_resident_add(c.device, vb), vkm_resident_add(c.device, ab);
            vkm_resident_commit(c.device);
            MTL4RenderPassDescriptor *q = [c->pass copy];
            q.visibilityResultBuffer = vb;
            c->pass = q;
        }
        return NO;
    }
    if (what == 1 && out) {
        const uint64_t *g = gone;
        if (!g) return NO;
        uint64_t x = key_of(out, r, (__bridge void *)p);
        return bsearch(&x, g + 1, g[0], 8, by_key) != NULL;
    }
    if (!vb) return NO;
    if (what == 1) {
        BOOL ind = r->kind == REC_DRAW_INDIRECT || r->kind == REC_DRAW_INDEXED_INDIRECT;
        Row w = {me, nc, (int)c->passW, (int)c->passH, k, ind ? 0 : r->a32[0], ind ? 0 : r->a32[1], ind, key_of(class_of(nc, c->passW), r, (__bridge void *)p)};
        ((uint64_t *)ab.contents)[k] = ind ? r->a64[0] : 0;
        [rs appendBytes:&w length:sizeof w];
        [ns addObject:p.label ?: @"-"];
        [e setVisibilityResultMode:MTLVisibilityResultModeCounting offset:8 * (NSUInteger)k];
        k++;
    } else {
        // The indirect draws' counts, by their addresses, after the pass.
        static id<MTLComputePipelineState> cp;
        static dispatch_once_t made;
        dispatch_once(&made, ^{
            NSString *t = @"#include <metal_stdlib>\nusing namespace metal;\n"
                           "kernel void f(device const ulong *a [[buffer(0)]], device uint2 *o [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
                           "    if (a[i]) { device const uint *p = reinterpret_cast<device const uint *>(a[i]); o[i] = uint2(p[0], p[1]); }\n}\n";
            NSError *err = nil;
            id<MTLLibrary> l = [c.device.dev newLibraryWithSource:t options:nil error:&err];
            if (l) cp = [c.device.dev newComputePipelineStateWithFunction:[l newFunctionWithName:@"f"] error:&err];
            if (!cp) vkm_log("vkmtl: vis: %s", err.localizedDescription.UTF8String);
        });
        if (cp && k) {
            MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
            td.maxBufferBindCount = 2;
            id<MTL4ArgumentTable> tb = [c.device.dev newArgumentTableWithDescriptor:td error:nil];
            [tb setAddress:ab.gpuAddress atIndex:0];
            [tb setAddress:ab.gpuAddress + ab.length / 2 atIndex:1];
            id<MTL4ComputeCommandEncoder> x = [c.cb computeCommandEncoder];
            [x barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            [x setComputePipelineState:cp];
            [x setArgumentTable:tb];
            [x dispatchThreads:MTLSizeMake(k, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            [x endEncoding];
        }
        vb = nil, rs = nil, ns = nil;
    }
    return NO;
}
