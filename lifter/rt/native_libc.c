/* SPDX-License-Identifier: GPL-3.0-or-later */
/* The title's libc memcpy and memset (its own modules' code, 0x3803c00 and 0x3810710 in the image)
 * by the host's: lifted, each call moved ~1 KiB of the guest's vector registers in and out.
 * Registers a call may change are left as they are. The host's copy may use non-temporal stores and
 * whole-line zeroing, which other cores can see after a later plain store: the barrier keeps the
 * copied bytes before what the title stores next (x86's order: a flag that says they are there). */
#include <string.h>
#include "lifted.h"
void L_3803c00(Ctx *c) {
    uint64_t d = c->rdi;
    memmove((void *)(uintptr_t)d, (const void *)(uintptr_t)c->rsi, c->rdx);
    __asm__ volatile("dmb ishst\n dmb ishld" ::: "memory");
    c->rax = d;
    c->rsp += 8;
}
void L_3810710(Ctx *c) {
    uint64_t d = c->rdi;
    memset((void *)(uintptr_t)d, (int)(uint8_t)c->rsi, c->rdx);
    __asm__ volatile("dmb ishst\n dmb ishld" ::: "memory");
    c->rax = d;
    c->rsp += 8;
}

/* The scene tree's search by name (0xc5bd40: `find(node, name)`): the node whose name (its text at
 * +0xc0, its length at +0xc8) is `name` whatever the case, else the first found under its children (+0x30..+0x38).
 * The title takes strlen(name) at every node and walks a tree of a boss's arena for each name: 110 ms
 * in one go at 3-3's Old Monk. The same walk, the length taken once.
 * On a Mac short of memory the tree lies packed in the kernel's compressor when a boss appears: 12,000 pages brought back
 * one after another by one thread, 350 ms of a standing picture (3-3, 2026-12-28). A walk found slow is given helpers: they
 * walk the same tree from its other end and only touch it, so the pages come back on many cores at once. They compare
 * nothing and have left before the answer is given. DS_FIND_HELP=0: alone, as before.
 * DS_FIND_CHECK=1 (diagnosis): the lifted one too, the answers compared, the time of both. */
#include <stdio.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <time.h>
#include <pthread.h>
#include <dispatch/dispatch.h>
#include <os/lock.h>
static inline uint8_t fold(uint8_t b) { return b >= 'A' && b <= 'Z' ? b + 32 : b; }
static inline void ahead(uint64_t n) {
    __builtin_prefetch((const void *)(uintptr_t)(n + 0x30));
    __builtin_prefetch((const void *)(uintptr_t)(n + 0xc0));
}
#define FIND_HELPERS 7
typedef struct {
    os_unfair_lock lock;
    uint64_t *todo, n, room; /* nodes nobody has touched yet, the last ones first */
    unsigned busy;           /* helpers that may still add to them */
    _Atomic int stop;
    dispatch_group_t left;
    uint64_t t0, last, root; 
    int state;               /* 0 quick so far, 1 with helpers, 2 never any (switched off, no memory) */
} Find;
static void find_helper(void *v) {
    Find *f = v;
    uint64_t mine[16];
    int had = 0;
    while (!atomic_load_explicit(&f->stop, memory_order_relaxed)) {
        os_unfair_lock_lock(&f->lock);
        f->busy -= had; had = 0;
        unsigned k = 0;
        /* (a few at a time, no more than a share: the others need some too) */
        uint64_t take = f->n / FIND_HELPERS + 1;
        while (k < 16 && k < take && f->n) mine[k++] = f->todo[--f->n];
        f->busy += had = k > 0;
        unsigned busy = f->busy;
        os_unfair_lock_unlock(&f->lock);
        if (!k) {
            if (!busy) return;
            pthread_yield_np();
            continue;
        }
        for (unsigned i = 0; i < k && !atomic_load_explicit(&f->stop, memory_order_relaxed); i++) {
            const volatile uint64_t *n = (const volatile uint64_t *)(uintptr_t)mine[i];
            (void)n[0xc8 / 8];
            const uint64_t *p = (const uint64_t *)(uintptr_t)n[0x30 / 8], *e = (const uint64_t *)(uintptr_t)n[0x38 / 8];
            if (p == e) continue;
            uint64_t c = (uint64_t)(e - p);
            (void)*(const volatile uint64_t *)p; /* (its page here, not under the lock) */
            for (uint64_t j = 0; j < c; j += 2048) (void)((const volatile uint64_t *)p)[j];
            (void)((const volatile uint64_t *)p)[c - 1];
            os_unfair_lock_lock(&f->lock);
            if (f->n + c > f->room) {
                uint64_t r = (f->n + c) * 2;
                uint64_t *t = realloc(f->todo, r * 8);
                if (t) f->todo = t, f->room = r;
            }
            if (f->n + c <= f->room) memcpy(f->todo + f->n, p, c * 8), f->n += c;
            os_unfair_lock_unlock(&f->lock);
        }
    }
    if (had) { os_unfair_lock_lock(&f->lock); f->busy--; os_unfair_lock_unlock(&f->lock); }
}
/* Every 256 nodes: 0.3 ms for them is a walk through packed memory (else ~3 us). */
static __attribute__((noinline)) void find_look(Find *f) {
    static int off = -1;
    if (off < 0) { const char *v = getenv("DS_FIND_HELP"); off = v && *v == '0'; }
    if (off) { f->state = 2; return; }
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), took = now - f->last;
    f->last = now;
    if (took < 300000) return;
    f->state = 2;
    f->room = 4096;
    if (!(f->todo = malloc(f->room * 8))) return;
    f->todo[f->n++] = f->root;
    f->left = dispatch_group_create();
    f->state = 1;
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    for (int i = 0; i < FIND_HELPERS; i++) dispatch_group_async_f(f->left, q, f, find_helper);
}
static uint64_t find_node(uint64_t n, const uint8_t *name, uint64_t len, uint64_t *seen, Find *f);
static uint64_t find_from(uint64_t n, const uint8_t *name, uint64_t *seen) {
    Find f = {.lock = OS_UNFAIR_LOCK_INIT, .root = n};
    f.t0 = f.last = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t r = find_node(n, name, strlen((const char *)name), seen, &f);
    if (f.state != 1) return r;
    uint64_t a = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    atomic_store(&f.stop, 1);
    dispatch_group_wait(f.left, DISPATCH_TIME_FOREVER);
    dispatch_release(f.left);
    free(f.todo);
    static _Atomic unsigned said;
    unsigned k = ++said;
    if (k <= 20 || k % 100 == 0) fprintf(stderr, "lifted: find: %llu nodes of packed memory in %.1f ms with helpers (%u so far), %.2f ms for them to leave\n", *seen, (a - f.t0) / 1e6, k, (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - a) / 1e6);
    return r;
}
static uint64_t find_node(uint64_t n, const uint8_t *name, uint64_t len, uint64_t *seen, Find *f) {
    if (*(const uint64_t *)(uintptr_t)(n + 0xc8) == len) {
        const uint8_t *t = *(const uint8_t *const *)(uintptr_t)(n + 0xc0);
        uint64_t i = 0;
        while (i < len && fold(t[i]) == fold(name[i])) i++;
        if (i == len) return n;
    }
    const uint64_t *p = *(const uint64_t *const *)(uintptr_t)(n + 0x30), *e = *(const uint64_t *const *)(uintptr_t)(n + 0x38);
    *seen += 1;
    if (*seen % 256 == 0 && !f->state) find_look(f);
    // (the next few siblings' two lines asked for ahead: the walk is all cache misses)
    for (int i = 0; i < 6 && p + i < e; i++) ahead(p[i]);
    for (; p != e; p++) {
        if (e - p > 6) ahead(p[6]);
        uint64_t r = find_node(*p, name, len, seen, f);
        if (r) return r;
    }
    return 0;
}
void L_c5bd40_lifted(Ctx *c);
static int find_check = -1;
void L_c5bd40(Ctx *c) {
    const uint8_t *name = (const uint8_t *)(uintptr_t)c->rsi;
    uint64_t seen = 0;
    if (find_check < 0) { const char *v = getenv("DS_FIND_CHECK"); find_check = v && *v == '1'; }
    if (!find_check) {
        c->rax = find_from(c->rdi, name, &seen);
        c->rsp += 8;
        return;
    }
    static _Atomic uint64_t calls, nodes, wrong, ns0, ns1;
    uint64_t a = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t r = find_from(c->rdi, name, &seen);
    uint64_t b = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    L_c5bd40_lifted(c);
    uint64_t d = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    ns0 += b - a; ns1 += d - b; nodes += seen;
    if (r != c->rax) wrong++;
    uint64_t k = ++calls;
    if (k % 64 == 0 || d - b > 2000000 || (r != c->rax && wrong < 20)) fprintf(stderr, "find: %llu calls, %llu nodes, %llu wrong, %.2f ms by the host, then %.2f ms lifted; this one '%.40s' %llu nodes, %.3f and %.3f ms, found %d\n", k, (uint64_t)nodes, (uint64_t)wrong, ns0 / 1e6, ns1 / 1e6, (const char *)name, seen, (b - a) / 1e6, (d - b) / 1e6, r != 0);
}

/* The title's think lists, looked at again under their lock (tables/fixups.txt): how often a think was in the list already (0, 3)
 * or out of it (1, 2, 4, 5) by the time the lock was had. Each of the latter was an unlink with old neighbours. */
void ds_think_skip(int k) {
    static _Atomic unsigned long long n[6];
    unsigned long long c = atomic_fetch_add(&n[k], 1) + 1;
    if (!(c & (c - 1))) fprintf(stderr, "lifted: think lists: case %d was settled by another thread before the lock, %llu so far\n", k, c);
}

/* The end of the title's CComponentBroadcastEventSimple (0xd2efb0): it takes its events off the event manager it
 * holds at +0xe8. The manager is put there by the last step of the component's making (0xd2eb80, state 2 -> 3), and an object the
 * title gives up before that step (the hero moved away again within a moment, a level left) is ended all the same: a read
 * of 0x10 at a load of 2-2, 2026-12-28. Without a manager there is nothing to take off: only what the title does after it, the
 * component's "off" bit. The making cannot come later: an ended component is in state 4, and 0x8dc680 asks for state 2. */
void L_d2efb0_lifted(Ctx *c);
void L_d2efb0(Ctx *c) {
    static int off = -1;
    uint64_t o = c->rdi;
    if (off < 0) { const char *v = getenv("DS_END_GUARD"); off = v && *v == '0'; }
    if (off || *(const volatile uint64_t *)(uintptr_t)(o + 0xe8)) { L_d2efb0_lifted(c); return; }
    *(volatile uint32_t *)(uintptr_t)(*(const uint64_t *)(uintptr_t)(o + 0x18) + 8) |= 1;
    c->rsp += 8;
    static _Atomic unsigned long long n;
    unsigned long long k = ++n;
    if (!(k & (k - 1))) fprintf(stderr, "lifted: an event listener was ended before it was made, %llu so far\n", k);
}
