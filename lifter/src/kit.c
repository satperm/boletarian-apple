/* SPDX-License-Identifier: GPL-3.0-or-later
 * The small steps of build_from_game.sh, in C so that the player's Mac needs nothing but the app:
 *   kit merge <functions_extra.txt> <funcs.txt> <out>   the function list for the lifter
 *   kit fix <fixups.txt> <file.c>...                     the title's own faults mended in the lifted C
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { unsigned long long s, l; } Fn;
static int by_start(const void *a, const void *b) {
    const Fn *x = a, *y = b;
    if (x->s != y->s) return x->s < y->s ? -1 : 1;
    return x->l > y->l ? -1 : x->l < y->l; /* the longest of one start first */
}

/* The runtime's list (unwind tables, entries, exports) and ours, a start once with its longest length. A function of
 * unknown length runs to the next start, 64 KiB at most, and is marked (the lifter stops after its last ret or jmp). */
static int merge(const char *extra, const char *funcs, const char *out) {
    size_t n = 0, cap = 1 << 19;
    Fn *f = malloc(cap * sizeof *f);
    const char *in[2] = { funcs, extra };
    for (int i = 0; i < 2; i++) {
        FILE *h = fopen(in[i], "r");
        if (!h) { fprintf(stderr, "kit: no %s\n", in[i]); return 1; }
        char line[256];
        while (fgets(line, sizeof line, h)) {
            Fn x;
            if (line[0] == '#' || sscanf(line, "%llx %llx", &x.s, &x.l) != 2) continue;
            if (n == cap) f = realloc(f, (cap *= 2) * sizeof *f);
            f[n++] = x;
        }
        fclose(h);
    }
    qsort(f, n, sizeof *f, by_start);
    size_t m = 0;
    for (size_t i = 0; i < n; i++) if (!m || f[m - 1].s != f[i].s) f[m++] = f[i];
    FILE *o = fopen(out, "w");
    if (!o) return 1;
    for (size_t i = 0; i < m; i++) {
        if (f[i].l) { fprintf(o, "%llx %llx\n", f[i].s, f[i].l); continue; }
        unsigned long long next = i + 1 < m ? f[i + 1].s : f[i].s + 0x10000, l = next - f[i].s;
        fprintf(o, "%llx %llx 1\n", f[i].s, l < 0x10000 ? l : 0x10000);
    }
    printf("functions %zu\n", m);
    return fclose(o) != 0;
}

static char *slurp(const char *path, size_t *len) {
    FILE *h = fopen(path, "r");
    if (!h) return NULL;
    fseek(h, 0, SEEK_END); long n = ftell(h); rewind(h);
    char *b = malloc((size_t)n + 1);
    *len = fread(b, 1, (size_t)n, h); b[*len] = 0;
    fclose(h);
    return b;
}

/* fixups.txt, a line each: "rename <hex>": the lifted function L_<hex> becomes L_<hex>_lifted (rt/native_libc.c has the
 * one that runs); "skip <label> <case> <to> <test>": at the label, when the byte flags of the think in rbx pass the test,
 * go on at <to> (rt/native_libc.c, ds_think_skip). Every line must fit exactly once over all the files. */
static int fix(const char *table, int nfiles, char **files) {
    char line[512], find[128], find2[128], put[512];
    static int hits[256], skips[4096]; int total = 0;
    char *rows[256]; int nrows = 0;
    FILE *t = fopen(table, "r");
    if (!t) return 1;
    while (fgets(line, sizeof line, t) && nrows < 256) { line[strcspn(line, "\n")] = 0; if (line[0] && line[0] != '#') rows[nrows++] = strdup(line); }
    fclose(t);
    for (int k = 0; k < nfiles; k++) {
        size_t len; char *b = slurp(files[k], &len);
        if (!b) { fprintf(stderr, "kit: no %s\n", files[k]); return 1; }
        int changed = 0;
        for (int r = 0; r < nrows; r++) {
            char addr[32], label[32], to[32], test[64]; int kase;
            if (sscanf(rows[r], "rename %31s", addr) == 1) {
                snprintf(find, sizeof find, "\nvoid L_%s(Ctx *c) {", addr);
                snprintf(put, sizeof put, "\nvoid L_%s_lifted(Ctx *c) {", addr);
            } else if (sscanf(rows[r], "skip %31s %d %31s %63[^\n]", label, &kase, to, test) == 4) {
                snprintf(find, sizeof find, "\n%s:;\n", label);
                snprintf(put, sizeof put, "\n%s:;\n    if ((*(volatile u8u *)(uintptr_t)(0x24ull + R_rbx) %s) { ds_think_skip(%d); goto %s; }\n", label, test, kase, to);
            } else { fprintf(stderr, "kit: what is '%s'?\n", rows[r]); return 1; }
            char *p = strstr(b, find);
            if (!p) continue;
            if (strstr(p + 1, find)) { fprintf(stderr, "kit: '%s' fits twice\n", rows[r]); return 1; }
            if (put[1] != 'v') {
                snprintf(find2, sizeof find2, "\n%s:;\n", to);
                if (!strstr(b, find2)) { fprintf(stderr, "kit: no %s\n", to); return 1; }
                skips[k] = 1;
            }
            size_t fl = strlen(find), pl = strlen(put), at = (size_t)(p - b);
            char *q = malloc(len + pl - fl + 1);
            memcpy(q, b, at); memcpy(q + at, put, pl); memcpy(q + at + pl, p + fl, len - at - fl + 1);
            free(b); b = q; len += pl - fl; changed = 1; hits[r]++; total++;
        }
        if (changed) {
            FILE *o = fopen(files[k], "w");
            if (!o) return 1;
            const char *inc = "#include \"lifted.h\"\n";
            if (skips[k]) {
                if (strncmp(b, inc, strlen(inc))) { fprintf(stderr, "kit: %s begins otherwise\n", files[k]); return 1; }
                fprintf(o, "%svoid ds_think_skip(int k);\n%s", inc, b + strlen(inc));
            } else fwrite(b, 1, len, o);
            if (fclose(o)) return 1;
        }
        free(b);
    }
    for (int r = 0; r < nrows; r++) if (hits[r] != 1) { fprintf(stderr, "kit: '%s' fits %d times\n", rows[r], hits[r]); return 1; }
    printf("fixups %d\n", total);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 5 && !strcmp(argv[1], "merge")) return merge(argv[2], argv[3], argv[4]);
    if (argc >= 4 && !strcmp(argv[1], "fix")) return fix(argv[2], argc - 3, argv + 3);
    fprintf(stderr, "usage: kit merge <extra> <funcs> <out> | kit fix <fixups> <file.c>...\n");
    return 2;
}
