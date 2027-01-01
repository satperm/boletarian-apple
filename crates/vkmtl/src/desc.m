#import <CommonCrypto/CommonDigest.h>
#import <objc/message.h>
// Descriptor sets (the bindless heap as argument buffers of resource ids, buffer bindings as
// addresses), pipeline layouts, shader modules and compute pipelines.
#import "vkm.h"
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <malloc/malloc.h>

@implementation VkmSetLayout
@end
@implementation VkmSet
@end
@implementation VkmPipeLayout
@end
@implementation VkmShader
@end
static _Atomic long pipes_n[2], pipes_b[2]; // graphics, compute: alive, Metal's count of their bytes
void vkm_free_variants(VkmPipeline *p); // (gfx.m)
@implementation VkmPipeline
- (void)dealloc {
    vkm_free_variants(self);
    int k = self.compute ? 1 : 0;
    if (self.bytes) pipes_n[k]--, pipes_b[k] -= (long)self.bytes;
}
@end

static BOOL is_image_kind(VkDescriptorType t) {
    return t == VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE || t == VK_DESCRIPTOR_TYPE_STORAGE_IMAGE || t == VK_DESCRIPTOR_TYPE_SAMPLER;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateDescriptorSetLayout(VkDevice dv, const VkDescriptorSetLayoutCreateInfo *ci, const VkAllocationCallbacks *a, VkDescriptorSetLayout *out) {
    VKM_POOL
    (void)dv, (void)a;
    NSMutableData *bs = [NSMutableData dataWithLength:sizeof(VkmBinding) * ci->bindingCount];
    VkmBinding *b = bs.mutableBytes;
    BOOL heap = ci->bindingCount > 0;
    for (uint32_t i = 0; i < ci->bindingCount; i++) {
        b[i] = (VkmBinding){ci->pBindings[i].binding, ci->pBindings[i].descriptorType, ci->pBindings[i].descriptorCount};
        // (The heap: image and sampler arrays at bindings 0..2, `rdna::translate::native`.)
        heap &= is_image_kind(b[i].type) && b[i].binding <= 2 && b[i].count > 1;
    }
    VkmSetLayout *l = [VkmSetLayout new];
    l.bindings = bs;
    l.heap = heap;
    *out = VKM_NEW(VkDescriptorSetLayout, l);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyDescriptorSetLayout(VkDevice dv, VkDescriptorSetLayout l, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)dv, (void)a;
    VKM_FREE(l);
}

VKAPI_ATTR void VKAPI_CALL vkm_GetDescriptorSetLayoutSupport(VkDevice dv, const VkDescriptorSetLayoutCreateInfo *ci, VkDescriptorSetLayoutSupport *s) {
    (void)dv, (void)ci;
    s->supported = VK_TRUE;
    for (VkBaseOutStructure *x = (VkBaseOutStructure *)s->pNext; x; x = x->pNext)
        if (x->sType == VK_STRUCTURE_TYPE_DESCRIPTOR_SET_VARIABLE_DESCRIPTOR_COUNT_LAYOUT_SUPPORT)
            ((VkDescriptorSetVariableDescriptorCountLayoutSupport *)x)->maxVariableDescriptorCount = 1u << 20;
}

// Pools hold nothing: sets are objects of their own.
@interface VkmPool : NSObject
@end
@implementation VkmPool
@end

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateDescriptorPool(VkDevice dv, const VkDescriptorPoolCreateInfo *ci, const VkAllocationCallbacks *a, VkDescriptorPool *out) {
    VKM_POOL
    (void)dv, (void)ci, (void)a;
    *out = VKM_NEW(VkDescriptorPool, [VkmPool new]);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyDescriptorPool(VkDevice dv, VkDescriptorPool p, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)dv, (void)a;
    VKM_FREE(p);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_ResetDescriptorPool(VkDevice dv, VkDescriptorPool p, VkDescriptorPoolResetFlags f) {
    VKM_POOL
    (void)dv, (void)p, (void)f;
    VKM_TODO("vkResetDescriptorPool (sets are freed one by one)");
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_AllocateDescriptorSets(VkDevice dv, const VkDescriptorSetAllocateInfo *ai, VkDescriptorSet *out) {
    VKM_POOL
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    const VkDescriptorSetVariableDescriptorCountAllocateInfo *var = NULL;
    for (const VkBaseInStructure *s = ai->pNext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_DESCRIPTOR_SET_VARIABLE_DESCRIPTOR_COUNT_ALLOCATE_INFO) var = (const void *)s;
    for (uint32_t i = 0; i < ai->descriptorSetCount; i++) {
        VkmSetLayout *l = VKM_GET(VkmSetLayout, ai->pSetLayouts[i]);
        VkmSet *s = [VkmSet new];
        s.layout = l;
        s.addrs = [NSMutableDictionary new];
        if (l.heap) {
            s.arrays = [NSMutableDictionary new];
            const VkmBinding *b = l.bindings.bytes;
            uint32_t n = (uint32_t)(l.bindings.length / sizeof(VkmBinding));
            for (uint32_t k = 0; k < n; k++) {
                uint32_t count = b[k].count;
                if (var && k == n - 1 && i < var->descriptorSetCount) count = var->pDescriptorCounts[i];
                id<MTLBuffer> arr = [d.dev newBufferWithLength:(NSUInteger)count * 8 + 8 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
                if (!arr) return VK_ERROR_OUT_OF_DEVICE_MEMORY;
                arr.label = [NSString stringWithFormat:@"heap binding %u", b[k].binding];
                memset(arr.contents, 0, arr.length);
                vkm_resident_add(d, arr);
                s.arrays[@(b[k].binding)] = arr;
            }
        }
        out[i] = VKM_NEW(VkDescriptorSet, s);
    }
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_FreeDescriptorSets(VkDevice dv, VkDescriptorPool p, uint32_t n, const VkDescriptorSet *sets) {
    VKM_POOL
    (void)p;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    for (uint32_t i = 0; i < n; i++) {
        if (!sets[i]) continue;
        VkmSet *s = VKM_GET(VkmSet, sets[i]);
        for (id<MTLBuffer> b in s.arrays.allValues) vkm_resident_remove(d, b);
        VKM_FREE(sets[i]);
    }
    return VK_SUCCESS;
}

static void put_id(VkmSet *s, uint32_t binding, uint32_t elem, uint64_t rid, BOOL sampler) {
    id<MTLBuffer> arr = s.arrays[@(binding)];
    if (!arr && !s.layout.heap) {
        // (A set without a heap: its images and samplers bound by index at the bind.)
        NSMutableDictionary *m = sampler ? s.smps : s.texs;
        if (!m) {
            m = [NSMutableDictionary new];
            if (sampler) s.smps = m;
            else s.texs = m;
        }
        m[@(binding + elem)] = @(rid);
        return;
    }
    if (!arr || (uint64_t)elem * 8 + 8 > arr.length) {
        VKM_TODO("descriptor write past a heap array or to a non-heap image binding");
        return;
    }
    memcpy((char *)arr.contents + (size_t)elem * 8, &rid, 8);
}

VKAPI_ATTR void VKAPI_CALL vkm_UpdateDescriptorSets(VkDevice dv, uint32_t nw, const VkWriteDescriptorSet *w, uint32_t nc, const VkCopyDescriptorSet *c) {
    VKM_POOL
    (void)dv;
    for (uint32_t i = 0; i < nw; i++) {
        VkmSet *s = VKM_GET(VkmSet, w[i].dstSet);
        if (!s.layout.heap) s->flatOk = NO;
        for (uint32_t k = 0; k < w[i].descriptorCount; k++) {
            uint32_t e = w[i].dstArrayElement + k;
            switch (w[i].descriptorType) {
            case VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE:
            case VK_DESCRIPTOR_TYPE_STORAGE_IMAGE: {
                VkImageView v = w[i].pImageInfo[k].imageView;
                MTLResourceID rid = v ? VKM_GET(VkmView, v).tex.gpuResourceID : (MTLResourceID){0};
                uint64_t raw;
                memcpy(&raw, &rid, 8);
                put_id(s, w[i].dstBinding, e, raw, NO);
                break;
            }
            case VK_DESCRIPTOR_TYPE_SAMPLER: {
                VkSampler x = w[i].pImageInfo[k].sampler;
                MTLResourceID rid = x ? VKM_GET(VkmSampler, x).s.gpuResourceID : (MTLResourceID){0};
                uint64_t raw;
                memcpy(&raw, &rid, 8);
                put_id(s, w[i].dstBinding, e, raw, YES);
                break;
            }
            case VK_DESCRIPTOR_TYPE_STORAGE_BUFFER:
            case VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER:
            case VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC:
            case VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC: {
                const VkDescriptorBufferInfo *bi = &w[i].pBufferInfo[k];
                uint64_t addr = bi->buffer ? vkm_buffer_address(VKM_GET(VkmBuffer, bi->buffer)) + bi->offset : 0;
                s.addrs[@(w[i].dstBinding + e)] = @(addr);
                break;
            }
            default:
                VKM_TODO("descriptor type other than images, samplers and buffers");
                break;
            }
        }
    }
    if (nc) VKM_TODO("vkUpdateDescriptorSets copies");
    (void)c;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreatePipelineLayout(VkDevice dv, const VkPipelineLayoutCreateInfo *ci, const VkAllocationCallbacks *a, VkPipelineLayout *out) {
    VKM_POOL
    (void)dv, (void)a;
    NSMutableArray *sets = [NSMutableArray new];
    for (uint32_t i = 0; i < ci->setLayoutCount; i++) {
        if (ci->pSetLayouts[i])
            [sets addObject:VKM_GET(VkmSetLayout, ci->pSetLayouts[i])];
        else
            [sets addObject:[VkmSetLayout new]];
    }
    VkmPipeLayout *l = [VkmPipeLayout new];
    l.sets = sets;
    *out = VKM_NEW(VkPipelineLayout, l);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyPipelineLayout(VkDevice dv, VkPipelineLayout l, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)dv, (void)a;
    VKM_FREE(l);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateShaderModule(VkDevice dv, const VkShaderModuleCreateInfo *ci, const VkAllocationCallbacks *a, VkShaderModule *out) {
    VKM_POOL
    (void)dv, (void)a;
    VkmShader *s = [VkmShader new];
    s.spirv = [NSData dataWithBytes:ci->pCode length:ci->codeSize];
    *out = VKM_NEW(VkShaderModule, s);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyShaderModule(VkDevice dv, VkShaderModule m, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)dv, (void)a;
    VKM_FREE(m);
}

// Pipeline caches: none yet (Metal's own compiler cache; binary archives later).
@interface VkmCache : NSObject
@end
@implementation VkmCache
@end

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreatePipelineCache(VkDevice dv, const VkPipelineCacheCreateInfo *ci, const VkAllocationCallbacks *a, VkPipelineCache *out) {
    VKM_POOL
    (void)dv, (void)ci, (void)a;
    *out = VKM_NEW(VkPipelineCache, [VkmCache new]);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyPipelineCache(VkDevice dv, VkPipelineCache c, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)dv, (void)a;
    VKM_FREE(c);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetPipelineCacheData(VkDevice dv, VkPipelineCache c, size_t *size, void *data) {
    VKM_POOL
    (void)dv, (void)c, (void)data;
    *size = 0;
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_MergePipelineCaches(VkDevice dv, VkPipelineCache dst, uint32_t n, const VkPipelineCache *src) {
    VKM_POOL
    (void)dv, (void)dst, (void)n, (void)src;
    return VK_SUCCESS;
}

// ---------------------------------------------------------------------------------------------
// SPIR-V: specialization constants' values written in as their defaults, the workgroup size.

NSMutableData *vkm_specialize(NSData *spirv, const VkSpecializationInfo *si) {
    NSMutableData *m = [spirv mutableCopy];
    if (!si || !si->mapEntryCount) return m;
    uint32_t *w = m.mutableBytes;
    size_t n = m.length / 4;
    // SpecId decorations: result id -> constant id.
    NSMutableDictionary<NSNumber *, NSNumber *> *ids = [NSMutableDictionary new];
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xFFFF, len = w[i] >> 16;
        if (!len) break;
        if (op == 71 && len >= 4 && w[i + 2] == 1) ids[@(w[i + 1])] = @(w[i + 3]);
        i += len;
    }
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xFFFF, len = w[i] >> 16;
        if (!len) break;
        if (op == 48 || op == 49 || op == 50) {
            NSNumber *cid = ids[@(w[i + 2])];
            for (uint32_t k = 0; cid && k < si->mapEntryCount; k++) {
                const VkSpecializationMapEntry *e = &si->pMapEntries[k];
                if (e->constantID != cid.unsignedIntValue) continue;
                const uint8_t *src = (const uint8_t *)si->pData + e->offset;
                if (op == 50) {
                    memcpy(&w[i + 3], src, e->size < (len - 3) * 4 ? e->size : (len - 3) * 4);
                } else {
                    uint32_t v = 0;
                    memcpy(&v, src, e->size < 4 ? e->size : 4);
                    w[i] = (len << 16) | (v ? 48u : 49u);
                }
            }
        }
        i += len;
    }
    return m;
}

static MTLSize local_size(NSData *spirv) {
    const uint32_t *w = spirv.bytes;
    size_t n = spirv.length / 4;
    NSMutableDictionary<NSNumber *, NSNumber *> *consts = [NSMutableDictionary new];
    MTLSize s = MTLSizeMake(1, 1, 1);
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xFFFF, len = w[i] >> 16;
        if (!len) break;
        if ((op == 43 || op == 50) && len >= 4) consts[@(w[i + 2])] = @(w[i + 3]);
        if (op == 16 && len >= 6 && w[i + 2] == 17) s = MTLSizeMake(w[i + 3], w[i + 4], w[i + 5]);
        if (op == 331 && len >= 6 && w[i + 2] == 38) // OpExecutionModeId LocalSizeId
            s = MTLSizeMake(consts[@(w[i + 3])].unsignedIntValue, consts[@(w[i + 4])].unsignedIntValue, consts[@(w[i + 5])].unsignedIntValue);
        i += len;
    }
    return s;
}

// MSL source of a module (with `crates/msl`'s binding model), or nil and a logged message.
static NSString *msl_make(NSData *spirv, uint32_t flags) {
    char *out = NULL, *err = NULL;
    int rc = ds_spv_to_msl(spirv.bytes, spirv.length / 4, flags | DS_MSL_V4, &out, &err);
    NSString *s = rc == 0 ? [NSString stringWithUTF8String:out] : nil;
    if (rc) vkm_log("vkmtl: SPIR-V to MSL: %s", err ? err : "?");
    ds_msl_free(out);
    ds_msl_free(err);
    return s;
}

// Whether `name` in `t` is only read through its members: never written, its address never taken,
// never handed to another function.
static BOOL only_read(const char *t, const char *name) {
    size_t l = strlen(name);
    for (const char *p = t; (p = strstr(p, name)); p += l) {
        char b = p > t ? p[-1] : ' ', a = p[l];
        if (isalnum((unsigned char)b) || b == '_' || isalnum((unsigned char)a) || a == '_') continue;
        if (b == '&' || a != '.') return NO;
        const char *q = strchr(p, '[');
        int d = 0;
        for (; q && *q && *q != ';'; q++) {
            d += *q == '[' ? 1 : *q == ']' ? -1 : 0;
            if (!d) break;
        }
        if (!q || *q != ']') return NO;
        if (!strncmp(q + 1, " = ", 3)) return NO;
    }
    return YES;
}

// Each ` kc<id> = *(reinterpret_cast<[const ]device ` of `s` made `constant`.
static NSString *ro_loads(NSString *s) {
    static const char CAST[] = " = *(reinterpret_cast<";
    const char *t = s.UTF8String, *from = t;
    size_t n = strlen(t), o = 0;
    char *out = malloc(n + n / 8 + 64); // (`constant` is one longer than `device`, a load over 40)
    for (const char *p = t; (p = strstr(p, " kc"));) {
        const char *q = p + 3;
        while (*q >= '0' && *q <= '9') q++;
        if (q == p + 3 || strncmp(q, CAST, sizeof CAST - 1)) { p += 3; continue; }
        q += sizeof CAST - 1;
        const char *d = strncmp(q, "const ", 6) ? q : q + 6;
        if (strncmp(d, "device ", 7)) { p = q; continue; }
        memcpy(out + o, from, q - from), o += q - from;
        memcpy(out + o, "constant ", 9), o += 9;
        from = p = d + 7;
    }
    if (from == t) { free(out); return s; }
    memcpy(out + o, from, t + n - from), o += t + n - from;
    NSString *r = [[NSString alloc] initWithBytesNoCopy:out length:o encoding:NSUTF8StringEncoding freeWhenDone:YES];
    return r ?: s;
}

// The entry point's declaration in an MSL text and its stage (1: kernel, 2: fragment, 4: vertex; 0: none). (Most pixel shaders
// begin with `[[ early_fragment_tests ]] fragment`: until 2026-12-24 those were taken for vertex programs here.)
static const char *entry_of(const char *t, int *stage) {
    static const char *const word[] = {"\nkernel void main0(", "\n[[ early_fragment_tests ]] fragment ", "\nfragment ", "\nvertex "};
    static const int st[] = {1, 2, 2, 4};
    for (int i = 0; i < 4; i++) {
        const char *m = strstr(t, word[i]);
        if (m) return *stage = st[i], m;
    }
    *stage = 0;
    return NULL;
}

// `VKM_FUSE=<bits>` (default 3): a multiply whose result is only added becomes one operation with the addition (1: kernels,
// 2: fragment programs, 4: vertex programs). The translator marks every float operation NoContraction, and SPIRV-Cross then writes
// `fma(l, r, 0)` and `fma(1, l, r)`: Metal's compiler fuses none of them, 350-490 pairs in a heavy pixel shader, whose code
// is 5-6% smaller fused. Only the fusing is allowed (`contract`), nothing else about the arithmetic. Not for vertex
// programs: two passes over one mesh are to give the same positions. And not for the programs with the title's
// noise (1,096 of 6,029, the particles' most; they have 0.3183099, the hash's factor, to the bit): its hash takes a
// cell corner's number times that factor, plus 0.1, rounded twice for one corner and through a fused multiply and
// an addition for the next, which are the same number from both cells that share the corner. Fused here, the first
// was one bit off in one corner of eight, the hash of it another, and the noise broke at the cells' sides: the
// loading screen's smoke flickered, 20 to 35 puffs a frame lit from elsewhere (2026-12-25; every register of the
// smoke's program is as the interpreter's since, to 2e-4).
static NSString *fuse(NSString *s) {
    static int on = -1;
    if (on < 0) on = getenv("VKM_FUSE") ? atoi(getenv("VKM_FUSE")) : 3;
    if (!on || !s) return s;
    const char *t = s.UTF8String;
    int stage;
    entry_of(t, &stage);
    if (!(on & stage) || strstr(t, "1050868100u") || strstr(t, "0.31830990")) return s;
    static NSString *const from[3] = {@"return fma(l, r, T(0));", @"return fma(T(1), l, r);", @"return fma(T(-1), r, l);"};
    static NSString *const to[3] = {@"return l * r;", @"return l + r;", @"return l - r;"};
    NSMutableString *o = [s mutableCopy];
    for (int i = 0; i < 3; i++) {
        // (The helpers stand at the text's head.)
        NSRange r = [o rangeOfString:from[i] options:NSLiteralSearch range:NSMakeRange(0, MIN(o.length, (NSUInteger)16384))];
        if (r.location != NSNotFound)
            [o replaceCharactersInRange:r withString:[@"\n#pragma METAL fp math_mode(safe)\n#pragma METAL fp contract(fast)\n    " stringByAppendingString:to[i]]];
    }
    return o;
}

// `VKM_REC_CONST=<bits>`: the buffers a program only reads its binding records (slot 0, a fragment
// program's 24) from are declared `constant`, not `device`: Metal's compiler may then load them once,
// ahead of the threads, and need not read them again after each store. 1: kernels; 2: vertex and
// fragment programs; 4: the tables of texture handles (slots 28 to 30) too.
// 8: the loads the translator names `kc<id>` (memory the program only reads, `T::ro_ptrs`) through
// `constant` pointers; 16: the same, in kernels alone; 32: bit 4's tables in vertex and fragment programs.
// 17 by default 2026-12-22 (native 1080p standing 27.80 -> 30.12 FPS), 59 since 2026-12-24: with `VKM_FUSE=3` and
// `VKM_REC_BASE=7` a heavy pixel shader's code is 37% smaller, the start 34.6 -> 37.1 FPS, the first arena 30.2 -> 32.3.
static NSString *rec_const(NSString *s) {
    static int on = -1;
    if (on < 0) on = getenv("VKM_REC_CONST") ? atoi(getenv("VKM_REC_CONST")) : 59;
    if (!on || !s) return s;
    if ((on & 8) || ((on & 16) && strstr(s.UTF8String, "kernel void main0("))) {
        s = ro_loads(s);
    }
    // (The tables all at once, with SPIRV-Cross's wrapper of them: never written by a program.)
    int stage;
    entry_of(s.UTF8String, &stage);
    if (((on & 4) && stage == 1) || ((on & 32) && (stage & 6))) {
        for (NSArray<NSString *> *r in @[@[@"const device spvDescriptor", @"constant spvDescriptor"], @[@"device spvDescriptor", @"constant spvDescriptor"],
                                         @[@"const device void *ptr_", @"constant void *ptr_"], @[@"const device T& operator []", @"constant T& operator []"], @[@"const device T* ptr;", @"constant T* ptr;"]])
            s = [s stringByReplacingOccurrencesOfString:r[0] withString:r[1]];
    }
    const char *t = s.UTF8String, *m = entry_of(t, &stage);
    BOOL cs = stage == 1, fs = stage == 2;
    if (!m || !(on & (cs ? 1 : 2))) return s;
    const char *end = strstr(m, "\n{");
    if (!end) return s;
    NSMutableString *head = [[NSMutableString alloc] initWithBytes:m length:end - m encoding:NSUTF8StringEncoding];
    BOOL any = NO;
    for (int slot = 0; slot < 31; slot++) {
        if (slot != (fs ? 24 : 0)) continue;
        NSRange r = [head rangeOfString:[NSString stringWithFormat:@" [[buffer(%d)]]", slot]];
        if (r.location == NSNotFound) continue;
        NSRange c = [head rangeOfString:@"device " options:NSBackwardsSearch range:NSMakeRange(0, r.location)];
        if (c.location == NSNotFound) continue;
        NSString *decl = [head substringWithRange:NSMakeRange(c.location, r.location - c.location)];
        NSArray<NSString *> *w = [decl componentsSeparatedByString:@"& "];
        if (w.count != 2 || [decl containsString:@","] || !only_read(end, w[1].UTF8String)) continue;
        NSUInteger from = c.location;
        if (from >= 6 && [[head substringWithRange:NSMakeRange(from - 6, 6)] isEqualToString:@"const "]) from -= 6;
        [head replaceCharactersInRange:NSMakeRange(from, c.location + 7 - from) withString:@"constant "];
        any = YES;
    }
    if (!any) return s;
    NSMutableString *o = [[NSMutableString alloc] initWithBytes:t length:m - t encoding:NSUTF8StringEncoding];
    [o appendString:head];
    [o appendString:[NSString stringWithUTF8String:end]];
    return o;
}

// `VKM_REC_BASE=<bits>` (1: kernels, 2: fragment, 4: vertex programs; 16: not dispatches made one; 0: off): the binding records read through one pointer.
// The translator reads dword n of a program's record as `_24._m0[_569._m0 + n]`, `_569._m0` being the record's place in the
// buffer. The sum is 32 bits wide and might wrap, so Metal's compiler computes and widens it again for each of 200-500 reads
// and joins no neighbours. As `rec[n]` from `rec = &_24._m0[_569._m0]` (the same dword: a record never crosses 2^32) heavy
// kernels are 4-8% smaller, pixel shaders 6-7%.
static NSString *rec_base(NSString *s) {
    static int on = -1;
    if (on < 0) on = getenv("VKM_REC_BASE") ? atoi(getenv("VKM_REC_BASE")) : 7;
    if (!on || !s) return s;
    int stage;
    const char *t = s.UTF8String, *m = entry_of(t, &stage);
    const char *body = stage ? strstr(m, "\n{") : NULL, *slot = m ? strstr(m, stage == 2 ? " [[buffer(24)]]" : " [[buffer(0)]]") : NULL;
    if (!(on & stage) || !body || !slot || slot > body) return s;
    // The buffer's declaration, `<space> <type>& <name>`: a structure of nothing but the array of dwords.
    const char *a = slot;
    while (a > m && *a != '(' && *a != ',') a--;
    for (a++; *a == ' '; a++) {}
    char space[24] = "", type[48] = "", name[48] = "", st[96], pre[64];
    if (sscanf(a, "const device %40[A-Za-z0-9_]& %40[A-Za-z0-9_] ", type, name) == 2) strcpy(space, "const device");
    else if (sscanf(a, "device %40[A-Za-z0-9_]& %40[A-Za-z0-9_] ", type, name) == 2) strcpy(space, "device");
    else if (sscanf(a, "constant %40[A-Za-z0-9_]& %40[A-Za-z0-9_] ", type, name) == 2) strcpy(space, "constant");
    else return s;
    snprintf(st, sizeof st, "struct %s\n{\n    uint _m0[1];\n};", type);
    if (!strstr(t, st)) return s;
    snprintf(pre, sizeof pre, "%s._m0[", name);
    size_t pl = strlen(pre);
#define WORD(c) (isalnum((unsigned char)(c)) || (c) == '_')
    // The record's place: the member the first such read adds to.
    char at[64] = "";
    for (const char *p = body; !at[0] && (p = strstr(p, pre)); p += pl) {
        char w[48];
        int k = 0;
        if (!WORD(p[-1]) && sscanf(p + pl, "%40[A-Za-z0-9_]._m0%n", w, &k) == 1 && k && (p[pl + k] == ']' || !strncmp(p + pl + k, " + ", 3)))
            snprintf(at, sizeof at, "%s._m0", w);
    }
    // Dispatches made one (`Spec::batched`): a group's record from a table, `uint _459 = _447 ? (_436._m0 & 2147483647u) : _456;`.
    // (The triangle culling read each of 74 dwords there by a sum of its own.)
    const char *set = body + 2;
    static const char flag[] = "._m0 & 2147483647u) : ";
    for (const char *p = at[0] || stage != 1 || (on & 16) ? NULL : strstr(body, flag); p;) {
        const char *b = p, *z = strchr(p, '\n');
        while (b > body && *b != '\n') b--;
        char w[48], c[48];
        if (z && sscanf(b, "\n    uint %40[A-Za-z0-9_] = %40[A-Za-z0-9_] ? (", w, c) == 2) snprintf(at, sizeof at, "%s", w), set = z;
        break;
    }
    if (!at[0]) return s;
    size_t al = strlen(at);
    // Names given to places in the record (`uint _646 = _569._m0 + 541u;`), set once.
    NSMutableDictionary<NSString *, NSNumber *> *named = [NSMutableDictionary new];
    char def[80];
    snprintf(def, sizeof def, " = %s + ", at);
    for (const char *p = body; (p = strstr(p, def)); p++) {
        const char *b = p;
        while (WORD(b[-1])) b--;
        unsigned n;
        int k = 0;
        if (b == p || strncmp(b - 5, "uint ", 5) || sscanf(p + strlen(def), "%uu;%n", &n, &k) != 1 || !k) continue;
        NSString *w = [[NSString alloc] initWithBytes:b length:p - b encoding:NSUTF8StringEncoding];
        named[w] = named[w] ? @(-1) : @((int)n);
    }
    size_t len = strlen(t), o = 0;
    char *out = malloc(2 * len + 512); // (`vkm_rec[541u]` for `_24._m0[_646]`, at most half as long again)
#define PUT(from, n) (memcpy(out + o, from, n), o += (n))
    const char *from = t;
    PUT(from, set - from);
    from = set;
    // (8: a kernel's dwords as parts of whole vectors; a record starts at a multiple of 256 bytes, `ring_alloc`.)
    BOOL four = (on & 8) && stage == 1;
    o += snprintf(out + o, 200, "\n    %s uint* vkm_rec = &%s%s];", space, pre, at);
    if (four) o += snprintf(out + o, 200, "\n    %s uint4* vkm_rec4 = (%s uint4*)vkm_rec;", space, space);
    for (const char *p = from; (p = strstr(p, pre));) {
        const char *q = p + pl;
        unsigned n = 0;
        int k = 0;
        if (WORD(p[-1])) { p = q; continue; }
        if (!strncmp(q, at, al) && q[al] == ']') k = (int)al + 1;
        else if (!strncmp(q, at, al) && sscanf(q + al, " + %uu]%n", &n, &k) == 1 && k) k += (int)al;
        else {
            const char *z = q;
            while (WORD(*z)) z++;
            NSNumber *v = *z == ']' && z > q ? named[[[NSString alloc] initWithBytes:q length:z - q encoding:NSUTF8StringEncoding]] : nil;
            if (!v || v.intValue < 0) { p = q; continue; }
            n = v.unsignedIntValue, k = (int)(z + 1 - q);
        }
        PUT(from, p - from);
        char r[32];
        int l = four ? snprintf(r, sizeof r, "vkm_rec4[%uu][%u]", n / 4, n % 4) : snprintf(r, sizeof r, "vkm_rec[%uu]", n);
        PUT(r, (size_t)l);
        from = p = q + k;
    }
    PUT(from, t + len - from);
#undef PUT
#undef WORD
    return [[NSString alloc] initWithBytesNoCopy:out length:o encoding:NSUTF8StringEncoding freeWhenDone:YES] ?: s;
}

// `VKM_CVT=0` (a measurement): the conversions as the translator writes them. A float made an integer is 0 for a NaN and held in range
// (`v_cvt_u32_f32`), three operations around each `uint(precise::clamp(f, ..))`: SPIR-V leaves the rest undefined. Apple's GPU
// converts just so by itself (tried on a million values of every exponent, M3 Max, 2026-12-24): pixel shaders 2-3% smaller, kernels 0-3%.
static NSString *cvt(NSString *s) {
    static int on = -1;
    if (on < 0) on = !getenv("VKM_CVT") || atoi(getenv("VKM_CVT"));
    if (!on || !s) return s;
    static const char nan[] = " & 2147483647u) > 2139095040u) ? 0u : ((", clamp[] = "precise::clamp(";
    const char *t = s.UTF8String, *from = t;
    size_t len = strlen(t), o = 0;
    char *out = NULL;
#define WORD(c) (isalnum((unsigned char)(c)) || (c) == '_')
    for (const char *p = t; (p = strstr(p, nan)); p++) {
        // `((<x> & 2147483647u) > 2139095040u) ? 0u : ((<f> >= <top>) ? <max> : uint([int(]precise::clamp(<f>, <lo>, <hi>)[)]))`
        const char *b = p, *f = p + sizeof nan - 1, *e = f;
        while (WORD(b[-1])) b--;
        while (WORD(*e)) e++;
        size_t fl = e - f;
        BOOL sign;
        if (b == p || b[-1] != '(' || b[-2] != '(' || !fl) continue;
        static const char u[] = " >= 4294967296.0) ? 4294967295u : uint(", i[] = " >= 2147483648.0) ? 2147483647u : uint(int(";
        const char *c;
        if (!strncmp(e, u, sizeof u - 1)) sign = NO, c = e + sizeof u - 1;
        else if (!strncmp(e, i, sizeof i - 1)) sign = YES, c = e + sizeof i - 1;
        else continue;
        static const char ue[] = ", 0.0, 4294967040.0)))", ie[] = ", -2147483648.0, 2147483520.0))))";
        const char *tail = sign ? ie : ue;
        if (strncmp(c, clamp, sizeof clamp - 1) || strncmp(c + sizeof clamp - 1, f, fl) || strncmp(c + sizeof clamp - 1 + fl, tail, strlen(tail))) continue;
        if (!out) out = malloc(len + 1);
        memcpy(out + o, from, b - 2 - from), o += b - 2 - from;
        o += sprintf(out + o, sign ? "uint(int(%.*s))" : "uint(%.*s)", (int)fl, f);
        from = c + sizeof clamp - 1 + fl + strlen(tail);
        p = from - 1;
    }
#undef WORD
    if (!out) return s;
    memcpy(out + o, from, t + len - from), o += t + len - from;
    return [[NSString alloc] initWithBytesNoCopy:out length:o encoding:NSUTF8StringEncoding freeWhenDone:YES] ?: s;
}

// `VKM_ROG=0` turns it off: a pixel program that loads and stores images (`access::read_write`) takes its place in
// raster order group 0. The title's G-buffer decals read four or five layers at their own pixel, blend and store
// them, draw over draw in one pass; the console's pixel waves wait for the overlapping ones before them, Apple's run
// beside them and one decal's layer was lost in blocks of 8x4 to 32x32 pixels, others each frame (the pillar's dirt in
// 1-1, the user's find of 25 December 2026; since 24 December, when these programs got faster). A field of an argument
// buffer takes the attribute as `array<T, n>`, not as `T[n]`, and the order holds for what is read through a cast of its
// address (64 full-screen triangles, v = 3 v + i: every pixel wrong without it, none with it, the GPU's time the same).
static NSString *ordered(NSString *s) {
    static int on = -1;
    if (on < 0) on = !(getenv("VKM_ROG") && !strcmp(getenv("VKM_ROG"), "0"));
    if (!on || !s) return s;
    int stage;
    entry_of(s.UTF8String, &stage);
    if (stage != 2 || !strstr(s.UTF8String, "access::read_write>> ")) return s;
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        re = [NSRegularExpression regularExpressionWithPattern:@"^    spvDescriptor<(texture[^\\n;]*access::read_write>)> (m_[0-9]+) \\[\\[id\\(([0-9]+)\\)\\]\\]\\[1\\]" options:NSRegularExpressionAnchorsMatchLines error:nil];
    });
    NSArray<NSTextCheckingResult *> *all = [re matchesInString:s options:0 range:NSMakeRange(0, s.length)];
    if (!all.count) return s;
    NSMutableString *o = [s mutableCopy];
    for (NSTextCheckingResult *r in all.reverseObjectEnumerator) {
        NSString *type = [s substringWithRange:[r rangeAtIndex:1]], *name = [s substringWithRange:[r rangeAtIndex:2]], *at = [s substringWithRange:[r rangeAtIndex:3]];
        [o replaceCharactersInRange:r.range withString:[NSString stringWithFormat:@"    array<%@, 1> %@ [[id(%@), raster_order_group(0)]]", type, name, at]];
        // (`_35 {spvDescriptorSet2.m_35}`: by its address, through the wrapper's constructor of any pointer.)
        NSRegularExpression *use = [NSRegularExpression regularExpressionWithPattern:[NSString stringWithFormat:@"\\{(spvDescriptorSet[0-9]+\\.%@)\\}", name] options:0 error:nil];
        [use replaceMatchesInString:o options:0 range:NSMakeRange(0, o.length) withTemplate:@"{&$1}"];
    }
    return o;
}

// SPIR-V to MSL, through the MSL kept across runs (`cache.m`).
// (`VKM_TG_HINT=1`, a test: a kernel declares its workgroup's size as its largest threadgroup,
// `max_total_threads_per_threadgroup`, so Metal's compiler may give each thread more registers.
// Slower: the GPU 55 ms a flip against 48 at 1080p (2026-12-19), fewer threads resident to hide
// the translated programs' memory waits. Off by default.)
NSString *vkm_msl(NSData *spirv, uint32_t flags) {
    NSString *s = ordered(cvt(rec_base(fuse(rec_const(vkm_msl_cached(spirv, flags, msl_make))))));
    static int hint = -1;
    if (hint < 0) hint = getenv("VKM_TG_HINT") && !strcmp(getenv("VKM_TG_HINT"), "1");
    if (s && hint && [s rangeOfString:@"kernel void main0("].location != NSNotFound) {
        MTLSize l = local_size(spirv);
        NSUInteger t = l.width * l.height * l.depth;
        if (t > 0 && t <= 1024)
            s = [s stringByReplacingOccurrencesOfString:@"kernel void main0(" withString:[NSString stringWithFormat:@"[[max_total_threads_per_threadgroup(%lu)]] kernel void main0(", (unsigned long)t]];
    }
    return s;
}

// `VKM_SALT=<name>` (a measurement): the programs' entries renamed by it, so that neither Metal's own
// cache nor the metallib store knows any of them: a first start on this machine, again.
static NSString *salted(void) {
    static NSString *v;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *e = getenv("VKM_SALT");
        v = e && *e ? [@"main0_" stringByAppendingString:@(e)] : @"main0";
    });
    return v;
}
NSString *vkm_entry(void) { return salted(); }

static __thread BOOL lib_kept; // the last library was in the store (`vkm_prepare_library`)

id<MTLLibrary> vkm_library(VkmDevice *d, NSString *src) {
    if (salted().length > 5) src = [src stringByReplacingOccurrencesOfString:@" main0(" withString:[NSString stringWithFormat:@" %@(", salted()]];
    MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
    ld.source = src;
    MTLCompileOptions *o = [MTLCompileOptions new];
    o.languageVersion = MTLLanguageVersion4_0;
    // (`VKM_MATH=safe|relaxed|fast`: the math mode. Relaxed by default since 2026-12-17: the
    // standing bench 21.0 FPS against 19.3 with safe (the GPU sets the pace there), gameplay's
    // frames as with safe. `safe` is IEEE, as the interpreter the translation is checked against.)
    static int mode = -1;
    if (mode < 0) {
        const char *m = getenv("VKM_MATH");
        mode = m && !strcmp(m, "fast") ? 2 : m && !strcmp(m, "safe") ? 0 : 1;
    }
    o.mathMode = mode == 2 ? MTLMathModeFast : mode == 1 ? MTLMathModeRelaxed : MTLMathModeSafe;
    // (`VKM_MATHFN=precise|fast`: the built-in functions' precision, sin, cos, exp, log and the
    // like; Metal's default is fast.)
    static int fn = -1;
    if (fn < 0) {
        const char *m = getenv("VKM_MATHFN");
        fn = m && !strcmp(m, "precise") ? 1 : 0;
    }
    o.mathFloatingPointFunctions = fn ? MTLMathFloatingPointFunctionsPrecise : MTLMathFloatingPointFunctionsFast;
    ld.options = o;
    // (Kept compiled ahead, `metallib.m`: the same options as the compiler's flags.)
    static char *const math_flags[3] = {"-fmetal-math-mode=safe", "-fmetal-math-mode=relaxed", "-fmetal-math-mode=fast"};
    static char *const fn_flags[2] = {"-fmetal-math-fp32-functions=fast", "-fmetal-math-fp32-functions=precise"};
    static char *const *flag_sets[3][2];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (int m = 0; m < 3; m++)
            for (int f = 0; f < 2; f++) {
                char **v = calloc(4, sizeof *v);
                v[0] = "-std=metal4.0", v[1] = math_flags[m], v[2] = fn_flags[f];
                flag_sets[m][f] = v;
            }
    });
    char opts[32];
    snprintf(opts, sizeof opts, "4.0 m%d f%d", mode, fn);
    NSString *name = nil;
    id<MTLLibrary> kept = vkm_metallib_load(d.dev, src, opts, &name);
    lib_kept = kept != nil;
    if (kept || (kept = vkm_metallib_build(d.dev, src, name, flag_sets[mode][fn]))) {
        kept.label = name; // (the pipelines' key in the archives' index, `pipe_key`)
        return kept;
    }
    NSError *e = nil;
    id<MTLLibrary> lib = [d.compiler newLibraryWithDescriptor:ld error:&e];
    if (!lib) vkm_log("vkmtl: MSL compile: %s", e.localizedDescription.UTF8String);
    else lib.label = name, vkm_metallib_make(src, name, flag_sets[mode][fn]);
    if (lib) vkm_metallib_keep(lib, name); //~
    return lib;
}

// Compute pipeline hints (from WinMac's measured set; tests, all off by default):
// VKM_FWD_PROGRESS=1|2 (macOS 27 forwardProgressUsage: weak|simd), VKM_CONTENTION=1 (contentionRelief none),
// VKM_REQ_TPG=1 (requiredThreadsPerThreadgroup = the kernel's workgroup size, when it is known).
static int vkm_env_int(const char *n) {
    const char *e = getenv(n);
    return e ? atoi(e) : 0;
}
int vkm_req_tpg(void) {
    static int v = -1;
    if (v < 0) v = vkm_env_int("VKM_REQ_TPG");
    return v;
}
static void vkm_compute_hints(MTL4ComputePipelineDescriptor *pd, MTLSize local) {
    static int fwd = -1, cr = -1;
    if (fwd < 0) fwd = vkm_env_int("VKM_FWD_PROGRESS"), cr = vkm_env_int("VKM_CONTENTION");
    if (vkm_req_tpg() && local.width && local.height && local.depth && local.width * local.height * local.depth <= 1024 &&
        [pd respondsToSelector:@selector(setRequiredThreadsPerThreadgroup:)])
        pd.requiredThreadsPerThreadgroup = local;
    if (fwd && [pd respondsToSelector:@selector(setForwardProgressUsage:)])
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(pd, @selector(setForwardProgressUsage:), (NSInteger)fwd);
    if (cr && [pd respondsToSelector:@selector(setContentionRelief:)])
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(pd, @selector(setContentionRelief:), (NSInteger)cr);
}

id<MTLComputePipelineState> vkm_compute_state(VkmDevice *d, id<MTLLibrary> lib, NSString *entry) {
    return vkm_compute_state_sized(d, lib, entry, MTLSizeMake(0, 0, 0));
}

static __thread uint64_t label_hash; // (`VKM_LABEL`)
id<MTLComputePipelineState> vkm_compute_state_sized(VkmDevice *d, id<MTLLibrary> lib, NSString *entry, MTLSize local) {
    MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
    fd.library = lib;
    fd.name = entry;
    MTL4ComputePipelineDescriptor *pd = [MTL4ComputePipelineDescriptor new];
    pd.computeFunctionDescriptor = fd;
    vkm_compute_hints(pd, local);
    if (label_hash) pd.label = [NSString stringWithFormat:@"cs%016llx", label_hash];
    NSError *e = nil;
    id<MTLComputePipelineState> p = vkm_make_compute(d, pd, &e);
    if (!p) vkm_log("vkmtl: compute pipeline: %s", e.localizedDescription.UTF8String);
    return p;
}

static _Atomic long cps_shared;
static NSData *lib_key(NSString *src);
static id<MTLLibrary> library_of(VkmDevice *d, NSString *src, NSData *key);

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateComputePipelines(VkDevice dv, VkPipelineCache cache, uint32_t n, const VkComputePipelineCreateInfo *ci, const VkAllocationCallbacks *a, VkPipeline *out) {
    VKM_POOL
    (void)cache, (void)a;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkResult r = VK_SUCCESS;
    for (uint32_t i = 0; i < n; i++) {
        @autoreleasepool {
            out[i] = VK_NULL_HANDLE;
            VkmShader *sh = VKM_GET(VkmShader, ci[i].stage.module);
            double t_all = vkm_now_ms();
            vkm_t_msl = vkm_t_lib = 0;
            NSData *spirv = vkm_specialize(sh.spirv, ci[i].stage.pSpecializationInfo);
            // (Programs of the same MSL share one pipeline state; the library is not even loaded then.)
            double tl = vkm_now_ms();
            // (Its library by the SPIR-V's hash where it is known, no text made: cache.m.)
            const BOOL named = vkm_names_on();
            uint64_t nk[2];
            NSString *nm = nil;
            if (named) vkm_text_key(spirv, 0, NULL, nk), nm = vkm_name_get(nk);
            id<MTLComputePipelineState> ps = nil;
            id<MTLLibrary> lib = nil;
            NSData *key = [nm dataUsingEncoding:NSUTF8StringEncoding];
            if (key) {
                @synchronized(d.libs) {
                    ps = [d.cps objectForKey:key];
                }
                if (!ps && !(lib = vkm_library_named(d, nm))) key = nil;
            }
            NSString *src = key ? nil : vkm_msl(spirv, 0);
            vkm_t_msl += vkm_now_ms() - tl;
            tl = vkm_now_ms();
            if (!key && src) {
                static NSMutableDictionary<NSData *, NSString *> *called; // (a shared state's library's name)
                key = lib_key(src);
                @synchronized(d.libs) {
                    ps = [d.cps objectForKey:key];
                    if (ps) nm = called[key];
                }
                if (!ps) {
                    lib = library_of(d, src, key);
                    nm = lib.label;
                    if (nm.length) @synchronized(d.libs) {
                            if (!called) called = [NSMutableDictionary new];
                            called[key] = nm;
                        }
                }
                if (named && nm.length) vkm_name_put(nk, nm);
            }
            if (ps) cps_shared++;
            vkm_t_lib += vkm_now_ms() - tl;
            double tp = vkm_now_ms();
            if (getenv("VKM_LABEL")) {
                unsigned long long h = 1469598103934665603ull;
                const unsigned char *b = spirv.bytes;
                for (NSUInteger k = 0; k < spirv.length; k++) h = (h ^ b[k]) * 1099511628211ull;
                label_hash = h, ps = nil;
                if (!lib && key) lib = library_of(d, src, key);
            }
            if (lib && !ps) {
                ps = vkm_compute_state_sized(d, lib, vkm_entry(), local_size(spirv));
                if (ps) @synchronized(d.libs) {
                        [d.cps setObject:ps forKey:key];
                    }
            }
            vkm_pipe_times(YES, vkm_t_msl, vkm_t_lib, vkm_now_ms() - tp, vkm_now_ms() - t_all);
            if (!ps) {
                r = VK_ERROR_UNKNOWN;
                continue;
            }
            VkmPipeline *p = [VkmPipeline new];
            p.compute = YES;
            {
                static _Atomic uint32_t next_cid;
                p.cid = ++next_cid;
            }
            p.cps = ps;
            {
                unsigned long long h = 1469598103934665603ull;
                const unsigned char *b = spirv.bytes;
                for (NSUInteger k = 0; k < spirv.length; k++) h = (h ^ b[k]) * 1099511628211ull;
                p.name = [NSString stringWithFormat:@"cs%016llx", h];
            }
            if (getenv("VKM_LIVE")) vkm_log("vkmtl: compute pipeline %u: %s", p.cid, p.name.UTF8String);
            // (`VKM_ALT_DIR=<dir>`, diagnosis: `<dir>/<name>.metal`, `<name>.2.metal` and so on are the program's other
            // texts, as `VKM_CS_DIR` writes them; `native set alt 1` runs the first in the program's place, 0 the
            // program, 2 each in turn, a frame each: forms measured in one run, `VKM_PROF=alt`.)
            const char *alt = getenv("VKM_ALT_DIR");
            for (int k = 1; alt && k < 9; k++) {
                NSString *f = k == 1 ? [NSString stringWithFormat:@"%s/%@.metal", alt, p.name] : [NSString stringWithFormat:@"%s/%@.%d.metal", alt, p.name, k];
                NSString *other = [NSString stringWithContentsOfFile:f encoding:NSUTF8StringEncoding error:nil];
                // (Or its SPIR-V, `DS_NATIVE_ALT_SPV`.)
                NSData *words = other || k > 1 ? nil : [NSData dataWithContentsOfFile:[NSString stringWithFormat:@"%s/%@.spv", alt, p.name]];
                if (words) other = vkm_msl(words, 0);
                if (words && getenv("VKM_CS_DIR")) [other writeToFile:[NSString stringWithFormat:@"%s/%@.other.metal", getenv("VKM_CS_DIR"), p.name] atomically:NO encoding:NSUTF8StringEncoding error:nil];
                if (!other) break;
                id<MTLLibrary> l = library_of(d, other, lib_key(other));
                id<MTLComputePipelineState> o = l ? vkm_compute_state_sized(d, l, vkm_entry(), local_size(spirv)) : nil;
                vkm_log("vkmtl: %s: its other text %d %s", p.name.UTF8String, k, o ? "ready" : "does not compile");
                p.alts = [(p.alts ?: @[]) arrayByAddingObject:o ?: ps];
            }
            const char *sd = getenv("VKM_CS_DIR");
            if (sd) [vkm_msl(spirv, 0) writeToFile:[NSString stringWithFormat:@"%s/%@.metal", sd, p.name] atomically:NO encoding:NSUTF8StringEncoding error:nil];
            // (Beside them `index.tsv`: each kernel's name and its SPIR-V's bytes, to find the program
            // among `DS_NATIVE_SPV_DUMP`'s files by size.)
            if (sd) {
                static dispatch_once_t once;
                static FILE *f;
                dispatch_once(&once, ^{ f = fopen([NSString stringWithFormat:@"%s/index.tsv", sd].UTF8String, "w"); });
                if (f) { fprintf(f, "%s\t%lu\n", p.name.UTF8String, (unsigned long)sh.spirv.length); fflush(f); }
            }
            p.local = local_size(spirv);
            vkm_pipe_count(p);
            out[i] = VKM_NEW(VkPipeline, p);
        }
    }
    return r;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyPipeline(VkDevice dv, VkPipeline p, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)dv, (void)a;
    VKM_FREE(p);
}

// Milliseconds of a monotonic clock.
double vkm_now_ms(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

// This thread's pipeline's time so far in SPIR-V to MSL and MSL to libraries.
__thread double vkm_t_msl, vkm_t_lib;

// The pipelines' making, by stage (SPIR-V to MSL, MSL to libraries, the pipeline), summed and
// logged every 100 of a kind and for each one past 100 ms: where a pipeline's wait goes.
void vkm_pipe_times(BOOL compute, double msl, double lib, double pipe, double all) {
    static _Atomic uint64_t n[2];
    static double s[2][4]; // (made on the pipeline workers: sums unlocked, a report)
    int k = compute ? 1 : 0;
    s[k][0] += msl, s[k][1] += lib, s[k][2] += pipe, s[k][3] += all;
    uint64_t c = ++n[k];
    const char *what = compute ? "compute" : "graphics";
    if (all > 100) vkm_log("vkmtl: a slow %s pipeline: %.0f ms (MSL %.0f, libraries %.0f, pipeline %.0f)", what, all, msl, lib, pipe);
    if (c % 100 == 0) vkm_log("vkmtl: %llu %s pipelines made: %.0f ms in all (MSL %.0f, libraries %.0f, pipelines %.0f)", (unsigned long long)c, what, s[k][3], s[k][0], s[k][1], s[k][2]);
}

// A library from MSL, by its source: made once a device.
// (The libraries keyed by their source's SHA-256, not the source: the sources as keys held
// ~28,000 strings, 2.2 GB, 2026-12-20.)
static NSData *lib_key(NSString *src) {
    unsigned char h[CC_SHA256_DIGEST_LENGTH];
    @autoreleasepool {
        NSData *t = [src dataUsingEncoding:NSUTF8StringEncoding];
        CC_SHA256(t.bytes, (CC_LONG)t.length, h);
    }
    return [[NSData alloc] initWithBytes:h length:sizeof h];
}

// A made pipeline needs its libraries no more, and one in the metallib store is loaded again in ~0.2 ms: such a
// library is held by the last LIBS_HELD only (one stage goes into several pipelines made close together). One the
// store has not is held for good: Metal's front end takes up to a second. `VKM_LIBS_KEEP=1`: all held, as before.
#define LIBS_HELD 256
static _Atomic long libs_n;
static void lib_hold(VkmDevice *d, NSData *key, id<MTLLibrary> lib, BOOL kept) {
    static __strong id last[LIBS_HELD];
    static unsigned at;
    static NSMutableArray *held;
    static int all = -1;
    @synchronized(d.libs) {
        if (all < 0) all = getenv("VKM_LIBS_KEEP") && !strcmp(getenv("VKM_LIBS_KEEP"), "1");
        if (!held) held = [NSMutableArray new];
        if (all || !kept) [held addObject:lib], libs_n = (long)held.count;
        else last[at++ % LIBS_HELD] = lib;
        [d.libs setObject:lib forKey:key];
    }
}

static id<MTLLibrary> library_of(VkmDevice *d, NSString *src, NSData *key) {
    @synchronized(d.libs) {
        id<MTLLibrary> l = [d.libs objectForKey:key];
        if (l) return l;
    }
    lib_kept = NO;
    id<MTLLibrary> lib = vkm_library(d, src);
    if (lib) lib_hold(d, key, lib, lib_kept);
    return lib;
}

id<MTLLibrary> vkm_source_library(VkmDevice *d, NSString *src) { return library_of(d, src, lib_key(src)); }

// The library the store calls `name` (cache.m's names), or nil.
id<MTLLibrary> vkm_library_named(VkmDevice *d, NSString *name) {
    NSData *key = [name dataUsingEncoding:NSUTF8StringEncoding];
    @synchronized(d.libs) {
        id<MTLLibrary> l = [d.libs objectForKey:key];
        if (l) return l;
    }
    id<MTLLibrary> lib = vkm_metallib_named(d.dev, name);
    if (lib) {
        lib.label = name;
        lib_hold(d, key, lib, YES);
    }
    return lib;
}

// Metal's count of a pipeline's size, for the report.
void vkm_pipe_count(VkmPipeline *p) {
    id<MTLAllocation> s = p.compute ? (id<MTLAllocation>)p.cps : (id<MTLAllocation>)p.rps;
    p.bytes = s.allocatedSize ?: 1;
    int k = p.compute ? 1 : 0;
    pipes_n[k]++, pipes_b[k] += (long)p.bytes;
}

// Who holds this layer's memory, a line every 30 s (`wsi.m`, at a present). "graphics" is the kernel's own count of
// Metal's memory in the footprint, malloc the C heap's (Metal's objects; Rust's memory is mimalloc's, in neither).
_Atomic long vkm_mem_cmds, vkm_mem_allocs, vkm_mem_rings;
extern _Atomic long vkm_mem_renewed, vkm_mem_idled; // (cmd.m)
extern _Atomic long vkm_mem_ghosts, vkm_mem_ghost_b, vkm_dead_n; // (mem.m)
void vkm_dead_images(char *o, size_t n);
void vkm_mem_report(VkmDevice *d) {
    static double next;
    double now = vkm_now_ms();
    if (now < next) return;
    next = now + 30000;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        task_vm_info_data_t vi;
        mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) != KERN_SUCCESS) return;
        malloc_statistics_t ms;
        malloc_zone_statistics(NULL, &ms);
        const double M = 1048576;
        vkm_log("vkmtl: memory: footprint %.0f MiB (graphics %.0f, compressed %.0f), Metal's count %.0f; malloc %.0f in use of %.0f held; "
                "graphics pipelines %ld, %.0f MiB; compute %ld, %.0f MiB (%ld shared a state); libraries held for good %ld; "
                "command buffers %ld, allocators %.0f MiB (%ld made anew, %ld given up idle), upload rings %.0f MiB; heaps freed and still held by something %ld, %.0f MiB",
                vi.phys_footprint / M, vi.ledger_tag_graphics_footprint / M, vi.compressed / M, d.dev.currentAllocatedSize / M, ms.size_in_use / M, ms.size_allocated / M,
                (long)pipes_n[0], pipes_b[0] / M, (long)pipes_n[1], pipes_b[1] / M, (long)cps_shared, (long)libs_n,
                (long)vkm_mem_cmds, vkm_mem_allocs / M, (long)vkm_mem_renewed, (long)vkm_mem_idled, vkm_mem_rings / M, (long)vkm_mem_ghosts, vkm_mem_ghost_b / M);
        extern _Atomic long vkm_rps_shared; vkm_log("vkmtl: memory: %ld graphics pipelines are a state made before (counted above all the same)", (long)vkm_rps_shared); //~
        char dead[800];
        vkm_dead_images(dead, sizeof dead);
        vkm_log("vkmtl: memory: %ld images destroyed and not gone; %s", (long)vkm_dead_n, dead);
        vkm_log("vkmtl: memory: the residency set holds %.0f MiB in %lu; the GPU's limit %.0f MiB", d.residency.allocatedSize / M, (unsigned long)d.residency.allocationCount, d.dev.recommendedMaxWorkingSetSize / M); //~
        // (`VKM_MEM_LIST=1`, diagnosis: the residency set's allocations by kind, label and size.)
        if (!getenv("VKM_MEM_LIST")) return;
        NSMutableDictionary<NSString *, NSNumber *> *sum = [NSMutableDictionary new], *num = [NSMutableDictionary new];
        uint64_t all = 0;
        for (id<MTLAllocation> x in d.residency.allAllocations) {
            uint64_t b = x.allocatedSize;
            all += b;
            NSString *k;
            if ([x conformsToProtocol:@protocol(MTLHeap)])
                k = [NSString stringWithFormat:@"heap %@ %.1fM%s%@", ((id<MTLHeap>)x).storageMode == MTLStorageModeShared ? @"shared" : @"private", ((id<MTLHeap>)x).size / M, ((id<MTLHeap>)x).label ? " " : "", ((id<MTLHeap>)x).label ?: @""];
            else if ([x conformsToProtocol:@protocol(MTLTexture)])
                k = [NSString stringWithFormat:@"texture %lux%lux%lu f%lu", (unsigned long)((id<MTLTexture>)x).width, (unsigned long)((id<MTLTexture>)x).height, (unsigned long)((id<MTLTexture>)x).arrayLength, (unsigned long)((id<MTLTexture>)x).pixelFormat];
            else
                k = [NSString stringWithFormat:@"buffer '%@' %.1fM", ((id<MTLBuffer>)x).label ?: @"", ((id<MTLBuffer>)x).length / M];
            sum[k] = @(sum[k].unsignedLongLongValue + b), num[k] = @(num[k].intValue + 1);
        }
        NSMutableString *o = [NSMutableString string];
        NSArray *ks = [sum keysSortedByValueUsingComparator:^(NSNumber *a, NSNumber *b) { return [b compare:a]; }];
        for (NSUInteger i = 0; i < ks.count && i < 60; i++) [o appendFormat:@"; %@ x%@ = %.0f", ks[i], num[ks[i]], sum[ks[i]].doubleValue / M];
        vkm_log("vkmtl: memory list: the residency set holds %.0f MiB in %lu%s", all / M, (unsigned long)d.residency.allocationCount, o.UTF8String);
    });
}

// A stage's library put into the metallib store, for a preparation (`DS_NATIVE_PREPARE`): nothing of it
// stays in memory. 0: it failed; 1: kept already; 2: made. (A vertex stage whose outputs are filled
// up to a pixel stage's inputs, `pad_outputs`, is another text and is not met here.)
int vkm_prepare_library(VkDevice dv, const uint32_t *code, size_t words, uint32_t flags) {
    @autoreleasepool {
        VkmDevice *d = VKM_GET(VkmDevice, dv);
        NSData *spirv = [NSData dataWithBytes:code length:words * 4];
        uint64_t nk[2];
        if (vkm_names_on()) {
            vkm_text_key(spirv, flags, NULL, nk);
            NSString *nm = vkm_name_get(nk);
            if (nm && vkm_library_named(d, nm)) return 1;
        }
        NSString *src = vkm_msl(spirv, flags);
        if (!src) return 0;
        lib_kept = NO;
        id<MTLLibrary> lib = vkm_library(d, src);
        if (lib.label.length && vkm_names_on()) vkm_name_put(nk, lib.label);
        return !lib ? 0 : lib_kept ? 1 : 2;
    }
}

id<MTLLibrary> vkm_module_library(VkmDevice *d, NSData *spirv, uint32_t flags) {
    double t = vkm_now_ms();
    NSString *src = vkm_msl(spirv, flags);
    vkm_t_msl += vkm_now_ms() - t;
    t = vkm_now_ms();
    id<MTLLibrary> lib = src ? vkm_source_library(d, src) : nil;
    vkm_t_lib += vkm_now_ms() - t;
    return lib;
}

// vkCmdFillBuffer's word pattern (Metal's fill takes a byte).
static NSString *const FILL_SRC = @"#include <metal_stdlib>\nusing namespace metal;\n"
                                   "struct P { ulong at; uint words; uint value; };\n"
                                   "kernel void fill32(constant P& p [[buffer(0)]], uint i [[thread_position_in_grid]])\n"
                                   "{ if (i < p.words) reinterpret_cast<device uint*>(p.at)[i] = p.value; }\n";

// Indirect draws' arguments copied into Metal's form: the ones past the count zeroed, a rect
// list's vertex count and start doubled (`DS_MSL_RECT`).
static NSString *const FIXUP_SRC = @"#include <metal_stdlib>\nusing namespace metal;\n"
                                    "struct P { ulong src; ulong cnt; ulong dst; uint stride; uint max; uint words; uint rect; };\n"
                                    "kernel void fixup(constant P& p [[buffer(0)]], uint i [[thread_position_in_grid]])\n"
                                    "{ if (i >= p.max) return;\n"
                                    "  uint n = p.cnt ? *reinterpret_cast<device uint*>(p.cnt) : p.max;\n"
                                    "  device uint* s = reinterpret_cast<device uint*>(p.src + ulong(i) * p.stride);\n"
                                    "  device uint* d = reinterpret_cast<device uint*>(p.dst + ulong(i) * p.words * 4);\n"
                                    "  for (uint k = 0; k < p.words; k++) d[k] = i < n ? s[k] : 0u;\n"
                                    "  if (p.rect && i < n) { d[0] *= 2u; d[2] *= 2u; } }\n";

// Single texels written with one value (the executor's stores to some texels of an image, one
// copy region a texel: a blit each in Metal, 16,200 a movie frame took ~29 ms): their
// coordinates (x | y << 16) in a list.
static NSString *const TEXELS_SRC = @"#include <metal_stdlib>\nusing namespace metal;\n"
                                     "struct P { ulong list; uint n; uint pad; uint4 v; texture2d<uint, access::write> t; };\n"
                                     "kernel void texels(constant P& p [[buffer(0)]], uint i [[thread_position_in_grid]])\n"
                                     "{ if (i >= p.n) return; uint c = reinterpret_cast<device uint*>(p.list)[i];\n"
                                     "  p.t.write(p.v, uint2(c & 0xffffu, c >> 16)); }\n";

void vkm_fill_init(VkmDevice *d) {
    d.libs = [NSMapTable strongToWeakObjectsMapTable];
    d.cps = [NSMapTable strongToWeakObjectsMapTable];
    d.dss = [NSMutableDictionary new];
    d.clears = [NSMutableDictionary new];
    id<MTLLibrary> lib = vkm_library(d, FILL_SRC);
    if (lib) d.fill32 = vkm_compute_state(d, lib, @"fill32");
    lib = vkm_library(d, FIXUP_SRC);
    if (lib) d.fixup = vkm_compute_state(d, lib, @"fixup");
    lib = vkm_library(d, TEXELS_SRC);
    if (lib) d.texels = vkm_compute_state(d, lib, @"texels");
    NSMutableArray *cl = [NSMutableArray new];
    for (NSString *t in @[ @"float", @"uint", @"int" ]) {
        NSString *src = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\nstruct P { %@4 v; texture2d<%@, access::write> t; };\n"
                                                    "kernel void clear(constant P& p [[buffer(0)]], uint2 i [[thread_position_in_grid]]) { p.t.write(p.v, i); }\n", t, t];
        id<MTLLibrary> l = vkm_library(d, src);
        id<MTLComputePipelineState> s = l ? vkm_compute_state(d, l, @"clear") : nil;
        if (s) [cl addObject:s];
    }
    if (cl.count == 3) d.clearKs = cl;
}

// What the kernel did for this process's memory so far: pages taken out of the compressor, and all page faults. (The
// first takes the map's lock for reading: not on a thread that must not wait.)
void vkm_paging(uint64_t out[2]) {
    task_vm_info_data_t vi;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    memset(&vi, 0, sizeof vi);
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS) out[0] = (uint64_t)(uint32_t)vi.decompressions;
    task_events_info_data_t ev;
    n = TASK_EVENTS_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_EVENTS_INFO, (task_info_t)&ev, &n) == KERN_SUCCESS) out[1] = (uint64_t)(uint32_t)ev.faults;
}
