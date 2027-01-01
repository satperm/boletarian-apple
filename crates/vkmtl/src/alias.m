// The guest's memory as the GPU's own (`DS_NATIVE_ALIAS=1`): the pages the title commits in the
// GPU's window come from shared placement heaps, mapped a second time at the guest's address
// (`mach_vm_remap`), and the mirror's sparse buffer has the same pages under the same address
// (`vkm_QueueBindSparse`). One memory for the CPU and the GPU, as on the console: no copies into a
// mirror, no write-backs. (A no-copy buffer cannot back a sparse one, and a sparse buffer must be
// private; the other way round Metal takes both, tested 2026-12-22.)
#import "vkm.h"
#include <compression.h>
#include <mach/mach.h>
#include <sys/mman.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>

extern kern_return_t mach_vm_remap(vm_map_t, mach_vm_address_t *, mach_vm_size_t, mach_vm_offset_t, int, vm_map_t, mach_vm_address_t, boolean_t, vm_prot_t *, vm_prot_t *, vm_inherit_t);

#define BLOCK 65536ull        // the placement sparse page
#define HPAGE 16384ull        // the host's page

// A Mac with less than 32 GB (`VKM_SMALL=1`: as if, `=0`: not). The GPU's memory is wired there out of so
// little that a 24 GB one refused the GPU after 40 minutes of play (2026-12-26): of 11 GB of heaps wired
// the GPU had touched 4.6 GB in the last two seconds. So: smaller heaps, each let go of on its own, and the pages the GPU
// leaves alone given back sooner (the runtime's `mirror_rounds`).
#define SMALL_HEAP_MB 1
BOOL vkm_small_mac(void) {
    static int small = -1;
    if (small < 0) {
        const char *v = getenv("VKM_SMALL");
        small = v ? strcmp(v, "0") != 0 : [NSProcessInfo processInfo].physicalMemory < 32ull << 30;
        if (small) vkm_log("vkmtl: a Mac with little memory");
    }
    return small;
}

static uint64_t win_lo, win_hi, mirror_base;
static uint32_t hb = 64;      // blocks a heap: 4 MiB (`VKM_ALIAS_HEAP_MB`)
static uint32_t *slot_of;     // a block's place: heap * hb + block in it + 1; 0: none
static uint8_t *live;         // a bit a host page of each block: committed now
static uint8_t *off;          // blocks the mirror keeps memory of its own for
static uint8_t *asked;        // blocks the mirror bound before the title committed them
static uint8_t *gave;         // a bit a host page of each block: committed, but its bytes given up by us (`vkm_alias_drop`)
static uint32_t *come_n;      // commits of each block so far (from 1)
static uint64_t n_gave;       // blocks given up now
static uint8_t *idle;         // the same of blocks on the title's list of free pages, without memory (`vkm_alias_freed`)
static uint64_t n_idle;
static _Atomic uint64_t n_idle_all;
static _Atomic uint64_t n_gave_all, n_gave_asked; // so far; such blocks the mirror asked for
static uint8_t *is_bare;      // heaps without memory (`home_let`)
#define HEAPS_MAX (1u << 20)
static char **heap_at;        // by heap: where its bytes are (room for all once: read without the lock)
static NSMutableArray<id<MTLHeap>> *heaps;
static NSMutableArray<id<MTLBuffer>> *views;
static NSMutableIndexSet *in_set; // the heaps the residency set has
// How many of a heap's blocks the mirror has mapped. With none left the heap leaves the residency set
// (`leaving`, applied outside the lock): its pages are the system's again to pack or swap out, until
// the mirror maps one of them anew.
static uint16_t *mapped_in;
static uint32_t mapped_cap;
static NSMutableIndexSet *leaving;
static double *empty_at; // when a heap's last mapped block went (as long as `mapped_in`)
static uint64_t n_left;
// A bit a host page of each place: handed to the title before, so not zero by itself. A new heap's
// memory takes no pages until something touches it (or the residency set takes the heap in), and the
// system gives them zeroed; the title commits its console's whole budget and leaves a quarter of it
// untouched (3.3 of 12 GB in the first castle, 2026-12-24).
static uint8_t *used;
static uint32_t used_cap;
static uint64_t n_spared;
static uint32_t next_slot;
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static _Atomic uint64_t n_blocks, n_failed, n_late;
// Blocks the title gave back (nothing of them committed) keep their place for `KEEP_S`; then a new
// block may take it: the mirror's tile at the old one is unmapped, and mapped anew when the title
// commits there again. (Kept for ever, a tour of five levels held 19.9 GiB, twice what the title
// had committed at a time, 2026-12-23.)
typedef struct { uint32_t block; double at; } Dead;
static Dead *dead;            // a ring, oldest first
static uint32_t dead_cap, dead_head, dead_n;
static uint8_t *dying;        // blocks in the ring
static uint8_t *mapped;       // blocks the mirror has bound (or wants bound at their next commit)
static id<MTL4CommandQueue> bind_q;
static id<MTLBuffer> bind_buf;
static double *gone_at;       // when a block's last page was given back
static float *come_at;        // when a block last got its first page (seconds of the clock below, rounded)
static uint32_t *from;        // the block whose place this one took + 1 (0: a new place)
static VkmDevice *bind_dev;
static NSMutableArray<id<MTLHeap>> *late_heaps;
static uint64_t n_live, n_taken;
static double start_s;
#define KEEP_S 5.0

static double now_s(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9; }

// Whether blocks given back lend their place again (`VKM_ALIAS_REUSE=0`: never).
static BOOL reuse_on(void) {
    static int on = -1;
    if (on < 0) { const char *v = getenv("VKM_ALIAS_REUSE"); on = !(v && !strcmp(v, "0")); }
    return on;
}

// Block `b` counted (or no longer) among its heap's mapped ones, by its place and `mapped`. (Under the lock.)
static void count_mapped(uint64_t b, int by) {
    if (!slot_of[b] || !mapped[b] || off[b]) return;
    uint32_t h = (slot_of[b] - 1) / hb;
    if (h >= mapped_cap) {
        uint32_t n = MAX(2 * mapped_cap, h + 256);
        mapped_in = realloc(mapped_in, n * sizeof *mapped_in);
        memset(mapped_in + mapped_cap, 0, (n - mapped_cap) * sizeof *mapped_in);
        empty_at = realloc(empty_at, n * sizeof *empty_at);
        memset(empty_at + mapped_cap, 0, (n - mapped_cap) * sizeof *empty_at);
        mapped_cap = n;
    }
    mapped_in[h] += by;
    if (!mapped_in[h]) [leaving addIndex:h], empty_at[h] = now_s();
    else if (by > 0) [leaving removeIndex:h];
}

// (`DS_PAGE_WHO=1`, diagnosis:) the pages in the compressor of a heap that goes into the residency set, which takes them all
// out of it: [heaps, their pages in the compressor, of those about the share of blocks the mirror has not mapped]. (Under the lock.)
extern kern_return_t mach_vm_page_range_query(vm_map_t, mach_vm_offset_t, mach_vm_size_t, mach_vm_address_t, mach_vm_size_t *);
static uint64_t who[3];
static uint32_t came[4096][2], came_n;
static uint8_t came_out[4096][64]; // (compressed pages of each block of such a heap)
void (*vkm_page_who_block)(uint64_t g, uint32_t pages, uint32_t is_mapped); // (told of each block of theirs with any)
static void count_in(uint32_t h) {
    static int on = -1;
    if (on < 0) { const char *v = getenv("DS_PAGE_WHO"); on = v && strcmp(v, "0"); }
    if (!on || h >= views.count || is_bare[h]) return;
    int d[256 * 4];
    mach_vm_size_t n = MIN(hb * 4, 1024);
    if (mach_vm_page_range_query(mach_task_self(), (mach_vm_address_t)heap_at[h], n * HPAGE, (mach_vm_address_t)d, &n)) return;
    uint32_t out = 0;
    for (uint64_t i = 0; i < n; i++) out += !(d[i] & VM_PAGE_QUERY_PAGE_PRESENT) && (d[i] & VM_PAGE_QUERY_PAGE_PAGED_OUT);
    who[0]++, who[1] += out;
    // (How long ago such heaps left: heaps and their packed pages under 5, 20, 60, 180 s, longer, never in the set.)
    static uint64_t ago[6][2], said;
    double s = h < mapped_cap && empty_at[h] ? now_s() - empty_at[h] : -1;
    int k = s < 0 ? 5 : s < 5 ? 0 : s < 20 ? 1 : s < 60 ? 2 : s < 180 ? 3 : 4;
    ago[k][0]++, ago[k][1] += out;
    if (who[1] / 20000 != said) said = who[1] / 20000, vkm_log("vkmtl: alias: heaps back in the set and their packed pages, gone under 5 s %llu %llu, 20 s %llu %llu, 60 s %llu %llu, 180 s %llu %llu, longer %llu %llu, never there %llu %llu; %u heaps in it", ago[0][0], ago[0][1], ago[1][0], ago[1][1], ago[2][0], ago[2][1], ago[3][0], ago[3][1], ago[4][0], ago[4][1], ago[5][0], ago[5][1], (unsigned)in_set.count);
    if (came_n >= 4096) return;
    memset(came_out[came_n], 0, 64);
    for (uint64_t i = 0; i < n && i < 256; i++) came_out[came_n][i / 4] += !(d[i] & VM_PAGE_QUERY_PAGE_PRESENT) && (d[i] & VM_PAGE_QUERY_PAGE_PAGED_OUT);
    came[came_n][0] = h, came[came_n++][1] = out;
}
// Heaps on their way into the residency set, their packed pages brought back here first, by several threads. The kernel does it
// alone and one page after another when it wires them, with the GPU waiting: 30-39 thousand pages, 76-90 ms, in the longest
// frames of 109 minutes of play on a 24 GB Mac (2026-12-28), where the hero came back to a place left a minute before.
// `VKM_ALIAS_WARM=0`: left to the kernel, as before 2026-12-29.
static uint64_t ns(void);
static uint32_t *warm;
static uint32_t warm_n, warm_cap;
static void warm_add(uint32_t h) { // (under the lock, before the heap is added to the set's list)
    static int on = -1;
    if (on < 0) { const char *v = getenv("VKM_ALIAS_WARM"); on = !(v && !strcmp(v, "0")); }
    if (!on) return;
    if (warm_n == warm_cap) warm_cap = MAX(2 * warm_cap, 256), warm = realloc(warm, warm_cap * sizeof *warm);
    warm[warm_n++] = h;
}
// (On the thread that commits the set, right before it.) `ms`, `pages`: what it took and found.
uint32_t vkm_alias_warm(double *ms, uint32_t *pages) {
    *ms = 0, *pages = 0;
    os_unfair_lock_lock(&lock);
    uint32_t n = warm_n;
    char **at = n ? malloc(n * sizeof *at) : NULL;
    uint32_t m_ = 0;
    for (uint32_t i = 0; i < n; i++) if (!is_bare[warm[i]]) at[m_++] = heap_at[warm[i]];
    n = m_;
    warm_n = 0;
    os_unfair_lock_unlock(&lock);
    if (!n) return 0;
    uint64_t t0 = ns();
    __block _Atomic uint32_t got = 0;
    const uint64_t np = MIN(hb * 4, 1024);
    // (Eight heaps a turn: a few hundred heaps make some tens of turns.)
    dispatch_apply((n + 7) / 8, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t k) {
        int d[1024];
        uint32_t c = 0;
        for (size_t i = k * 8; i < MIN(k * 8 + 8, (size_t)n); i++) {
            mach_vm_size_t m = np;
            if (mach_vm_page_range_query(mach_task_self(), (mach_vm_address_t)at[i], np * HPAGE, (mach_vm_address_t)d, &m)) continue;
            for (uint64_t p = 0; p < m; p++)
                if (!(d[p] & VM_PAGE_QUERY_PAGE_PRESENT) && (d[p] & VM_PAGE_QUERY_PAGE_PAGED_OUT)) (void)*(volatile char *)(at[i] + p * HPAGE), c++;
        }
        got += c;
    });
    free(at);
    *pages = got, *ms = (ns() - t0) / 1e6;
    return n;
}

// Of the block at `g`: 4 when the mirror maps it, + 8 when its heap is resident; or -1.
// (Diagnosis, `DS_PAGE_WHO`.)
int vkm_alias_state(uint64_t g) {
    uint64_t b = (g - win_lo) / BLOCK;
    if (g < win_lo || g >= win_hi) return -1;
    os_unfair_lock_lock(&lock);
    uint32_t s = slot_of[b];
    int r = !s || !live[b] ? -1 : (mapped[b] && !off[b] ? 4 : 0) | ([in_set containsIndex:(s - 1) / hb] ? 8 : 0);
    os_unfair_lock_unlock(&lock);
    return r;
}
void vkm_page_who(uint64_t out[3]) {
    os_unfair_lock_lock(&lock);
    // (Of the heaps that came since the last look: the share of their blocks the mirror has mapped none of by now.)
    for (uint32_t i = 0; i < came_n; i++) {
        uint32_t m = came[i][0] < mapped_cap ? mapped_in[came[i][0]] : 0;
        who[2] += (uint64_t)came[i][1] * (hb - MIN(m, hb)) / hb;
    }
    if (came_n && vkm_page_who_block) {
        static uint16_t *at;
        if (!at) at = malloc(65536 * sizeof *at);
        memset(at, 0, 65536 * sizeof *at);
        for (uint32_t i = 0; i < came_n; i++) if (came[i][0] < 65536) at[came[i][0]] = (uint16_t)(i + 1);
        for (uint64_t b = 0; b < (win_hi - win_lo) / BLOCK; b++) {
            uint32_t s = slot_of[b], h = s ? (s - 1) / hb : 0, k = s && h < 65536 ? at[h] : 0;
            if (k && (s - 1) % hb < 64 && came_out[k - 1][(s - 1) % hb]) vkm_page_who_block(win_lo + b * BLOCK, came_out[k - 1][(s - 1) % hb], mapped[b] && !off[b]);
        }
    }
    came_n = 0;
    for (int i = 0; i < 3; i++) out[i] = who[i];
    os_unfair_lock_unlock(&lock);
}

// The heaps with no mapped block left, out of the residency set. (Outside the lock; the set's
// changes apply in the order asked, so a heap wanted again since is added after.)
static void let_go(void) {
    os_unfair_lock_lock(&lock);
    VkmDevice *d = bind_dev;
    if (d && leaving.count) {
        [leaving enumerateIndexesUsingBlock:^(NSUInteger h, BOOL *stop) {
            (void)stop;
            if (![in_set containsIndex:h]) return;
            [in_set removeIndex:h];
            n_left++;
            vkm_resident_remove(d, heaps[h]);
        }];
        [leaving removeAllIndexes];
    }
    os_unfair_lock_unlock(&lock);
}

// The mirror's tiles of `n` blocks from `b` mapped to their places from `slot` on, or unmapped (`slot` 0). (Under the lock.)
static void map_tiles(uint64_t b, uint32_t slot, uint64_t n) {
    vkm_end_gate();
    MTL4UpdateSparseBufferMappingOperation op = {slot ? MTLSparseTextureMappingModeMap : MTLSparseTextureMappingModeUnmap,
                                                 NSMakeRange((win_lo - mirror_base) / BLOCK + b, n), slot ? (slot - 1) % hb : 0};
    [bind_q updateBufferMappings:bind_buf heap:slot ? heaps[(slot - 1) / hb] : nil operations:&op count:1];
}
static void map_tile(uint64_t b, uint32_t slot) {
    if (!bind_q || !bind_buf || !mapped[b] || off[b]) return;
    map_tiles(b, slot, 1);
}

// The place of a block given back at least `KEEP_S` ago, or 0. (Under the lock.)
static uint32_t take_dead(uint32_t *was) {
    while (dead_n && reuse_on()) {
        Dead d = dead[dead_head];
        if (live[d.block]) { // (committed again since)
            dying[d.block] = 0;
            dead_head = (dead_head + 1) % dead_cap, dead_n--;
            continue;
        }
        if (now_s() - d.at < KEEP_S) return 0;
        dead_head = (dead_head + 1) % dead_cap, dead_n--;
        if (gone_at[d.block] > d.at) { // (given back again since: from then)
            dead[(dead_head + dead_n++) % dead_cap] = (Dead){d.block, gone_at[d.block]};
            continue;
        }
        dying[d.block] = 0;
        uint32_t s = slot_of[d.block];
        if (!s) continue;
        map_tile(d.block, 0);
        count_mapped(d.block, -1);
        slot_of[d.block] = 0;
        n_taken++;
        *was = d.block + 1;
        return s;
    }
    return 0;
}

// Places zeroed before they are wanted. The title commits under one lock of its own, so every thread that wants memory
// waits for the zeroes: 123 MiB of them, 21 ms, inside one frame where 1-1 streams (2026-12-27). A thread of its own takes a
// block's place when `take_dead` would give it away, zeroes it and keeps up to `ready_max` such.
// As many as the title gives back (2 GiB, `VKM_ALIAS_READY=<blocks>`; 4096 before): what is not zeroed soon macOS packs as
// it is, and it comes out of the compressor only to be written over. In a short tour as a 24 GB Mac 616 of 1,065 thousand
// pages zeroed came from there, and 1.2 GiB of blocks given back waited with their old bytes (2026-12-28).
// `VKM_ALIAS_AHEAD=0`: zeroed at the commit, as before.
typedef struct { uint32_t slot, was; } Ready;
#define READY_MAX 65536
static Ready ready[READY_MAX];
static uint32_t ready_max(void) {
    static uint32_t n;
    if (!n) { const char *v = getenv("VKM_ALIAS_READY"); n = v && atoi(v) > 0 ? MIN((uint32_t)atoi(v), READY_MAX) : 32768; }
    return n;
}
static uint32_t n_ready;
static uint64_t n_ahead;
static char *block_ptr(uint32_t s);
static BOOL lazy_on(void);
// [p, p + n), whole host pages, made zero. (Not by `MADV_ZERO`, which drops pages out of the compressor unread: one run of
// two ended with a GPU that took no work, 2026-12-28.)
static void wipe(char *p, uint64_t n) {
    static _Atomic int who_on = -1;
    static _Atomic uint64_t packed, all, took;
    if (who_on < 0) { const char *w = getenv("DS_PAGE_WHO"); who_on = w && strcmp(w, "0"); }
    uint64_t t = 0;
    if (who_on) {
        int d[BLOCK / HPAGE];
        mach_vm_size_t c = MIN(n, BLOCK) / HPAGE;
        if (!mach_vm_page_range_query(mach_task_self(), (mach_vm_address_t)p, c * HPAGE, (mach_vm_address_t)d, &c))
            for (uint64_t i = 0; i < c; i++) packed += !(d[i] & VM_PAGE_QUERY_PAGE_PRESENT) && (d[i] & VM_PAGE_QUERY_PAGE_PAGED_OUT);
        t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    }
    memset(p, 0, n);
    if (who_on) {
        took += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t;
        uint64_t was = atomic_fetch_add(&all, n / HPAGE);
        if (was / 16384 != (was + n / HPAGE) / 16384) vkm_log("vkmtl: alias: %llu pages made zero in %.1f ms, %llu of them from the compressor; %u blocks given back wait", was + n / HPAGE, took / 1e6, packed, dead_n);
    }
}
static BOOL ahead_on(void) {
    static int on = -1;
    if (on < 0) { const char *v = getenv("VKM_ALIAS_AHEAD"); on = !(v && !strcmp(v, "0")); }
    return on;
}

// A heap for each piece of the guest's addresses. A block took the place given back last, wherever that was, so what the GPU
// maps lay strewn: 2.7 GiB of the title's memory by its addresses, in pieces of 2 MiB, in 6.3 GiB of heaps of that size (the
// M5 Pro after 100 minutes, 2026-12-28), and the residency set wires whole heaps: 60-80 % of the pages it brought out of the
// compressor nothing had asked for. Now the blocks of one piece lie in one heap, each at its own place in it (`home_of`);
// one given back is zeroed there and stays the piece's, and a heap with none of its blocks left goes to another piece.
// So a commit's blocks are neighbours in the heap too, and take one mapping, not one each.
// Until 2027-01-01 only on a Mac with little memory: the holes of the pieces stay in their heaps, zeroed but counted as ours, and
// with heaps of 4 MiB the benchmark's 17 places took 26.3 GB, not 21.6, with the same frame times (2026-12-29). Now heaps of 1 MiB
// that go when none of their blocks is left (`home_let`): 19.7 -> 19.5 GiB standing at 1-3 on 36 GB, and 17.5 with the title's
// streamed textures held once and its free pages given back (`vkm_alias_drop`, `vkm_alias_freed`), 22.4 ms a frame all the same.
// `VKM_ALIAS_HOME=0`: any place for any block, in heaps of 4 MiB.
static uint32_t *home_of;   // a piece's heap + 1
static uint32_t *last_home; // by heap: the piece it was before this one + 1 (for `from`)
static uint16_t *held_in;   // by heap: blocks that have their place there
static uint32_t *free_heap; // heaps of no piece
static uint32_t held_cap, n_free_heap;
// Heaps of no piece past the first `FREE_KEPT` lose their memory `FREE_S` after their last block went: nobody's zeroes counted
// as ours and, on a Mac with little memory, went through the compressor. Made anew when a piece wants one.
// `VKM_ALIAS_LET=0`: kept, as before 2027-01-01.
static uint32_t *bare_heap, n_bare; // heaps without memory
static float *free_at;
static uint64_t n_let, n_back;
#define FREE_KEPT 64
#define FREE_S 2.0
static BOOL heap_back(uint32_t h);
static BOOL let_on(void) {
    static int on = -1;
    if (on < 0) { const char *v = getenv("VKM_ALIAS_LET"); on = !(v && !strcmp(v, "0")); }
    return on;
}
// The heap longest free gives its memory back. NO: none is due. (On the zeroing thread.)
static uint32_t *due_heap, n_due; // heaps of no piece whose bytes nobody zeroed: theirs to give back at once
static BOOL home_let(void) {
    if (!let_on()) return NO;
    id<MTLHeap> h_ = nil;
    id<MTLBuffer> v_ = nil;
    os_unfair_lock_lock(&lock);
    uint32_t h = 0, at = 0;
    while (at < n_due && [in_set containsIndex:due_heap[at]]) at++;
    BOOL now = at < n_due, due = now;
    if (now) h = due_heap[at];
    else if (n_free_heap > FREE_KEPT) h = free_heap[0], due = now_s() - start_s - free_at[h] >= FREE_S && ![in_set containsIndex:h];
    if (due) {
        if (now) memmove(due_heap + at, due_heap + at + 1, (--n_due - at) * sizeof *due_heap);
        else memmove(free_heap, free_heap + 1, --n_free_heap * sizeof *free_heap);
        h_ = heaps[h], v_ = views[h];
        heaps[h] = (id)NSNull.null, views[h] = (id)NSNull.null, heap_at[h] = NULL;
        is_bare[h] = 1, bare_heap[n_bare++] = h, n_let++;
    }
    os_unfair_lock_unlock(&lock);
    return due; // (the heap goes here, outside the lock)
}
static _Atomic uint32_t busy; // the place the zeroing thread is at (it holds no lock then)
static BOOL home_on(void) {
    static int on = -1;
    if (on < 0) { const char *v = getenv("VKM_ALIAS_HOME"); on = !(v && !strcmp(v, "0")) && ahead_on() && reuse_on() && lazy_on(); }
    return on;
}
static BOOL add_heap(void);
// The place of block `b` in its piece's heap (0: no memory). `*clean`: nothing was there since it was zero. (Under the lock.)
static uint32_t home_place(uint64_t b, uint32_t *was, BOOL *clean) {
    uint64_t w = b / hb;
    if (!home_of[w]) {
        // (One without memory first: 5 us to make anew, and only what the title touches of it counts as ours. One zeroed is there
        // whole, for a piece that may want one block of it.)
        if (n_bare && heap_back(bare_heap[n_bare - 1])) home_of[w] = bare_heap[--n_bare] + 1, n_back++;
        else if (n_free_heap) home_of[w] = free_heap[--n_free_heap] + 1;
        else if (add_heap()) home_of[w] = (uint32_t)heaps.count;
        else return 0;
    }
    uint32_t h = home_of[w] - 1, s = h * hb + (uint32_t)(b % hb) + 1;
    held_in[h]++;
    if (last_home[h]) *was = (last_home[h] - 1) * hb + (uint32_t)(b % hb) + 1, n_taken++;
    else n_blocks++;
    *clean = !used[s - 1];
    return s;
}
// Block `b`'s place is being zeroed now: waited for (some microseconds). (Under the lock, let go meanwhile.)
static void home_wait(uint64_t b) {
    uint32_t h;
    while (busy && (h = home_of[b / hb]) && busy == (h - 1) * hb + (uint32_t)(b % hb) + 1) {
        os_unfair_lock_unlock(&lock);
        usleep(10);
        os_unfair_lock_lock(&lock);
    }
}
// The next block given back `KEEP_S` ago: its place zeroed, its heap free with its last one. NO: none is due.
static BOOL home_clean(void) {
    os_unfair_lock_lock(&lock);
    uint32_t was = 0, s = take_dead(&was);
    uint8_t dirty = s ? used[s - 1] : 0;
    // (A heap none of whose blocks is anyone's any more goes as it is, not zeroed first.)
    if (s && let_on()) {
        uint64_t b = (was - 1) / hb * hb;
        uint32_t i = 0;
        while (i < hb && !live[b + i]) i++;
        if (i == hb) dirty = 0;
    }
    busy = dirty ? s : 0;
    os_unfair_lock_unlock(&lock);
    if (!s) return NO;
    char *p = block_ptr(s);
    for (uint32_t i = 0; i < BLOCK / HPAGE;) {
        uint32_t e = i;
        while (e < BLOCK / HPAGE && dirty >> e & 1) e++;
        if (e > i) wipe(p + i * HPAGE, (e - i) * HPAGE);
        i = e + 1;
    }
    os_unfair_lock_lock(&lock);
    if (dirty) used[s - 1] = 0;
    busy = 0;
    n_ahead++;
    uint32_t h = (s - 1) / hb;
    uint64_t w = (was - 1) / hb;
    if (!--held_in[h] && home_of[w] == h + 1) {
        home_of[w] = 0, last_home[h] = (uint32_t)w + 1;
        uint32_t i = 0;
        while (i < hb && !used[h * hb + i]) i++;
        if (i < hb) due_heap[n_due++] = h;
        else free_at[h] = now_s() - start_s, free_heap[n_free_heap++] = h;
    }
    os_unfair_lock_unlock(&lock);
    return YES;
}

static void let_go(void);
static void *zero_ahead(void *x) {
    (void)x;
    pthread_setname_np("vkmtl.zeroes");
    while (home_on()) {
        VKM_POOL
        if (home_clean()) continue;
        let_go();
        for (int i = 0; i < 64 && home_let(); i++) {}
        usleep(50000);
    }
    for (;;) {
        VKM_POOL
        uint32_t was = 0, s = 0;
        char *p = NULL;
        os_unfair_lock_lock(&lock);
        if (n_ready < ready_max() && (s = take_dead(&was))) p = block_ptr(s);
        os_unfair_lock_unlock(&lock);
        if (!s) {
            usleep(50000);
            continue;
        }
        wipe(p, BLOCK);
        os_unfair_lock_lock(&lock);
        used[s - 1] = 0;
        ready[n_ready++] = (Ready){s, was};
        n_ahead++;
        os_unfair_lock_unlock(&lock);
    }
    return NULL;
}
// A place zeroed ahead (the last one: its bytes are the likeliest to be near), else a block's given back. (Under the lock.)
static uint32_t take_place(uint32_t *was, BOOL *clean) {
    if (!n_ready) return take_dead(was);
    Ready r = ready[--n_ready];
    *was = r.was, *clean = YES;
    return r.slot;
}

// The window the GPU addresses, once, before the title commits memory in it.
// `base`: the guest address of the mirror's first byte.
void vkm_alias_window(uint64_t lo, uint64_t hi, uint64_t base) {
    mirror_base = base;
    asked = calloc((hi - lo) / BLOCK, 1);
    off = calloc((hi - lo) / BLOCK, 1);
    gave = calloc((hi - lo) / BLOCK, 1);
    idle = calloc((hi - lo) / BLOCK, 1);
    come_n = calloc((hi - lo) / BLOCK, sizeof *come_n);
    slot_of = calloc((hi - lo) / BLOCK, sizeof *slot_of);
    live = calloc((hi - lo) / BLOCK, 1);
    dying = calloc((hi - lo) / BLOCK, 1);
    mapped = calloc((hi - lo) / BLOCK, 1);
    dead_cap = (uint32_t)((hi - lo) / BLOCK) + 1;
    dead = malloc(dead_cap * sizeof *dead);
    gone_at = calloc((hi - lo) / BLOCK, sizeof *gone_at);
    come_at = calloc((hi - lo) / BLOCK, sizeof *come_at);
    from = calloc((hi - lo) / BLOCK, sizeof *from);
    home_of = calloc((hi - lo) / BLOCK, sizeof *home_of);
    late_heaps = [NSMutableArray new];
    heaps = [NSMutableArray new], views = [NSMutableArray new], in_set = [NSMutableIndexSet new], leaving = [NSMutableIndexSet new];
    if (home_on()) hb = 16 * SMALL_HEAP_MB;
    const char *mb = getenv("VKM_ALIAS_HEAP_MB");
    if (mb && atoi(mb) > 0) hb = (uint32_t)MIN(atoi(mb), 1024) * 16;
    start_s = now_s();
    win_lo = lo;
    win_hi = hi;
    if (ahead_on() && reuse_on() && lazy_on()) {
        pthread_attr_t at;
        pthread_t t;
        pthread_attr_init(&at);
        pthread_attr_set_qos_class_np(&at, QOS_CLASS_UTILITY, 0);
        pthread_create(&t, &at, zero_ahead, NULL);
        pthread_attr_destroy(&at);
    }
}

BOOL vkm_alias_on(void) { return win_hi != 0; }
uint64_t vkm_alias_base(void) { return mirror_base; }

// Whether new pages are taken as zero (`VKM_ALIAS_LAZY=0`: always written).
static BOOL lazy_on(void) {
    static int on = -1;
    if (on < 0) { const char *v = getenv("VKM_ALIAS_LAZY"); on = !(v && !strcmp(v, "0")); }
    return on;
}

// (By a table, not by the view: asking an object of Metal's leaves a reference to it in the thread's pool, and a thread
// without one, the textures' fill, kept 490 of 512 heaps let go in memory, 2027-01-01.)
static char *block_ptr(uint32_t s) { return heap_at[(s - 1) / hb] + (uint64_t)((s - 1) % hb) * BLOCK; }

// What commits cost, by step (ns): the lock, places and heaps, the mirror's tiles, zeroes, the mapping; and blocks, runs
// mapped, bytes zeroed. A burst of 8 ms or more inside 50 ms goes to the log, the first 200 (a long frame's cause: the
// title commits under one lock of its own, and every thread that wants memory waits).
enum { C_LOCK, C_PLACE, C_TILE, C_ZERO, C_MAP, C_BLOCKS, C_RUNS, C_BYTES, C_CALLS, C_N };
static uint64_t cost[C_N], burst[C_N], burst_from;
static uint64_t ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static void burst_end(uint64_t now) { // (under the lock)
    if (now - burst_from < 50000000) return;
    uint64_t t = 0;
    for (int i = 0; i <= C_MAP; i++) t += cost[i] - burst[i];
    static int said;
    if (t >= 8000000 && burst_from && said++ < 200)
#define D(i) ((cost[i] - burst[i]) / 1e6)
        vkm_log("vkmtl: alias: a burst of commits, %.1f ms in %.0f: %llu calls, %llu blocks, %llu mappings; its lock %.1f, places %.1f, tiles %.1f, %llu KiB of zeroes %.1f, the mapping %.1f", t / 1e6, (now - burst_from) / 1e6,
                cost[C_CALLS] - burst[C_CALLS], cost[C_BLOCKS] - burst[C_BLOCKS], cost[C_RUNS] - burst[C_RUNS], D(C_LOCK), D(C_PLACE), D(C_TILE), (cost[C_BYTES] - burst[C_BYTES]) >> 10, D(C_ZERO), D(C_MAP));
#undef D
    memcpy(burst, cost, sizeof burst);
    burst_from = now;
}

// A heap and the buffer over it. (Under the lock.)
static id<MTLBuffer> heap_new(id<MTLHeap> __strong *out) {
    static id<MTLDevice> dev;
    if (!dev) dev = MTLCreateSystemDefaultDevice();
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypePlacement;
    hd.storageMode = MTLStorageModeShared;
    hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    hd.size = hb * BLOCK;
    hd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;
    *out = [dev newHeapWithDescriptor:hd];
    return [*out newBufferWithLength:hb * BLOCK options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked offset:0];
}
// Heap `h`'s pages told: those there already are not new ones, not taken for zero. (None were met.)
static void heap_look(uint32_t h) {
    char *in = malloc(hb * BLOCK / HPAGE);
    int no = mincore(heap_at[h], hb * BLOCK, in);
    memset(used + h * hb, 0, hb);
    for (uint32_t i = 0; i < hb * BLOCK / HPAGE; i++)
        if (no || (in[i] & (MINCORE_INCORE | MINCORE_PAGED_OUT))) used[h * hb + i / 4] |= 1 << i % 4;
    free(in);
}
// Heap `h`, its memory given back before (`home_let`), made again. NO: Metal has none to give. (Under the lock.)
static BOOL heap_back(uint32_t h) {
    id<MTLHeap> n;
    id<MTLBuffer> v = heap_new(&n);
    if (!v) return NO;
    heaps[h] = n, views[h] = v, is_bare[h] = 0, heap_at[h] = v.contents;
    heap_look(h);
    return YES;
}

// One heap more, none of its places given. (Under the lock.)
static BOOL add_heap(void) {
    id<MTLHeap> h;
    id<MTLBuffer> v = heap_new(&h);
    if (!v || heaps.count >= HEAPS_MAX) return NO;
    if (!heap_at) heap_at = calloc(HEAPS_MAX, sizeof *heap_at);
    heap_at[heaps.count] = v.contents;
    [heaps addObject:h], [views addObject:v];
    if (heaps.count * hb > used_cap) {
        used = realloc(used, 2 * heaps.count * hb);
        memset(used + used_cap, 0, 2 * heaps.count * hb - used_cap);
        used_cap = (uint32_t)(2 * heaps.count * hb);
    }
    if (heaps.count > held_cap) {
        uint32_t n = MAX(2 * held_cap, 1024);
        held_in = realloc(held_in, n * sizeof *held_in), last_home = realloc(last_home, n * sizeof *last_home), free_heap = realloc(free_heap, n * sizeof *free_heap);
        bare_heap = realloc(bare_heap, n * sizeof *bare_heap), due_heap = realloc(due_heap, n * sizeof *due_heap), is_bare = realloc(is_bare, n), free_at = realloc(free_at, n * sizeof *free_at);
        memset(held_in + held_cap, 0, (n - held_cap) * sizeof *held_in), memset(last_home + held_cap, 0, (n - held_cap) * sizeof *last_home);
        memset(is_bare + held_cap, 0, n - held_cap);
        held_cap = n;
    }
    heap_look((uint32_t)heaps.count - 1);
    return YES;
}

// The game's memory [g, g + n) is about to be read (a texture's first fill): its packed pages brought back by several threads
// meanwhile. (Through the heaps' own addresses, which stay whatever the title does with its own.) One thread unpacked 34 thousand
// pages of one texture in 227 ms of a 254 ms frame (as a 24 GB Mac, 2026-12-29). `VKM_ALIAS_WARM=0`: not.
void vkm_alias_warm_guest(uint64_t g, uint64_t n) {
    static int on = -1;
    if (on < 0) { const char *v = getenv("VKM_ALIAS_WARM"); on = !(v && !strcmp(v, "0")); }
    if (!on || !win_hi || g < win_lo || g + n > win_hi || !n) return;
    uint64_t b0 = (g - win_lo) / BLOCK, b1 = (g + n - 1 - win_lo) / BLOCK + 1;
    char **at = malloc((b1 - b0) * sizeof *at);
    uint32_t c = 0;
    os_unfair_lock_lock(&lock);
    for (uint64_t b = b0; b < b1; b++) if (slot_of[b] && live[b]) at[c++] = block_ptr(slot_of[b]);
    os_unfair_lock_unlock(&lock);
    if (!c) { free(at); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        dispatch_apply((c + 31) / 32, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t k) {
            for (size_t i = k * 32, e = MIN(i + 32, (size_t)c); i < e;) {
                size_t j = i + 1; // (neighbours in the heap asked about at once)
                while (j < e && at[j] == at[j - 1] + BLOCK) j++;
                int d[128];
                mach_vm_size_t m = (j - i) * 4;
                if (!mach_vm_page_range_query(mach_task_self(), (mach_vm_address_t)at[i], m * HPAGE, (mach_vm_address_t)d, &m))
                    for (uint64_t p = 0; p < m; p++)
                        if (!(d[p] & VM_PAGE_QUERY_PAGE_PRESENT) && (d[p] & VM_PAGE_QUERY_PAGE_PAGED_OUT)) (void)*(volatile char *)(at[i] + p * HPAGE);
                i = j;
            }
        });
        free(at);
    });
}

// A given-up page is the title's again, or no more. (Under the lock.)
static void ungive(uint64_t b, uint8_t pages) {
    if (idle[b] & pages && !(idle[b] &= ~pages)) n_idle--;
    if (!(gave[b] & pages)) return;
    gave[b] &= ~pages;
    if (!gave[b]) n_gave--;
}

// [a, a + n) committed by the title: its host pages in the window mapped from the heaps, zeroed
// where they were not committed already. 0, or the first address left as it was.
uint64_t vkm_alias_commit(uint64_t a, uint64_t n) {
    uint64_t lo = MAX(a & ~(HPAGE - 1), win_lo), hi = MIN((a + n + HPAGE - 1) & ~(HPAGE - 1), win_hi), bad = 0;
    if (!win_hi || lo >= hi) return 0;
    uint64_t t0 = ns(), t1;
    os_unfair_lock_lock(&lock);
#define STEP(i) (t1 = ns(), cost[i] += t1 - t0, t0 = t1)
    burst_end(ns());
    cost[C_CALLS]++;
    STEP(C_LOCK);
    const BOOL home = home_on();
    // (`home`: pages next to each other here and in the heap take one mapping, tiles next to each other one operation.)
    uint64_t rt = 0, rn = 0, tb = 0, tn = 0;
    char *rs = NULL;
    uint32_t ts = 0;
#define FLUSH_RUN()                                                                                                                                                   \
    do {                                                                                                                                                              \
        mach_vm_address_t t_ = rt;                                                                                                                                    \
        vm_prot_t c_ = 0, m_ = 0;                                                                                                                                     \
        if (rn && mach_vm_remap(mach_task_self(), &t_, rn, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(), (mach_vm_address_t)rs, FALSE, &c_, &m_, VM_INHERIT_NONE)) \
            bad = bad ? MIN(bad, rt) : rt, n_failed++;                                                                                                                \
        if (rn) cost[C_RUNS]++;                                                                                                                                       \
        rn = 0;                                                                                                                                                       \
    } while (0)
#define FLUSH_TILES()                       \
    do {                                    \
        if (tn) map_tiles(tb, ts, tn);      \
        tn = 0;                             \
    } while (0)
    @autoreleasepool {
        for (uint64_t p = lo; p < hi && !bad;) {
            uint64_t b = (p - win_lo) / BLOCK, end = MIN(hi, win_lo + (b + 1) * BLOCK);
            uint32_t was = 0;
            BOOL clean = NO; // (zeroed ahead, and this block's from here on: nothing the GPU did there before)
            if (home) home_wait(b);
            uint32_t took = slot_of[b] ? 0 : home ? home_place(b, &was, &clean) : take_place(&was, &clean);
            if (home && !took && !slot_of[b]) { bad = p; break; }
            if (!slot_of[b]) from[b] = was;
            if (took) {
                slot_of[b] = took;
            } else if (!slot_of[b]) {
                if (next_slot / hb >= heaps.count && !add_heap()) { bad = p; break; }
                slot_of[b] = ++next_slot;
                n_blocks++;
                took = next_slot;
                if (asked[b] && !mapped[b] && n_late++ < 20) vkm_log("vkmtl: alias: block %#llx committed after the mirror bound it", win_lo + b * BLOCK);
            }
            // (Bound by the mirror before it lost its place: its tile mapped to the new one, the heap
            // resident with the set's next commit.)
            if (took) count_mapped(b, 1);
            cost[C_BLOCKS]++;
            STEP(C_PLACE);
            if (took && mapped[b] && !off[b] && bind_q) {
                if (home && tn && tb + tn == b && ts + tn == took && (ts - 1) / hb == (took - 1) / hb) tn++;
                else {
                    FLUSH_TILES();
                    tb = b, ts = took, tn = 1;
                }
                if (!home) FLUSH_TILES();
                if (![in_set containsIndex:(took - 1) / hb]) count_in((took - 1) / hb), warm_add((took - 1) / hb), [in_set addIndex:(took - 1) / hb], [late_heaps addObject:heaps[(took - 1) / hb]];
            }
            STEP(C_TILE);
            if (!live[b]) n_live++, come_at[b] = now_s() - start_s;
            come_n[b]++;
            char *src = block_ptr(slot_of[b]);
            // (Runs of pages not committed yet; pages committed already keep their bytes.)
            while (p < end) {
                uint64_t k = (p - win_lo) % BLOCK / HPAGE;
                if (live[b] >> k & 1) { p += HPAGE; continue; }
                uint64_t e = p;
                while (e < end && !(live[b] >> ((e - win_lo) % BLOCK / HPAGE) & 1)) live[b] |= 1 << ((e - win_lo) % BLOCK / HPAGE), e += HPAGE;
                if (gave[b] | idle[b]) for (uint64_t x = p; x < e; x += HPAGE) ungive(b, 1 << ((x - win_lo) % BLOCK / HPAGE));
                uint8_t *u = &used[slot_of[b] - 1], want = 0;
                for (uint64_t x = p; x < e; x += HPAGE) want |= 1 << ((x - win_lo) % BLOCK / HPAGE);
                if (!(*u & want) && (!mapped[b] || clean) && lazy_on()) n_spared += (e - p) / HPAGE;
                else wipe(src + (p - win_lo) % BLOCK, e - p), cost[C_BYTES] += e - p;
                STEP(C_ZERO);
                *u |= want;
                if (home) {
                    char *from_ = src + (p - win_lo) % BLOCK;
                    if (rn && rt + rn == p && rs + rn == from_ && ((p - win_lo) / BLOCK) % hb) rn += e - p;
                    else {
                        FLUSH_RUN();
                        rt = p, rs = from_, rn = e - p;
                    }
                    STEP(C_MAP);
                    p = e;
                    continue;
                }
                mach_vm_address_t t = p;
                vm_prot_t cur = 0, max = 0;
                if (mach_vm_remap(mach_task_self(), &t, e - p, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(), (mach_vm_address_t)(src + (p - win_lo) % BLOCK), FALSE, &cur, &max, VM_INHERIT_NONE)) { bad = p; n_failed++; break; }
                cost[C_RUNS]++;
                STEP(C_MAP);
                p = e;
            }
        }
        FLUSH_RUN();
        STEP(C_MAP);
        FLUSH_TILES();
        STEP(C_TILE);
    }
#undef FLUSH_RUN
#undef FLUSH_TILES
    NSArray<id<MTLHeap>> *add = late_heaps.count ? late_heaps.copy : nil;
    [late_heaps removeAllObjects];
    VkmDevice *d = bind_dev;
    for (id<MTLHeap> h in add) vkm_resident_add(d, h);
    os_unfair_lock_unlock(&lock);
    if (add) vkm_resident_commit(d);
#undef STEP
    return bad;
}

// The mirror binds its tiles on this queue (its sparse buffer `buf`), from now on.
void vkm_alias_binder(VkmDevice *d, id<MTL4CommandQueue> q, id<MTLBuffer> buf) {
    if (bind_q) return;
    os_unfair_lock_lock(&lock);
    bind_dev = d, bind_buf = buf, bind_q = q;
    os_unfair_lock_unlock(&lock);
}

// The mirror unmapped these bytes from `g` on.
void vkm_alias_unmapped(uint64_t g, uint64_t n) {
    if (!win_hi) return;
    VKM_POOL
    os_unfair_lock_lock(&lock);
    for (uint64_t p = MAX(g, win_lo); p < MIN(g + n, win_hi); p += BLOCK) {
        uint64_t b = (p - win_lo) / BLOCK;
        count_mapped(b, -1);
        mapped[b] = 0;
    }
    os_unfair_lock_unlock(&lock);
    let_go();
}

// [a, a + n) decommitted or released: its guest pages are other pages now. (The blocks keep their
// heap's place until another needs it, `take_dead`.)
void vkm_alias_gone(uint64_t a, uint64_t n) {
    uint64_t lo = MAX(a & ~(HPAGE - 1), win_lo), hi = MIN((a + n + HPAGE - 1) & ~(HPAGE - 1), win_hi);
    if (!win_hi || lo >= hi) return;
    os_unfair_lock_lock(&lock);
    for (uint64_t p = lo; p < hi; p += HPAGE) {
        uint64_t b = (p - win_lo) / BLOCK;
        uint8_t was = live[b];
        if (gave[b] | idle[b]) ungive(b, 1 << ((p - win_lo) % BLOCK / HPAGE));
        live[b] &= ~(1 << ((p - win_lo) % BLOCK / HPAGE));
        if (!was || live[b]) continue;
        n_live--;
        gone_at[b] = now_s();
        if (slot_of[b] && !off[b] && !dying[b]) {
            dying[b] = 1;
            dead[(dead_head + dead_n++) % dead_cap] = (Dead){(uint32_t)b, now_s()};
        }
    }
    os_unfair_lock_unlock(&lock);
}

// The commits so far of the block at `g` when all of it is committed and lies in our heaps; 0: it is not to be given up.
uint32_t vkm_alias_seq(uint64_t g) {
    if (!win_hi || g < win_lo || g >= win_hi) return 0;
    uint64_t b = (g - win_lo) / BLOCK;
    return slot_of[b] && !off[b] && live[b] == (1 << BLOCK / HPAGE) - 1 ? come_n[b] : 0;
}

// The block at `g` (diagnosis): its live pages (4 bits), those given up (4 bits), whether it has a place (bit 8), and the blocks
// its heap holds (from bit 16).
uint32_t vkm_alias_look(uint64_t g) {
    if (!win_hi || g < win_lo || g >= win_hi) return 0;
    uint64_t b = (g - win_lo) / BLOCK;
    uint32_t s = slot_of[b], h = s ? (s - 1) / hb : 0;
    return live[b] | (uint32_t)gave[b] << 4 | (s ? 1u << 8 | (uint32_t)(held_in && h < held_cap ? held_in[h] : 0) << 16 : 0);
}

static float *lent_at; // by block: when `lend` took it last (s since the start; 0: never)
void vkm_alias_times(uint64_t g, uint64_t out[4]) {
    memset(out, 0, 4 * sizeof *out);
    if (!win_hi || g < win_lo || g >= win_hi) return;
    uint64_t b = (g - win_lo) / BLOCK;
    out[0] = come_n[b], out[1] = gone_at[b] ? (uint64_t)((now_s() - gone_at[b]) * 1e3) : 0;
    out[2] = lent_at && lent_at[b] ? (uint64_t)((now_s() - start_s - lent_at[b]) * 1e3) : 0, out[3] = vkm_alias_look(g);
}

// `n` blocks from `g`: other pages at their addresses, zeroes (closed: `trap`), their places lent as if the title had given them
// back. `as`: whose they are now, `gave` or `idle`. (Under the lock.)
static uint32_t lend(uint64_t g, uint32_t n, BOOL trap, uint8_t *as) {
    void *p = mmap((void *)g, (uint64_t)n * BLOCK, trap ? PROT_NONE : PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
    if (p == MAP_FAILED) return 0;
    for (uint32_t i = 0; i < n; i++) {
        uint64_t b = (g - win_lo) / BLOCK + i;
        live[b] = 0, as[b] = (1 << BLOCK / HPAGE) - 1;
        n_live--;
        gone_at[b] = now_s();
        if (!lent_at) lent_at = calloc((win_hi - win_lo) / BLOCK, sizeof *lent_at);
        lent_at[b] = now_s() - start_s;
        if (!dying[b]) dying[b] = 1, dead[(dead_head + dead_n++) % dead_cap] = (Dead){(uint32_t)b, now_s()};
    }
    return n;
}

// Pages given up or on the free list whose own addresses hold bytes now: someone wrote there and nobody told us. Their number;
// each block's story the first time. (Diagnosis, `VKM_ALIAS_WATCH=1`.)
uint32_t vkm_alias_silent(void) {
    static uint8_t *said;
    static uint32_t lines;
    if (!win_hi) return 0;
    uint64_t nb = (win_hi - win_lo) / BLOCK;
    if (!said) said = calloc(nb, 1);
    uint32_t hit = 0;
    for (uint64_t b = 0; b < nb; b++) {
        uint8_t m = gave[b] | idle[b];
        if (!m) continue;
        int d[BLOCK / HPAGE];
        mach_vm_size_t n = BLOCK / HPAGE;
        uint64_t g = win_lo + b * BLOCK;
        if (mach_vm_page_range_query(mach_task_self(), g, BLOCK, (mach_vm_address_t)d, &n)) continue;
        uint8_t w = 0;
        os_unfair_lock_lock(&lock);
        m = gave[b] | idle[b];
        for (uint32_t k = 0; k < BLOCK / HPAGE; k++) {
            if (!(m >> k & 1) || !(d[k] & (VM_PAGE_QUERY_PAGE_PRESENT | VM_PAGE_QUERY_PAGE_PAGED_OUT))) continue;
            const uint64_t *q = (const uint64_t *)(g + k * HPAGE);
            uint64_t any = 0;
            for (uint64_t i = 0; i < HPAGE / 8 && !any; i++) any = q[i];
            if (any) w |= 1 << k;
        }
        uint8_t ga = gave[b], id = idle[b];
        uint64_t t[4];
        vkm_alias_times(g, t);
        os_unfair_lock_unlock(&lock);
        if (!w) { said[b] = 0; continue; }
        hit++;
        if (said[b]) continue;
        said[b] = 1;
        if (lines++ < 400) vkm_log("vkmtl: alias: bytes in %#llx, pages %x, %s: commits %llu, lent %llu ms ago, live %x; words %llx %llx", g, w, ga ? "given up" : id ? "the title's free ones" : "?", t[0], t[2], (unsigned)(t[3] & 15), ((uint64_t *)g)[0], ((uint64_t *)g)[1]);
    }
    return hit;
}

// The title's page allocator put [a, a + n) on its list of free pages: still mapped, and nobody's until it hands them out again
// (`vkm_alias_taken`). What we gave up there nobody needs any more; the rest loses its memory `REST_S` later, unless handed out
// meanwhile. (The executor is frames behind the title and may read there still.)
#define REST_S 3.0
static double rest_s(void) { // (`VKM_ALIAS_REST`: another time, a test's)
    static double s;
    if (!s) { const char *v = getenv("VKM_ALIAS_REST"); s = v ? MAX(atof(v), 0.001) : REST_S; }
    return s;
}
// Nor before the executor is `REST_FLIPS` flips on (`flips`, its count): stopped or far behind, it has yet to read what the title
// thinks done with.
#define REST_FLIPS 8
static struct { uint32_t block, seq; uint64_t flips; double at; } *rest;
static uint32_t rest_cap, rest_head, rest_n;
void vkm_alias_freed(uint64_t a, uint64_t n, uint64_t flips) {
    if (!win_hi || a < win_lo || a + n > win_hi) return;
    os_unfair_lock_lock(&lock);
    for (uint64_t g = (a + BLOCK - 1) & ~(BLOCK - 1); g + BLOCK <= a + n; g += BLOCK) {
        uint64_t b = (g - win_lo) / BLOCK;
        if (gave[b] == (1 << BLOCK / HPAGE) - 1) {
            gave[b] = 0, n_gave--;
            idle[b] = (1 << BLOCK / HPAGE) - 1, n_idle++;
            continue;
        }
        if (!vkm_alias_seq(g)) continue;
        if (rest_n == rest_cap) {
            uint32_t c = MAX(2 * rest_cap, 4096);
            typeof(rest) r = malloc(c * sizeof *r);
            for (uint32_t i = 0; i < rest_n; i++) r[i] = rest[(rest_head + i) % rest_cap];
            free(rest);
            rest = r, rest_cap = c, rest_head = 0;
        }
        rest[(rest_head + rest_n++) % rest_cap] = (typeof(*rest)){(uint32_t)b, come_n[b], flips, now_s()};
    }
    os_unfair_lock_unlock(&lock);
}
// Those due. (On the thread that gives up textures' bytes.)
void vkm_alias_rest(BOOL trap, uint64_t flips) {
    for (;;) {
        os_unfair_lock_lock(&lock);
        uint32_t n = 0;
        uint64_t b = 0;
        while (rest_n && n < 32 && now_s() - rest[rest_head].at >= rest_s() && flips >= rest[rest_head].flips + REST_FLIPS) {
            uint32_t at = rest[rest_head].block;
            if (n && at != b + n) break;
            BOOL ok = vkm_alias_seq(win_lo + (uint64_t)at * BLOCK) == rest[rest_head].seq;
            if (!ok && n) break;
            rest_head = (rest_head + 1) % rest_cap, rest_n--;
            if (!ok) continue;
            if (!n) b = at;
            n++;
        }
        if (n) {
            uint32_t d = lend(win_lo + b * BLOCK, n, trap, idle);
            n_idle += d, n_idle_all += d;
        }
        os_unfair_lock_unlock(&lock);
        if (!n) return;
    }
}

// Blocks the title keeps but whose bytes only we read, and hold elsewhere now (a texture's image): their memory lent to other
// blocks as if the title had given them back, the title's addresses left readable, as zeroes. Not a block committed again since
// `seq` was asked. How many were given up. `trap`: the addresses closed, so that whoever reads them is caught (diagnosis).
uint32_t vkm_alias_drop(const uint64_t *g, const uint32_t *seq, uint32_t n, BOOL trap) {
    uint32_t did = 0;
    if (!win_hi) return 0;
    for (uint32_t i = 0; i < n;) {
        os_unfair_lock_lock(&lock);
        // (Neighbours as one mapping, 2 MiB at most under one lock.)
        uint32_t j = i;
        while (j < n && j - i < 32 && g[j] == g[i] + (uint64_t)(j - i) * BLOCK && vkm_alias_seq(g[j]) == seq[j] && seq[j]) j++;
        if (j == i) {
            os_unfair_lock_unlock(&lock);
            i++;
            continue;
        }
        uint32_t d = lend(g[i], j - i, trap, gave);
        n_gave += d, n_gave_all += d, did += d, i = j;
        os_unfair_lock_unlock(&lock);
    }
    return did;
}

// The title hands [a, a + n) to a new owner without committing it: what was given up there gets memory again, and what was about
// to be (`vkm_alias_seq` asked before) is not. Blocks that got memory.
uint32_t vkm_alias_taken(uint64_t a, uint64_t n) {
    if (!win_hi || a < win_lo || a + n > win_hi || !n) return 0;
    uint32_t did = 0;
    uint64_t from_ = 0;
    for (uint64_t g = a & ~(BLOCK - 1); g < a + n; g += BLOCK) {
        os_unfair_lock_lock(&lock);
        uint64_t b = (g - win_lo) / BLOCK;
        BOOL was = (gave[b] | idle[b]) != 0;
        come_n[b]++;
        os_unfair_lock_unlock(&lock);
        if (was && !from_) from_ = g;
        if (from_ && (!was || g + BLOCK >= a + n)) {
            uint64_t to = was ? g + BLOCK : g;
            if (vkm_alias_commit(from_, to - from_)) vkm_log("vkmtl: alias: no memory for %#llx + %#llx, given up before", from_, to - from_);
            did += (to - from_) / BLOCK, from_ = 0;
        }
    }
    return did;
}

// Whether any of [g, g + n)'s pages was given up (`vkm_alias_drop`) and neither committed again nor given back since.
static BOOL any_of(const uint8_t *m, uint64_t g, uint64_t n) {
    if (!win_hi || !n || g + n <= win_lo || g >= win_hi) return NO;
    uint64_t lo = MAX(g, win_lo) - win_lo, hi = MIN(g + n, win_hi) - win_lo;
    for (uint64_t b = lo / BLOCK; b <= (hi - 1) / BLOCK; b++) {
        if (!m[b]) continue;
        for (uint64_t p = MAX(lo, b * BLOCK) / HPAGE; p <= (MIN(hi, (b + 1) * BLOCK) - 1) / HPAGE; p++)
            if (m[b] >> p % (BLOCK / HPAGE) & 1) return YES;
    }
    return NO;
}
BOOL vkm_alias_given(uint64_t g, uint64_t n) { return n_gave && any_of(gave, g, n); }
// Whether the title's bytes at [g, g + n) are not all there: given up, or its pages free.
BOOL vkm_alias_blank(uint64_t g, uint64_t n) { return (n_gave && any_of(gave, g, n)) || (n_idle && any_of(idle, g, n)); }
// Blocks given up now, so far, and asked for by the mirror since.
// Heaps without memory now, and how often one lost it and got it back.
void vkm_alias_gave(uint64_t out[8]) { out[6] = n_idle, out[7] = n_idle_all, out[0] = n_gave, out[1] = n_gave_all, out[2] = n_gave_asked, out[3] = n_bare, out[4] = n_let, out[5] = n_back; }

// Whether every host page of the block at `g` that is there comes from the heaps: the block has a place. Or had one, and its
// memory is lent (`lend`): the title still counts it as its own, and gets it back before it writes there. (Taken for a mirror
// of its own, the GPU never saw the title's bytes there again: commands two frames old, a hang, a crash, 2027-01-01.)
BOOL vkm_alias_has(uint64_t g) {
    if (!win_hi || g < win_lo || g >= win_hi) return NO;
    os_unfair_lock_lock(&lock);
    uint64_t b = (g - win_lo) / BLOCK;
    BOOL r = slot_of[b] != 0 || gave[b] || idle[b];
    os_unfair_lock_unlock(&lock);
    return r;
}

// The place of the block at `g` + 1 (0: none), for a report.
uint32_t vkm_alias_place(uint64_t g) { return win_hi && g >= win_lo && g < win_hi ? slot_of[(g - win_lo) / BLOCK] : 0; }

void vkm_alias_off(uint64_t g) {
    if (g >= win_lo && g < win_hi) off[(g - win_lo) / BLOCK] = 1;
}

// The heap and its tile behind the window's block at `g`, the heap made resident; nil for a block of
// the mirror's own, and with `*tile` UINT64_MAX for a shared one without a place now (given back by
// the title, its place another's): unmapped until the title commits there again.
id<MTLHeap> vkm_alias_block(VkmDevice *d, uint64_t g, uint64_t *tile) {
    VKM_POOL
    *tile = 0;
    if (!win_hi || g < win_lo || g >= win_hi) return nil;
    uint64_t b = (g - win_lo) / BLOCK;
    os_unfair_lock_lock(&lock);
    uint32_t s = off[b] ? 0 : slot_of[b];
    id<MTLHeap> h = s ? heaps[(s - 1) / hb] : nil;
    BOOL add = s && ![in_set containsIndex:(s - 1) / hb];
    if (s) *tile = (s - 1) % hb;
    else if (!off[b]) asked[b] = 1, *tile = UINT64_MAX;
    if (gave[b]) n_gave_asked++; // (A record's ranges are claimed whole, by an estimate: 1,900 blocks at 5-2's load, none read.)
    if (!off[b] && !mapped[b]) mapped[b] = 1, count_mapped(b, 1);
    if (add) count_in((s - 1) / hb), warm_add((s - 1) / hb), [in_set addIndex:(s - 1) / hb];
    if (add) vkm_resident_add(d, h);
    os_unfair_lock_unlock(&lock);
    return h;
}

// The block at `g`, for a crash's report (no lock: a thread that holds it may be the one that fell):
// its place, how long ago it was committed and last given back (s, -1: never), and the block that had
// its place before (0: none). NO outside the window.
BOOL vkm_alias_story(uint64_t g, uint64_t *slot, double *came, double *gone, uint64_t *before, uint32_t *pages) {
    if (!win_hi || g < win_lo || g >= win_hi) return NO;
    uint64_t b = (g - win_lo) / BLOCK;
    *slot = slot_of[b], *pages = live[b];
    *came = come_at[b] ? now_s() - start_s - come_at[b] : -1;
    *gone = gone_at[b] ? now_s() - gone_at[b] : -1;
    *before = from[b] ? win_lo + (uint64_t)(from[b] - 1) * BLOCK : 0;
    return YES;
}

// Blocks given a place, blocks refused, heaps made, heaps resident, blocks bound too early, blocks
// committed now, places taken from blocks given back, heaps let out of the residency set, host pages
// given to the title without a write.
void vkm_alias_stats(uint64_t out[9]) {
    os_unfair_lock_lock(&lock);
    out[0] = n_blocks, out[1] = n_failed, out[2] = heaps.count, out[3] = in_set.count, out[4] = n_late, out[5] = n_live, out[6] = n_taken, out[7] = n_left, out[8] = n_spared;
    os_unfair_lock_unlock(&lock);
}

// The title's committed memory by the guest's addresses, in pieces of 1, 2 and 4 MiB: the MiB of pieces with
// anything committed, and of blocks committed.
void vkm_alias_pieces(uint32_t out[4]) {
    uint64_t n = win_hi ? (win_hi - win_lo) / BLOCK : 0, last[3] = {UINT64_MAX, UINT64_MAX, UINT64_MAX}, c[4] = {0};
    for (uint64_t b = 0; b < n; b++) {
        if (!live[b]) continue;
        c[3]++;
        for (int k = 0; k < 3; k++)
            if (last[k] != b >> (4 + k)) last[k] = b >> (4 + k), c[k] += 16ull << k;
    }
    for (int i = 0; i < 4; i++) out[i] = (uint32_t)(c[i] >> 4);
}

// About how many bytes with memory lie in heaps outside the residency set: the system's to pack or swap
// out, so no part of what the GPU's budget is about (`vkm_budget`). One heap in eight looked at each
// time, the turn moving on (a look at all 3,000 took 80 ms).
uint64_t vkm_alias_cold(void) {
    static uint64_t part[8];
    static uint32_t turn;
    if (!win_hi) return 0;
    uint32_t k = turn++ % 8;
    uint64_t pages = hb * BLOCK / HPAGE, got = 0;
    char *in = malloc(pages);
    for (uint32_t h = k;; h += 8) {
        os_unfair_lock_lock(&lock);
        void *p = h < heaps.count && !is_bare[h] && ![in_set containsIndex:h] ? heap_at[h] : NULL;
        BOOL end = h >= heaps.count;
        os_unfair_lock_unlock(&lock);
        if (end) break;
        if (!p || mincore(p, pages * HPAGE, in)) continue;
        for (uint64_t i = 0; i < pages; i++) got += (in[i] & (MINCORE_INCORE | MINCORE_PAGED_OUT)) != 0;
    }
    free(in);
    uint64_t sum = 0;
    part[k] = got * HPAGE;
    for (int i = 0; i < 8; i++) sum += part[i];
    return sum;
}

// What the title's committed memory holds, for a report (diagnosis: gigabytes read, seconds): per
// class of block (0: in no heap the GPU has resident, 1: resident, never bound, 2: bound) the MiB
// committed, of those the MiB of host pages all zero, of blocks all zero, and what a sample of the
// others (one page of 16) takes packed by LZ4, in percent, and the MiB nothing has touched yet.
static void say_run(uint64_t b0, uint64_t b1, uint64_t core) {
    if (b1 - b0 >= 128) vkm_log("vkmtl: alias: zeros at %#llx + %llu MiB, %llu MiB of them with memory", win_lo + b0 * BLOCK, (b1 - b0) >> 4, core >> 6);
}
void vkm_alias_census(uint32_t out[3][5]) {
    uint64_t c[3][6] = {{0}};
    uint8_t *tmp = malloc(2 * HPAGE);
    uint32_t turn = 0;
    uint64_t run = 0, core = 0; // (a run of zero blocks: its first + 1, its pages with memory)
    for (uint64_t b = 0; b < (win_hi - win_lo) / BLOCK; b++) {
        uint32_t s = slot_of[b];
        uint8_t l = live[b];
        if (run && (!s || !l)) say_run(run - 1, b, core), run = 0;
        if (!s || !l) continue;
        os_unfair_lock_lock(&lock);
        int k = ![in_set containsIndex:(s - 1) / hb] ? 0 : mapped[b] ? 2 : 1;
        os_unfair_lock_unlock(&lock);
        const uint64_t *m = (const uint64_t *)block_ptr(s);
        int zero = 0, n = 0, has = 0;
        char in[4] = {0};
        mincore((void *)m, BLOCK, in);
        for (int i = 0; i < 4; i++) {
            if (!(l >> i & 1)) continue;
            if (!(in[i] & (MINCORE_INCORE | MINCORE_PAGED_OUT))) { // (read, it would take a page)
                n++, zero++, c[k][5]++;
                continue;
            }
            has++;
            const uint64_t *w = m + i * HPAGE / 8;
            size_t j = 0;
            while (j < HPAGE / 8 && !w[j]) j++;
            n++;
            if (j == HPAGE / 8) zero++;
            else if (turn++ % 16 == 0) {
                size_t z = compression_encode_buffer(tmp, 2 * HPAGE, (const uint8_t *)w, HPAGE, NULL, COMPRESSION_LZ4_RAW);
                c[k][3] += HPAGE, c[k][4] += z ? MIN(z, HPAGE) : HPAGE;
            }
        }
        c[k][0] += n, c[k][1] += zero;
        if (zero == n) c[k][2] += n;
        if (zero == n) core = run ? core + has : has, run = run ? run : b + 1;
        else if (run) say_run(run - 1, b, core), run = 0;
    }
    free(tmp);
    for (int k = 0; k < 3; k++) {
        for (int i = 0; i < 3; i++) out[k][i] = (uint32_t)(c[k][i] * HPAGE >> 20);
        out[k][4] = (uint32_t)(c[k][5] * HPAGE >> 20);
        out[k][3] = c[k][3] ? (uint32_t)(100 * c[k][4] / c[k][3]) : 0;
    }
}

// What the heaps hold, in MiB: with memory, their blocks that are someone's, pages of these in RAM or packed, the places that
// are nobody's, pages of these in RAM or packed (zeroes that count as ours). (Diagnosis.)
void vkm_alias_holes(uint32_t out[6]) {
    os_unfair_lock_lock(&lock);
    uint64_t n = heaps.count * hb, o[6] = {0};
    uint8_t *own = calloc(n + 1, 1);
    for (uint64_t b = 0; b < (win_hi - win_lo) / BLOCK; b++) if (slot_of[b] && live[b]) own[slot_of[b] - 1] = 1;
    for (uint32_t h = 0; h < n / hb; h++) {
        if (is_bare && h < held_cap && is_bare[h]) continue;
        o[0] += hb * 4;
        int d[64 * 4];
        mach_vm_size_t c = hb * 4;
        if (hb > 64 || mach_vm_page_range_query(mach_task_self(), (mach_vm_address_t)heap_at[h], c * HPAGE, (mach_vm_address_t)d, &c)) continue;
        for (uint32_t i = 0; i < hb * 4; i++) {
            int k = own[h * hb + i / 4] ? 1 : 3;
            o[k]++, o[k + 1] += (d[i] & (VM_PAGE_QUERY_PAGE_PRESENT | VM_PAGE_QUERY_PAGE_PAGED_OUT)) != 0;
        }
    }
    os_unfair_lock_unlock(&lock);
    free(own);
    for (int i = 0; i < 6; i++) out[i] = (uint32_t)(o[i] >> 6);
}

// The same by who has it (`who`: the title's allocator of an address, 0 its page allocator's free pages), in host pages:
// committed, in RAM, in the compressor, of both all zero, nothing touched yet, in heaps the GPU has resident.
void vkm_alias_census_who(uint8_t (*who_has)(uint64_t g), uint64_t out[256][6]) {
    for (uint64_t b = 0; b < (win_hi - win_lo) / BLOCK; b++) {
        uint32_t s = slot_of[b];
        uint8_t l = live[b];
        if (!s || !l) continue;
        os_unfair_lock_lock(&lock);
        BOOL set = [in_set containsIndex:(s - 1) / hb];
        os_unfair_lock_unlock(&lock);
        uint64_t *o = out[who_has(win_lo + b * BLOCK)];
        const uint64_t *m = (const uint64_t *)block_ptr(s);
        int d[BLOCK / HPAGE] = {0};
        mach_vm_size_t n = BLOCK / HPAGE;
        mach_vm_page_range_query(mach_task_self(), (mach_vm_address_t)m, BLOCK, (mach_vm_address_t)d, &n);
        for (int i = 0; i < (int)(BLOCK / HPAGE); i++) {
            if (!(l >> i & 1)) continue;
            BOOL in = (d[i] & VM_PAGE_QUERY_PAGE_PRESENT) != 0, packed = !in && (d[i] & VM_PAGE_QUERY_PAGE_PAGED_OUT);
            o[0]++, o[1] += in, o[2] += packed, o[4] += !in && !packed, o[5] += set;
            if (!in && !packed) continue;
            const uint64_t *w = m + i * HPAGE / 8;
            size_t j = 0;
            while (j < HPAGE / 8 && !w[j]) j++;
            o[3] += j == HPAGE / 8;
        }
    }
}
