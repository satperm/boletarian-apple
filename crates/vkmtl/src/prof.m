// `VKM_PROF=1` (diagnosis): the GPU's time by compute pipeline. Each dispatch an encoder of its
// own between two of the command buffer's timestamps (a pair of entries in a ring of counter
// heaps); the pairs a command buffer holds are resolved when its submission completes, summed by
// the pipeline's name, and the most costly logged every 5 s.
#import "cmd.h"
#import <objc/runtime.h>

#define PROF_HEAPS 16u // of VKM_TS_HEAP entries: a ring of 65536

int vkm_prof_on(void) {
    static int v = -1;
    if (v < 0) v = !getenv("VKM_PROF") ? 0 : !strcmp(getenv("VKM_PROF"), "alt") ? 2 : 1;
    return v;
}

static NSArray<id<MTL4CounterHeap>> *heaps;
static atomic_uint next;
static double ns_per_tick = 1.0;
static char key;

static NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *sums; // name: [ns, count]
static uint64_t last_log_ns;

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void init(id<MTLDevice> dev) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *hs = [NSMutableArray new];
        for (uint32_t i = 0; i < PROF_HEAPS; i++) {
            MTL4CounterHeapDescriptor *d = [MTL4CounterHeapDescriptor new];
            d.type = MTL4CounterHeapTypeTimestamp;
            d.count = VKM_TS_HEAP;
            id<MTL4CounterHeap> h = [dev newCounterHeapWithDescriptor:d error:nil];
            if (h) [hs addObject:h];
        }
        heaps = hs;
        uint64_t hz = [dev queryTimestampFrequency];
        ns_per_tick = hz ? 1e9 / (double)hz : 1.0;
        sums = [NSMutableDictionary new];
        last_log_ns = now_ns();
        vkm_log("vkmtl: VKM_PROF: %lu heaps, %.3f ns a tick", (unsigned long)hs.count, ns_per_tick);
    });
}

// Before a dispatch (no encoder open): its start's entry; UINT32_MAX when off.
uint32_t vkm_prof_begin(VkmCmd *c) {
    init(c.device.dev);
    if (!heaps.count) return UINT32_MAX;
    uint32_t total = (uint32_t)heaps.count * VKM_TS_HEAP;
    uint32_t i = (atomic_fetch_add(&next, 2) * 1u) % total; // (even: a pair never straddles heaps)
    [c.cb writeTimestampIntoHeap:heaps[i / VKM_TS_HEAP] atIndex:i % VKM_TS_HEAP];
    return i;
}

// After the dispatch's encoder ended: its end's entry, and the pair noted on the command buffer.
void vkm_prof_end(VkmCmd *c, uint32_t i, NSString *name) {
    if (i == UINT32_MAX) return;
    [c.cb writeTimestampIntoHeap:heaps[i / VKM_TS_HEAP] atIndex:i % VKM_TS_HEAP + 1];
    NSMutableArray *recs = objc_getAssociatedObject(c.cb, &key);
    if (!recs) {
        recs = [NSMutableArray new];
        objc_setAssociatedObject(c.cb, &key, recs, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [recs addObject:@[ name ?: @"?", @(i) ]];
}

// At commit: the pairs of these command buffers (taken off them), for `vkm_prof_resolve`.
NSArray *vkm_prof_take(NSArray<id<MTL4CommandBuffer>> *cbs) {
    NSUInteger n = cbs.count;
    if (!vkm_prof_on()) return nil;
    NSMutableArray *all = nil;
    for (NSUInteger k = 0; k < n; k++) {
        NSMutableArray *recs = objc_getAssociatedObject(cbs[k], &key);
        if (!recs.count) continue;
        if (!all) all = [NSMutableArray new];
        [all addObjectsFromArray:recs];
        objc_setAssociatedObject(cbs[k], &key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return all;
}

// When the submission completed: the pairs read, summed by name; the sums logged every 5 s.
void vkm_prof_resolve(NSArray *recs) {
    if (!recs.count) return;
    @synchronized(sums) {
        // (`VKM_PROF_RAW=<path>`: each dispatch's start, its ns and its name, a line each.)
        static FILE *raw;
        static BOOL asked;
        if (!asked) asked = YES, raw = getenv("VKM_PROF_RAW") ? fopen(getenv("VKM_PROF_RAW"), "w") : NULL;
        for (NSArray *r in recs) {
            uint32_t i = [r[1] unsignedIntValue];
            NSData *d = [heaps[i / VKM_TS_HEAP] resolveCounterRange:NSMakeRange(i % VKM_TS_HEAP, 2)];
            if (d.length < 2 * sizeof(MTL4TimestampHeapEntry)) continue;
            const MTL4TimestampHeapEntry *e = d.bytes;
            if (!e[0].timestamp || e[1].timestamp < e[0].timestamp) continue;
            double ns = (double)(e[1].timestamp - e[0].timestamp) * ns_per_tick;
            if (raw) fprintf(raw, "%.0f %.0f %s\n", (double)e[0].timestamp * ns_per_tick, ns, [r[0] UTF8String]);
            NSMutableArray *s = sums[r[0]];
            if (!s) sums[r[0]] = s = [@[ @0.0, @0 ] mutableCopy];
            s[0] = @([s[0] doubleValue] + ns);
            s[1] = @([s[1] unsignedLongValue] + 1);
        }
        uint64_t t = now_ns();
        if (t - last_log_ns < 5000000000ull) return;
        double span = (double)(t - last_log_ns);
        last_log_ns = t;
        NSArray *names = [sums keysSortedByValueUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
            return [b[0] compare:a[0]];
        }];
        double total = 0;
        for (NSString *k in names) total += [sums[k][0] doubleValue];
        NSMutableString *line = [NSMutableString stringWithFormat:@"vkmtl: VKM_PROF the last %.1f s: dispatches %.1f ms of GPU (%.0f%%) by %lu pipelines; the most:", span / 1e9, total / 1e6, 100 * total / span, (unsigned long)names.count];
        for (NSUInteger k = 0; k < names.count && k < 60; k++)
            [line appendFormat:@" %@ %.1f ms (%lu, %.1f us each)", names[k], [sums[names[k]][0] doubleValue] / 1e6, [sums[names[k]][1] unsignedLongValue], [sums[names[k]][0] doubleValue] / 1e3 / [sums[names[k]][1] doubleValue]];
        // (The cheapest dispatches' time: the floor an encoder of its own between two timestamps
        // costs, in every dispatch's figure above.)
        double lo = 1e30;
        NSString *loName = @"";
        for (NSString *k in names) {
            double n = [sums[k][1] doubleValue];
            if (n < 50) continue;
            double a = [sums[k][0] doubleValue] / n;
            if (a < lo) { lo = a; loName = k; }
        }
        [line appendFormat:@"; the cheapest of 50 or more: %@ %.1f us each", loName, lo / 1e3];
        vkm_log("%s", line.UTF8String);
        // (`VKM_PROF_FILE=<path>`: every pipeline's sum and count of this report, the file
        // rewritten at each.)
        const char *path = getenv("VKM_PROF_FILE");
        FILE *f = path ? fopen(path, "w") : NULL;
        if (f) {
            fprintf(f, "# span_ns %.0f floor_ns %.0f\n", span, lo);
            for (NSString *k in names) fprintf(f, "%s %.0f %lu\n", k.UTF8String, [sums[k][0] doubleValue], [sums[k][1] unsignedLongValue]);
            fclose(f);
        }
        [sums removeAllObjects];
    }
}
