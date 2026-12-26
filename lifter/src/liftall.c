/* SPDX-License-Identifier: GPL-3.0-or-later
 * The whole program lifted: every function of the list whose instructions are all supported becomes a C function;
 * anything else is reached through rt_dispatch. Output: <outdir>/lifted.h, shard_NNN.c, dispatch.c. Coverage report
 * on stdout. From iss_mac_port's lifter (port/native/lifter, GPL-2.0-or-later), with what Demon's Souls needed.
 * usage: LIFT_SWITCHES=disc.switches liftall image.bin funcs.txt outdir [functions per shard] */
#define MAX_INSNS 60000
#define main lift5_main
#include "lift5.c"
#undef main

/* The code ranges (LIFT_CODE=<file>: "start length [name]" lines, hex, from the image's base; the
 * runtime's DS_DUMP_IMAGE writes it as code.txt). Without it: the eboot's text alone. */
static uint64_t code_s[16], code_e[16]; static int ncode;
static void code_load(void) {
    const char *p = getenv("LIFT_CODE"); FILE *f = p ? fopen(p, "r") : NULL; unsigned long long a, l;
    if (f) { char line[256]; while (ncode < 16 && fgets(line, sizeof line, f)) if (sscanf(line, "%llx %llx", &a, &l) == 2) { code_s[ncode] = a; code_e[ncode++] = a + l; } fclose(f); }
    if (!ncode) { code_s[0] = 0; code_e[0] = CODE_END; ncode = 1; }
}
static int in_code(uint64_t a) { for (int i = 0; i < ncode; ++i) if (a >= code_s[i] && a < code_e[i]) return 1; return 0; }

static uint64_t *lifted; static size_t nlifted;
static int lifted_cmp(const void *a, const void *b) { uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b; return x < y ? -1 : x > y; }
static long lifted_index_impl(uint64_t a) { uint64_t *p = bsearch(&a, lifted, nlifted, sizeof(uint64_t), lifted_cmp); return p ? (long)(p - lifted) : -1; }
static int is_lifted_impl(uint64_t a) { return bsearch(&a, lifted, nlifted, sizeof(uint64_t), lifted_cmp) != NULL; }

static uint64_t g_variants[64]; static int n_variants = -1; static uint8_t *vimg;
static int is_variant(uint64_t fn) {
    if (n_variants < 0) { n_variants = 0; const char *p = getenv("LIFT_VARIANTS"); FILE *f = p ? fopen(p, "r") : NULL; unsigned long long a0;
        while (f && n_variants < 64 && fscanf(f, "%llx", &a0) == 1) g_variants[n_variants++] = a0; if (f) fclose(f);
        const char *vp = getenv("LIFT_VARIANT_IMAGE");
        if (vp) { FILE *vf = fopen(vp, "rb"); if (vf) { vimg = malloc(size); if (fread(vimg, 1, size, vf) != size) { free(vimg); vimg = NULL; } fclose(vf); } }
        if (!vimg) n_variants = 0; }
    for (int i = 0; i < n_variants; ++i) if (g_variants[i] == fn) return 1;
    return 0;
}
static int g_trunc;
/* LIFT_EXTRA_RANGES=<file>: "function start length" lines: code a patch put elsewhere (a cave the
 * function jumps to and back from) is lifted as part of that function, so the jumps are gotos. */
static struct { uint64_t fn, s, l; } g_extra[64]; static int n_extra = -1;
static void load_extra(void) {
    if (n_extra >= 0) return; n_extra = 0;
    const char *p = getenv("LIFT_EXTRA_RANGES"); FILE *f = p ? fopen(p, "r") : NULL;
    unsigned long long a, b, c;
    while (f && n_extra < 64 && fscanf(f, "%llx %llx %llx", &a, &b, &c) == 3) { g_extra[n_extra].fn = a; g_extra[n_extra].s = b; g_extra[n_extra].l = c; ++n_extra; }
    if (f) fclose(f);
}
/* Real starts (LIFT_HARD: the runtime's dump, FDEs/entries/exports): the fall-through past a
 * range's end stops at one (Ghidra's own starts it goes through). Sorted. */
static uint64_t *g_hard; static size_t n_hard;
static void load_hard(void) {
    static int done; if (done) return; done = 1;
    const char *p = getenv("LIFT_HARD"); if (!p) return;
    FILE *f = fopen(p, "r"); if (!f) return;
    size_t cap = 1 << 18; g_hard = malloc(cap * 8);
    unsigned long long a, l; char line[128];
    while (fgets(line, sizeof line, f)) if (sscanf(line, "%llx %llx", &a, &l) == 2) { if (n_hard == cap) g_hard = realloc(g_hard, (cap *= 2) * 8); g_hard[n_hard++] = a; }
    fclose(f); qsort(g_hard, n_hard, 8, cmp_u64);
}
static int is_hard(uint64_t a) {
    load_hard(); size_t lo = 0, hi = n_hard;
    while (lo < hi) { size_t m = (lo + hi) / 2; if (g_hard[m] < a) lo = m + 1; else hi = m; }
    return lo < n_hard && g_hard[lo] == a;
}
/* Where decode_fn stops for [s, s+l): past the end while the code falls through (see there). */
static uint64_t ext_end(uint64_t s, uint64_t l) {
    uint64_t a = s; int falls = 1;
    while (a < s + l || (falls && a < s + l + 0x1000)) {
        if (a >= s + l && (!in_code(a) || is_hard(a))) break;
        ZydisDecodedInstruction in; ZydisDecodedOperand ops[ZYDIS_MAX_OPERAND_COUNT];
        if (!ZYAN_SUCCESS(ZydisDecoderDecodeFull(&dec, img + a, 15, &in, ops))) break;
        falls = !(in.mnemonic == ZYDIS_MNEMONIC_RET || in.meta.category == ZYDIS_CATEGORY_UNCOND_BR ||
                  in.mnemonic == ZYDIS_MNEMONIC_INT3 || in.mnemonic == ZYDIS_MNEMONIC_UD2 || in.mnemonic == ZYDIS_MNEMONIC_HLT);
        a += in.length;
        if (a > s + l && !falls) break;
    }
    return a > s + l ? a : s + l;
}
static int decode_fn(uint64_t s, uint64_t l, Insn *xs, int *pn, char *why, size_t wn) {
    int n = 0, has_end = 0; uint64_t truncated_at = 0;
    load_extra();
    /* Past the range's end while the code falls through (a boundary of Ghidra's in the middle of
     * a function, as at the modules' entries): on to the first ret/jmp/ud2, so flags and jumps
     * back stay inside one function (the next start is lifted on its own as well). */
    int falls = 1;
    for (uint64_t a = s; a < s + l || (falls && a < s + l + 0x1000);) {
        if (n == MAX_INSNS) { snprintf(why, wn, "too long"); return 0; }
        if (a >= s + l && (!in_code(a) || is_hard(a))) break;
        Insn *x = &xs[n];
        if (!ZYAN_SUCCESS(ZydisDecoderDecodeFull(&dec, img + a, 15, &x->in, x->ops))) break;
        x->addr = a;
        if (x->in.mnemonic == ZYDIS_MNEMONIC_INT3 && has_end && g_trunc) break; /* FDE functions: int3 can sit mid-function */
        if (has_end && !supported(x)) { truncated_at = a; break; } /* padding/data after the code (checked below) */
        if (!supported(x)) { if (getenv("LIFT_SHOW") && x->in.mnemonic == ZYDIS_MNEMONIC_MOV) { static int shown; if (shown++ < 12) { char t[96]; ZydisFormatter fm; ZydisFormatterInit(&fm, ZYDIS_FORMATTER_STYLE_INTEL); ZydisFormatterFormatInstruction(&fm, &x->in, x->ops, x->in.operand_count_visible, t, sizeof(t), x->addr, NULL); fprintf(stderr, "%llx %s\n", (unsigned long long)x->addr, t); } } snprintf(why, wn, "%s%s", x->in.encoding == ZYDIS_INSTRUCTION_ENCODING_VEX ? "vex " : "", ZydisMnemonicGetString(x->in.mnemonic)); return 0; }
        if (x->in.mnemonic == ZYDIS_MNEMONIC_RET || x->in.meta.category == ZYDIS_CATEGORY_UNCOND_BR) has_end = 1;
        falls = !(x->in.mnemonic == ZYDIS_MNEMONIC_RET || x->in.meta.category == ZYDIS_CATEGORY_UNCOND_BR ||
                  x->in.mnemonic == ZYDIS_MNEMONIC_INT3 || x->in.mnemonic == ZYDIS_MNEMONIC_UD2 || x->in.mnemonic == ZYDIS_MNEMONIC_HLT);
        if (a >= s + l && !falls) { a += x->in.length; ++n; break; }
        a += x->in.length;
        ++n;
    }
    for (int e = 0; e < n_extra; ++e) {
        if (g_extra[e].fn != s) continue;
        for (uint64_t a = g_extra[e].s; a < g_extra[e].s + g_extra[e].l && n < MAX_INSNS;) {
            Insn *x = &xs[n];
            if (!ZYAN_SUCCESS(ZydisDecoderDecodeFull(&dec, img + a, g_extra[e].s + g_extra[e].l - a, &x->in, x->ops))) break;
            x->addr = a;
            if (!supported(x)) { snprintf(why, wn, "extra range: %s", ZydisMnemonicGetString(x->in.mnemonic)); return 0; }
            a += x->in.length; ++n;
        }
    }
    if (n < 1) { snprintf(why, wn, "empty"); return 0; }
    for (int i = 0; i < n; ++i) {
        const Insn *x = &xs[i];
        const ZydisDecodedInstruction *in = &x->in;
        if ((in->meta.category == ZYDIS_CATEGORY_COND_BR || in->meta.category == ZYDIS_CATEGORY_CMOV ||
             in->meta.category == ZYDIS_CATEGORY_SETCC) && !cond_expr(in->mnemonic) &&
            in->mnemonic != ZYDIS_MNEMONIC_LOOPE && in->mnemonic != ZYDIS_MNEMONIC_LOOPNE && in->mnemonic != ZYDIS_MNEMONIC_LOOP) { snprintf(why, wn, "cond %s", ZydisMnemonicGetString(in->mnemonic)); return 0; }
        const int cat = in->meta.category;
        if (cat == ZYDIS_CATEGORY_UNCOND_BR && x->ops[0].type == ZYDIS_OPERAND_TYPE_REGISTER && switch_at(x->addr)) {
            const Switch *w = switch_at(x->addr);
            for (int e = 0; e < w->entries; ++e) {
                const uint64_t t = switch_target(w, e); int in_fn = 0;
                for (int j = 0; j < n; ++j) if (xs[j].addr == t) { in_fn = 1; break; }
                if (!in_fn) continue; /* outside the function: a tail dispatch */
                if (truncated_at && t >= truncated_at && !g_trunc) { snprintf(why, wn, "switch into tail"); return 0; }
            }
            continue;
        }
        if (truncated_at && (cat == ZYDIS_CATEGORY_COND_BR || cat == ZYDIS_CATEGORY_UNCOND_BR) && x->ops[0].type == ZYDIS_OPERAND_TYPE_IMMEDIATE) {
            const uint64_t t = x->addr + in->length + (uint64_t)x->ops[0].imm.value.s;
            if (t >= truncated_at && t < s + l && !g_trunc) { snprintf(why, wn, "%s", ZydisMnemonicGetString(xs[n].in.mnemonic)); return 0; }
        }
        if (cat == ZYDIS_CATEGORY_COND_BR) {
            const uint64_t t = x->addr + in->length + (uint64_t)x->ops[0].imm.value.s; int inside = 0;
            for (int j = 0; j < n; ++j) if (xs[j].addr == t) { inside = 1; break; }
            (void)inside; /* outside: a tail dispatch */
        }
    }
    *pn = n;
    return 1;
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: %s image.bin funcs.txt outdir [per shard]\n", argv[0]); return 2; }
    const int per = argc > 4 ? atoi(argv[4]) : 1500;
    FILE *f = fopen(argv[1], "rb");
    fseek(f, 0, SEEK_END); size = (size_t)ftell(f); fseek(f, 0, SEEK_SET);
    img = malloc(size); if (fread(img, 1, size, f) != size) return 1; fclose(f);
    ZydisDecoderInit(&dec, ZYDIS_MACHINE_MODE_LONG_64, ZYDIS_STACK_WIDTH_64);
    {
        const char *sp = getenv("LIFT_SWITCHES");
        FILE *sw = sp ? fopen(sp, "r") : NULL;
        unsigned long long j, t, lo_, hi_; int e;
        switches = malloc(100000 * sizeof(Switch));
        while (sw && fscanf(sw, "%llx %llx %d %llx %llx", &j, &t, &e, &lo_, &hi_) == 5 && nswitches < 100000)
            switches[nswitches++] = (Switch){j, t, e};
        if (sw) fclose(sw);
        qsort(switches, nswitches, sizeof(Switch), cmp_switch);
    }
    lift_all = 1;
    code_load();
    is_lifted = is_lifted_impl;
    lifted_index = lifted_index_impl;
    typedef struct { uint64_t s, l; int extra; } F;
    const size_t cap_f = 400000; F *fs = malloc(cap_f * sizeof(F)); size_t nf = 0;
    FILE *fl = fopen(argv[2], "r"); unsigned long long s, l; char line[128];
    while (fgets(line, sizeof(line), fl)) { int ex = 0; if (sscanf(line, "%llx %llx %d", &s, &l, &ex) < 2) continue;
        if (in_code(s))
            fs[nf++] = (F){s, l, ex}; /* eboot text, libc.prx, second module (bootinfo exec segments) */
    }
    fclose(fl);
    {   /* direct call/jmp targets outside every function (PLT stubs, code without FDEs) become functions,
         * each up to the next known start (decoding stops after its last ret/jmp, LIFT_TRUNCATE). */
        size_t base_n = nf;
        /* Rounds until no new target: a direct call's target that is no start, a jump's target
         * outside its own function (in the middle of another one, as Ghidra's boundaries can put it,
         * or in no function), the address after a function whose last instruction falls through:
         * each a function of its own (they may overlap others; dispatch finds only starts). */
        size_t scan_lo = 0, scan_hi = base_n;
        while (scan_lo < scan_hi) {
        for (size_t i = scan_lo; i < scan_hi; ++i) {
            int falls = 0; uint64_t a = fs[i].s; const uint64_t E = ext_end(fs[i].s, fs[i].l);
            while (a < E) {
                ZydisDecodedInstruction in; ZydisDecodedOperand ops[ZYDIS_MAX_OPERAND_COUNT];
                if (!ZYAN_SUCCESS(ZydisDecoderDecodeFull(&dec, img + a, 15, &in, ops))) { falls = 0; break; }
                uint64_t t = 0; int want = 0;
                if ((in.meta.category == ZYDIS_CATEGORY_CALL || in.meta.category == ZYDIS_CATEGORY_UNCOND_BR || in.meta.category == ZYDIS_CATEGORY_COND_BR) &&
                    ops[0].type == ZYDIS_OPERAND_TYPE_IMMEDIATE) {
                    t = a + in.length + (uint64_t)ops[0].imm.value.s;
                    want = in.meta.category == ZYDIS_CATEGORY_CALL || t < fs[i].s || t >= E;
                }
                falls = !(in.mnemonic == ZYDIS_MNEMONIC_RET || in.meta.category == ZYDIS_CATEGORY_UNCOND_BR ||
                          in.mnemonic == ZYDIS_MNEMONIC_INT3 || in.mnemonic == ZYDIS_MNEMONIC_UD2 || in.mnemonic == ZYDIS_MNEMONIC_HLT);
                a += in.length;
                for (int pass = 0; pass < 2; ++pass) {
                    if (pass == 1) { if (!(falls && a >= E)) break; t = a; want = 1; }
                    if (!want || !in_code(t)) continue;
                    int known = 0;
                    { size_t lo = 0, hi = base_n; while (lo < hi) { size_t m = (lo + hi) / 2; if (fs[m].s <= t) lo = m + 1; else hi = m; }
                      if (lo && fs[lo - 1].s == t) known = 1; }
                    for (size_t k = base_n; k < nf && !known; ++k) if (fs[k].s == t) known = 1;
                    if (!known && nf < cap_f) fs[nf++] = (F){t, 0, 1};
                }
            }
        }
        /* lengths of the new ones: up to the next start of any function */
        for (size_t k = scan_hi; k < nf; ++k) {
            uint64_t end = fs[k].s + 0x1000;
            { size_t lo = 0, hi = base_n; while (lo < hi) { size_t m = (lo + hi) / 2; if (fs[m].s <= fs[k].s) lo = m + 1; else hi = m; }
              if (lo < base_n && fs[lo].s < end) end = fs[lo].s;
              if (lo && fs[lo - 1].s + fs[lo - 1].l > fs[k].s && fs[lo - 1].s + fs[lo - 1].l < end) end = fs[lo - 1].s + fs[lo - 1].l; }
            for (size_t j = base_n; j < nf; ++j) if (fs[j].s > fs[k].s && fs[j].s < end) end = fs[j].s;
            fs[k].l = end - fs[k].s;
        }
        scan_lo = scan_hi; scan_hi = nf;
        }
        fprintf(stderr, "%zu extra functions at direct call/jump targets\n", nf - base_n);
    }
    static Insn xs[MAX_INSNS];
    lifted = malloc(nf * sizeof(uint64_t));
    typedef struct { char k[48]; long n; } Why; static Why whys[2048]; int nwhy = 0;
    uint64_t insns_ok = 0, insns_all = 0;
    for (size_t i = 0; i < nf; ++i) {
        char why[48]; int n = 0;
        g_trunc = fs[i].extra;
        const char *wq = getenv("LIFT_WHY");
        if (wq) { unsigned long long w = strtoull(wq, NULL, 16);
            if (w >= fs[i].s && w < fs[i].s + (fs[i].l ? fs[i].l : 1)) { int nn = 0; char ww[48] = "ok";
                if (!decode_fn(fs[i].s, fs[i].l, xs, &nn, ww, sizeof(ww))) {}
                fprintf(stderr, "WHY %llx: function %llx+%llx extra %d: %s\n", w, (unsigned long long)fs[i].s, (unsigned long long)fs[i].l, fs[i].extra, ww); } }
        if (decode_fn(fs[i].s, fs[i].l, xs, &n, why, sizeof(why))) { lifted[nlifted++] = fs[i].s; insns_ok += (uint64_t)n; }
        else {
            if (getenv("LIFT_LIST")) fprintf(stderr, "UNLIFTED %llx %s\n", (unsigned long long)fs[i].s, why);
            int k = 0; for (; k < nwhy; ++k) if (!strcmp(whys[k].k, why)) break;
            if (k == nwhy && nwhy < 2048) { snprintf(whys[nwhy].k, 48, "%s", why); whys[nwhy++].n = 0; }
            if (k < 2048) whys[k].n++;
        }
    }
    qsort(lifted, nlifted, sizeof(uint64_t), lifted_cmp);
    char path[4096];
    snprintf(path, sizeof(path), "%s/lifted.h", argv[3]);
    FILE *h = fopen(path, "w");
    fprintf(h, "/* Generated from the player's own game by liftall.c: not to be passed on. */\n#pragma once\n#include <stdint.h>\n#include <string.h>\n");
    fprintf(h, "typedef struct { uint64_t rax, rcx, rdx, rbx, rsp, rbp, rsi, rdi, r8, r9, r10, r11, r12, r13, r14, r15; uint32_t v[16][8]; uint64_t fs_base; } Ctx;\n");
    fprintf(h, "#if defined(__aarch64__)\n#define RT_PAUSE() __asm__ volatile(\"yield\" ::: \"memory\")\n#else\n#define RT_PAUSE() __builtin_ia32_pause()\n#endif\n");
    fprintf(h, "void rt_call_out(Ctx *c, uint64_t target);\n#ifdef RT_ALL_ON\n#define RT_CALL(i, fn, addr) (SYNC_OUT, fn(c), SYNC_IN_CALL)\n#else\nextern unsigned char g_on[];\n#define RT_CALL(i, fn, addr) do { SYNC_OUT; if (g_on[i]) fn(c); else rt_call_out(c, addr); SYNC_IN_CALL; } while (0)\n#endif\n");
    fprintf(h, "#include <math.h>\ntypedef struct { double st[8]; unsigned top; } X87;\nextern __thread X87 g_x87;\n"
               "#define X87ST(i) g_x87.st[(g_x87.top + (i)) & 7]\n#define X87PUSH(v) do { double _v = (v); g_x87.top = (g_x87.top - 1) & 7; X87ST(0) = _v; } while (0)\n"
               "#define X87POP() (g_x87.top = (g_x87.top + 1) & 7)\n"
               "static inline double X80TOD(const void *p) { uint64_t m; uint16_t se; memcpy(&m, p, 8); memcpy(&se, (const uint8_t *)p + 8, 2);\n"
               "    int e = se & 0x7fff; double s = (se & 0x8000) ? -1.0 : 1.0; if (e == 0 && m == 0) return s * 0.0;\n"
               "    if (e == 0x7fff) return (m << 1) ? NAN : s * INFINITY; return s * ldexp((double)m, e - 16383 - 63); }\n"
               "static inline void DTOX80(void *p, double d) { uint64_t m = 0; uint16_t se = signbit(d) ? 0x8000 : 0; double a = fabs(d);\n"
               "    if (d != d) { m = 0xc000000000000000ull; se |= 0x7fff; } else if (isinf(a)) { m = 0x8000000000000000ull; se |= 0x7fff; }\n"
               "    else if (a != 0) { int e; double f = frexp(a, &e); m = (uint64_t)ldexp(f, 64); se |= (uint16_t)(e - 1 + 16383); }\n"
               "    memcpy(p, &m, 8); memcpy((uint8_t *)p + 8, &se, 2); }\n");
    fprintf(h, "extern uint64_t g_ib; /* guest image base */\nvoid rt_dispatch(Ctx *c, uint64_t target);\nuint64_t rt_rdtsc(void);\nvoid rt_trap(Ctx *c, uint64_t at);\nvoid rt_cpuid(Ctx *c);\n");
    fputs(simd_prelude, h);
    for (size_t i = 0; i < nlifted; ++i) fprintf(h, "void L_%llx(Ctx *c);\n", (unsigned long long)lifted[i]);
    hook_for(0); for (int i = 0; i < nhooks; ++i) fprintf(h, "%s %s(Ctx *c);\n", hook_target[i] ? "int" : "void", hook_name[i]);
    fclose(h);
    uint8_t *patchable = calloc(nlifted, 1); uint64_t *lens = calloc(nlifted, 8);
    int shard = -1; FILE *so = NULL; size_t emitted = 0;
    /* LIFT_SHARD_BYTES=N: also start a new shard once the current one holds N bytes of C (balances compile time
     * and clang's memory: by function count alone one shard got 24 MB and set the whole build's tail). */
    const char *sb_env = getenv("LIFT_SHARD_BYTES");
    const long shard_bytes = sb_env ? atol(sb_env) : 0;
    for (size_t i = 0; i < nlifted; ++i) {
        if (i % (size_t)per == 0 || (shard_bytes > 0 && so && ftell(so) > shard_bytes)) {
            if (so) fclose(so);
            snprintf(path, sizeof(path), "%s/shard_%03d.c", argv[3], ++shard);
            so = fopen(path, "w");
            fprintf(so, "#include \"lifted.h\"\n\n");
        }
        uint64_t st = lifted[i], ln = 0;
        for (size_t k = 0; k < nf; ++k) if (fs[k].s == st) { ln = fs[k].l; g_trunc = fs[k].extra; break; }
        char why[48]; int n = 0;
        decode_fn(st, ln, xs, &n, why, sizeof(why));
        out = so;
        /* LIFT_BIG=N (default 4000): a function of more than N instructions in a file of its own
         * (big_<off>.c): the shards then compile at -O2, the giants as their size allows. */
        static long big = -1; if (big < 0) { const char *b = getenv("LIFT_BIG"); big = b ? atol(b) : 4000; }
        FILE *bigf = NULL;
        if (big > 0 && n > big && !is_variant(st)) {
            char bp[1100]; snprintf(bp, sizeof bp, "%s/big_%llx.c", argv[3], (unsigned long long)st);
            bigf = fopen(bp, "w"); fprintf(bigf, "#include \"lifted.h\"\n\n"); out = bigf;
        }
        if (is_variant(st)) {
            /* v0: the shipped bytes; v1: the variant image with live immediates; L_x picks by g_variant_native */
            g_name_suffix = "__v0";
            if (emit_function(st, xs, n) <= 0) { fprintf(stderr, "emit failed %llx\n", (unsigned long long)st); return 1; }
            uint8_t *keep = img; img = vimg; g_live_on = 1;
            Insn *vx = malloc(sizeof(Insn) * MAX_INSNS); int vn = 0; char vwhy[48];
            if (!decode_fn(st, ln, vx, &vn, vwhy, sizeof(vwhy))) { fprintf(stderr, "variant decode failed %llx: %s\n", (unsigned long long)st, vwhy); return 1; }
            g_name_suffix = "__v1";
            if (emit_function(st, vx, vn) <= 0) { fprintf(stderr, "variant emit failed %llx\n", (unsigned long long)st); return 1; }
            free(vx); img = keep; g_live_on = 0; g_name_suffix = "";
            fprintf(out, "extern unsigned char g_variant_native;\nvoid L_%llx(Ctx *c) { if (g_variant_native) L_%llx__v1(c); else L_%llx__v0(c); }\n\n",
                    (unsigned long long)st, (unsigned long long)st, (unsigned long long)st);
        } else
        if (emit_function(st, xs, n) <= 0) { fprintf(stderr, "emit failed %llx\n", (unsigned long long)st); return 1; }
        if (bigf) { fclose(bigf); out = so; }
        {   /* entry patchable: 13+ bytes and no branch/switch target inside the first 13 bytes */
            int okp = ln >= 13;
            for (int q = 0; q < n && okp; ++q) {
                const Insn *xq = &xs[q]; const int cat = xq->in.meta.category;
                if ((cat == ZYDIS_CATEGORY_COND_BR || cat == ZYDIS_CATEGORY_UNCOND_BR) && xq->ops[0].type == ZYDIS_OPERAND_TYPE_IMMEDIATE) {
                    const uint64_t t = xq->addr + xq->in.length + (uint64_t)xq->ops[0].imm.value.s;
                    if (t > st && t < st + 13) okp = 0;
                }
                if (cat == ZYDIS_CATEGORY_UNCOND_BR && xq->ops[0].type == ZYDIS_OPERAND_TYPE_REGISTER && switch_at(xq->addr)) {
                    const Switch *w = switch_at(xq->addr);
                    for (int e = 0; e < w->entries; ++e) { const uint64_t t = switch_target(w, e); if (t > st && t < st + 13) okp = 0; }
                }
            }
            patchable[i] = (uint8_t)okp; lens[i] = ln;
        }
        ++emitted;
    }
    if (so) fclose(so);
    snprintf(path, sizeof(path), "%s/dispatch.c", argv[3]);
    FILE *d = fopen(path, "w");
    fprintf(d, "#include \"lifted.h\"\ntypedef void (*LiftedFn)(Ctx *);\nconst uint64_t lifted_off[] = {\n");
    for (size_t i = 0; i < nlifted; ++i) fprintf(d, "0x%llxull,\n", (unsigned long long)lifted[i]); /* image offsets */
    fprintf(d, "};\nconst LiftedFn lifted_fn[] = {\n");
    for (size_t i = 0; i < nlifted; ++i) fprintf(d, "L_%llx,\n", (unsigned long long)lifted[i]);
    fprintf(d, "};\nconst unsigned long lifted_count = %zu;\nconst unsigned int lifted_len[] = {\n", nlifted);
    for (size_t i = 0; i < nlifted; ++i) fprintf(d, "%llu,", (unsigned long long)lens[i]);
    fprintf(d, "};\nconst unsigned char lifted_patchable[] = {\n");
    for (size_t i = 0; i < nlifted; ++i) fprintf(d, "%d,", patchable[i]);
    fprintf(d, "};\n");
    fclose(d);
    for (size_t i = 0; i < nf; ++i) {
        uint64_t st = fs[i].s, en = st + fs[i].l;
        for (uint64_t a = st; a < en;) {
            ZydisDecodedInstruction in; ZydisDecodedOperand ops[ZYDIS_MAX_OPERAND_COUNT];
            if (!ZYAN_SUCCESS(ZydisDecoderDecodeFull(&dec, img + a, en - a, &in, ops))) break;
            ++insns_all; a += in.length;
        }
    }
    printf("functions %zu, lifted %zu (%.1f%%), instructions in lifted functions %llu of %llu (%.1f%%), %d shards\n",
           nf, nlifted, 100.0 * nlifted / nf, (unsigned long long)insns_ok, (unsigned long long)insns_all,
           100.0 * insns_ok / insns_all, shard + 1);
    printf("store-releases at locked locations: %llu, immediate-store fences: %llu\n", n_release_stores, n_imm_fences);
    printf("LIFT_TSO: release stores %llu, acquire loads %llu\n", n_tso_st, n_tso_ld);
    for (int a = 0; a < nwhy; ++a) for (int b = a + 1; b < nwhy; ++b) if (whys[b].n > whys[a].n) { Why t = whys[a]; whys[a] = whys[b]; whys[b] = t; }
    printf("not lifted, first blocker:\n");
    for (int a = 0; a < nwhy && a < 300; ++a) printf("  %-24s %ld\n", whys[a].k, whys[a].n);
    return 0;
}
