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
 * DS_FIND_CHECK=1 (diagnosis): the lifted one too, the answers compared, the time of both. */
#include <stdio.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <time.h>
static inline uint8_t fold(uint8_t b) { return b >= 'A' && b <= 'Z' ? b + 32 : b; }
static inline void ahead(uint64_t n) {
    __builtin_prefetch((const void *)(uintptr_t)(n + 0x30));
    __builtin_prefetch((const void *)(uintptr_t)(n + 0xc0));
}
static uint64_t find_node(uint64_t n, const uint8_t *name, uint64_t len, uint64_t *seen) {
    if (*(const uint64_t *)(uintptr_t)(n + 0xc8) == len) {
        const uint8_t *t = *(const uint8_t *const *)(uintptr_t)(n + 0xc0);
        uint64_t i = 0;
        while (i < len && fold(t[i]) == fold(name[i])) i++;
        if (i == len) return n;
    }
    const uint64_t *p = *(const uint64_t *const *)(uintptr_t)(n + 0x30), *e = *(const uint64_t *const *)(uintptr_t)(n + 0x38);
    *seen += 1;
    // (the next few siblings' two lines asked for ahead: the walk is all cache misses)
    for (int i = 0; i < 6 && p + i < e; i++) ahead(p[i]);
    for (; p != e; p++) {
        if (e - p > 6) ahead(p[6]);
        uint64_t r = find_node(*p, name, len, seen);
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
        c->rax = find_node(c->rdi, name, strlen((const char *)name), &seen);
        c->rsp += 8;
        return;
    }
    static _Atomic uint64_t calls, nodes, wrong, ns0, ns1;
    uint64_t a = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t r = find_node(c->rdi, name, strlen((const char *)name), &seen);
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
