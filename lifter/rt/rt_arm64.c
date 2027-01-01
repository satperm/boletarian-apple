/* SPDX-License-Identifier: GPL-3.0-or-later
 * The runtime's side of the lifted modules (static recompilation), linked into liblifted.dylib with the lifted files.
 * dsport (arm64) loads the library and calls ds_lifted_init with its callbacks (DsHost), getting the entry points
 * back (DsLifted). Adapted from rt_arm64.c of iss_mac_port (port/native, GPL-2.0-or-later). */
#include "lifted.h"
#include <setjmp.h>
#include <stdarg.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <unistd.h>

typedef void (*LiftedFn)(Ctx *);
extern const uint64_t lifted_off[];
extern const LiftedFn lifted_fn[];
extern const unsigned long lifted_count;

/* What dsport gives (Rust, `lifted.rs`): keep in step with it. */
typedef struct {
    uint32_t version;
    uint64_t image_base, image_size;           /* the lifted image: [base, base + size) */
    int64_t (*stub_index)(uint64_t addr);      /* an unresolved import's stub: its index, else -1 */
    uint64_t (*unresolved_call)(uint64_t index, const uint64_t *args, uint64_t ret);
    void (*fatal)(const char *what);           /* logs and ends the process */
    void (*log)(const char *what);
    void (*hook)(uint64_t *regs, uint32_t idx); /* a title fix's hook (ABI 3) */
} DsHost;
/* What the dylib gives back. */
typedef struct {
    uint32_t version;
    uint64_t (*guest_call)(uint64_t target, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5);
    uint64_t (*thread_call)(uint64_t entry, uint64_t a0, uint64_t a1, uint64_t *saved);
    void (*thread_exit)(uint64_t saved, uint64_t value);
    int (*presignal)(int sig, siginfo_t *si, void *uap);
    void (*set_fs)(uint64_t tp);
    uint64_t (*get_fs)(void);
    void (*stack_init)(uint64_t bytes);
    void *(*ctx)(void);                        /* this thread's Ctx */
    void (*stats)(char *out, unsigned long n);
    void *(*ctx_alloc)(void);                  /* a Ctx of its own for a fiber (its stack: the fiber's) */
    void (*set_ctx)(void *ctx);                /* this thread runs ctx now (a fiber resumed here): fs is the thread's */
} DsLifted;
#define DS_ABI 3

static DsHost H;
uint64_t g_ib, g_isize;
unsigned char g_on[1u << 20];
__thread X87 g_x87;
void native_hle_invoke(void *fn, Ctx *c);
void native_host_to_guest_tramp(void);

static __thread Ctx *t_ctx;
static __thread uint64_t t_tp;
static __thread unsigned long long n_hle, n_guest;
static unsigned long long g_missing;

static void fatalf(const char *fmt, ...) __attribute__((format(printf, 1, 2), noreturn));
static void fatalf(const char *fmt, ...) {
    char b[512]; va_list ap; va_start(ap, fmt); vsnprintf(b, sizeof b, fmt, ap); va_end(ap);
    if (H.fatal) H.fatal(b);
    fprintf(stderr, "%s\n", b); _exit(30);
}

static uint64_t t_stack_bytes;
static void stack_init(uint64_t bytes) { t_stack_bytes = bytes; }
static Ctx *ctx_new(void) {
    size_t bytes = t_stack_bytes ? t_stack_bytes : (8u << 20);
    if (bytes < (1u << 20)) bytes = 1u << 20;
    Ctx *c = aligned_alloc(64, (sizeof(Ctx) + 63) & ~(size_t)63);
    memset(c, 0, sizeof(*c));
    unsigned char *st = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (st == MAP_FAILED) fatalf("lifted: no guest stack (%zu bytes)", bytes);
    c->rsp = (uint64_t)(st + bytes - 64) & ~15ull;
    c->fs_base = t_tp;
    return c;
}
static inline Ctx *native_ctx(void) { if (!t_ctx) t_ctx = ctx_new(); return t_ctx; }
static void *ctx_get(void) { return native_ctx(); }
static void set_fs(uint64_t tp) { t_tp = tp; if (t_ctx) t_ctx->fs_base = tp; }
static void *ctx_alloc(void) {
    Ctx *c = aligned_alloc(64, (sizeof(Ctx) + 63) & ~(size_t)63);
    memset(c, 0, sizeof(*c));
    c->fs_base = t_tp;
    return c;
}
static void set_ctx(void *p) { t_ctx = p; t_ctx->fs_base = t_tp; }
static uint64_t get_fs(void) { return t_ctx ? t_ctx->fs_base : t_tp; }

/* Image offset -> lifted function (lifted.h's rt_dispatch_fast reads the same table). */
#define HBITS 18
uint64_t rt_hkey[1u << HBITS]; LiftedFn rt_hfn[1u << HBITS];
static inline uint32_t hslot(uint64_t off) { return (uint32_t)((off * 0x9E3779B97F4A7C15ull) >> (64 - HBITS)); }
static void hash_build(void) {
    for (unsigned long i = 0; i < lifted_count; ++i) {
        uint32_t s = hslot(lifted_off[i]);
        while (rt_hfn[s]) s = (s + 1) & ((1u << HBITS) - 1);
        rt_hkey[s] = lifted_off[i]; rt_hfn[s] = lifted_fn[i];
    }
}
static inline LiftedFn hfind(uint64_t off) {
    uint32_t s = hslot(off);
    for (;;) { LiftedFn f = rt_hfn[s]; if (!f) return 0; if (rt_hkey[s] == off) return f; s = (s + 1) & ((1u << HBITS) - 1); }
}

#define HOSTS 2048u
static volatile uint64_t g_hosts[HOSTS];
void rt_dispatch(Ctx *c, uint64_t t) {
    const uint64_t o = t - g_ib;
    if (o < g_isize) {
        const LiftedFn f = hfind(o);
        if (f) { f(c); return; }
        ++g_missing;
        fatalf("lifted: guest code at %#llx (image +%#llx) is not lifted (rsp %#llx, [rsp] %#llx)", (unsigned long long)t,
               (unsigned long long)o, (unsigned long long)c->rsp, (unsigned long long)*(uint64_t *)(uintptr_t)c->rsp);
    }
    /* (A host function met before: no question about the stubs again. The title's threads write their draws by tens of
     * thousands of these calls a frame.) */
    const uint32_t hk = (uint32_t)((t >> 2) ^ (t >> 13)) & (HOSTS - 1);
    if (__builtin_expect(g_hosts[hk] == t, 1)) {
        native_hle_invoke((void *)(uintptr_t)t, c);
        c->rsp += 8;
        return;
    }
    const int64_t idx = H.stub_index(t);
    if (idx >= 0) {
        const uint64_t a[6] = {c->rdi, c->rsi, c->rdx, c->rcx, c->r8, c->r9};
        c->rax = H.unresolved_call((uint64_t)idx, a, *(uint64_t *)(uintptr_t)c->rsp);
        c->rsp += 8;
        return;
    }
    if (t < 0x100000000ull) fatalf("lifted: a call to %#llx, outside the game and the host (rsp %#llx, [rsp] %#llx)", (unsigned long long)t,
                                   (unsigned long long)c->rsp, (unsigned long long)*(uint64_t *)(uintptr_t)c->rsp);
    ++n_hle;
    g_hosts[hk] = t;
    native_hle_invoke((void *)(uintptr_t)t, c);
    c->rsp += 8; /* the host function's ret */
}
void rt_call_out(Ctx *c, uint64_t t) { rt_dispatch(c, t); }
/* The title fixes' hooks (hooks.c from the dump's hooks.txt: ds_hk_<i> calls this). */
void rt_hook(Ctx *c, uint32_t idx) { H.hook((uint64_t *)c, idx); }

/* A host call into guest code: on this thread's context, with a sentinel return address. */
static uint64_t guest_call(uint64_t target, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) {
    Ctx *c = native_ctx();
    Ctx saved; memcpy(&saved, c, sizeof(saved));
    c->rsp = ((c->rsp - 256) & ~15ull) - 8;
    *(uint64_t *)(uintptr_t)c->rsp = 0x00dead00beef0000ull;
    c->rdi = a0; c->rsi = a1; c->rdx = a2; c->rcx = a3; c->r8 = a4; c->r9 = a5;
    ++n_guest;
    rt_dispatch(c, target);
    const uint64_t r = c->rax;
    const uint64_t fs = c->fs_base;
    memcpy(c, &saved, sizeof(saved));
    c->fs_base = fs;
    return r;
}
uint64_t native_guest_call(uint64_t target, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5) {
    return guest_call(target, a0, a1, a2, a3, a4, a5);
}

/* A guest thread: its entry run until it returns or the thread exits (pthread_exit: a jump back). */
static __thread uint64_t t_exit_val;
static uint64_t thread_call(uint64_t entry, uint64_t a0, uint64_t a1, uint64_t *saved) {
    jmp_buf jb;
    *saved = (uint64_t)(uintptr_t)&jb;
    if (_setjmp(jb)) return t_exit_val;
    return guest_call(entry, a0, a1, 0, 0, 0, 0);
}
static void thread_exit(uint64_t saved, uint64_t value) {
    t_exit_val = value;
    _longjmp(*(jmp_buf *)(uintptr_t)saved, 1);
}

uint64_t rt_rdtsc(void) {
    uint64_t v, f; __asm__ volatile("mrs %0, cntvct_el0" : "=r"(v)); __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(f));
    if (__builtin_expect(f == 1000000000u, 1)) return v;
    if (f == 24000000u) return v * 125u / 3u;
    return (uint64_t)((unsigned __int128)v * 1000000000u / f);
}
void rt_trap(Ctx *c, uint64_t at) {
    fatalf("lifted: trap at %#llx (image +%#llx, rsp %#llx)", (unsigned long long)at, (unsigned long long)(at - g_ib), (unsigned long long)c->rsp);
}
/* Zen 2 (the PS5's processor), as the title's code may ask. */
void rt_cpuid(Ctx *c) {
    const uint32_t leaf = (uint32_t)c->rax, sub = (uint32_t)c->rcx;
    c->rax = c->rbx = c->rcx = c->rdx = 0;
    if (leaf == 0) { c->rax = 0x10; c->rbx = 0x68747541; c->rdx = 0x69746e65; c->rcx = 0x444d4163; }
    else if (leaf == 1) { c->rax = 0x00870f10; c->rbx = 0x00100800; c->rcx = 0x7ed8320b; c->rdx = 0x178bfbff; }
    else if (leaf == 7 && sub == 0) { c->rbx = 0x219c91a9; c->rcx = 0x00400004; }
    else if (leaf == 0x80000000u) { c->rax = 0x8000001f; }
    else if (leaf == 0x80000001u) { c->rcx = 0x75c237ff; c->rdx = 0x2fd3fbff; }
}

/* The fault handler's first look (winshim's PRE_SIGNAL): the host called the game's bytes (their
 * pages are not executable): on to their lifted function, as a call. */
static int presignal(int sig, siginfo_t *si, void *uap) {
    (void)si;
    if (sig != SIGSEGV && sig != SIGBUS) return 0;
    ucontext_t *uc = uap;
    const uint64_t pc = uc->uc_mcontext->__ss.__pc;
    if (pc - g_ib < g_isize || H.stub_index(pc) >= 0) {
        uc->uc_mcontext->__ss.__x[16] = pc;
        uc->uc_mcontext->__ss.__pc = (uint64_t)(uintptr_t)native_host_to_guest_tramp;
        return 1;
    }
    return 0;
}

static void stats(char *out, unsigned long n) {
    snprintf(out, n, "this thread: %llu host calls, %llu guest calls from the host; functions not lifted reached: %llu", n_hle, n_guest, g_missing);
}

/* The title copied `n` bytes to `at` (native_libc.c). By the hooks' call, with an index no fix has: a dsport that does not
 * know it does nothing. */
void ds_copied(uint64_t at, uint64_t n) {
    uint64_t r[2] = {at, n};
    if (H.hook) H.hook(r, 0x7fff0001u);
}
/* The title's page allocator handed out [at, at + n), pages it had mapped before (native_libc.c). The same way. */
void ds_taken(uint64_t at, uint64_t n) {
    uint64_t r[2] = {at, n};
    if (H.hook) H.hook(r, 0x7fff0002u);
}
/* It is about to free them. */
void ds_freed(uint64_t at, uint64_t n) {
    uint64_t r[2] = {at, n};
    if (H.hook) H.hook(r, 0x7fff0003u);
}
int ds_lifted_init(const DsHost *h, DsLifted *out) {
    if (h->version != DS_ABI) return -1;
    H = *h;
    g_ib = h->image_base; g_isize = h->image_size;
    if (g_ib != 0x800000000ull) return -2; /* the shards are lifted for that base (LIFT_FIXED_IB) */
    hash_build();
    out->version = DS_ABI;
    out->guest_call = guest_call;
    out->thread_call = thread_call;
    out->thread_exit = thread_exit;
    out->presignal = presignal;
    out->set_fs = set_fs;
    out->get_fs = get_fs;
    out->stack_init = stack_init;
    out->ctx = ctx_get;
    out->stats = stats;
    out->ctx_alloc = ctx_alloc;
    out->set_ctx = set_ctx;
    char b[160]; snprintf(b, sizeof b, "lifted: %lu functions, image %#llx+%#llx", lifted_count, (unsigned long long)g_ib, (unsigned long long)g_isize);
    if (H.log) H.log(b);
    return (int)lifted_count;
}
