// Command pools and buffers: a Vulkan command buffer is one MTL4 command buffer with its own
// allocator; compute, copies and fills go to one compute encoder (Metal 4's has the blit
// commands), opened on demand and closed for a render pass (clears).
#import "cmd.h"
#include <os/lock.h>
#include <sys/stat.h>

int vkm_trace_on(void) {
    static long left = -1;
    if (left < 0) left = getenv("VKM_TRACE") ? atol(getenv("VKM_TRACE")) : 0;
    return left > 0 && left-- > 0;
}

#define RING_BLOCK (4u << 20)



@implementation VkmCmd
@end

@interface VkmCmdPool : NSObject
@property(nonatomic, direct, strong) NSMutableArray<VkmCmd *> *cmds;
@end
@implementation VkmCmdPool
@end

@interface VkmQueryPool ()
@end
@implementation VkmQueryPool
@end

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateCommandPool(VkDevice dv, const VkCommandPoolCreateInfo *ci, const VkAllocationCallbacks *a, VkCommandPool *out) {
    (void)dv, (void)ci, (void)a;
    VkmCmdPool *p = [VkmCmdPool new];
    p.cmds = [NSMutableArray new];
    *out = VKM_NEW(VkCommandPool, p);
    return VK_SUCCESS;
}

// Command buffers in nobody's use. The executor takes the one given back last, so a peak's others (a level's load: 41 of
// them where 8 to 12 do) lie idle for good, each with its allocator's memory and its upload ring: 410 MiB on a 24 GB Mac,
// 450 here (2027-01-01). One that has lain 10 s since its reset gives both up, one a second; its next begin makes a new
// allocator, and the ring grows by need as ever. `VKM_CMD_IDLE=<seconds>`; 0: kept for good, as before.
static os_unfair_lock idle_lock = OS_UNFAIR_LOCK_INIT;
static struct { void *c; double at; } idle[256];
static int idle_n;
_Atomic long vkm_mem_idled;
static double idle_ms(void) {
    static double ms = -1;
    if (ms < 0) ms = (getenv("VKM_CMD_IDLE") ? atof(getenv("VKM_CMD_IDLE")) : 10) * 1000;
    return ms;
}
// (Begun or freed: from here on no one else looks at it.)
static void idle_take(VkmCmd *__unsafe_unretained c) {
    if (idle_ms() <= 0) return;
    void *p = (__bridge void *)c;
    os_unfair_lock_lock(&idle_lock);
    for (int i = idle_n - 1; i >= 0; i--)
        if (idle[i].c == p) {
            idle[i] = idle[--idle_n];
            break;
        }
    os_unfair_lock_unlock(&idle_lock);
}
static void idle_put(VkmCmd *__unsafe_unretained c) {
    if (idle_ms() <= 0) return;
    static double next;
    double now = vkm_now_ms();
    id<MTL4CommandAllocator> al = nil;
    NSArray<id<MTLBuffer>> *ring = nil;
    VkmDevice *d = nil;
    void *p = (__bridge void *)c;
    os_unfair_lock_lock(&idle_lock);
    int at = 0;
    while (at < idle_n && idle[at].c != p) at++;
    if (at < 256) {
        idle[at].c = p, idle[at].at = now;
        if (at == idle_n) idle_n++;
    }
    if (now >= next)
        for (int i = 0; i < idle_n; i++)
            if (now - idle[i].at > idle_ms()) {
                VkmCmd *__unsafe_unretained o = (__bridge VkmCmd *)idle[i].c;
                idle[i] = idle[--idle_n];
                next = now + 1000;
                d = o.device, al = o.allocator, ring = [o.ring copy];
                o.allocator = nil;
                [o.ring removeAllObjects];
                vkm_mem_allocs -= o->allocBytes, vkm_mem_idled++;
                o->allocBytes = o->allocUsual = 0, o->allocBegun = 0;
                break;
            }
    os_unfair_lock_unlock(&idle_lock);
    if (!al) return;
    for (id<MTLBuffer> b in ring) vkm_mem_rings -= (long)b.length, vkm_resident_remove(d, b);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [al reset]; (void)ring; }); // (let go there)
}

static void cmd_release(VkmDevice *d, VkmCmd *c) {
    idle_take(c);
    vkm_mem_cmds--, vkm_mem_allocs -= c->allocBytes;
    for (id<MTLBuffer> b in c.ring) vkm_mem_rings -= (long)b.length;
    for (id<MTLBuffer> b in c.ring) vkm_resident_remove(d, b);
    [c.ring removeAllObjects];
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyCommandPool(VkDevice dv, VkCommandPool pool, const VkAllocationCallbacks *a) {
    (void)a;
    if (!pool) return;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmCmdPool *p = VKM_GET(VkmCmdPool, pool);
    for (VkmCmd *c in p.cmds) {
        cmd_release(d, c);
        CFRelease((__bridge const void *)c); // the handle's own reference
    }
    VKM_FREE(pool);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_ResetCommandPool(VkDevice dv, VkCommandPool pool, VkCommandPoolResetFlags f) {
    (void)dv, (void)pool, (void)f;
    return VK_SUCCESS; // (each buffer's allocator is reset when it is begun again)
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_AllocateCommandBuffers(VkDevice dv, const VkCommandBufferAllocateInfo *ai, VkCommandBuffer *out) {
    VKM_POOL
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmCmdPool *p = VKM_GET(VkmCmdPool, ai->commandPool);
    for (uint32_t i = 0; i < ai->commandBufferCount; i++) {
        VkmCmd *c = [VkmCmd new];
        c.device = d;
        c.allocator = [d.dev newCommandAllocator];
        MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
        td.maxBufferBindCount = 31;
        td.maxTextureBindCount = 16; // (set 0's images of the runtime's kernels)
        td.maxSamplerStateBindCount = 8;
        NSError *e = nil;
        c.table = [d.dev newArgumentTableWithDescriptor:td error:&e];
        if (!c.allocator || !c.table) {
            vkm_log("vkmtl: command buffer: %s", e.localizedDescription.UTF8String);
            return VK_ERROR_OUT_OF_DEVICE_MEMORY;
        }
        c.ring = [NSMutableArray new];
        [p.cmds addObject:c];
        vkm_mem_cmds++;
        out[i] = VKM_NEW(VkCommandBuffer, c);
    }
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_FreeCommandBuffers(VkDevice dv, VkCommandPool pool, uint32_t n, const VkCommandBuffer *cbs) {
    VKM_POOL
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmCmdPool *p = VKM_GET(VkmCmdPool, pool);
    for (uint32_t i = 0; i < n; i++) {
        if (!cbs[i]) continue;
        VkmCmd *c = VKM_GET(VkmCmd, cbs[i]);
        cmd_release(d, c);
        [p.cmds removeObjectIdenticalTo:c];
        VKM_FREE(cbs[i]);
    }
}

// Whether this command buffer's allocator, `ab` bytes now, is to be made anew: it keeps what its largest recording took
// (a level's load, a crowd) and never gives it back: 197 -> 491 MiB in 96 minutes on a 24 GB Mac (2026-12-27). So: once
// it is well over what its first 200 recordings took, and one every 5 s at the most, as the new one's memory has to be found.
// A level's load among those 200 made its size the usual one: 371 MiB again after 100 minutes and 135 made anew (2026-12-28).
// So what is usual grows by a quarter at most from one made anew to the next: a load is forgotten, a level that takes more is
// met in some steps. `VKM_ALLOC_RENEW=0`: kept, as before; `1`: without that limit.
_Atomic long vkm_mem_renewed;
static BOOL alloc_renew(VkmCmd *__unsafe_unretained c, long ab) {
    static int use = -1;
    static _Atomic long last;
    if (use < 0) use = getenv("VKM_ALLOC_RENEW") ? atoi(getenv("VKM_ALLOC_RENEW")) : 2;
    if (c->allocBegun < 200) {
        c->allocBegun++;
        if (ab > c->allocUsual) c->allocUsual = ab;
        if (c->allocBegun == 200) {
            long most = c->allocBefore * 5 / 4 + (1 << 20);
            if (use == 2 && c->allocBefore && c->allocUsual > most) c->allocUsual = most;
            c->allocBefore = c->allocUsual;
        }
        return NO;
    }
    if (!use || ab <= c->allocUsual * 3 / 2 + (2 << 20)) return NO;
    long now = (long)vkm_now_ms(), was = last;
    return now - was > 5000 && atomic_compare_exchange_strong(&last, &was, now);
}

// (The objects a recording function is given and those behind the handles live as long as the call: neither kept nor let go
// around it, a tenth of the recording thread.)
#pragma clang attribute push(__attribute__((objc_externally_retained)), apply_to = any(function))
VKAPI_ATTR VkResult VKAPI_CALL vkm_BeginCommandBuffer(VkCommandBuffer cb, const VkCommandBufferBeginInfo *bi) {
    (void)bi;
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    VkmDevice *__unsafe_unretained d = c.device;
    idle_take(c);
    if (!c.allocator && !(c.allocator = [d.dev newCommandAllocator])) return VK_ERROR_OUT_OF_DEVICE_MEMORY;
    // (Its size at the most so far: an allocator keeps what its largest recording took.)
    long ab = (long)c.allocator.allocatedSize;
    vkm_mem_allocs += ab - c->allocBytes;
    c->allocBytes = ab;
    if (alloc_renew(c, ab)) {
        id<MTL4CommandAllocator> grown = c.allocator, fresh = [d.dev newCommandAllocator];
        if (fresh) {
            c.allocator = fresh;
            vkm_mem_allocs -= ab, vkm_mem_renewed++;
            c->allocBytes = c->allocUsual = 0, c->allocBegun = 0;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [grown reset]; }); // (its memory given back there)
        }
    }
    [c.allocator reset];
    c.segs = nil;
    c.cb = [d.dev newCommandBuffer];
    [c.cb beginCommandBufferWithAllocator:c.allocator];
    [c.cb useResidencySet:d.residency];
    c.cenc = nil;
    c->qpend = YES;
    c.pipe = nil;
    c.ringBlock = 0;
    c.ringOff = 0;
    c.barrier = NO;
    c.recording = YES;
    c->pushDirty = YES;
    memset(c->addrs, 0, sizeof c->addrs);
    c->rendering = NO;
    c->pend = nil;
    c->ahead = c->hoist = c->pendWrites = NO;
    c->gpipe = nil;
    memset(&c->cur, 0, sizeof c->cur);
    c->cur.vp = (MTLViewport){0, 0, 1, 1, 0, 1};
    c->cur.sc = (MTLScissorRect){0, 0, 1, 1};
    c->curDirty = YES;
    memset(&c->ds, 0, sizeof c->ds);
    c->dsDirty = YES;
    c->topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
    c->indexAddr = c->indexLen = 0;
    return VK_SUCCESS;
}

// The commands from here (`on`) until it is called again (0) need nothing of the passes put off (`c->pend`) and give them
// nothing: the executor's checks of a batch's indirect records and its records' copies, which read what compute wrote before.
// They are encoded at once, so ahead of those passes, and split no run of passes that can be one. `VKM_AHEAD=0`: in order.
void vkm_ahead(VkCommandBuffer cb, int on) {
    static int use = -1;
    if (use < 0) use = !(getenv("VKM_AHEAD") && !strcmp(getenv("VKM_AHEAD"), "0"));
    VKM_GET(VkmCmd, cb)->ahead = on && use;
}
// (The last pass's draws write memory.)
void vkm_pass_writes(VkCommandBuffer cb) { VKM_GET(VkmCmd, cb)->pendWrites = YES; }
static BOOL running_ahead(VkmCmd *c) { return c->ahead && c->pend.count && !c->pendWrites; }

// `VKM_ENC_LOG=<file>` (diagnosis): every compute encoder numbered in its label (`E<n>`, a GPU trace's intervals name
// it), and a line of what it holds: programs by their names' first digits, `*<n>` in a row, `.` for a copy or a
// fill, `|` for a barrier.
FILE *vkm_enc_log(void) {
    static FILE *f;
    static dispatch_once_t o;
    dispatch_once(&o, ^{ if (getenv("VKM_ENC_LOG")) f = fopen(getenv("VKM_ENC_LOG"), "w"); });
    return f;
}
static void enc_put(VkmCmd *c, const char *w) {
    if (c->encTxt) [c->encTxt appendFormat:@" %s", w];
}
// (A copy, a fill or an update by its size, right behind its `.`.)
static void enc_put_n(VkmCmd *c, const char *what, uint64_t n) {
    if (c->encTxt) [c->encTxt appendFormat:@"%s%llu", what, n];
}

void vkm_end_compute(VkmCmd *c) {
    if (c->pend.count) vkm_flush_passes(c);
    if (c.cenc) {
        if (c->encTxt) {
            fprintf(vkm_enc_log(), "E%llu\t%.3f\t%s\n", c->encNo, vkm_now_ms(), c->encTxt.UTF8String);
            c->encTxt = nil;
        }
        [c.cenc endEncoding];
        c.cenc = nil;
    }
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_EndCommandBuffer(VkCommandBuffer cb) {
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    vkm_end_compute(c);
    [c.cb endCommandBuffer];
    c.recording = NO;
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_ResetCommandBuffer(VkCommandBuffer cb, VkCommandBufferResetFlags f) {
    (void)f;
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    if (c.recording) {
        vkm_end_compute(c);
        [c.cb endCommandBuffer];
        c.recording = NO;
    }
    c.cb = nil;
    c.segs = nil;
    idle_put(c);
    return VK_SUCCESS;
}

void *vkm_ring(VkmCmd *c, size_t n, id<MTLBuffer> *buf, uint64_t *off) {
    n = (n + 15) & ~(size_t)15;
    for (;;) {
        if (c.ringBlock < c.ring.count) {
            id<MTLBuffer> b = c.ring[c.ringBlock];
            if (c.ringOff + n <= b.length) {
                *buf = b;
                *off = c.ringOff;
                c.ringOff += n;
                return (char *)b.contents + *off;
            }
            c.ringBlock++;
            c.ringOff = 0;
            continue;
        }
        NSUInteger len = n > RING_BLOCK ? n : RING_BLOCK;
        id<MTLBuffer> b = [c.device.dev newBufferWithLength:len options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
        if (!b) return NULL;
        b.label = @"vkmtl upload ring";
        vkm_resident_add(c.device, b);
        [c.ring addObject:b];
        vkm_mem_rings += (long)len;
    }
}

// The compute encoder, opened after every earlier command of the queue (a Metal 4 encoder is
// not ordered after the ones before it on its own).
_Atomic unsigned long long vkm_bstat[6];

// (`VKM_BAR_STATS=1`: vkCmdPipelineBarrier calls by their stage masks, the top logged with the
// counts above.)
#define BAR_KINDS 64
static _Atomic unsigned long long bar_key[BAR_KINDS], bar_n[BAR_KINDS];
int vkm_bar_stats(void) {
    static int on = -1;
    if (on < 0) on = getenv("VKM_BAR_STATS") != NULL;
    return on;
}
void vkm_bar_note(VkPipelineStageFlags s, VkPipelineStageFlags d, uint32_t ni) {
    unsigned long long k = ((unsigned long long)s << 32 | d) ^ ((unsigned long long)(ni > 0) << 63);
    for (int i = 0; i < BAR_KINDS; i++) {
        unsigned long long cur = bar_key[i];
        if (cur == k + 1) { bar_n[i]++; return; }
        if (cur == 0) {
            unsigned long long z = 0;
            if (atomic_compare_exchange_strong(&bar_key[i], &z, k + 1) || bar_key[i] == k + 1) { bar_n[i]++; return; }
        }
    }
}
void vkm_bar_report(double per) {
    char buf[2048];
    int o = 0;
    for (int r = 0; r < 8; r++) {
        int best = -1;
        unsigned long long bn = 0;
        for (int i = 0; i < BAR_KINDS; i++) if (bar_key[i] && bar_n[i] > bn) bn = bar_n[i], best = i;
        if (best < 0) break;
        unsigned long long k = bar_key[best] - 1;
        o += snprintf(buf + o, sizeof buf - o, "%s%s%llx->%llx %.1f", r ? "; " : "", (k >> 63) ? "img " : "", (k >> 32) & 0x7fffffff, k & 0xffffffff, bn / per);
        bar_n[best] = 0;
        if (o >= (int)sizeof buf - 64) break;
    }
    for (int i = 0; i < BAR_KINDS; i++) bar_n[i] = 0;
    vkm_log("vkmtl: vkCmdPipelineBarrier calls a present by stage masks (src->dst): %s", buf);
}

extern _Atomic int vkm_phase; // (below)
BOOL vkm_ab(const char *w);
// Passes into small targets: their tiles made smaller, so that more of the GPU's cores have one. The fog volume's
// 160x90 slices, eight at once, are 15 tiles of 32x32 for 30 cores, with hundreds of particles in each.
// Called before the pass's encoder is made and after.
static int slices, slices_before;
void vkm_tiles(MTL4RenderPassDescriptor *p, id<MTL4RenderCommandEncoder> e) {
    NSUInteger w = p.renderTargetWidth, h = p.renderTargetHeight, area = w * h;
    BOOL eight = p.colorAttachments[7].texture != nil && area && area <= 256 * 256;
    if (!e) {
        slices = eight;
        // (`VKM_SMALL_TILES=0`: as Metal chooses. `t0`, `ta`..`td` of `vkm_ab`, a measurement: not these, and others.)
        static int off = -1;
        if (off < 0) off = getenv("VKM_SMALL_TILES") && !strcmp(getenv("VKM_SMALL_TILES"), "0");
        BOOL small = eight && !off;
        if (vkm_phase && area) {
            if (vkm_ab("t0")) small = NO;
            if (vkm_ab("ta")) small |= area <= 256 * 256;
            if (vkm_ab("tb")) small |= area <= 640 * 360;
            if (vkm_ab("tc")) small |= area <= 1024 * 1024;
            if (vkm_ab("td")) small = YES;
        }
        if (small) p.tileWidth = p.tileHeight = 16;
        return;
    }
    static atomic_int n;
    static NSUInteger seen[16];
    NSUInteger k = area * 64 + e.tileWidth + (e.tileHeight >> 4);
    if (atomic_load(&n) < 16) {
        for (int i = 0; i < 16; i++) if (seen[i] == k) return;
        int i = atomic_fetch_add(&n, 1);
        if (i >= 16) return;
        seen[i] = k;
        int nc = 0;
        for (int x = 0; x < 8; x++) nc += p.colorAttachments[x].texture != nil;
        vkm_log("vkmtl: a %lux%lu pass of %d colours in tiles of %lux%lu", (unsigned long)w, (unsigned long)h, nc, (unsigned long)e.tileWidth, (unsigned long)e.tileHeight);
    }
}

// Two passes on end into one target with no Vulkan barrier between them: the title asks for none, as the console's and a
// desktop's GPU keep the order of what is drawn into a target. Metal 4 does not: the second pass may load the target's tiles
// before the first has stored them. In 2-1 the far haze lost a layer so in one frame of five (2026-12-31).
// `VKM_TARGET_BAR=0`: no barrier there, as before.
static BOOL target_bar(void) {
    static int on = -1;
    if (on < 0) { const char *v = getenv("VKM_TARGET_BAR"); on = !(v && !strcmp(v, "0")); }
    return on;
}
typedef struct { const void *tex; uint32_t level, slice; } Target;
static uint32_t targets(MTL4RenderPassDescriptor *p, Target t[10]) {
    uint32_t n = 0;
    for (int i = 0; i < 10; i++) {
        MTLRenderPassAttachmentDescriptor *a = i < 8 ? (MTLRenderPassAttachmentDescriptor *)p.colorAttachments[i] : i == 8 ? (MTLRenderPassAttachmentDescriptor *)p.depthAttachment : (MTLRenderPassAttachmentDescriptor *)p.stencilAttachment;
        id<MTLTexture> x = a.texture;
        if (!x) continue;
        id<MTLTexture> up = x.parentTexture;
        t[n++] = (Target){(__bridge const void *)(up ? up : x), (uint32_t)(a.level + (up ? x.parentRelativeLevel : 0)), (uint32_t)(p.renderTargetArrayLength > 1 ? 0xffff : a.slice + a.depthPlane + (up ? x.parentRelativeSlice : 0))};
    }
    return n;
}
BOOL vkm_target_again(VkmCmd *c, MTL4RenderPassDescriptor *p) {
    if (!target_bar() || !c->nwrote || c->qpend) return NO;
    if (vkm_phase && vkm_ab("xt")) return NO; // (`xt` of `vkm_ab`: what it costs)
    Target t[10];
    uint32_t n = targets(p, t);
    BOOL again = c->nwrote > 24;
    for (uint32_t i = 0; i < n && !again; i++)
        for (uint32_t k = 0; k < c->nwrote && !again; k++)
            again = c->wrote[k].tex == t[i].tex && c->wrote[k].level == t[i].level && (c->wrote[k].slice == t[i].slice || c->wrote[k].slice == 0xffff || t[i].slice == 0xffff);
    if (again) {
        static _Atomic unsigned long long times;
        unsigned long long k = atomic_fetch_add(&times, 1) + 1;
        if (k <= 4 || !(k & (k - 1))) vkm_log("vkmtl: a target drawn into again with no barrier asked for: one put in (%llu so far; %lux%lu)", k, (unsigned long)p.renderTargetWidth, (unsigned long)p.renderTargetHeight);
    }
    return again;
}
void vkm_target_note(VkmCmd *c, MTL4RenderPassDescriptor *p) {
    if (!target_bar()) return;
    Target t[10];
    uint32_t n = targets(p, t);
    for (uint32_t i = 0; i < n; i++) {
        if (c->nwrote >= 24) { c->nwrote = 25; return; } // (too many to know: the next pass waits)
        c->wrote[c->nwrote].tex = t[i].tex, c->wrote[c->nwrote].level = t[i].level, c->wrote[c->nwrote++].slice = t[i].slice;
    }
}

BOOL vkm_qbar(VkmCmd *c, BOOL force) {
    static int lazy = -1;
    if (lazy < 0) lazy = !(getenv("VKM_LAZY_BAR") && !strcmp(getenv("VKM_LAZY_BAR"), "0"));
    BOOL b = !lazy || force || c->qpend;
    c->qpend = NO;
    if (b) c->nwrote = 0;
    if (b && vkm_phase && vkm_ab("nq")) return NO;
    // (`b8` of `vkm_ab`, a bound: no barrier between two such passes on end.)
    BOOL on_end = slices && slices_before;
    slices_before = slices;
    slices = 0;
    if (b && on_end && vkm_phase && vkm_ab("b8")) return NO;
    return b;
}

id<MTL4ComputeCommandEncoder> vkm_cenc(VkmCmd *c) {
    BOOL ahead = running_ahead(c);
    if (!ahead && c->pend.count) vkm_flush_passes(c);
    c->ranSince = YES;
    c->markClean = NO;
    if (!c.cenc) {
        @autoreleasepool { c.cenc = [c.cb computeCommandEncoder]; } // (see vkm_CmdEndRendering)
        if (vkm_enc_log()) {
            static atomic_ullong n;
            c->encNo = atomic_fetch_add(&n, 1) + 1;
            c->encTxt = [NSMutableString new];
            c.cenc.label = [NSString stringWithFormat:@"E%llu k%d", c->encNo, (int)vkm_phase];
        }
        BOOL qb = vkm_qbar(c, c.barrier || c->pbar || c->tbar);
        if (qb) enc_put(c, "||");
        if (qb) [c.cenc barrierAfterQueueStages:vkm_phase && vkm_ab("nf") ? MTLStageDispatch | MTLStageBlit | MTLStageVertex : MTLStageAll beforeStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        vkm_bstat[qb ? 0 : 1]++;
        if (ahead) {
            if (!c->htable) {
                MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
                td.maxBufferBindCount = 31;
                c->htable = [c.device.dev newArgumentTableWithDescriptor:td error:nil];
            }
            for (uint32_t i = 0; i < 31; i++) [c->htable setAddress:c->addrs[i] atIndex:i];
        }
        c->hoist = ahead;
        [c.cenc setArgumentTable:ahead ? c->htable : c.table];
        c.barrier = NO;
        c->pushDirty = YES;
    } else if (c.barrier) {
        vkm_bstat[2]++;
        enc_put(c, "|");
        [c.cenc barrierAfterEncoderStages:MTLStageDispatch | MTLStageBlit beforeEncoderStages:MTLStageDispatch | MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        c.barrier = NO;
    } else if (c->tbar && !c->pbar) {
        [c.cenc barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch | MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    } else if (c->pbar) {
        // (A pipeline change's barrier, `pre_dispatch`: `VKM_BAR_PIPE_VIS=none` orders the
        // dispatches without the caches' flush to the device's coherence point.)
        static int vis = -1;
        if (vis < 0) vis = getenv("VKM_BAR_PIPE_VIS") && !strcmp(getenv("VKM_BAR_PIPE_VIS"), "none") ? 0 : 1;
        vkm_bstat[3]++;
        enc_put(c, "|p");
        [c.cenc barrierAfterEncoderStages:MTLStageDispatch | MTLStageBlit beforeEncoderStages:MTLStageDispatch | MTLStageBlit visibilityOptions:vis ? MTL4VisibilityOptionDevice : MTL4VisibilityOptionNone];
    }
    c->pbar = NO;
    c->tbar = NO;
    enc_put(c, ".");
    return c.cenc;
}

void vkm_set_addr(VkmCmd *c, uint32_t i, uint64_t a) {
    if (i < 31 && c->addrs[i] != a) {
        c->addrs[i] = a;
        if (c->rendering || c->pend.count) {
            // (Inside a rendering instance, or after one put off: set as the pass is encoded.)
            VkmRec r = {.kind = REC_BIND, .a32 = {i}, .a64 = {a}};
            [c->recs appendBytes:&r length:sizeof r];
            if (c->hoist) [c->htable setAddress:a atIndex:i];
        } else {
            [c.table setAddress:a atIndex:i];
        }
    }
}

// ---------------------------------------------------------------------------------------------

VKAPI_ATTR void VKAPI_CALL vkm_CmdPipelineBarrier(VkCommandBuffer cb, VkPipelineStageFlags s, VkPipelineStageFlags d, VkDependencyFlags f, uint32_t nm, const VkMemoryBarrier *m, uint32_t nb, const VkBufferMemoryBarrier *b, uint32_t ni, const VkImageMemoryBarrier *im) {
    if (vkm_plog()) vkm_log("vkmtl: pass cb %p barrier %x -> %x (%u memory, %u buffer)", VKM_GET(VkmCmd, cb), s, d, nm, nb);
    (void)d, (void)f, (void)nm, (void)m, (void)nb, (void)b, (void)im;
    // (`VKM_STAGE_BAR=1`: a barrier from the transfer stage alone, no images (the executor's
    // uploads), waits inside an encoder for the copies alone (Metal's blit stage), the dispatches
    // before it running on, as Vulkan asks. Standing GPU 64 -> 60 ms a flip at 1080p, but one
    // run in six had its picture overexposed from the start to the end (the eye adaptation's
    // chain out of order; none in ~15 runs without it): off by default.)
    static int stage = -1;
    if (stage < 0) stage = getenv("VKM_STAGE_BAR") && !strcmp(getenv("VKM_STAGE_BAR"), "1");
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    if (c->pend.count && !running_ahead(c)) vkm_flush_passes(c);
    if (vkm_bar_stats()) vkm_bar_note(s, d, ni);
    if (stage && !ni && s && !(s & ~(VkPipelineStageFlags)(VK_PIPELINE_STAGE_TRANSFER_BIT | VK_PIPELINE_STAGE_HOST_BIT)))
        c->tbar = YES;
    else
        c.barrier = YES;
    c->qpend = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdPipelineBarrier2(VkCommandBuffer cb, const VkDependencyInfo *di) {
    (void)di;
    if (VKM_GET(VkmCmd, cb)->pend.count) vkm_flush_passes(VKM_GET(VkmCmd, cb));
    VKM_GET(VkmCmd, cb).barrier = YES;
    VKM_GET(VkmCmd, cb)->qpend = YES;
}


// `VKM_COPY_STATS=1`: the copies and fills asked for, by kind, formats and size, a present (`wsi.m`).
static NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *copy_seen;
static os_unfair_lock copy_lock = OS_UNFAIR_LOCK_INIT;
BOOL vkm_copy_stats(void) {
    static int on = -1;
    if (on < 0) on = getenv("VKM_COPY_STATS") != NULL;
    return on == 1;
}
void vkm_copy_note(NSString *k, uint64_t bytes) {
    os_unfair_lock_lock(&copy_lock);
    if (!copy_seen) copy_seen = [NSMutableDictionary new];
    NSMutableArray *a = copy_seen[k];
    if (!a) copy_seen[k] = a = [@[@0, @0] mutableCopy];
    a[0] = @([a[0] unsignedLongLongValue] + 1), a[1] = @([a[1] unsignedLongLongValue] + bytes);
    os_unfair_lock_unlock(&copy_lock);
}
static NSString *size_class(uint64_t t) { return t <= 64 ? @"<=64" : t < 1024 ? @"<1K" : t < 16384 ? @"<16K" : t < 262144 ? @"<256K" : t < (1u << 20) ? @"<1M" : @">=1M"; }
void vkm_copy_report(double presents) {
    os_unfair_lock_lock(&copy_lock);
    NSDictionary *d = copy_seen;
    copy_seen = nil;
    os_unfair_lock_unlock(&copy_lock);
    NSArray *ks = [d keysSortedByValueUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [b[1] compare:a[1]]; }];
    int n = 0;
    for (NSString *k in ks) {
        if (n++ >= 60) break;
        vkm_log("vkmtl: copies a present: %6.2f x %-60s %9.1f KiB", [d[k][0] doubleValue] / presents, k.UTF8String, [d[k][1] doubleValue] / 1024 / presents);
    }
}

// (VKM_PROF: an op other than a dispatch timed alone under its name.)
static uint32_t prof_op_begin(VkmCmd *c) {
    if (vkm_prof_on() != 1) return UINT32_MAX;
    vkm_end_compute(c);
    return vkm_prof_begin(c);
}
static void prof_op_end(VkmCmd *c, uint32_t at, NSString *name) {
    if (vkm_prof_on() != 1) return;
    vkm_end_compute(c);
    vkm_prof_end(c, at, name);
}
#define PROF_OP(name, call) do { VkmCmd *__unsafe_unretained pc_ = VKM_GET(VkmCmd, cb); uint32_t pa_ = prof_op_begin(pc_); call; prof_op_end(pc_, pa_, name); } while (0)

static void cmd_CopyBuffer_impl(VkCommandBuffer cb, VkBuffer src, VkBuffer dst, uint32_t n, const VkBufferCopy *r);
// (VKM_PROF: copies named by their bytes and regions, "copy<4K/r1".)
static NSString *copy_name(uint32_t n, const VkBufferCopy *r) {
    if (vkm_prof_on() != 1) return @"copy";
    uint64_t t = 0;
    for (uint32_t i = 0; i < n; i++) t += r[i].size;
    const char *b = t < 256 ? "<256" : t < 4096 ? "<4K" : t < 65536 ? "<64K" : t < (1u << 20) ? "<1M" : t < (16u << 20) ? "<16M" : ">=16M";
    return [NSString stringWithFormat:@"copy%s/r%s", b, n == 1 ? "1" : n < 8 ? "<8" : n < 64 ? "<64" : ">=64"];
}
VKAPI_ATTR void VKAPI_CALL vkm_CmdCopyBuffer(VkCommandBuffer cb, VkBuffer src, VkBuffer dst, uint32_t n, const VkBufferCopy *r) { PROF_OP(copy_name(n, r), cmd_CopyBuffer_impl(cb, src, dst, n, r)); }
static void cmd_CopyBuffer_impl(VkCommandBuffer cb, VkBuffer src, VkBuffer dst, uint32_t n, const VkBufferCopy *r) {
    if (vkm_plog()) { uint64_t t = 0; for (uint32_t i = 0; i < n; i++) t += r[i].size; vkm_log("vkmtl: pass cb %p copy %u regions %llu bytes to %p+%llx", VKM_GET(VkmCmd, cb), n, t, (void *)dst, r[0].dstOffset); }
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    uint64_t sb, db;
    id<MTLBuffer> s = vkm_buffer_mtl(VKM_GET(VkmBuffer, src), &sb), d = vkm_buffer_mtl(VKM_GET(VkmBuffer, dst), &db);
    id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
    enc_put_n(c, n > 1 ? "copies" : "copy", n ? r[0].size : 0);
    if (vkm_copy_stats())
        for (uint32_t i = 0; i < n; i++) vkm_copy_note([@"buffer " stringByAppendingString:size_class(r[i].size)], r[i].size);
    for (uint32_t i = 0; i < n; i++)
        [e copyFromBuffer:s sourceOffset:sb + r[i].srcOffset toBuffer:d destinationOffset:db + r[i].dstOffset size:r[i].size];
    // (`VKM_COPY_TWICE=<n>`, a measurement as `VKM_UPDATE_TWICE`: each small copy made n times more.)
    static int more = -1;
    if (more < 0) more = getenv("VKM_COPY_TWICE") ? atoi(getenv("VKM_COPY_TWICE")) : 0;
    for (int k = 0; k < more; k++)
        for (uint32_t i = 0; i < n; i++)
            if (r[i].size <= 256) [e copyFromBuffer:s sourceOffset:sb + r[i].srcOffset toBuffer:d destinationOffset:db + r[i].dstOffset size:r[i].size];
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdCopyBuffer2(VkCommandBuffer cb, const VkCopyBufferInfo2 *i) {
    for (uint32_t k = 0; k < i->regionCount; k++) {
        VkBufferCopy r = {i->pRegions[k].srcOffset, i->pRegions[k].dstOffset, i->pRegions[k].size};
        vkm_CmdCopyBuffer(cb, i->srcBuffer, i->dstBuffer, 1, &r);
    }
}

static void cmd_FillBuffer_impl(VkCommandBuffer cb, VkBuffer dst, VkDeviceSize off, VkDeviceSize size, uint32_t value);
VKAPI_ATTR void VKAPI_CALL vkm_CmdFillBuffer(VkCommandBuffer cb, VkBuffer dst, VkDeviceSize off, VkDeviceSize size, uint32_t value) { PROF_OP(@"fill", cmd_FillBuffer_impl(cb, dst, off, size, value)); }
static void cmd_FillBuffer_impl(VkCommandBuffer cb, VkBuffer dst, VkDeviceSize off, VkDeviceSize size, uint32_t value) {
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    VkmBuffer *__unsafe_unretained b = VKM_GET(VkmBuffer, dst);
    if (size == VK_WHOLE_SIZE) size = (b.size - off) & ~3ull;
    if (!size) return;
    uint64_t base;
    id<MTLBuffer> m = vkm_buffer_mtl(b, &base);
    id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
    enc_put_n(c, "fill", size);
    uint8_t b0 = value & 0xFF;
    if (vkm_copy_stats()) vkm_copy_note([(value == b0 * 0x01010101u ? @"fill " : @"fill words ") stringByAppendingString:size_class(size)], size);
    if (value == b0 * 0x01010101u) {
        [e fillBuffer:m range:NSMakeRange(base + off, size) value:b0];
        return;
    }
    struct {
        uint64_t at;
        uint32_t words, value;
    } p = {vkm_buffer_address(b) + off, (uint32_t)(size / 4), value};
    id<MTLBuffer> rb;
    uint64_t ro;
    memcpy(vkm_ring(c, sizeof p, &rb, &ro), &p, sizeof p);
    uint64_t was = c->addrs[0];
    vkm_set_addr(c, 0, rb.gpuAddress + ro);
    [e setComputePipelineState:c.device.fill32];
    [e dispatchThreads:MTLSizeMake(p.words, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    vkm_set_addr(c, 0, was);
    c.pipe = nil; // (the program is set again at the next dispatch)
}

static void cmd_UpdateBuffer_impl(VkCommandBuffer cb, VkBuffer dst, VkDeviceSize off, VkDeviceSize size, const void *data);
VKAPI_ATTR void VKAPI_CALL vkm_CmdUpdateBuffer(VkCommandBuffer cb, VkBuffer dst, VkDeviceSize off, VkDeviceSize size, const void *data) { PROF_OP(@"update", cmd_UpdateBuffer_impl(cb, dst, off, size, data)); }
static void cmd_UpdateBuffer_impl(VkCommandBuffer cb, VkBuffer dst, VkDeviceSize off, VkDeviceSize size, const void *data) {
    if (vkm_plog()) vkm_log("vkmtl: pass cb %p update %p+%llx %llu bytes", VKM_GET(VkmCmd, cb), (void *)dst, off, size);
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    id<MTLBuffer> rb;
    uint64_t ro, base;
    if (vkm_copy_stats()) vkm_copy_note([@"update " stringByAppendingString:size_class(size)], size);
    memcpy(vkm_ring(c, size, &rb, &ro), data, size);
    id<MTLBuffer> m = vkm_buffer_mtl(VKM_GET(VkmBuffer, dst), &base);
    [vkm_cenc(c) copyFromBuffer:rb sourceOffset:ro toBuffer:m destinationOffset:base + off size:size];
    enc_put_n(c, "update", size);
    // (`VKM_UPDATE_TWICE=1`, a measurement: each update's copy made twice, the picture the same:
    // the FPS lost is the updates' cost in the stream.)
    static int twice = -1;
    if (twice < 0) twice = getenv("VKM_UPDATE_TWICE") != NULL;
    if (twice) [vkm_cenc(c) copyFromBuffer:rb sourceOffset:ro toBuffer:m destinationOffset:base + off size:size];
}

// VK_AMD_buffer_marker: `marker` written at `dst`+`off` once the work before it is done, the work
// after it not held back (the executor's labels, `Exec::write_marker`: without it each label had a
// full barrier pair). The copy alone waits: a barrier from everything before (earlier encoders
// and this one's dispatches and copies) to the blit stage, then the copy; later dispatches have
// no barrier for it. A barrier asked for stays asked for the next command.
VKAPI_ATTR void VKAPI_CALL vkm_CmdWriteBufferMarkerAMD(VkCommandBuffer cb, VkPipelineStageFlagBits stage, VkBuffer dst, VkDeviceSize off, uint32_t marker) {
    if (vkm_plog()) vkm_log("vkmtl: pass cb %p marker %p+%llx = %x", VKM_GET(VkmCmd, cb), (void *)dst, off, marker);
    (void)stage;
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    id<MTLBuffer> rb;
    uint64_t ro, base;
    memcpy(vkm_ring(c, 4, &rb, &ro), &marker, 4);
    id<MTLBuffer> m = vkm_buffer_mtl(VKM_GET(VkmBuffer, dst), &base);
    // (Markers in a row, nothing encoded between them: the first one's barriers serve them all.)
    id<MTL4ComputeCommandEncoder> e = c.cenc;
    if (!e || !c->markClean) {
        if (!e) e = vkm_cenc(c);
        [e barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        [e barrierAfterEncoderStages:MTLStageDispatch | MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        c->markClean = YES;
    }
    [e copyFromBuffer:rb sourceOffset:ro toBuffer:m destinationOffset:base + off size:4];
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdPushConstants(VkCommandBuffer cb, VkPipelineLayout l, VkShaderStageFlags s, uint32_t off, uint32_t size, const void *v) {
    (void)l, (void)s;
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    if (off + size > sizeof c->push) return;
    memcpy(c->push + off, v, size);
    c->pushDirty = YES;
}

// (`VKM_ALT_DIR`'s texts in place of the programs: `native set alt 1` the first, 2 each in turn, a frame each.)
// (3: the first where the executor's phase is 1, `vkm_set_phase`, which each submission's `C` line of `VKM_SUBLOG` ends with.)
static _Atomic int alt_on;
_Atomic int vkm_phase;
void vkm_set_alt(int on) { alt_on = on; }
void vkm_set_phase(int p) { vkm_phase = p; }
// Whether the frame's set of `DS_NATIVE_EXEC_SKIP` (diagnosis; the sets take turns by the phase) holds this word:
// `s<targets>`, `s<targets>x<width>` (0 targets: depth alone): such passes rasterize one pixel, their vertices run;
// `n<targets>`, `n<targets>x<width>`: their depth test never passes: rasterized, nothing shaded;
// `rb`: a pass's queue barrier by stages; `nf`: compute not after earlier fragments (a bound); `nq`: no queue barriers (a bound: the picture may break).
BOOL vkm_ab(const char *w) {
    static NSArray<NSSet<NSString *> *> *sets;
    static dispatch_once_t o;
    dispatch_once(&o, ^{
        NSMutableArray *a = [NSMutableArray new];
        const char *ab = getenv("DS_NATIVE_AB"), *v = getenv("DS_NATIVE_EXEC_SKIP");
        if (ab && v && !strcmp(ab, "skip"))
            for (NSString *s in [@(v) componentsSeparatedByString:@";"]) [a addObject:[NSSet setWithArray:[s componentsSeparatedByString:@"+"]]];
        sets = a;
    });
    int p = vkm_phase;
    return p > 0 && (NSUInteger)p <= sets.count && [sets[p - 1] containsObject:@(w)];
}
// (`2cs<8 digits of its name>` of `vkm_ab`, diagnosis: such a program dispatched twice, one beside the other: what it costs, where
// leaving it out would break the frame. For programs that write the same words each time.)
static BOOL twice(VkmCmd *__unsafe_unretained c) {
    char w[16];
    snprintf(w, sizeof w, "2%.10s", c.pipe.name.UTF8String ?: "");
    return vkm_ab(w);
}
static inline NSUInteger alt_of(VkmPipeline *__unsafe_unretained p) {
    return !alt_on || !p.alts ? 0 : alt_on == 1 ? 1 : alt_on == 3 ? (vkm_phase != 0) : vkm_presents % (p.alts.count + 1);
}
static inline id<MTLComputePipelineState> cps_of(VkmPipeline *__unsafe_unretained p) {
    NSUInteger k = alt_of(p);
    return k ? p.alts[k - 1] : p.cps;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdBindPipeline(VkCommandBuffer cb, VkPipelineBindPoint bp, VkPipeline p) {
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    if (bp == VK_PIPELINE_BIND_POINT_COMPUTE) {
        c.pipe = VKM_GET(VkmPipeline, p);
        if (c.cenc) [c.cenc setComputePipelineState:cps_of(c.pipe)];
    } else {
        c->gpipe = VKM_GET(VkmPipeline, p);
        c->cur.rps = (__bridge void *)c->gpipe.rps;
        c->cur.pl = (__bridge void *)c->gpipe;
        c->cur.clamp = c->gpipe.clamp;
        c->curDirty = YES;
    }
}

static void set_flat(VkmSet *s) {
    uint32_t n = 0;
    if (s.layout.heap) {
        for (NSNumber *k in s.arrays) {
            if (n < 40) s->flat[n].at = VKM_HEAP_BUFFER0 + k.unsignedIntValue, s->flat[n++].a = s.arrays[k].gpuAddress;
        }
    } else {
        for (NSNumber *k in s.addrs) {
            int at = vkm_set0_buffer(k.unsignedIntValue);
            if (at >= 0 && n < 40) s->flat[n].at = (uint32_t)at, s->flat[n++].a = s.addrs[k].unsignedLongLongValue;
        }
    }
    s->nflat = n;
    s->flatOk = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdBindDescriptorSets(VkCommandBuffer cb, VkPipelineBindPoint bp, VkPipelineLayout l, uint32_t first, uint32_t n, const VkDescriptorSet *sets, uint32_t nd, const uint32_t *dyn) {
    (void)l, (void)dyn;
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    if (nd) VKM_TODO("dynamic descriptor offsets");
    for (uint32_t i = 0; i < n; i++) {
        if (!sets[i]) continue;
        VkmSet *__unsafe_unretained s = VKM_GET(VkmSet, sets[i]);
        if (!s->flatOk) set_flat(s);
        for (uint32_t k = 0; k < s->nflat; k++) vkm_set_addr(c, s->flat[k].at, s->flat[k].a);
        if (!s.layout.heap) {
            if (first + i != 0) VKM_TODO("buffer bindings outside set 0");
            // (Its images and samplers at their bindings' indices (the shim's set-0 model), the
            // compute table's: before this they were never bound and the upscaler's kernels read
            // whatever ids were there, a GPU hang.)
            if (bp == VK_PIPELINE_BIND_POINT_COMPUTE && (s.texs || s.smps)) {
                for (NSNumber *k in s.texs) {
                    uint64_t raw = s.texs[k].unsignedLongLongValue;
                    MTLResourceID rid;
                    memcpy(&rid, &raw, 8);
                    if (k.unsignedIntValue < 16) [c.table setTexture:rid atIndex:k.unsignedIntValue];
                }
                for (NSNumber *k in s.smps) {
                    uint64_t raw = s.smps[k].unsignedLongLongValue;
                    MTLResourceID rid;
                    memcpy(&rid, &raw, 8);
                    if (k.unsignedIntValue < 8) [c.table setSamplerState:rid atIndex:k.unsignedIntValue];
                }
            } else if (s.texs.count || s.smps.count) {
                VKM_TODO("a graphics set without a heap with images");
            }
        }
    }
}

void vkm_push_upload(VkmCmd *c) {
    if (c->pushDirty) {
        id<MTLBuffer> rb;
        uint64_t ro;
        memcpy(vkm_ring(c, sizeof c->push, &rb, &ro), c->push, sizeof c->push);
        vkm_set_addr(c, VKM_PUSH_BUFFER, rb.gpuAddress + ro);
        c->pushDirty = NO;
    }
}

// (`VKM_SPLIT=1`, diagnosis: each dispatch an encoder of its own, labelled with its pipeline's
// name, for the GPU's time by encoder in Instruments' Metal System Trace.)
static int split_on(void) {
    static int v = -1;
    if (v < 0) v = getenv("VKM_SPLIT") != NULL;
    return v;
}

// `VKM_LIVE=<file>` (diagnosis, read again while the game runs): `bar <lo> <hi>` lines, with
// `VKM_BAR_PIPE=0`, put the pipeline change's barrier back before compute pipelines lo..hi alone
// (their numbers in creation order, logged): which dispatches need it, by bisection.
#define LIVE_BARS 16
static _Atomic uint32_t bar_lo[LIVE_BARS], bar_hi[LIVE_BARS];
static BOOL live_bar(uint32_t cid) {
    static const char *path;
    static _Atomic uint64_t calls;
    static time_t seen;
    if (!path) {
        path = getenv("VKM_LIVE");
        if (!path) path = "";
    }
    if (!*path) return NO;
    if ((++calls & 255) == 1) {
        struct stat st;
        if (stat(path, &st) == 0 && st.st_mtime != seen) {
            seen = st.st_mtime;
            FILE *f = fopen(path, "r");
            char line[128];
            int n = 0;
            while (f && fgets(line, sizeof line, f)) {
                unsigned lo, hi;
                if (sscanf(line, "bar %u %u", &lo, &hi) == 2 && n < LIVE_BARS) bar_lo[n] = lo, bar_hi[n] = hi, n++;
            }
            if (f) fclose(f);
            for (int i = n; i < LIVE_BARS; i++) bar_lo[i] = bar_hi[i] = 0;
            vkm_log("vkmtl: live: pipeline barriers before %d ranges of compute pipelines", n);
        }
    }
    for (int i = 0; i < LIVE_BARS && bar_lo[i]; i++)
        if (cid >= bar_lo[i] && cid <= bar_hi[i]) return YES;
    return NO;
}

// (`VKM_PROF=alt`: only the programs that have another text, `VKM_ALT_DIR`, are timed; the rest run as ever.)
static inline BOOL prof_pipe(VkmPipeline *__unsafe_unretained p) {
    int v = vkm_prof_on();
    return v == 1 || (v == 2 && p.alts);
}
static __thread NSUInteger prof_alt; // which text the last dispatch ran

static __thread void *last_pipe; // (the last dispatch's pipeline, `pre_dispatch`)

// The pipeline change's barrier on or off (`pre_dispatch`): the runtime turns it off where it
// orders the dependent dispatches itself (`DS_NATIVE_DEP_BAR=2`, its census); `VKM_BAR_PIPE`
// set in the env wins.
static int pipe_bar = -1;
void vkm_set_pipe_barriers(int on) {
    if (!getenv("VKM_BAR_PIPE")) pipe_bar = on ? 1 : 0;
}
static uint32_t prof_at = UINT32_MAX; // (the dispatch being profiled's pair; recording is on one thread per command buffer)

static id<MTL4ComputeCommandEncoder> pre_dispatch(VkmCmd *c) {
    // (`VKM_BAR_ALL=1`, diagnosis: a barrier before every dispatch.)
    static int all = -1;
    if (all < 0) all = getenv("VKM_BAR_ALL") != NULL;
    if (all) c.barrier = YES;
    // (A barrier where the pipeline changes between dispatches: the executor follows the title's
    // own synchronization, and some of its dependent dispatches have none there; with Metal's
    // dispatches of one encoder overlapping, gameplay's world drew white (its culling's results
    // wrong) until each dispatch was ordered. Runs of one program stay overlapped. Costs ~7% of
    // the GPU's time against a barrier before every dispatch. `VKM_BAR_PIPE=0` without.)
    if (pipe_bar < 0) pipe_bar = !(getenv("VKM_BAR_PIPE") && !strcmp(getenv("VKM_BAR_PIPE"), "0"));
    if (last_pipe != (__bridge void *)c.pipe && (pipe_bar || live_bar(c.pipe.cid))) c->pbar = YES;
    last_pipe = (__bridge void *)c.pipe;
    if (split_on() || prof_pipe(c.pipe)) vkm_end_compute(c);
    if (prof_pipe(c.pipe)) prof_at = vkm_prof_begin(c);
    id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
    if (split_on()) e.label = c.pipe.name;
    if (c->encTxt) [c->encTxt appendFormat:@"%@", c.pipe.name];
    vkm_push_upload(c);
    prof_alt = alt_of(c.pipe);
    [e setComputePipelineState:prof_alt ? c.pipe.alts[prof_alt - 1] : cps_of(c.pipe)];
    return e;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdDispatch(VkCommandBuffer cb, uint32_t x, uint32_t y, uint32_t z) {
    if (vkm_plog()) vkm_log("vkmtl: pass cb %p disp %s %ux%ux%u", VKM_GET(VkmCmd, cb), VKM_GET(VkmCmd, cb).pipe.name.UTF8String, x, y, z);
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    if (!c.pipe || !x || !y || !z) return;
    [pre_dispatch(c) dispatchThreadgroups:MTLSizeMake(x, y, z) threadsPerThreadgroup:c.pipe.local];
    if (vkm_phase && twice(c)) [c.cenc dispatchThreadgroups:MTLSizeMake(x, y, z) threadsPerThreadgroup:c.pipe.local];
    if (split_on() || prof_pipe(c.pipe)) vkm_end_compute(c);
    if (prof_pipe(c.pipe)) vkm_prof_end(c, prof_at, prof_alt ? [c.pipe.name stringByAppendingFormat:@"/%lu", (unsigned long)prof_alt] : c.pipe.name);
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdDispatchIndirect(VkCommandBuffer cb, VkBuffer b, VkDeviceSize off) {
    if (vkm_plog()) vkm_log("vkmtl: pass cb %p disp %s indirect", VKM_GET(VkmCmd, cb), VKM_GET(VkmCmd, cb).pipe.name.UTF8String);
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    if (!c.pipe) return;
    // (`VKM_BAR_IND=1`, a test: a barrier before each indirect dispatch, whose arguments an
    // earlier dispatch may write, the culling's: the title's command processor reads them after
    // its own wait, which the executor may not make a barrier.)
    static int ind = -1;
    // (`VKM_BAR_IND=2`: only where the pipeline changes, with `VKM_BAR_PIPE=0` the direct
    // dispatches' changes left without.)
    if (ind < 0) ind = getenv("VKM_BAR_IND") ? atoi(getenv("VKM_BAR_IND")) : 0;
    if (ind == 1 || (ind == 2 && last_pipe != (__bridge void *)c.pipe)) c->pbar = YES;
    [pre_dispatch(c) dispatchThreadgroupsWithIndirectBuffer:vkm_buffer_address(VKM_GET(VkmBuffer, b)) + off threadsPerThreadgroup:c.pipe.local];
    if (vkm_phase && twice(c)) [c.cenc dispatchThreadgroupsWithIndirectBuffer:vkm_buffer_address(VKM_GET(VkmBuffer, b)) + off threadsPerThreadgroup:c.pipe.local];
    if (split_on() || prof_pipe(c.pipe)) vkm_end_compute(c);
    if (prof_pipe(c.pipe)) vkm_prof_end(c, prof_at, prof_alt ? [c.pipe.name stringByAppendingFormat:@"/%lu", (unsigned long)prof_alt] : c.pipe.name);
}

// ---------------------------------------------------------------------------------------------
// Images.

static MTLSize texels(VkExtent3D e) { return MTLSizeMake(e.width, e.height, e.depth); }

// A buffer region's rows: bytes per row and per image.
static void rows(VkmImage *im, const VkBufferImageCopy *r, NSUInteger *row, NSUInteger *img) {
    uint32_t w = r->bufferRowLength ? r->bufferRowLength : r->imageExtent.width;
    uint32_t h = r->bufferImageHeight ? r->bufferImageHeight : r->imageExtent.height;
    uint32_t bytes = vkm_format_bytes(im.format);
    // (A depth and stencil format's aspects copy apart: 4 bytes of depth, 1 of stencil.)
    if (vkm_format_depth(im.format) && vkm_format_stencil(im.format))
        bytes = (r->imageSubresource.aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT) ? 1 : 4;
    if (vkm_format_block(im.format)) {
        *row = (NSUInteger)((w + 3) / 4) * bytes;
        *img = *row * ((h + 3) / 4);
    } else {
        *row = (NSUInteger)w * bytes;
        *img = *row * h;
    }
}

static MTLBlitOption aspect_opt(VkmImage *im, VkImageAspectFlags a) {
    if (vkm_format_depth(im.format) && vkm_format_stencil(im.format))
        return (a & VK_IMAGE_ASPECT_STENCIL_BIT) ? MTLBlitOptionStencilFromDepthStencil : MTLBlitOptionDepthFromDepthStencil;
    return MTLBlitOptionNone;
}

// Many single texels of a 2D integer texture of 32-bit channels, one value from one buffer
// offset: written by a kernel (`texels`) instead of a blit a texel.
static BOOL texels_kernel(VkmCmd *c, id<MTLBuffer> b, uint64_t base, VkmImage *im, uint32_t n, const VkBufferImageCopy *r) {
    if (n < 64 || !c.device.texels || im.tex.textureType != MTLTextureType2D || !(im.tex.usage & MTLTextureUsageShaderWrite)) return NO;
    MTLPixelFormat pf = im.tex.pixelFormat;
    uint32_t ch = pf == MTLPixelFormatR32Uint ? 1 : pf == MTLPixelFormatRG32Uint ? 2 : pf == MTLPixelFormatRGBA32Uint ? 4 : 0;
    if (!ch || im.tex.mipmapLevelCount != 1) return NO;
    for (uint32_t i = 0; i < n; i++) {
        if (r[i].imageExtent.width != 1 || r[i].imageExtent.height != 1 || r[i].imageExtent.depth > 1 || r[i].bufferOffset != r[0].bufferOffset || r[i].imageSubresource.mipLevel || r[i].imageSubresource.baseArrayLayer || r[i].imageOffset.x < 0 || r[i].imageOffset.y < 0 || r[i].imageOffset.x > 0xffff || r[i].imageOffset.y > 0xffff) return NO;
    }
    id<MTLBuffer> lb;
    uint64_t lo;
    uint32_t *list = vkm_ring(c, 4ull * n, &lb, &lo);
    if (!list) return NO;
    for (uint32_t i = 0; i < n; i++) list[i] = (uint32_t)r[i].imageOffset.x | ((uint32_t)r[i].imageOffset.y << 16);
    struct {
        uint64_t list;
        uint32_t n, pad;
        uint32_t v[4];
        MTLResourceID t;
    } p = {lb.gpuAddress + lo, n, 0, {0, 0, 0, 0}, im.tex.gpuResourceID};
    memcpy(p.v, (const char *)b.contents + base + r[0].bufferOffset, 4 * ch);
    id<MTLBuffer> pb;
    uint64_t po;
    void *pp = vkm_ring(c, sizeof p, &pb, &po);
    if (!pp) return NO;
    memcpy(pp, &p, sizeof p);
    id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
    uint64_t was = c->addrs[0];
    vkm_set_addr(c, 0, pb.gpuAddress + po);
    [e setComputePipelineState:c.device.texels];
    [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    vkm_set_addr(c, 0, was);
    c.pipe = nil;
    return YES;
}

static void buf_img(VkmCmd *c, VkBuffer buf, VkImage img, uint32_t n, const VkBufferImageCopy *r, BOOL to_image) {
    VkmImage *__unsafe_unretained im = VKM_GET(VkmImage, img);
    vkm_settle(c, im);
    uint64_t base;
    id<MTLBuffer> b = vkm_buffer_mtl(VKM_GET(VkmBuffer, buf), &base);
    if (to_image && b.contents && texels_kernel(c, b, base, im, n, r)) {
        if (vkm_copy_stats()) vkm_copy_note(@"texels (our kernel)", n * 16);
        return;
    }
    id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
    for (uint32_t i = 0; i < n; i++) {
        NSUInteger row, imgb;
        rows(im, &r[i], &row, &imgb);
        BOOL is3d = im.type == VK_IMAGE_TYPE_3D;
        if (im.type == VK_IMAGE_TYPE_1D) row = 0, imgb = 0;
        uint32_t layers = r[i].imageSubresource.layerCount == VK_REMAINING_ARRAY_LAYERS ? im.layers - r[i].imageSubresource.baseArrayLayer : r[i].imageSubresource.layerCount;
        MTLBlitOption o = aspect_opt(im, r[i].imageSubresource.aspectMask);
        for (uint32_t l = 0; l < layers; l++) {
            uint64_t at = base + r[i].bufferOffset + (uint64_t)l * imgb * (is3d ? r[i].imageExtent.depth : 1);
            NSUInteger slice = r[i].imageSubresource.baseArrayLayer + l;
            MTLOrigin org = MTLOriginMake(r[i].imageOffset.x, r[i].imageOffset.y, r[i].imageOffset.z);
            if (vkm_copy_stats()) vkm_copy_note([NSString stringWithFormat:@"%s f%lu %ux%ux%u%s%s", to_image ? "buffer to image" : "image to buffer", (unsigned long)im.tex.pixelFormat, r[i].imageExtent.width, r[i].imageExtent.height, r[i].imageExtent.depth, o ? " aspect" : "", im.tex.usage & MTLTextureUsageShaderWrite ? " w" : ""], (uint64_t)row * r[i].imageExtent.height * r[i].imageExtent.depth);
            if (to_image)
                [e copyFromBuffer:b sourceOffset:at sourceBytesPerRow:row sourceBytesPerImage:is3d ? imgb : 0 sourceSize:texels(r[i].imageExtent) toTexture:im.tex destinationSlice:slice destinationLevel:r[i].imageSubresource.mipLevel destinationOrigin:org options:o];
            else
                [e copyFromTexture:im.tex sourceSlice:slice sourceLevel:r[i].imageSubresource.mipLevel sourceOrigin:org sourceSize:texels(r[i].imageExtent) toBuffer:b destinationOffset:at destinationBytesPerRow:row destinationBytesPerImage:is3d ? imgb : 0 options:o];
        }
    }
}

static void cmd_CopyBufferToImage_impl(VkCommandBuffer cb, VkBuffer b, VkImage im, VkImageLayout lay, uint32_t n, const VkBufferImageCopy *r);
VKAPI_ATTR void VKAPI_CALL vkm_CmdCopyBufferToImage(VkCommandBuffer cb, VkBuffer b, VkImage im, VkImageLayout lay, uint32_t n, const VkBufferImageCopy *r) {
    VkmImage *__unsafe_unretained pi_ = VKM_GET(VkmImage, im);
    NSString *pn_ = vkm_prof_on() == 1 ? [NSString stringWithFormat:@"buf2img_fmt%lu_%lux%lu_n%u", (unsigned long)pi_.tex.pixelFormat, (unsigned long)pi_.tex.width, (unsigned long)pi_.tex.height, n] : nil;
    PROF_OP(pn_, cmd_CopyBufferToImage_impl(cb, b, im, lay, n, r));
}
static void cmd_CopyBufferToImage_impl(VkCommandBuffer cb, VkBuffer b, VkImage im, VkImageLayout lay, uint32_t n, const VkBufferImageCopy *r) {
    (void)lay;
    buf_img(VKM_GET(VkmCmd, cb), b, im, n, r, YES);
}

static void cmd_CopyImageToBuffer_impl(VkCommandBuffer cb, VkImage im, VkImageLayout lay, VkBuffer b, uint32_t n, const VkBufferImageCopy *r);
VKAPI_ATTR void VKAPI_CALL vkm_CmdCopyImageToBuffer(VkCommandBuffer cb, VkImage im, VkImageLayout lay, VkBuffer b, uint32_t n, const VkBufferImageCopy *r) { PROF_OP(@"img2buf", cmd_CopyImageToBuffer_impl(cb, im, lay, b, n, r)); }
static void cmd_CopyImageToBuffer_impl(VkCommandBuffer cb, VkImage im, VkImageLayout lay, VkBuffer b, uint32_t n, const VkBufferImageCopy *r) {
    if (vkm_trace_on()) vkm_log("vkmtl: %s src tex %p %lux%lu fmt %lu", __func__, VKM_GET(VkmImage, im).tex, (unsigned long)VKM_GET(VkmImage, im).tex.width, (unsigned long)VKM_GET(VkmImage, im).tex.height, (unsigned long)VKM_GET(VkmImage, im).tex.pixelFormat);
    (void)lay;
    buf_img(VKM_GET(VkmCmd, cb), b, im, n, r, NO);
}

static void cmd_CopyImage_impl(VkCommandBuffer cb, VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl, uint32_t n, const VkImageCopy *r);
VKAPI_ATTR void VKAPI_CALL vkm_CmdCopyImage(VkCommandBuffer cb, VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl, uint32_t n, const VkImageCopy *r) { PROF_OP(@"img2img", cmd_CopyImage_impl(cb, src, sl, dst, dl, n, r)); }
static BOOL pf_bc(MTLPixelFormat pf) { return pf >= MTLPixelFormatBC1_RGBA && pf <= MTLPixelFormatBC7_RGBAUnorm_sRGB; }

// One layer copied between a block-compressed texture and an uncompressed one whose texels are its
// blocks (Vulkan's size-compatible copy). Metal has no such texture copy: given the source's size it
// wrote that many texels, not blocks, a 1/16 corner (the creator's faces, compressed by the title
// through RGBA32Uint views, stayed black, 2026-12-21). Through a buffer, the size in blocks.
static void copy_blocks_layer(VkmCmd *c, VkmImage *s, VkmImage *d, const VkImageCopy *r, uint32_t l) {
    BOOL sv = vkm_format_block(s.format), dv = vkm_format_block(d.format), sb = pf_bc(s.tex.pixelFormat), db = pf_bc(d.tex.pixelFormat);
    NSUInteger bw = sv ? (r->extent.width + 3) / 4 : r->extent.width, bh = sv ? (r->extent.height + 3) / 4 : r->extent.height;
    NSUInteger row = bw * vkm_format_bytes(s.format);
    uint64_t at = 0;
    if (!row || !bh) return;
    id<MTLBuffer> b = nil;
    void *p = vkm_ring(c, row * bh, &b, &at);
    if (!p) return;
    // (An origin in the image's own texels; a texture holding a compressed image's blocks: in blocks.)
    uint32_t su = sv && !sb ? 4 : 1, du = dv && !db ? 4 : 1;
    NSUInteger sx = r->srcOffset.x / su, sy = r->srcOffset.y / su, dx = r->dstOffset.x / du, dy = r->dstOffset.y / du;
    uint32_t sl = r->srcSubresource.mipLevel, dl = r->dstSubresource.mipLevel;
    NSUInteger sw = sb ? MIN(bw * 4, MAX(1u, s.tex.width >> sl) - sx) : bw, sh = sb ? MIN(bh * 4, MAX(1u, s.tex.height >> sl) - sy) : bh;
    NSUInteger dw = db ? MIN(bw * 4, MAX(1u, d.tex.width >> dl) - dx) : bw, dh = db ? MIN(bh * 4, MAX(1u, d.tex.height >> dl) - dy) : bh;
    id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
    [e copyFromTexture:s.tex sourceSlice:r->srcSubresource.baseArrayLayer + l sourceLevel:sl sourceOrigin:MTLOriginMake(sx, sy, 0) sourceSize:MTLSizeMake(sw, sh, 1) toBuffer:b destinationOffset:at destinationBytesPerRow:row destinationBytesPerImage:row * bh];
    [e barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    [e copyFromBuffer:b sourceOffset:at sourceBytesPerRow:row sourceBytesPerImage:row * bh sourceSize:MTLSizeMake(dw, dh, 1) toTexture:d.tex destinationSlice:r->dstSubresource.baseArrayLayer + l destinationLevel:dl destinationOrigin:MTLOriginMake(dx, dy, 0)];
}

static void cmd_CopyImage_impl(VkCommandBuffer cb, VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl, uint32_t n, const VkImageCopy *r) {
    if (vkm_trace_on()) vkm_log("vkmtl: %s src tex %p %lux%lu fmt %lu", __func__, VKM_GET(VkmImage, src).tex, (unsigned long)VKM_GET(VkmImage, src).tex.width, (unsigned long)VKM_GET(VkmImage, src).tex.height, (unsigned long)VKM_GET(VkmImage, src).tex.pixelFormat);
    (void)sl, (void)dl;
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    VkmImage *__unsafe_unretained s = VKM_GET(VkmImage, src), *__unsafe_unretained d = VKM_GET(VkmImage, dst);
    vkm_settle(c, s);
    vkm_settle(c, d);
    id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
    for (uint32_t i = 0; i < n; i++) {
        uint32_t layers = r[i].srcSubresource.layerCount == VK_REMAINING_ARRAY_LAYERS ? s.layers - r[i].srcSubresource.baseArrayLayer : r[i].srcSubresource.layerCount;
        if (pf_bc(s.tex.pixelFormat) != pf_bc(d.tex.pixelFormat)) {
            for (uint32_t l = 0; l < layers; l++) copy_blocks_layer(c, s, d, &r[i], l);
            continue;
        }
        if (vkm_copy_stats()) vkm_copy_note([NSString stringWithFormat:@"image to image f%lu f%lu %ux%ux%u%s%s", (unsigned long)s.tex.pixelFormat, (unsigned long)d.tex.pixelFormat, r[i].extent.width, r[i].extent.height, r[i].extent.depth, s.tex.usage & MTLTextureUsageShaderWrite ? " sw" : "", d.tex.usage & MTLTextureUsageShaderWrite ? " dw" : ""], (uint64_t)layers * r[i].extent.width * r[i].extent.height * r[i].extent.depth * vkm_format_bytes(s.format));
        for (uint32_t l = 0; l < layers; l++)
            [e copyFromTexture:s.tex sourceSlice:r[i].srcSubresource.baseArrayLayer + l sourceLevel:r[i].srcSubresource.mipLevel sourceOrigin:MTLOriginMake(r[i].srcOffset.x, r[i].srcOffset.y, r[i].srcOffset.z) sourceSize:texels(r[i].extent)
                     toTexture:d.tex destinationSlice:r[i].dstSubresource.baseArrayLayer + l destinationLevel:r[i].dstSubresource.mipLevel destinationOrigin:MTLOriginMake(r[i].dstOffset.x, r[i].dstOffset.y, r[i].dstOffset.z)];
    }
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdBlitImage(VkCommandBuffer cb, VkImage src, VkImageLayout sl, VkImage dst, VkImageLayout dl, uint32_t n, const VkImageBlit *r, VkFilter f) {
    if (vkm_trace_on()) vkm_log("vkmtl: %s src tex %p %lux%lu fmt %lu", __func__, VKM_GET(VkmImage, src).tex, (unsigned long)VKM_GET(VkmImage, src).tex.width, (unsigned long)VKM_GET(VkmImage, src).tex.height, (unsigned long)VKM_GET(VkmImage, src).tex.pixelFormat);
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    for (uint32_t i = 0; i < n; i++) {
        VkOffset3D s0 = r[i].srcOffsets[0], s1 = r[i].srcOffsets[1], d0 = r[i].dstOffsets[0], d1 = r[i].dstOffsets[1];
        // (A blit of the same size is a copy only between images of one format: a copy takes the bits as they are, a blit
        // the values. The title's 10-bit picture came to an 8-bit window of its own size as coloured noise, 2026-12-25.)
        BOOL one = VKM_GET(VkmImage, src).tex.pixelFormat == VKM_GET(VkmImage, dst).tex.pixelFormat;
        if (one && s1.x - s0.x == d1.x - d0.x && s1.y - s0.y == d1.y - d0.y && s1.z - s0.z == d1.z - d0.z && s1.x > s0.x && s1.y > s0.y && s1.z > s0.z) {
            VkImageCopy ic = {r[i].srcSubresource, s0, r[i].dstSubresource, d0, {(uint32_t)(s1.x - s0.x), (uint32_t)(s1.y - s0.y), (uint32_t)(s1.z - s0.z)}};
            vkm_CmdCopyImage(cb, src, sl, dst, dl, 1, &ic);
        } else {
            vkm_settle(c, VKM_GET(VkmImage, src));
            // (A clear put off goes with the blit's own pass, `blit_scaled`.)
            VkmImage *di = VKM_GET(VkmImage, dst);
            if (!(di->lazy && !di->lazyDs && di.type == VK_IMAGE_TYPE_2D && di.layers == 1 && di.levels == 1)) vkm_settle(c, di);
            vkm_blit_scaled(c, VKM_GET(VkmImage, src), VKM_GET(VkmImage, dst), &r[i], f);
        }
    }
}

// A format's numbers: 1 unsigned integers, 2 signed, 0 others.
static int vkm_int_format(MTLPixelFormat pf) {
    if (pf == MTLPixelFormatR8Uint || pf == MTLPixelFormatR16Uint || pf == MTLPixelFormatRG8Uint || pf == MTLPixelFormatR32Uint || pf == MTLPixelFormatRG16Uint || pf == MTLPixelFormatRGBA8Uint || pf == MTLPixelFormatRG32Uint || pf == MTLPixelFormatRGBA16Uint || pf == MTLPixelFormatRGBA32Uint || pf == MTLPixelFormatRGB10A2Uint) return 1;
    if (pf == MTLPixelFormatR8Sint || pf == MTLPixelFormatR16Sint || pf == MTLPixelFormatRG8Sint || pf == MTLPixelFormatR32Sint || pf == MTLPixelFormatRG16Sint || pf == MTLPixelFormatRGBA8Sint || pf == MTLPixelFormatRG32Sint || pf == MTLPixelFormatRGBA16Sint || pf == MTLPixelFormatRGBA32Sint) return 2;
    return 0;
}
// (Integer formats take the bits as they are; the clear colour is doubles in Metal.)
MTLClearColor vkm_clear_color(MTLPixelFormat pf, const VkClearColorValue *col) {
    switch (vkm_int_format(pf)) {
    case 1: return MTLClearColorMake(col->uint32[0], col->uint32[1], col->uint32[2], col->uint32[3]);
    case 2: return MTLClearColorMake(col->int32[0], col->int32[1], col->int32[2], col->int32[3]);
    default: return MTLClearColorMake(col->float32[0], col->float32[1], col->float32[2], col->float32[3]);
    }
}

// Clears: a render pass per level whose attachment loads with the clear value: `n` layers from the first at once
// (`renderTargetArrayLength`), or one. (A pass costs ~45 us whatever it does, `mb/clr.m`: 64 layers of 160x90 one by one
// 2.45 ms, at once 0.03; the title's fog volumes are cleared every frame, ~90 layers, 4 ms of the GPU until 2026-12-24.)
static void clear_pass_(VkmCmd *c, VkmImage *im, uint32_t level, uint32_t layer, uint32_t n, const VkClearColorValue *col, const VkClearDepthStencilValue *ds, VkImageAspectFlags aspect);
static void clear_pass(VkmCmd *c, VkmImage *im, uint32_t level, uint32_t layer, uint32_t n, const VkClearColorValue *col, const VkClearDepthStencilValue *ds, VkImageAspectFlags aspect) {
    @autoreleasepool { clear_pass_(c, im, level, layer, n, col, ds, aspect); }
}
static void clear_pass_(VkmCmd *c, VkmImage *im, uint32_t level, uint32_t layer, uint32_t n, const VkClearColorValue *col, const VkClearDepthStencilValue *ds, VkImageAspectFlags aspect) {
    if (vkm_plog()) vkm_log("vkmtl: pass cb %p clear f%lu %ux%u level %u layer %u, %u of %u", c, (unsigned long)im.tex.pixelFormat, im.extent.width, im.extent.height, level, layer, n, im.type == VK_IMAGE_TYPE_3D ? im.extent.depth : im.layers);
    vkm_end_compute(c);
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    if (n > 1) rp.renderTargetArrayLength = n;
    BOOL is3d = im.type == VK_IMAGE_TYPE_3D;
    if (col) {
        MTLRenderPassColorAttachmentDescriptor *a = rp.colorAttachments[0];
        a.texture = im.tex;
        a.level = level;
        if (is3d) a.depthPlane = layer; else a.slice = layer;
        a.loadAction = MTLLoadActionClear;
        a.storeAction = MTLStoreActionStore;
        a.clearColor = vkm_clear_color(im.tex.pixelFormat, col);
        rp.renderTargetWidth = MAX(1u, im.extent.width >> level);
        rp.renderTargetHeight = MAX(1u, im.extent.height >> level);
    } else {
        if (aspect & VK_IMAGE_ASPECT_DEPTH_BIT) {
            rp.depthAttachment.texture = im.tex;
            rp.depthAttachment.level = level;
            rp.depthAttachment.slice = layer;
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            rp.depthAttachment.clearDepth = ds->depth;
        }
        if ((aspect & VK_IMAGE_ASPECT_STENCIL_BIT) && vkm_format_stencil(im.format)) {
            rp.stencilAttachment.texture = im.tex;
            rp.stencilAttachment.level = level;
            rp.stencilAttachment.slice = layer;
            rp.stencilAttachment.loadAction = MTLLoadActionClear;
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
            rp.stencilAttachment.clearStencil = ds->stencil;
        }
        if (vkm_format_stencil(im.format) && !(aspect & VK_IMAGE_ASPECT_DEPTH_BIT)) {
            rp.depthAttachment.texture = im.tex; // (kept)
            rp.depthAttachment.level = level;
            rp.depthAttachment.slice = layer;
            rp.depthAttachment.loadAction = MTLLoadActionLoad;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
        }
        if (vkm_format_stencil(im.format) && !(aspect & VK_IMAGE_ASPECT_STENCIL_BIT)) {
            rp.stencilAttachment.texture = im.tex;
            rp.stencilAttachment.level = level;
            rp.stencilAttachment.slice = layer;
            rp.stencilAttachment.loadAction = MTLLoadActionLoad;
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
        }
        rp.renderTargetWidth = MAX(1u, im.extent.width >> level);
        rp.renderTargetHeight = MAX(1u, im.extent.height >> level);
    }
    id<MTL4RenderCommandEncoder> r = [c.cb renderCommandEncoderWithDescriptor:rp];
    if (vkm_qbar(c, vkm_target_again(c, rp))) [r barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    vkm_target_note(c, rp);
    [r endEncoding];
}

// A block texture's bytes a row of blocks and its rows at a level (0: not one): Metal's
// block-compressed formats, and an integer texture holding a compressed image's blocks (its
// texels a block each: smaller than the image's extent).
static NSUInteger block_rows(VkmImage *im, uint32_t lv, NSUInteger *rows) {
    MTLPixelFormat pf = im.tex.pixelFormat;
    NSUInteger w = MAX(1u, (NSUInteger)im.tex.width >> lv), h = MAX(1u, (NSUInteger)im.tex.height >> lv);
    NSUInteger bb = 0;
    if (pf >= MTLPixelFormatBC1_RGBA && pf <= MTLPixelFormatBC7_RGBAUnorm_sRGB) {
        bb = (pf <= MTLPixelFormatBC1_RGBA_sRGB || pf == MTLPixelFormatBC4_RUnorm || pf == MTLPixelFormatBC4_RSnorm) ? 8 : 16;
        w = (w + 3) / 4, h = (h + 3) / 4;
    } else if (im.tex.width < im.extent.width && (pf == MTLPixelFormatRG32Uint || pf == MTLPixelFormatRGBA32Uint)) {
        bb = pf == MTLPixelFormatRG32Uint ? 8 : 16;
    }
    *rows = h;
    return w * bb;
}

// Zeros into a block texture's level and layer: one blit from a zero buffer (a clear's render
// pass cannot target Metal's compressed formats; the executor's 64 KiB copies were ~8,000 blits
// a movie frame's image).
static BOOL zero_blocks(VkmCmd *c, VkmImage *im, uint32_t lv, uint32_t layer) {
    NSUInteger rows, row = block_rows(im, lv, &rows);
    if (!row || im.type == VK_IMAGE_TYPE_3D) return NO;
    static id<MTLBuffer> zero;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    [lock lock];
    if (zero.length < row * rows) {
        zero = [c.device.dev newBufferWithLength:MAX(row * rows, (NSUInteger)(4 << 20)) options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
        zero.label = @"vkmtl zero blocks";
        vkm_resident_add(c.device, zero);
    }
    id<MTLBuffer> z = zero;
    [lock unlock];
    id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
    NSUInteger w = MAX(1u, (NSUInteger)im.tex.width >> lv), h = MAX(1u, (NSUInteger)im.tex.height >> lv);
    [e copyFromBuffer:z sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:0 sourceSize:MTLSizeMake(w, h, 1) toTexture:im.tex destinationSlice:layer destinationLevel:lv destinationOrigin:MTLOriginMake(0, 0, 0)];
    return YES;
}

static void clear_ranges(VkmCmd *c, VkmImage *im, uint32_t n, const VkImageSubresourceRange *rs, const VkClearColorValue *col, const VkClearDepthStencilValue *ds) {
    BOOL zeros = col && !col->uint32[0] && !col->uint32[1] && !col->uint32[2] && !col->uint32[3];
    for (uint32_t i = 0; i < n; i++) {
        uint32_t levels = rs[i].levelCount == VK_REMAINING_MIP_LEVELS ? im.levels - rs[i].baseMipLevel : rs[i].levelCount;
        for (uint32_t lv = rs[i].baseMipLevel; lv < rs[i].baseMipLevel + levels; lv++) {
            uint32_t layers = im.type == VK_IMAGE_TYPE_3D ? MAX(1u, im.extent.depth >> lv) : (rs[i].layerCount == VK_REMAINING_ARRAY_LAYERS ? im.layers - rs[i].baseArrayLayer : rs[i].layerCount);
            uint32_t l0 = im.type == VK_IMAGE_TYPE_3D ? 0 : rs[i].baseArrayLayer;
            static int whole = -1; // (`VKM_CLEAR_LAYERS=0`: one by one, as before)
            if (whole < 0) whole = !(getenv("VKM_CLEAR_LAYERS") && !strcmp(getenv("VKM_CLEAR_LAYERS"), "0"));
            for (uint32_t l = l0; l < l0 + layers; l++) {
                if (zeros && zero_blocks(c, im, lv, l)) continue;
                uint32_t k = whole && l == 0 ? MIN(layers, 2048u) : 1;
                clear_pass(c, im, lv, l, k, col, ds, rs[i].aspectMask);
                l += k - 1;
            }
        }
    }
}

// Clears put off. The title clears its targets by their compression metadata, most just before the pass that draws into them
// and some it never uses (the arena, 2026-12-24: of 33 a frame 19 and 6): each was a render pass of its own, 2.4 ms of a
// frame's 21. The recorder says of a clear that it may wait (`vkm_image_hint` 1) and names an image before anything reads or
// writes it through a descriptor (2); the commands that take images look for themselves. So a clear becomes the load of the
// next pass that has the whole image for a target (`fold_clear`, gfx.m), is recorded at another use, or goes with the next
// clear of the same. (One thread records all, in order.)
_Atomic long vkm_lazy_n[4];
static void bar_all(VkmCmd *c) {
    if (c->pend.count) vkm_flush_passes(c);
    c.barrier = YES;
    c->qpend = YES;
}
// (A small image that programs store to, by a dispatch: no pass.)
static BOOL clear_kernel(VkmCmd *c, VkmImage *im, const VkClearColorValue *col) {
    id<MTLTexture> t = im.tex;
    if (!c.device.clearKs || t.textureType != MTLTextureType2D || !(t.usage & MTLTextureUsageShaderWrite) || t.width * t.height > 300000) return NO;
    MTLPixelFormat pf = t.pixelFormat;
    int k = vkm_int_format(pf);
    if (k == 0 && (pf == MTLPixelFormatRGBA8Unorm_sRGB || pf == MTLPixelFormatBGRA8Unorm_sRGB)) return NO;
    struct {
        VkClearColorValue v;
        MTLResourceID t;
        uint64_t pad;
    } p = {*col, t.gpuResourceID, 0};
    id<MTLBuffer> pb;
    uint64_t po;
    void *pp = vkm_ring(c, sizeof p, &pb, &po);
    if (!pp) return NO;
    memcpy(pp, &p, sizeof p);
    id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
    uint64_t was = c->addrs[0];
    vkm_set_addr(c, 0, pb.gpuAddress + po);
    [e setComputePipelineState:c.device.clearKs[k]];
    [e dispatchThreads:MTLSizeMake(t.width, t.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    vkm_set_addr(c, 0, was);
    c.pipe = nil;
    return YES;
}
void vkm_settle(VkmCmd *c, VkmImage *im) {
    if (!im->lazy) return;
    im->lazy = NO;
    atomic_fetch_add(&vkm_lazy_n[2], 1);
    bar_all(c);
    if (im->lazyDs || im.layers != 1 || !clear_kernel(c, im, &im->lazyCol)) {
        VkImageSubresourceRange r = im->lazyRange;
        uint64_t m = im->lazyMask;
        if (!m) clear_ranges(c, im, 1, &r, im->lazyDs ? NULL : &im->lazyCol, im->lazyDs ? &im->lazyDsv : NULL);
        while (m) { // (its runs of layers)
            uint32_t a = (uint32_t)__builtin_ctzll(m), n = ~(m >> a) ? (uint32_t)__builtin_ctzll(~(m >> a)) : 64 - a;
            r.baseArrayLayer = a;
            r.layerCount = n;
            clear_ranges(c, im, 1, &r, im->lazyDs ? NULL : &im->lazyCol, im->lazyDs ? &im->lazyDsv : NULL);
            m = a + n >= 64 ? 0 : m & ~(((1ull << n) - 1) << a);
        }
    }
    bar_all(c);
}
void vkm_image_hint(VkCommandBuffer cb, VkImage img, int kind) {
    VkmImage *__unsafe_unretained im = VKM_GET(VkmImage, img);
    if (kind == 1) im->lazyNext = YES;
    else {
        static atomic_int logged;
        if (im->lazy && getenv("VKM_LAZY_LOG") && vkm_presents > (unsigned long long)atoi(getenv("VKM_LAZY_LOG")) && atomic_fetch_add(&logged, 1) < 3000)
            vkm_log("vkmtl: a clear asked for: %ux%u f%lu layers %u", im.extent.width, im.extent.height, (unsigned long)im.tex.pixelFormat, im.layers);
        vkm_settle(VKM_GET(VkmCmd, cb), im);
    }
}
static void clear_image(VkmCmd *c, VkmImage *im, const VkClearColorValue *col, const VkClearDepthStencilValue *ds, uint32_t n, const VkImageSubresourceRange *rs) {
    BOOL may = im->lazyNext;
    im->lazyNext = NO;
    if (im->lazy) {
        const VkImageSubresourceRange *o = &im->lazyRange;
        if (n == 1 && im->lazyDs == (ds != NULL) && !memcmp(o, rs, sizeof *o)) {
            im->lazy = NO; // (nothing used it between)
            atomic_fetch_add(&vkm_lazy_n[3], 1);
        } else {
            vkm_settle(c, im);
        }
    }
    NSUInteger rows;
    if (may && n == 1 && im.levels == 1 && !rs->baseMipLevel && !block_rows(im, 0, &rows)) {
        im->lazy = YES;
        im->lazyDs = ds != NULL;
        if (ds) im->lazyDsv = *ds;
        else im->lazyCol = *col;
        im->lazyRange = *rs;
        uint32_t ln = rs->layerCount == VK_REMAINING_ARRAY_LAYERS ? im.layers - rs->baseArrayLayer : rs->layerCount;
        im->lazyMask = im.type == VK_IMAGE_TYPE_2D && rs->baseArrayLayer + ln <= 64 ? (ln == 64 ? ~0ull : (1ull << ln) - 1) << rs->baseArrayLayer : 0;
        long k = atomic_fetch_add(&vkm_lazy_n[0], 1) + 1;
        if (k % 20000 == 0) vkm_log("vkmtl: clears put off: %ld, %ld the load of a pass, %ld recorded after all, %ld never needed", k, (long)vkm_lazy_n[1], (long)vkm_lazy_n[2], (long)vkm_lazy_n[3]);
        return;
    }
    clear_ranges(c, im, n, rs, col, ds);
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdClearColorImage(VkCommandBuffer cb, VkImage img, VkImageLayout lay, const VkClearColorValue *col, uint32_t n, const VkImageSubresourceRange *rs) {
    (void)lay;
    clear_image(VKM_GET(VkmCmd, cb), VKM_GET(VkmImage, img), col, NULL, n, rs);
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdClearDepthStencilImage(VkCommandBuffer cb, VkImage img, VkImageLayout lay, const VkClearDepthStencilValue *ds, uint32_t n, const VkImageSubresourceRange *rs) {
    (void)lay;
    clear_image(VKM_GET(VkmCmd, cb), VKM_GET(VkmImage, img), NULL, ds, n, rs);
}

// ---------------------------------------------------------------------------------------------
// Queries: timestamps in a Metal 4 counter heap per pool, written through the compute encoder
// (precise: after the work before it), resolved on the CPU.

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateQueryPool(VkDevice dv, const VkQueryPoolCreateInfo *ci, const VkAllocationCallbacks *a, VkQueryPool *out) {
    VKM_POOL
    (void)a;
    VkmQueryPool *q = [VkmQueryPool new];
    q.count = ci->queryCount;
    if (ci->queryType == VK_QUERY_TYPE_TIMESTAMP && ci->queryCount) {
        NSMutableArray *hs = [NSMutableArray new];
        for (uint32_t at = 0; at < ci->queryCount; at += VKM_TS_HEAP) {
            MTL4CounterHeapDescriptor *d = [MTL4CounterHeapDescriptor new];
            d.type = MTL4CounterHeapTypeTimestamp;
            d.count = MIN(VKM_TS_HEAP, ci->queryCount - at);
            NSError *err = nil;
            id<MTL4CounterHeap> h = [VKM_GET(VkmDevice, dv).dev newCounterHeapWithDescriptor:d error:&err];
            if (!h) {
                NSLog(@"vkmtl: timestamp heap of %lu: %@", (unsigned long)d.count, err);
                hs = nil;
                break;
            }
            [hs addObject:h];
        }
        q.heaps = hs;
    }
    *out = VKM_NEW(VkQueryPool, q);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyQueryPool(VkDevice dv, VkQueryPool q, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)dv, (void)a;
    VKM_FREE(q);
}

static void query_reset(VkQueryPool q, uint32_t first, uint32_t n) {
    VkmQueryPool *__unsafe_unretained p = VKM_GET(VkmQueryPool, q);
    for (uint32_t i = first; p.heaps && i < p.count && i < first + n;) {
        uint32_t k = i / VKM_TS_HEAP, o = i % VKM_TS_HEAP, m = MIN(VKM_TS_HEAP - o, first + n - i);
        m = MIN(m, (uint32_t)p.heaps[k].count - o);
        [p.heaps[k] invalidateCounterRange:NSMakeRange(o, m)];
        i += m;
    }
}
// (Reset on the CPU at recording: the pools are reset before the commands that write them.)
VKAPI_ATTR void VKAPI_CALL vkm_CmdResetQueryPool(VkCommandBuffer cb, VkQueryPool q, uint32_t first, uint32_t n) { (void)cb; query_reset(q, first, n); }
VKAPI_ATTR void VKAPI_CALL vkm_ResetQueryPool(VkDevice dv, VkQueryPool q, uint32_t first, uint32_t n) { (void)dv; query_reset(q, first, n); }

static void timestamp(VkCommandBuffer cb, VkQueryPool q, uint32_t i) {
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    VkmQueryPool *__unsafe_unretained p = VKM_GET(VkmQueryPool, q);
    if (!p.heaps || i >= p.count) return;
    static int tslog = -1;
    if (tslog < 0) tslog = getenv("VKM_TS_LOG") != NULL;
    if (tslog && p.count > 512 && i >= 80 && i < 100) vkm_log("vkmtl: timestamp %u: %s", i, c->rendering ? "in a rendering instance" : c.cenc ? "compute encoder open" : "compute encoder opened");
    if (c->rendering) { // (encoded with the instance's draws, at vkCmdEndRendering)
        VkmRec r = {.kind = REC_TIMESTAMP};
        r.a64[0] = (uint64_t)(uintptr_t)(__bridge void *)p.heaps[i / VKM_TS_HEAP];
        r.a32[0] = i % VKM_TS_HEAP;
        [c->recs appendBytes:&r length:sizeof r];
        return;
    }
    if (c->pend.count) vkm_flush_passes(c);
    // (Between encoders, the command buffer's own: an encoder opened for a timestamp alone left
    // its entry unwritten.)
    if (c.cenc) [c.cenc writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:p.heaps[i / VKM_TS_HEAP] atIndex:i % VKM_TS_HEAP];
    else [c.cb writeTimestampIntoHeap:p.heaps[i / VKM_TS_HEAP] atIndex:i % VKM_TS_HEAP];
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdWriteTimestamp(VkCommandBuffer cb, VkPipelineStageFlagBits s, VkQueryPool q, uint32_t i) {
    (void)s;
    timestamp(cb, q, i);
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdWriteTimestamp2(VkCommandBuffer cb, VkPipelineStageFlags2 s, VkQueryPool q, uint32_t i) {
    (void)s;
    timestamp(cb, q, i);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetQueryPoolResults(VkDevice dv, VkQueryPool q, uint32_t first, uint32_t n, size_t size, void *data, VkDeviceSize stride, VkQueryResultFlags f) {
    VKM_POOL
    (void)dv;
    VkmQueryPool *__unsafe_unretained p = VKM_GET(VkmQueryPool, q);
    BOOL wide = f & VK_QUERY_RESULT_64_BIT, avail = f & VK_QUERY_RESULT_WITH_AVAILABILITY_BIT;
    memset(data, 0, size);
    // (A pool: the resolved ranges are autoreleased, and the reading thread (the executor's
    // lister) has none that drains: ~70,000 a minute kept before, 2026-12-20.)
    for (uint32_t i = 0; i < n;) @autoreleasepool {
        uint32_t qi = first + i, m = 1;
        NSData *r = nil;
        if (p.heaps && qi < p.count) {
            uint32_t k = qi / VKM_TS_HEAP, o = qi % VKM_TS_HEAP;
            m = MIN(n - i, (uint32_t)p.heaps[k].count - o);
            r = [p.heaps[k] resolveCounterRange:NSMakeRange(o, m)];
        }
        const MTL4TimestampHeapEntry *e = r ? (const MTL4TimestampHeapEntry *)r.bytes : NULL;
        size_t have = r ? r.length / sizeof(MTL4TimestampHeapEntry) : 0;
        for (uint32_t j = 0; j < m; j++) {
            char *at = (char *)data + (i + j) * stride;
            uint64_t t = j < have ? e[j].timestamp : 0;
            if (wide) ((uint64_t *)at)[0] = t;
            else ((uint32_t *)at)[0] = (uint32_t)t;
            if (avail) {
                if (wide) ((uint64_t *)at)[1] = 1;
                else ((uint32_t *)at)[1] = 1;
            }
        }
        i += m;
    }
    // (`VKM_TS_LOG=1`, diagnosis: the zeros among a large read's results.)
    if (n >= 64 && getenv("VKM_TS_LOG")) {
        static atomic_int k;
        if (atomic_fetch_add(&k, 1) < 6) {
            uint32_t zeros = 0, firstz = UINT32_MAX;
            uint64_t lo = UINT64_MAX, hi = 0;
            for (uint32_t i = 0; i < n; i++) {
                const char *at = (const char *)data + i * stride;
                uint64_t t = wide ? ((const uint64_t *)at)[0] : ((const uint32_t *)at)[0];
                if (!t) { zeros++; if (firstz == UINT32_MAX) firstz = i; }
                else { lo = MIN(lo, t); hi = MAX(hi, t); }
            }
            vkm_log("vkmtl: timestamps %u..%u: %u zeros (first %u), ticks %llu..%llu", first, first + n, zeros, firstz, lo, hi);
        }
    }
    return VK_SUCCESS;
}
#pragma clang attribute pop
