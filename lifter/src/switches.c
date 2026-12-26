/* SPDX-License-Identifier: GPL-3.0-or-later
 * The switch tables of the game's image, for liftall's LIFT_SWITCHES: clang's x86-64 form
 *   cmp idx, N ; ja default        (or jae: N entries)
 *   lea base, [rip + table]
 *   movsxd dst, dword [base + idx*4]
 *   add dst, base
 *   jmp dst
 * Each function of funcs.txt decoded linearly; a match whose every target lies in the code is kept.
 * usage: switches image.bin funcs.txt code.txt > switches.txt   ("jmp table entries 0 0", hex/dec/hex) */
#include <Zydis.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

static uint8_t *img; static size_t size;
static uint64_t cs[16], ce[16]; static int nc;
static int in_code(uint64_t a) { for (int i = 0; i < nc; ++i) if (a >= cs[i] && a < ce[i]) return 1; return 0; }
static ZydisRegister wide(ZydisRegister r) { return ZydisRegisterGetLargestEnclosing(ZYDIS_MACHINE_MODE_LONG_64, r); }

int main(int argc, char **argv) {
    if (argc < 4) return 2;
    FILE *f = fopen(argv[1], "rb"); fseek(f, 0, SEEK_END); size = ftell(f); fseek(f, 0, SEEK_SET);
    img = malloc(size); if (fread(img, 1, size, f) != size) return 1; fclose(f);
    FILE *c = fopen(argv[3], "r"); unsigned long long s, l; char line[256];
    while (c && fgets(line, sizeof line, c)) if (sscanf(line, "%llx %llx", &s, &l) == 2 && nc < 16) { cs[nc] = s; ce[nc++] = s + l; }
    ZydisDecoder dec; ZydisDecoderInit(&dec, ZYDIS_MACHINE_MODE_LONG_64, ZYDIS_STACK_WIDTH_64);
    FILE *fl = fopen(argv[2], "r"); long found = 0, seen = 0;
    enum { W = 32 };
    while (fgets(line, sizeof line, fl)) {
        if (sscanf(line, "%llx %llx", &s, &l) != 2 || !in_code(s)) continue;
        ZydisDecodedInstruction ins[W]; ZydisDecodedOperand ops[W][ZYDIS_MAX_OPERAND_COUNT]; uint64_t at[W]; int k = 0;
        static uint64_t leav[ZYDIS_REGISTER_MAX_VALUE + 1]; static uint64_t slotv[0x800]; memset(slotv, 0, sizeof slotv); static uint64_t hist[ZYDIS_REGISTER_MAX_VALUE + 1][8]; static int nh[ZYDIS_REGISTER_MAX_VALUE + 1]; memset(nh, 0, sizeof nh); memset(leav, 0, sizeof leav); /* a register's value when its last write was lea [rip+x] */
        for (uint64_t a = s; a < s + l && a < size;) {
            ZydisDecodedInstruction in; ZydisDecodedOperand op[ZYDIS_MAX_OPERAND_COUNT];
            if (!ZYAN_SUCCESS(ZydisDecoderDecodeFull(&dec, img + a, 15, &in, op))) break;
            int slot = k % W; ins[slot] = in; memcpy(ops[slot], op, sizeof op); at[slot] = a; ++k;
            /* the registers this instruction writes: no longer a known table (unless it is the lea) */
            for (int oi = 0; oi < in.operand_count; ++oi)
                if (op[oi].type == ZYDIS_OPERAND_TYPE_REGISTER && (op[oi].actions & ZYDIS_OPERAND_ACTION_MASK_WRITE)) leav[wide(op[oi].reg.value)] = 0;
            /* spills: [rbp/rsp + disp] slots keep a table value (64-bit moves only) */
            if (in.mnemonic == ZYDIS_MNEMONIC_MOV && op[0].size == 64) {
                const ZydisDecodedOperand *m = op[0].type == ZYDIS_OPERAND_TYPE_MEMORY ? &op[0] : op[1].type == ZYDIS_OPERAND_TYPE_MEMORY ? &op[1] : NULL;
                if (m && (m->mem.base == ZYDIS_REGISTER_RBP || m->mem.base == ZYDIS_REGISTER_RSP) && m->mem.index == ZYDIS_REGISTER_NONE) {
                    const int key = (int)((m->mem.disp.value & 0x3ff) | (m->mem.base == ZYDIS_REGISTER_RSP ? 0x400 : 0));
                    if (m == &op[0] && op[1].type == ZYDIS_OPERAND_TYPE_REGISTER) slotv[key] = leav[wide(op[1].reg.value)];
                    else if (m == &op[1] && op[0].type == ZYDIS_OPERAND_TYPE_REGISTER) leav[wide(op[0].reg.value)] = slotv[key];
                }
            }
            if (in.mnemonic == ZYDIS_MNEMONIC_MOV && op[0].type == ZYDIS_OPERAND_TYPE_REGISTER && op[1].type == ZYDIS_OPERAND_TYPE_REGISTER && op[0].size == 64)
                leav[wide(op[0].reg.value)] = leav[wide(op[1].reg.value)]; /* (a copy keeps the value; the write above cleared it first) */
            if (in.mnemonic == ZYDIS_MNEMONIC_LEA && op[1].mem.base == ZYDIS_REGISTER_RIP && op[1].mem.index == ZYDIS_REGISTER_NONE)
            { leav[wide(op[0].reg.value)] = a + in.length + (uint64_t)op[1].mem.disp.value;
              const ZydisRegister hr = wide(op[0].reg.value); hist[hr][nh[hr]++ % 8] = leav[hr]; }
            if (in.mnemonic == ZYDIS_MNEMONIC_JMP && op[0].type == ZYDIS_OPERAND_TYPE_REGISTER) {
                ++seen;
                const ZydisRegister dst = wide(op[0].reg.value);
                ZydisRegister base = ZYDIS_REGISTER_NONE, idx = ZYDIS_REGISTER_NONE; uint64_t table = 0; int n = -1, ok = 0;
                for (int b = 1; b < W && b < k; ++b) {
                    const int q = (k - 1 - b) % W; const ZydisDecodedInstruction *p = &ins[q]; const ZydisDecodedOperand *po = ops[q];
                    /* add dst, other: the table base is one of the two, the loaded offset the other */
                    static ZydisRegister other; static int swapped;
                    if (!ok && p->mnemonic == ZYDIS_MNEMONIC_ADD && po[0].type == ZYDIS_OPERAND_TYPE_REGISTER && wide(po[0].reg.value) == dst &&
                        po[1].type == ZYDIS_OPERAND_TYPE_REGISTER) { other = wide(po[1].reg.value); ok = 1; continue; }
                    if (ok == 1 && p->mnemonic == ZYDIS_MNEMONIC_MOVSXD && po[1].type == ZYDIS_OPERAND_TYPE_MEMORY && po[1].mem.scale == 4 && po[1].mem.disp.value == 0) {
                        const ZydisRegister ld = wide(po[0].reg.value), mb = wide(po[1].mem.base);
                        if (ld == dst && (mb == other || mb == dst)) { base = other; swapped = 0; } /* movsxd dst, [other+i*4] (or [dst+i*4], dst a copy): add's other the base */
                        else if (ld == other && mb == dst) { base = dst; swapped = 1; }       /* movsxd other, [dst+i*4]: dst the base */
                        else continue;
                        (void)swapped; idx = wide(po[1].mem.index); ok = 2; continue; }
                    if (ok >= 2 && !table && p->mnemonic == ZYDIS_MNEMONIC_LEA && wide(po[0].reg.value) == base && po[1].mem.base == ZYDIS_REGISTER_RIP) {
                        table = at[q] + p->length + (uint64_t)po[1].mem.disp.value; ok = 3; continue; }
                    if (ok >= 2 && n < 0 && (p->mnemonic == ZYDIS_MNEMONIC_JNBE || p->mnemonic == ZYDIS_MNEMONIC_JNB)) {
                        /* its cmp: before it, past instructions that leave the flags (mov, movzx, movsx, lea) */
                        for (int b2 = b + 1; b2 < W && b2 < k && b2 <= b + 7; ++b2) {
                            const int q2 = (k - 1 - b2) % W; const ZydisDecodedInstruction *cmp = &ins[q2]; const ZydisDecodedOperand *co = ops[q2];
                            if (cmp->mnemonic == ZYDIS_MNEMONIC_CMP) {
                                if (co[0].type == ZYDIS_OPERAND_TYPE_REGISTER && co[1].type == ZYDIS_OPERAND_TYPE_IMMEDIATE)
                                    n = (int)co[1].imm.value.u + (p->mnemonic == ZYDIS_MNEMONIC_JNBE ? 1 : 0);
                                break;
                            }
                            if (cmp->mnemonic != ZYDIS_MNEMONIC_MOV && cmp->mnemonic != ZYDIS_MNEMONIC_MOVZX && cmp->mnemonic != ZYDIS_MNEMONIC_MOVSX &&
                                cmp->mnemonic != ZYDIS_MNEMONIC_MOVSXD && cmp->mnemonic != ZYDIS_MNEMONIC_LEA) break;
                        }
                        continue;
                    }
                    if (ok >= 2 && n < 0 && p->mnemonic == ZYDIS_MNEMONIC_AND && po[0].type == ZYDIS_OPERAND_TYPE_REGISTER && wide(po[0].reg.value) == idx &&
                        po[1].type == ZYDIS_OPERAND_TYPE_IMMEDIATE && po[1].imm.value.u < 4096) { n = (int)po[1].imm.value.u + 1; continue; }
                    if (ok == 3 && n > 0) break;
                }
                /* (the table base loaded earlier: the base register's lea, still its value) */
                /* candidates: the value flow's (the base's last lea), the window's lea; the first whose targets all lie in the code */
                /* the value flow's, the window's lea, then the base register's other lea values in this function (another path's) */
                uint64_t cands[10] = { ok >= 2 ? leav[base] : 0, table }; int ncand = 2;
                if (ok >= 2) for (int h = 0; h < 8 && h < nh[base]; ++h) cands[ncand++] = hist[base][(nh[base] - 1 - h) % 8];
                if (ok >= 2) for (int h = 0; h < ncand; ++h) if (cands[h]) ok = 3;
                /* (no bound found: the entries while their targets stay in this function) */
                if (ok == 3 && n < 0) {
                    int e = 0; const uint64_t tb = cands[0] ? cands[0] : cands[1];
                    for (; tb && e < 1024 && tb + 4ull * (e + 1) <= size; ++e) {
                        int32_t r; memcpy(&r, img + tb + 4ull * e, 4); const uint64_t t = tb + (uint64_t)(int64_t)r;
                        if (t < s || t >= s + l + 0x1000) break;
                    }
                    if (e > 0) n = e;
                }
                if (getenv("SW_MISS") && !(ok == 3 && n > 0)) {
                    for (int b = 3; b >= 1; --b) if (b < k) fprintf(stderr, "%s ", ZydisMnemonicGetString(ins[(k - 1 - b) % W].mnemonic));
                    fprintf(stderr, "| ok%d\n", ok);
                }
                int good = 0;
                for (int ci = 0; ci < ncand && !good && ok == 3 && n > 0 && n < 4096; ++ci) {
                    table = cands[ci]; if (!table || table + 4ull * n > size) continue;
                    good = 1;
                    for (int e = 0; e < n && good; ++e) { int32_t r; memcpy(&r, img + table + 4ull * e, 4); const uint64_t t = table + (uint64_t)(int64_t)r; good = in_code(t) && t >= s && t < s + l + 0x1000; }
                }
                if (ok == 3 && n > 0 && n < 4096) {
                    if (!good && getenv("SW_MISS")) fprintf(stderr, "bad targets %llx table %llx n %d\n", (unsigned long long)a, (unsigned long long)table, n);
                    if (good) { printf("%llx %llx %d 0 0\n", (unsigned long long)a, (unsigned long long)table, n); ++found; }
                }
            }
            a += in.length;
        }
    }
    fprintf(stderr, "switches: %ld of %ld register jumps\n", found, seen);
    return 0;
}
