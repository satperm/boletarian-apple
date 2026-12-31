#include <objc/runtime.h>
#include <sys/stat.h>
// Graphics: pipelines (vertex and fragment stages through `msl`, a rect list's geometry stage as
// the vertex stage's 6-vertex form), rendering instances as MTL4 render passes encoded at
// vkCmdEndRendering, the dynamic state, draws (indirect count by a compute rewrite before the
// pass), depth/stencil clears inside a pass.
#import "cmd.h"
#import <os/lock.h>
#include <ctype.h>

// ---------------------------------------------------------------------------------------------
// Pipelines.

static MTLBlendFactor blend_factor(VkBlendFactor f) {
    switch (f) {
    case VK_BLEND_FACTOR_ZERO: return MTLBlendFactorZero;
    case VK_BLEND_FACTOR_ONE: return MTLBlendFactorOne;
    case VK_BLEND_FACTOR_SRC_COLOR: return MTLBlendFactorSourceColor;
    case VK_BLEND_FACTOR_ONE_MINUS_SRC_COLOR: return MTLBlendFactorOneMinusSourceColor;
    case VK_BLEND_FACTOR_DST_COLOR: return MTLBlendFactorDestinationColor;
    case VK_BLEND_FACTOR_ONE_MINUS_DST_COLOR: return MTLBlendFactorOneMinusDestinationColor;
    case VK_BLEND_FACTOR_SRC_ALPHA: return MTLBlendFactorSourceAlpha;
    case VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA: return MTLBlendFactorOneMinusSourceAlpha;
    case VK_BLEND_FACTOR_DST_ALPHA: return MTLBlendFactorDestinationAlpha;
    case VK_BLEND_FACTOR_ONE_MINUS_DST_ALPHA: return MTLBlendFactorOneMinusDestinationAlpha;
    case VK_BLEND_FACTOR_CONSTANT_COLOR: return MTLBlendFactorBlendColor;
    case VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_COLOR: return MTLBlendFactorOneMinusBlendColor;
    case VK_BLEND_FACTOR_CONSTANT_ALPHA: return MTLBlendFactorBlendAlpha;
    case VK_BLEND_FACTOR_ONE_MINUS_CONSTANT_ALPHA: return MTLBlendFactorOneMinusBlendAlpha;
    case VK_BLEND_FACTOR_SRC_ALPHA_SATURATE: return MTLBlendFactorSourceAlphaSaturated;
    case VK_BLEND_FACTOR_SRC1_COLOR: return MTLBlendFactorSource1Color;
    case VK_BLEND_FACTOR_ONE_MINUS_SRC1_COLOR: return MTLBlendFactorOneMinusSource1Color;
    case VK_BLEND_FACTOR_SRC1_ALPHA: return MTLBlendFactorSource1Alpha;
    case VK_BLEND_FACTOR_ONE_MINUS_SRC1_ALPHA: return MTLBlendFactorOneMinusSource1Alpha;
    default: return MTLBlendFactorOne;
    }
}

static MTLBlendOperation blend_op(VkBlendOp o) {
    switch (o) {
    case VK_BLEND_OP_SUBTRACT: return MTLBlendOperationSubtract;
    case VK_BLEND_OP_REVERSE_SUBTRACT: return MTLBlendOperationReverseSubtract;
    case VK_BLEND_OP_MIN: return MTLBlendOperationMin;
    case VK_BLEND_OP_MAX: return MTLBlendOperationMax;
    default: return MTLBlendOperationAdd;
    }
}

static MTLColorWriteMask write_mask(VkColorComponentFlags m) {
    MTLColorWriteMask w = MTLColorWriteMaskNone;
    if (m & VK_COLOR_COMPONENT_R_BIT) w |= MTLColorWriteMaskRed;
    if (m & VK_COLOR_COMPONENT_G_BIT) w |= MTLColorWriteMaskGreen;
    if (m & VK_COLOR_COMPONENT_B_BIT) w |= MTLColorWriteMaskBlue;
    if (m & VK_COLOR_COMPONENT_A_BIT) w |= MTLColorWriteMaskAlpha;
    return w;
}

static MTL4FunctionDescriptor *fn(id<MTLLibrary> lib, NSString *name) {
    MTL4LibraryFunctionDescriptor *f = [MTL4LibraryFunctionDescriptor new];
    f.library = lib;
    f.name = name;
    return f;
}

static BOOL topology_points(VkPrimitiveTopology t) { return t == VK_PRIMITIVE_TOPOLOGY_POINT_LIST; }
static BOOL topology_lines(VkPrimitiveTopology t) { return t == VK_PRIMITIVE_TOPOLOGY_LINE_LIST || t == VK_PRIMITIVE_TOPOLOGY_LINE_STRIP; }

// An MSL scalar or vector type's base and width ("float3": "float", 3).
static NSString *type_base(NSString *t, int *w) {
    NSUInteger i = t.length;
    while (i > 0 && isdigit([t characterAtIndex:i - 1])) i--;
    *w = i < t.length ? [t substringFromIndex:i].intValue : 1;
    return [t substringToIndex:i];
}

static int width(NSString *t) {
    int w;
    type_base(t, &w);
    return w;
}

// `e`, of type `from`, as type `to`: the width cut or padded with zeros, then the base type
// converted (float and half) or its bits taken (between the integers and floats of one size).
static NSString *convert(NSString *to, NSString *from, NSString *e) {
    int wt, wf;
    NSString *bt = type_base(to, &wt), *bf = type_base(from, &wf);
    NSString *v = e;
    if (wt < wf) v = wt == 1 ? [NSString stringWithFormat:@"%@.x", e] : [NSString stringWithFormat:@"%@.%@", e, [@"xyzw" substringToIndex:wt]];
    else if (wt > wf) {
        NSMutableString *z = [NSMutableString new];
        for (int k = wf; k < wt; k++) [z appendFormat:@", %@(0)", bf];
        v = [NSString stringWithFormat:@"%@%d(%@%@)", bf, wt, e, z];
    }
    NSString *mid = wt == 1 ? bf : [NSString stringWithFormat:@"%@%d", bf, wt];
    if ([bt isEqualToString:bf]) return v;
    BOOL small = [bt isEqualToString:@"half"] || [bt hasPrefix:@"short"] || [bt hasPrefix:@"ushort"];
    BOOL smallf = [bf isEqualToString:@"half"] || [bf hasPrefix:@"short"] || [bf hasPrefix:@"ushort"];
    if (small == smallf) return [NSString stringWithFormat:@"as_type<%@>(%@(%@))", to, mid, v];
    return [NSString stringWithFormat:@"%@(%@)", to, v];
}

// The fragment stage's inputs the vertex stage does not write, added to the vertex stage's
// outputs as zeros (Metal refuses the pair; Vulkan leaves them undefined, and the rect list's
// geometry stage writes zeros there): the padded source, or nil when nothing is missing.
static NSString *pad_outputs(NSString *vsrc, NSString *fsrc) {
    NSRange in = [fsrc rangeOfString:@"struct main0_in\n{\n"];
    NSRange out = [vsrc rangeOfString:@"struct main0_out\n{\n"];
    if (in.location == NSNotFound || out.location == NSNotFound) return nil;
    NSRange inEnd = [fsrc rangeOfString:@"};" options:0 range:NSMakeRange(in.location, fsrc.length - in.location)];
    NSRange outEnd = [vsrc rangeOfString:@"};" options:0 range:NSMakeRange(out.location, vsrc.length - out.location)];
    NSString *ins = [fsrc substringWithRange:NSMakeRange(in.location, inEnd.location - in.location)];
    NSString *outs = [vsrc substringWithRange:NSMakeRange(out.location, outEnd.location - out.location)];
    NSMutableString *add = [NSMutableString new];
    NSMutableArray<NSArray<NSString *> *> *moved = [NSMutableArray new];
    NSMutableString *sets = [NSMutableString new];
    for (NSString *line in [ins componentsSeparatedByString:@"\n"]) {
        NSRange u = [line rangeOfString:@"[[user(locn"];
        if (u.location == NSNotFound) continue;
        NSRange close = [line rangeOfString:@")" options:0 range:NSMakeRange(u.location, line.length - u.location)];
        if (close.location == NSNotFound) continue;
        NSString *loc = [line substringWithRange:NSMakeRange(u.location + 2, close.location + 1 - u.location - 2)]; // user(locnN)
        NSString *decl = [[line substringToIndex:u.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSRange sp = [decl rangeOfString:@" " options:NSBackwardsSearch];
        if (sp.location == NSNotFound) continue;
        NSString *type = [decl substringToIndex:sp.location];
        // (Per-vertex inputs, `vertex_value<T>`: the vertex stage writes a T there.)
        if ([type hasPrefix:@"vertex_value<"] && [type hasSuffix:@">"]) type = [type substringWithRange:NSMakeRange(13, type.length - 14)];
        if ([type containsString:@"<"]) continue;
        NSString *n = [loc substringWithRange:NSMakeRange(9, loc.length - 10)];
        // (A flat per-vertex attribute's halves, `crates/msl`'s `patch_per_vertex`: location
        // 64+2L+h the half h of each component of the vertex stage's location L, as a float.)
        // (... and at 128+L its raw bits, flat.)
        // (... and at 320+L its value as it is, interpolated: a location read flat and interpolated
        // both, `rdna`'s `interp_per_vertex`.)
        if (n.intValue >= 320 || (n.intValue >= 128 && n.intValue < 192)) {
            int L = n.intValue - (n.intValue >= 320 ? 320 : 128);
            NSRange src = [outs rangeOfString:[NSString stringWithFormat:@"[[user(locn%d)]]", L]];
            NSString *expr = [NSString stringWithFormat:@"%@(0)", type];
            if (src.location != NSNotFound) {
                NSRange ls = [outs rangeOfString:@"\n" options:NSBackwardsSearch range:NSMakeRange(0, src.location)];
                NSString *vdecl = [[outs substringWithRange:NSMakeRange(ls.location + 1, src.location - ls.location - 1)] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                NSRange vsp = [vdecl rangeOfString:@" " options:NSBackwardsSearch];
                if (vsp.location != NSNotFound) expr = convert(type, [vdecl substringToIndex:vsp.location], [NSString stringWithFormat:@"out.%@", [vdecl substringFromIndex:vsp.location + 1]]);
            }
            [add appendFormat:@"    %@ ds_pad%@ [[%@]];\n", type, n, loc];
            [sets appendFormat:@"        out.ds_pad%@ = %@;\n", n, expr];
            continue;
        }
        if (n.intValue >= 64) {
            // (... and at 192+4L+b its byte b as a number, `rdna`'s `pv_part`.)
            bool bytes = n.intValue >= 192;
            int L = bytes ? (n.intValue - 192) / 4 : (n.intValue - 64) / 2, h = bytes ? (n.intValue - 192) & 3 : (n.intValue - 64) & 1;
            NSRange src = [outs rangeOfString:[NSString stringWithFormat:@"[[user(locn%d)]]", L]];
            NSString *expr = [NSString stringWithFormat:@"%@(0)", type];
            if (src.location != NSNotFound) {
                NSRange ls = [outs rangeOfString:@"\n" options:NSBackwardsSearch range:NSMakeRange(0, src.location)];
                NSString *vdecl = [[outs substringWithRange:NSMakeRange(ls.location + 1, src.location - ls.location - 1)] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                NSRange vsp = [vdecl rangeOfString:@" " options:NSBackwardsSearch];
                if (vsp.location != NSNotFound) {
                    NSString *vtype = [vdecl substringToIndex:vsp.location], *vname = [vdecl substringFromIndex:vsp.location + 1];
                    int want = width(type), have = width(vtype);
                    NSMutableArray<NSString *> *cs = [NSMutableArray new];
                    for (int c = 0; c < want; c++) {
                        if (c >= have) { [cs addObject:@"0.0"]; continue; }
                        NSString *comp = have == 1 ? [NSString stringWithFormat:@"out.%@", vname] : [NSString stringWithFormat:@"out.%@.%c", vname, "xyzw"[c]];
                        [cs addObject:bytes ? [NSString stringWithFormat:@"float((as_type<uint>(%@) >> %du) & 255u)", comp, 8 * h] : [NSString stringWithFormat:@"float(as_type<half2>(%@)[%d])", comp, h]];
                    }
                    expr = [NSString stringWithFormat:@"%@(%@)", type, [cs componentsJoinedByString:@", "]];
                }
            }
            [add appendFormat:@"    %@ ds_pad%@ [[%@]];\n", type, n, loc];
            [sets appendFormat:@"        out.ds_pad%@ = %@;\n", n, expr];
            continue;
        }
        NSString *attr = [NSString stringWithFormat:@"[[%@", loc];
        NSRange have = [outs rangeOfString:attr];
        if (have.location == NSNotFound) {
            [add appendFormat:@"    %@ ds_pad%@ [[%@]];\n", type, n, loc];
            continue;
        }
        // (Written with another type: the vertex stage's member moved to a location of its own,
        // one of the fragment stage's type in its place, set from it at every return.)
        NSRange ls = [outs rangeOfString:@"\n" options:NSBackwardsSearch range:NSMakeRange(0, have.location)];
        NSString *vdecl = [[outs substringWithRange:NSMakeRange(ls.location + 1, have.location - ls.location - 1)] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSRange vsp = [vdecl rangeOfString:@" " options:NSBackwardsSearch];
        if (vsp.location == NSNotFound) continue;
        NSString *vtype = [vdecl substringToIndex:vsp.location], *vname = [vdecl substringFromIndex:vsp.location + 1];
        if ([vtype isEqualToString:type]) continue;
        [moved addObject:@[ attr, [NSString stringWithFormat:@"[[user(ds_moved%@", n], [NSString stringWithFormat:@"        out.ds_pad%@ = %@;\n", n, convert(type, vtype, [NSString stringWithFormat:@"out.%@", vname])] ]];
        [add appendFormat:@"    %@ ds_pad%@ [[%@]];\n", type, n, loc];
    }
    if (!add.length) return nil;
    NSMutableString *r = [vsrc mutableCopy];
    [r insertString:add atIndex:outEnd.location];
    for (NSArray<NSString *> *m in moved) {
        NSRange at = [r rangeOfString:m[0] options:0 range:NSMakeRange(out.location, outEnd.location - out.location)];
        if (at.location != NSNotFound) [r replaceCharactersInRange:at withString:m[1]];
    }
    for (NSArray<NSString *> *m in moved) [sets appendString:m[2]];
    if (sets.length) {
        NSRange main = [r rangeOfString:@" main0("];
        NSUInteger from = main.location == NSNotFound ? 0 : main.location;
        for (;;) {
            NSRange ret = [r rangeOfString:@"return out;" options:0 range:NSMakeRange(from, r.length - from)];
            if (ret.location == NSNotFound) break;
            NSString *block = [NSString stringWithFormat:@"{\n%@        return out; }", sets];
            [r replaceCharactersInRange:ret withString:block];
            from = ret.location + block.length;
        }
    }
    return r;
}

static unsigned long long src_hash(NSString *s) {
    unsigned long long h = 1469598103934665603ull;
    for (const char *p = s.UTF8String; *p; p++) h = (h ^ (unsigned char)*p) * 1099511628211ull;
    return h;
}

#include <mach/mach_time.h>

// Whether a module reads BuiltIn DrawIndex (OpDecorate <id> BuiltIn 4426).
static BOOL reads_draw_index(NSData *spirv) {
    const uint32_t *w = spirv.bytes;
    size_t n = spirv.length / 4;
    for (size_t i = 5; i < n;) {
        uint32_t op = w[i] & 0xFFFF, len = w[i] >> 16;
        if (!len) break;
        if (op == 71 && len >= 4 && i + 3 < n && w[i + 2] == 11 && w[i + 3] == 4426) return YES;
        i += len;
    }
    return NO;
}

// The push constants' word holding the draw's index in a multi-draw (`crates/msl`'s
// `patch_draw_index`); the executor's push constants take 128 of the 256 bytes.
#define VKM_DRAW_ID_WORD 63

static void set_draw_id(VkmCmd *c, uint32_t id) {
    uint32_t cur;
    memcpy(&cur, c->push + VKM_DRAW_ID_WORD * 4, 4);
    if (cur == id) return;
    memcpy(c->push + VKM_DRAW_ID_WORD * 4, &id, 4);
    c->pushDirty = YES;
}

#define getenv_int(name) ({ static int v_ = -1; if (v_ < 0) v_ = getenv(name) ? atoi(getenv(name)) : 0; v_; })

// ---------------------------------------------------------------------------------------------
// Passes joined.
//
// The renderer gives a pass the attachments its draws write, so a run of draws of which some
// write one target more (the G-buffer's fifth colour and its sixth, 2026-12-23: ~55 passes a
// frame before the Tower Knight) is as many passes, each loading and storing every target of the
// whole screen. A pass is encoded only when something else comes (compute, a copy, a barrier, the
// command buffer's end); the passes that follow it at once, with the same targets but for those
// one of them lacks, become one pass with all of them. A Metal pipeline must name every
// attachment of its pass: the draws of a pass without one get their pipeline's variant, with that
// attachment's format and nothing written to it, made in the background: until it is there the
// passes stay apart. `VKM_JOIN=0` turns it off.

static int join_on(void) {
    static int v = -1;
    if (v < 0) v = !(getenv("VKM_JOIN") && !strcmp(getenv("VKM_JOIN"), "0"));
    return v;
}

typedef struct VkmVariant {
    struct VkmVariant *next;
    uint16_t fmts[8];
    _Atomic(void *) rps; // retained; NULL while it is made (or it failed)
} VkmVariant;

void vkm_free_variants(VkmPipeline *p) {
    for (VkmVariant *v = atomic_load(&p->variants), *n; v; v = n) {
        n = v->next;
        void *r = atomic_load(&v->rps);
        if (r) CFRelease(r);
        free(v);
    }
}

// `VKM_FS_AB=1` (diagnosis): beside each pipeline of five colour targets or more, two others: its pixel program ending at
// once, and with its 2D textures' samples made up. The words `f0` and `ft` of `vkm_ab` put them in its place.
@interface VkmFsAlt : NSObject {
  @public
    MTL4RenderPipelineDescriptor *pd;
    NSString *src;
    _Atomic(void *) alt[2];
}
@end
@implementation VkmFsAlt
@end
static BOOL fs_ab(void) {
    static int on = -1;
    if (on < 0) on = getenv("VKM_FS_AB") != NULL;
    return on;
}
static CFMutableDictionaryRef fs_alts;
static os_unfair_lock fs_lock = OS_UNFAIR_LOCK_INIT;
static void fs_alt_note(VkmDevice *d, id<MTLRenderPipelineState> ps, MTL4RenderPipelineDescriptor *pd, NSString *src) {
    int n = 0;
    for (int i = 0; i < 8; i++) n += pd.colorAttachments[i].pixelFormat != MTLPixelFormatInvalid;
    if (!ps || !src || n < 5) return;
    VkmFsAlt *a = [VkmFsAlt new];
    a->pd = [pd copy];
    a->src = src;
    os_unfair_lock_lock(&fs_lock);
    if (!fs_alts) fs_alts = CFDictionaryCreateMutable(NULL, 0, NULL, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(fs_alts, (__bridge void *)ps, (__bridge void *)a);
    os_unfair_lock_unlock(&fs_lock);
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("vkmtl.fsab", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_UTILITY, 0)); });
    for (int k = 0; k < 2; k++)
        dispatch_async(q, ^{
            @autoreleasepool {
                NSString *t = a->src;
                if (k == 0) {
                    NSRange r = [t rangeOfString:@"main0_out out = {};"];
                    if (r.location == NSNotFound) return;
                    t = [t stringByReplacingCharactersInRange:r withString:@"main0_out out = {}; if (in.gl_x_() ) return out;"];
                    t = [t stringByReplacingOccurrencesOfString:@"if (in.gl_x_() ) return out;" withString:@"return out;"];
                } else {
                    NSRange r = [t rangeOfString:@"using namespace metal;"];
                    t = [t stringByReplacingOccurrencesOfString:@"<texture2d<float>>" withString:@"<ds_t2>"];
                    t = [t stringByReplacingCharactersInRange:r withString:
                        @"using namespace metal;\nstruct ds_t2 { texture2d<float> t; float4 sample(sampler, float2 c) const constant { return float4(c * 0.5, 0.5, 0.75); }"
                         "template <typename L> float4 sample(sampler, float2 c, L) const constant { return float4(c * 0.5, 0.5, 0.75); }"
                         "template <typename L> float4 read(L c) const constant { return t.read(c); } template <typename L> float4 read(L c, uint l) const constant { return t.read(c, l); }"
                         "float calculate_clamped_lod(sampler, float2 c) const constant { return 0; } float calculate_unclamped_lod(sampler, float2 c) const constant { return 0; }"
                         "uint get_width(uint l = 0) const constant { return t.get_width(l); } uint get_height(uint l = 0) const constant { return t.get_height(l); } uint get_num_mip_levels() const constant { return t.get_num_mip_levels(); } };\n"];
                }
                id<MTLLibrary> l = vkm_source_library(d, t);
                static atomic_int made, failed;
                if (!l) { if (atomic_fetch_add(&failed, 1) < 3) vkm_log("vkmtl: VKM_FS_AB: a text %d not made", k); return; }
                MTL4RenderPipelineDescriptor *x = [a->pd copy];
                x.fragmentFunctionDescriptor = fn(l, vkm_entry());
                NSError *e = nil;
                id<MTLRenderPipelineState> r = vkm_make_render(d, x, &e);
                if (r) a->alt[k] = (void *)CFBridgingRetain(r);
                int n = atomic_fetch_add(&made, 1) + 1;
                if (n % 500 == 0) vkm_log("vkmtl: VKM_FS_AB: %d pipelines, %d texts not made", n, (int)failed);
            }
        });
}
static void *fs_alt_of(void *rps, int k) {
    os_unfair_lock_lock(&fs_lock);
    VkmFsAlt *a = fs_alts ? (__bridge VkmFsAlt *)CFDictionaryGetValue(fs_alts, rps) : nil;
    void *r = a ? a->alt[k] : NULL;
    os_unfair_lock_unlock(&fs_lock);
    static atomic_int miss;
    if (!r && atomic_fetch_add(&miss, 1) % 100000 == 99999) vkm_log("vkmtl: VKM_FS_AB: %d draws without", (int)miss);
    return r ? r : rps;
}

// `p`'s state for a pass of `f`; NULL when there is none yet (asked for).
static void *variant(VkmDevice *d, VkmPipeline *p, const uint16_t f[8]) {
    if (!memcmp(p->fmts, f, sizeof p->fmts)) return (__bridge void *)p.rps;
    for (VkmVariant *v = atomic_load_explicit(&p->variants, memory_order_acquire); v; v = v->next)
        if (!memcmp(v->fmts, f, sizeof v->fmts)) return atomic_load_explicit(&v->rps, memory_order_acquire);
    if (!p->desc) return NULL;
    for (int i = 0; i < 8; i++) if (p->fmts[i] && p->fmts[i] != f[i]) return NULL;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&lock);
    VkmVariant *v = atomic_load(&p->variants);
    while (v && memcmp(v->fmts, f, sizeof v->fmts)) v = v->next;
    BOOL mine = !v;
    if (mine) {
        v = calloc(1, sizeof *v);
        memcpy(v->fmts, f, sizeof v->fmts);
        v->next = atomic_load(&p->variants);
        atomic_store_explicit(&p->variants, v, memory_order_release);
    }
    os_unfair_lock_unlock(&lock);
    if (!mine) return NULL;
    static dispatch_queue_t q;
    static dispatch_once_t once;
    static dispatch_semaphore_t slots;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("vkmtl.variants", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        slots = dispatch_semaphore_create(3);
    });
    dispatch_async(q, ^{
        dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                MTL4RenderPipelineDescriptor *pd = [p->desc copy];
                for (int i = 0; i < 8; i++) {
                    if (p->fmts[i] || !v->fmts[i]) continue;
                    pd.colorAttachments[i].pixelFormat = v->fmts[i];
                    pd.colorAttachments[i].writeMask = MTLColorWriteMaskNone;
                    pd.colorAttachments[i].blendingState = MTL4BlendStateDisabled;
                }
                NSError *e = nil;
                double t = vkm_now_ms();
                id<MTLRenderPipelineState> s = vkm_make_render(d, pd, &e);
                static atomic_int n, bad;
                static _Atomic uint64_t us;
                if (s) atomic_store_explicit(&v->rps, (void *)CFBridgingRetain(s), memory_order_release);
                if (fs_ab()) fs_alt_note(d, s, pd, p->fsText);
                else if (atomic_fetch_add(&bad, 1) < 5) vkm_log("vkmtl: a joined pass's pipeline: %s", e.localizedDescription.UTF8String);
                uint64_t u = atomic_fetch_add(&us, (uint64_t)((vkm_now_ms() - t) * 1000));
                int k = atomic_fetch_add(&n, 1) + 1;
                if (k == 1 || k % 200 == 0) vkm_log("vkmtl: joined passes: %d pipelines made for them, %.1f ms each", k, u / 1000.0 / k);
            }
            dispatch_semaphore_signal(slots);
        });
    });
    return NULL;
}

@interface VkmSeg : NSObject { // a pass ended, not encoded
  @public
    MTL4RenderPassDescriptor *pass;
    NSMutableData *recs, *states, *fixes;
    NSMutableArray *formats;
    uint16_t fmts[8];
    BOOL zw, sw;
}
@end
@implementation VkmSeg
@end

static VkmPipeline *make_gfx(VkmDevice *d, const VkGraphicsPipelineCreateInfo *ci) {
    double t_msl = 0, t_lib = 0, t_all = vkm_now_ms();
    const VkPipelineShaderStageCreateInfo *vs = NULL, *fs = NULL;
    BOOL rect = NO;
    for (uint32_t i = 0; i < ci->stageCount; i++) {
        switch (ci->pStages[i].stage) {
        case VK_SHADER_STAGE_VERTEX_BIT: vs = &ci->pStages[i]; break;
        case VK_SHADER_STAGE_FRAGMENT_BIT: fs = &ci->pStages[i]; break;
        case VK_SHADER_STAGE_GEOMETRY_BIT: rect = YES; break; // (the rect list's, `rect_list_gs`)
        default: vkm_log("vkmtl: graphics stage %#x not done", ci->pStages[i].stage); return nil;
        }
    }
    if (!vs) return nil;
    VkPrimitiveTopology top = ci->pInputAssemblyState ? ci->pInputAssemblyState->topology : VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
    uint32_t vflags = (rect ? DS_MSL_RECT : 0) | (topology_points(top) ? DS_MSL_POINTS : 0);
    BOOL raster = !(ci->pRasterizationState && ci->pRasterizationState->rasterizerDiscardEnable);
    NSString *fsrc = nil;
    id<MTLLibrary> fl = nil, vl = nil;
    NSData *fsp = fs && raster ? vkm_specialize(VKM_GET(VkmShader, fs->module).spirv, fs->pSpecializationInfo) : nil;
    NSData *vsp = vkm_specialize(VKM_GET(VkmShader, vs->module).spirv, vs->pSpecializationInfo);
    // (Both stages' libraries by their SPIR-V's hashes where they are known, no text made: cache.m.)
    const BOOL named = vkm_names_on();
    uint64_t fk[2], vk[2];
    if (named) {
        double t = vkm_now_ms();
        if (fsp) vkm_text_key(fsp, 0, NULL, fk);
        vkm_text_key(vsp, vflags, fsp ? fk : NULL, vk);
        NSString *vn = vkm_name_get(vk), *fnm = vn && fsp ? vkm_name_get(fk) : nil;
        if (vn && (fnm || !fsp)) {
            fl = fnm ? vkm_library_named(d, fnm) : nil;
            vl = fl || !fsp ? vkm_library_named(d, vn) : nil;
            if (!vl) fl = nil;
        }
        t_lib += vkm_now_ms() - t;
    }
    const BOOL known = vl != nil;
    if (fsp && !known) {
        double t = vkm_now_ms();
        fsrc = vkm_msl(fsp, 0);
        t_msl += vkm_now_ms() - t;
        t = vkm_now_ms();
        fl = fsrc ? vkm_source_library(d, fsrc) : nil; // (its MSL at hand: not converted again)
        t_lib += vkm_now_ms() - t;
        // (`VKM_FS_DIR`, diagnosis: `<dir>/<hash>.metal` in place of a fragment program.)
        const char *od = getenv("VKM_FS_DIR");
        if (od && fsrc) {
            NSString *alt = [NSString stringWithContentsOfFile:[NSString stringWithFormat:@"%s/%016llx.metal", od, src_hash(fsrc)] encoding:NSUTF8StringEncoding error:nil];
            if (alt) { fl = vkm_source_library(d, alt); vkm_log("vkmtl: fragment program %016llx replaced (%s)", src_hash(fsrc), fl ? "made" : "NOT MADE"); }
        }
        if (!fl) return nil;
    }
    double tv = vkm_now_ms();
    NSString *vsrc = fsrc ? vkm_msl(vsp, vflags) : nil;
    t_msl += vkm_now_ms() - tv;
    tv = vkm_now_ms();
    NSString *padded = vsrc ? pad_outputs(vsrc, fsrc) : nil;
    if (padded) vl = vkm_source_library(d, padded);
    else if (!known) vl = vkm_module_library(d, vsp, vflags);
    t_lib += vkm_now_ms() - tv;
    if (!vl) return nil;
    if (named && !known && vl.label.length && (!fsp || fl.label.length)) {
        if (fsp) vkm_name_put(fk, fl.label);
        vkm_name_put(vk, vl.label);
    }
    MTL4RenderPipelineDescriptor *pd = [MTL4RenderPipelineDescriptor new];
    pd.vertexFunctionDescriptor = fn(vl, vkm_entry());
    if (fl) pd.fragmentFunctionDescriptor = fn(fl, vkm_entry());
    pd.rasterizationEnabled = raster;
    pd.rasterSampleCount = 1;
    pd.inputPrimitiveTopology = rect ? MTLPrimitiveTopologyClassTriangle : topology_points(top) ? MTLPrimitiveTopologyClassPoint : topology_lines(top) ? MTLPrimitiveTopologyClassLine : MTLPrimitiveTopologyClassTriangle;
    const VkPipelineRenderingCreateInfo *ri = NULL;
    for (const VkBaseInStructure *x = ci->pNext; x; x = x->pNext)
        if (x->sType == VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO) ri = (const void *)x;
    const VkPipelineColorBlendStateCreateInfo *cb = ci->pColorBlendState;
    for (uint32_t i = 0; ri && i < ri->colorAttachmentCount; i++) {
        MTLPixelFormat pf = ri->pColorAttachmentFormats[i] ? vkm_format(ri->pColorAttachmentFormats[i]) : MTLPixelFormatInvalid;
        MTL4RenderPipelineColorAttachmentDescriptor *a = pd.colorAttachments[i];
        a.pixelFormat = pf;
        if (pf == MTLPixelFormatInvalid || !cb || i >= cb->attachmentCount) continue;
        const VkPipelineColorBlendAttachmentState *b = &cb->pAttachments[i];
        a.writeMask = write_mask(b->colorWriteMask);
        if (b->blendEnable) {
            a.blendingState = MTL4BlendStateEnabled;
            a.sourceRGBBlendFactor = blend_factor(b->srcColorBlendFactor);
            a.destinationRGBBlendFactor = blend_factor(b->dstColorBlendFactor);
            a.rgbBlendOperation = blend_op(b->colorBlendOp);
            a.sourceAlphaBlendFactor = blend_factor(b->srcAlphaBlendFactor);
            a.destinationAlphaBlendFactor = blend_factor(b->dstAlphaBlendFactor);
            a.alphaBlendOperation = blend_op(b->alphaBlendOp);
        } else {
            a.blendingState = MTL4BlendStateDisabled;
        }
    }
    static _Atomic uint32_t next_gid;
    uint32_t gid = ++next_gid;
    // (`VKM_LABEL=1`: the pipelines named, for Instruments' shader list: the number `VKM_SRC_DIR` names their MSL by, the targets.)
    if (getenv("VKM_LABEL")) {
        NSMutableString *l = [NSMutableString stringWithFormat:@"g%05u", gid];
        for (uint32_t i = 0; ri && i < ri->colorAttachmentCount; i++) [l appendFormat:@" %d%s%s", (int)ri->pColorAttachmentFormats[i], cb && i < cb->attachmentCount && cb->pAttachments[i].blendEnable ? "b" : "", cb && i < cb->attachmentCount && !cb->pAttachments[i].colorWriteMask ? "-" : ""];
        if (ri && ri->depthAttachmentFormat) [l appendFormat:@" d%d", (int)ri->depthAttachmentFormat];
        pd.label = l;
    }
    NSError *e = nil;
    double tp = vkm_now_ms();
    id<MTLRenderPipelineState> ps = vkm_make_render(d, pd, &e);
    vkm_pipe_times(NO, t_msl, t_lib, vkm_now_ms() - tp, vkm_now_ms() - t_all);
    if (!ps) {
        vkm_log("vkmtl: render pipeline: %s", e.localizedDescription.UTF8String);
        const char *dir = getenv("VKM_DUMP_DIR");
        if (dir) {
            static atomic_int k;
            int n = atomic_fetch_add(&k, 1);
            if (n < 8) {
                NSString *v = vkm_msl(vkm_specialize(VKM_GET(VkmShader, vs->module).spirv, vs->pSpecializationInfo), vflags);
                NSString *f = fs ? vkm_msl(vkm_specialize(VKM_GET(VkmShader, fs->module).spirv, fs->pSpecializationInfo), 0) : @"";
                [v writeToFile:[NSString stringWithFormat:@"%s/fail%d-vs.metal", dir, n] atomically:NO encoding:NSUTF8StringEncoding error:nil];
                [f writeToFile:[NSString stringWithFormat:@"%s/fail%d-fs.metal", dir, n] atomically:NO encoding:NSUTF8StringEncoding error:nil];
            }
        }
        return nil;
    }
    // (`VKM_SRC_DIR`, diagnosis: every graphics pipeline's MSL, named by its number.)
    const char *sd = getenv("VKM_SRC_DIR");
    if (sd) {
        [(padded ?: vsrc ?: @"") writeToFile:[NSString stringWithFormat:@"%s/g%05u-vs.metal", sd, gid] atomically:NO encoding:NSUTF8StringEncoding error:nil];
        [(fsrc ?: @"") writeToFile:[NSString stringWithFormat:@"%s/g%05u-fs.metal", sd, gid] atomically:NO encoding:NSUTF8StringEncoding error:nil];
    }
    VkmPipeline *p = [VkmPipeline new];
    p.gid = gid;
    p.drawid = reads_draw_index(vsp);
    p.rps = ps;
    if (fs_ab()) {
        p->fsText = fsrc;
        fs_alt_note(d, ps, pd, fsrc);
    }
    p.rect = rect;
    p.clamp = ci->pRasterizationState && ci->pRasterizationState->depthClampEnable;
    vkm_pipe_count(p);
    int nc = 0;
    for (int i = 0; i < 8; i++) {
        p->fmts[i] = (uint16_t)pd.colorAttachments[i].pixelFormat;
        nc += p->fmts[i] != 0;
    }
    if (nc >= 3 && join_on()) p->desc = pd;
    return p;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateGraphicsPipelines(VkDevice dv, VkPipelineCache cache, uint32_t n, const VkGraphicsPipelineCreateInfo *ci, const VkAllocationCallbacks *a, VkPipeline *out) {
    VKM_POOL
    (void)cache, (void)a;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkResult r = VK_SUCCESS;
    for (uint32_t i = 0; i < n; i++) {
        @autoreleasepool {
            VkmPipeline *p = make_gfx(d, &ci[i]);
            out[i] = p ? VKM_NEW(VkPipeline, p) : VK_NULL_HANDLE;
            if (!p) r = VK_ERROR_UNKNOWN;
        }
    }
    return r;
}

// ---------------------------------------------------------------------------------------------
// Depth-stencil states, by key (Vulkan's compare and stencil op enums are Metal's in value).

static id<MTLDepthStencilState> vkm_dss(VkmDevice *d, const VkmDsKey *k) {
    NSData *key = [[NSData alloc] initWithBytes:k length:sizeof *k]; // (not autoreleased: a draw's)
    @synchronized(d.dss) {
        id<MTLDepthStencilState> s = d.dss[key];
        if (s) return s;
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = k->ztest ? (MTLCompareFunction)k->zop : MTLCompareFunctionAlways;
        dd.depthWriteEnabled = k->ztest && k->zwrite;
        if (k->stest) {
            for (int face = 0; face < 2; face++) {
                const uint8_t *o = face ? k->b : k->f, *m = face ? k->bm : k->fm;
                MTLStencilDescriptor *sd = [MTLStencilDescriptor new];
                sd.stencilFailureOperation = (MTLStencilOperation)o[0];
                sd.depthStencilPassOperation = (MTLStencilOperation)o[1];
                sd.depthFailureOperation = (MTLStencilOperation)o[2];
                sd.stencilCompareFunction = (MTLCompareFunction)o[3];
                sd.readMask = m[0];
                sd.writeMask = m[1];
                if (face) dd.backFaceStencil = sd; else dd.frontFaceStencil = sd;
            }
        }
        s = [d.dev newDepthStencilStateWithDescriptor:dd];
        d.dss[key] = s;
        return s;
    }
}

// ---------------------------------------------------------------------------------------------
// Dynamic state.

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetViewport(VkCommandBuffer cb, uint32_t first, uint32_t n, const VkViewport *v) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    if (first != 0 || !n) return;
    // Vulkan maps NDC y -1 to the viewport's y and Metal maps +1 there: the
    // same transform, with clip space unflipped, is (y + h, -h). The renderer's
    // viewports have negative heights, which this turns into positive ones.
    c->cur.vp = (MTLViewport){v->x, v->y + v->height, v->width, -v->height, v->minDepth, v->maxDepth};
    c->curDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetScissor(VkCommandBuffer cb, uint32_t first, uint32_t n, const VkRect2D *r) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    if (first != 0 || !n) return;
    int64_t x = MAX(0, r->offset.x), y = MAX(0, r->offset.y);
    int64_t x1 = (int64_t)r->offset.x + r->extent.width, y1 = (int64_t)r->offset.y + r->extent.height;
    c->cur.sc = (MTLScissorRect){(NSUInteger)x, (NSUInteger)y, (NSUInteger)MAX(0, x1 - x), (NSUInteger)MAX(0, y1 - y)};
    c->curDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetCullMode(VkCommandBuffer cb, VkCullModeFlags m) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    c->cur.cull = m == VK_CULL_MODE_FRONT_BIT ? MTLCullModeFront : m == VK_CULL_MODE_BACK_BIT ? MTLCullModeBack : MTLCullModeNone;
    if (m == VK_CULL_MODE_FRONT_AND_BACK) VKM_TODO("cull mode front and back");
    c->curDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetFrontFace(VkCommandBuffer cb, VkFrontFace f) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    c->cur.front = f == VK_FRONT_FACE_CLOCKWISE ? MTLWindingClockwise : MTLWindingCounterClockwise;
    c->curDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetPrimitiveTopology(VkCommandBuffer cb, VkPrimitiveTopology t) { VKM_GET(VkmCmd, cb)->topology = t; }

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetPrimitiveRestartEnable(VkCommandBuffer cb, VkBool32 on) { (void)cb, (void)on; } // (Metal restarts strips always)
VKAPI_ATTR void VKAPI_CALL vkm_CmdSetLineWidth(VkCommandBuffer cb, float w) { (void)cb, (void)w; }

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetRasterizerDiscardEnable(VkCommandBuffer cb, VkBool32 on) {
    (void)cb;
    if (on) VKM_TODO("dynamic rasterizer discard");
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetDepthBoundsTestEnable(VkCommandBuffer cb, VkBool32 on) {
    (void)cb;
    if (on) VKM_TODO("depth bounds test");
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetDepthTestEnable(VkCommandBuffer cb, VkBool32 on) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    c->ds.ztest = on != 0;
    c->dsDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetDepthWriteEnable(VkCommandBuffer cb, VkBool32 on) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    c->ds.zwrite = on != 0;
    c->dsDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetDepthCompareOp(VkCommandBuffer cb, VkCompareOp op) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    c->ds.zop = (uint8_t)op;
    c->dsDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetStencilTestEnable(VkCommandBuffer cb, VkBool32 on) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    c->ds.stest = on != 0;
    c->dsDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetStencilOp(VkCommandBuffer cb, VkStencilFaceFlags face, VkStencilOp fail, VkStencilOp pass, VkStencilOp dfail, VkCompareOp cmp) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    uint8_t o[4] = {(uint8_t)fail, (uint8_t)pass, (uint8_t)dfail, (uint8_t)cmp};
    if (face & VK_STENCIL_FACE_FRONT_BIT) memcpy(c->ds.f, o, 4);
    if (face & VK_STENCIL_FACE_BACK_BIT) memcpy(c->ds.b, o, 4);
    c->dsDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetStencilCompareMask(VkCommandBuffer cb, VkStencilFaceFlags face, uint32_t m) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    if (face & VK_STENCIL_FACE_FRONT_BIT) c->ds.fm[0] = (uint8_t)m;
    if (face & VK_STENCIL_FACE_BACK_BIT) c->ds.bm[0] = (uint8_t)m;
    c->dsDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetStencilWriteMask(VkCommandBuffer cb, VkStencilFaceFlags face, uint32_t m) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    if (face & VK_STENCIL_FACE_FRONT_BIT) c->ds.fm[1] = (uint8_t)m;
    if (face & VK_STENCIL_FACE_BACK_BIT) c->ds.bm[1] = (uint8_t)m;
    c->dsDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetStencilReference(VkCommandBuffer cb, VkStencilFaceFlags face, uint32_t r) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    if (face & VK_STENCIL_FACE_FRONT_BIT) c->cur.refF = r & 0xFF;
    if (face & VK_STENCIL_FACE_BACK_BIT) c->cur.refB = r & 0xFF;
    c->curDirty = YES;
}

static void bias_apply(VkmCmd *c) {
    if (c->biasOn) {
        c->cur.bias[0] = c->biasRaw[0];
        c->cur.bias[1] = c->biasRaw[2];
        c->cur.bias[2] = c->biasRaw[1];
    } else {
        memset(c->cur.bias, 0, sizeof c->cur.bias);
    }
    c->curDirty = YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetDepthBiasEnable(VkCommandBuffer cb, VkBool32 on) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    c->biasOn = on != 0;
    bias_apply(c);
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetDepthBias(VkCommandBuffer cb, float constant, float clamp, float slope) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    c->biasRaw[0] = constant;
    c->biasRaw[1] = clamp;
    c->biasRaw[2] = slope;
    bias_apply(c);
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdSetBlendConstants(VkCommandBuffer cb, const float k[4]) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    memcpy(c->cur.blend, k, sizeof c->cur.blend);
    c->curDirty = YES;
}

// Metal keeps a draw's index buffer length in 32 bits: past them it is cut, and indices beyond what
// is left read 0 (a buffer bound "to the end" of guest memory, 5.1 GiB on, had 1.1 GiB: the joined
// shadow draws from far index buffers drew nothing, the sun shone through roofs, 2026-12-23).
static uint64_t index_len(uint64_t n) { return n > 0xFFFFFFFCull ? 0xFFFFFFFCull : n; }

VKAPI_ATTR void VKAPI_CALL vkm_CmdBindIndexBuffer(VkCommandBuffer cb, VkBuffer b, VkDeviceSize off, VkIndexType t) {
    VkmCmd *c = VKM_GET(VkmCmd, cb);
    VkmBuffer *buf = VKM_GET(VkmBuffer, b);
    c->indexAddr = vkm_buffer_address(buf) + off;
    c->indexLen = index_len(buf.size > off ? buf.size - off : 0);
    c->indexType = t == VK_INDEX_TYPE_UINT16 ? MTLIndexTypeUInt16 : MTLIndexTypeUInt32;
    if (t == VK_INDEX_TYPE_UINT8_EXT) VKM_TODO("8-bit indices");
}

// ---------------------------------------------------------------------------------------------
// Rendering instances.

// `VKM_PASS_STATS=1` (diagnosis): render passes counted every 5,000: with indirect rewrites
// (`fixes`), and those right after a pass with the same first colour and depth targets with
// nothing between (no compute, no barrier): what merging passes could save.
static void pass_stats(VkmCmd *c, const VkRenderingInfo *ri) {
    static int on = -1;
    if (on < 0) on = getenv("VKM_PASS_STATS") != NULL;
    if (!on) return;
    static atomic_long n, same, same_free, loads;
    void *c0 = ri->colorAttachmentCount && ri->pColorAttachments[0].imageView ? (__bridge void *)VKM_GET(VkmView, ri->pColorAttachments[0].imageView).tex : NULL;
    void *dp = ri->pDepthAttachment && ri->pDepthAttachment->imageView ? (__bridge void *)VKM_GET(VkmView, ri->pDepthAttachment->imageView).tex : NULL;
    BOOL eq = c0 == c->lastC0 && dp == c->lastDepth && (c0 || dp);
    BOOL ld = !ri->colorAttachmentCount || ri->pColorAttachments[0].loadOp == VK_ATTACHMENT_LOAD_OP_LOAD;
    long k = atomic_fetch_add(&n, 1) + 1;
    if (eq) atomic_fetch_add(&same, 1);
    if (eq && !c->ranSince && !c->qpend) atomic_fetch_add(&same_free, 1);
    if (eq && !c->ranSince && !c->qpend && ld) atomic_fetch_add(&loads, 1);
    if (k % 5000 == 0) vkm_log("vkmtl: pass stats: %ld passes, %ld with the last's targets, %ld of them with nothing between, %ld loading", k, (long)same, (long)same_free, (long)loads);
}

// Whether `p`, begun now, can be one pass with those put off: the size, the depth and the stencil
// the same, no attachment cleared, each colour the same where both have one.
static BOOL joins(VkmCmd *c, MTL4RenderPassDescriptor *p) {
    if ((c.cenc && !c->hoist) || c->pend.count >= 256) return NO;
    BOOL common = NO, none = YES; // (`none`: a depth pass)
    for (int i = 0; i < 8; i++) none &= !p.colorAttachments[i].texture;
    for (VkmSeg *s in c->pend) {
        MTL4RenderPassDescriptor *o = s->pass;
        if (o.renderTargetWidth != p.renderTargetWidth || o.renderTargetHeight != p.renderTargetHeight || o.renderTargetArrayLength != p.renderTargetArrayLength) return NO;
        if (o.depthAttachment.texture != p.depthAttachment.texture || o.stencilAttachment.texture != p.stencilAttachment.texture) return NO;
        for (int i = 0; i < 8; i++) {
            id<MTLTexture> a = o.colorAttachments[i].texture, b = p.colorAttachments[i].texture;
            if (a && b && a != b) return NO;
            common |= a && b;
            none &= !a;
        }
    }
    if (p.depthAttachment.texture && p.depthAttachment.loadAction == MTLLoadActionClear) return NO;
    if (p.stencilAttachment.texture && p.stencilAttachment.loadAction == MTLLoadActionClear) return NO;
    for (int i = 0; i < 8; i++) if (p.colorAttachments[i].texture && p.colorAttachments[i].loadAction != MTLLoadActionLoad) return NO;
    return common || (none && p.depthAttachment.texture);
}

// (The objects a recording function is given and those behind the handles live as long as the call: neither kept nor let go
// around it, a tenth of the recording thread.)
#pragma clang attribute push(__attribute__((objc_externally_retained)), apply_to = any(function))
// A clear put off of `a`'s image (`vkm_image_hint`) made the load of this pass, when the pass has the whole of it for a target;
// recorded before the pass otherwise. `both`: the pass has the image's depth and its stencil, or it has no stencil.
static BOOL fold_clear(VkmCmd *c, const VkRenderingInfo *ri, const VkRenderingAttachmentInfo *a, BOOL ds, BOOL both) {
    VkmView *__unsafe_unretained v = VKM_GET(VkmView, a->imageView);
    VkmImage *im = v.image;
    if (!im || !im->lazy) return NO;
    uint32_t layer = v.tex == im.tex ? 0 : (uint32_t)v.tex.parentRelativeSlice;
    BOOL whole = a->loadOp == VK_ATTACHMENT_LOAD_OP_LOAD && im->lazyDs == ds && both && im.type == VK_IMAGE_TYPE_2D && im.levels == 1 && v.tex.pixelFormat == im.tex.pixelFormat &&
                 !ri->renderArea.offset.x && !ri->renderArea.offset.y && ri->renderArea.extent.width >= im.extent.width && ri->renderArea.extent.height >= im.extent.height &&
                 ri->layerCount <= 1;
    if (whole && layer < 64 && im->lazyMask && !(im->lazyMask >> layer & 1)) return NO; // (another layer's; the pass leaves it)
    if (!whole || layer >= 64 || !im->lazyMask) {
        static atomic_int logged;
        if (getenv_int("VKM_LAZY_LOG") && vkm_presents > getenv_int("VKM_LAZY_LOG") && atomic_fetch_add(&logged, 1) < 3000)
            vkm_log("vkmtl: a clear not folded: %ux%u type %d levels %u layers %u, range %u mask %llx, view layer %u f%lu/f%lu, area %u,%u %ux%u layers %u, load %d ds %d/%d both %d", im.extent.width, im.extent.height, im.type, im.levels, im.layers, im->lazyRange.baseArrayLayer, im->lazyMask, layer, (unsigned long)v.tex.pixelFormat, (unsigned long)im.tex.pixelFormat, ri->renderArea.offset.x, ri->renderArea.offset.y, ri->renderArea.extent.width, ri->renderArea.extent.height, ri->layerCount, a->loadOp, im->lazyDs, ds, both);
        vkm_settle(c, im);
        return NO;
    }
    im->lazyMask &= ~(1ull << layer);
    im->lazy = im->lazyMask != 0;
    atomic_fetch_add(&vkm_lazy_n[1], 1);
    return YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdBeginRendering(VkCommandBuffer cb, const VkRenderingInfo *ri) {
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    pass_stats(c, ri);
    MTL4RenderPassDescriptor *p = [MTL4RenderPassDescriptor new];
    NSMutableArray *fmts = [NSMutableArray new];
    for (uint32_t i = 0; i < ri->colorAttachmentCount; i++) {
        const VkRenderingAttachmentInfo *a = &ri->pColorAttachments[i];
        if (!a->imageView) {
            [fmts addObject:@(MTLPixelFormatInvalid)];
            continue;
        }
        id<MTLTexture> t = VKM_GET(VkmView, a->imageView).tex;
        [fmts addObject:@(t.pixelFormat)];
        MTLRenderPassColorAttachmentDescriptor *d = p.colorAttachments[i];
        d.texture = t;
        d.loadAction = a->loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR ? MTLLoadActionClear : a->loadOp == VK_ATTACHMENT_LOAD_OP_DONT_CARE ? MTLLoadActionDontCare : MTLLoadActionLoad;
        d.storeAction = MTLStoreActionStore;
        static int red = -1;
        if (red < 0) red = getenv("VKM_DEBUG_RED") != NULL;
        if (red) { d.loadAction = MTLLoadActionClear; d.clearColor = MTLClearColorMake(1, 0, 0, 1); }
        const VkClearColorValue *k = &a->clearValue.color;
        d.clearColor = MTLClearColorMake(k->float32[0], k->float32[1], k->float32[2], k->float32[3]);
        if (fold_clear(c, ri, a, NO, YES)) {
            d.loadAction = MTLLoadActionClear;
            d.clearColor = vkm_clear_color(t.pixelFormat, &VKM_GET(VkmView, a->imageView).image->lazyCol);
        }
    }
    BOOL cleared = NO; // (the depth, and the stencil with it, by the clear put off)
    if (ri->pDepthAttachment && ri->pDepthAttachment->imageView) {
        const VkRenderingAttachmentInfo *a = ri->pDepthAttachment;
        p.depthAttachment.texture = VKM_GET(VkmView, a->imageView).tex;
        p.depthAttachment.loadAction = a->loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR ? MTLLoadActionClear : a->loadOp == VK_ATTACHMENT_LOAD_OP_DONT_CARE ? MTLLoadActionDontCare : MTLLoadActionLoad;
        p.depthAttachment.storeAction = MTLStoreActionStore;
        p.depthAttachment.clearDepth = a->clearValue.depthStencil.depth;
        VkmImage *__unsafe_unretained im = VKM_GET(VkmView, a->imageView).image;
        BOOL st = ri->pStencilAttachment && ri->pStencilAttachment->imageView && VKM_GET(VkmView, ri->pStencilAttachment->imageView).image == im && ri->pStencilAttachment->loadOp == VK_ATTACHMENT_LOAD_OP_LOAD;
        cleared = fold_clear(c, ri, a, YES, im && (!vkm_format_stencil(im.format) || (st && (im->lazyRange.aspectMask & VK_IMAGE_ASPECT_STENCIL_BIT))));
        if (cleared) {
            p.depthAttachment.loadAction = MTLLoadActionClear;
            p.depthAttachment.clearDepth = im->lazyDsv.depth;
        }
    }
    if (ri->pStencilAttachment && ri->pStencilAttachment->imageView) {
        const VkRenderingAttachmentInfo *a = ri->pStencilAttachment;
        id<MTLTexture> t = VKM_GET(VkmView, a->imageView).tex;
        // (The view of a depth-and-stencil image the depth attachment took: its own texture.)
        if (t.pixelFormat == MTLPixelFormatX32_Stencil8 && t.parentTexture) t = t.parentTexture;
        p.stencilAttachment.texture = t;
        p.stencilAttachment.loadAction = a->loadOp == VK_ATTACHMENT_LOAD_OP_CLEAR ? MTLLoadActionClear : a->loadOp == VK_ATTACHMENT_LOAD_OP_DONT_CARE ? MTLLoadActionDontCare : MTLLoadActionLoad;
        p.stencilAttachment.storeAction = MTLStoreActionStore;
        p.stencilAttachment.clearStencil = a->clearValue.depthStencil.stencil;
        VkmImage *__unsafe_unretained im = VKM_GET(VkmView, a->imageView).image;
        if (cleared) {
            p.stencilAttachment.loadAction = MTLLoadActionClear;
            p.stencilAttachment.clearStencil = im->lazyDsv.stencil;
        } else if (im) {
            vkm_settle(c, im);
        }
    }
    c->passW = (uint32_t)MAX(1, ri->renderArea.offset.x + (int64_t)ri->renderArea.extent.width);
    c->passH = (uint32_t)MAX(1, ri->renderArea.offset.y + (int64_t)ri->renderArea.extent.height);
    p.renderTargetWidth = c->passW;
    p.renderTargetHeight = c->passH;
    p.defaultRasterSampleCount = 1;
    if (ri->layerCount > 1) p.renderTargetArrayLength = ri->layerCount;
    if (!c->pend.count || !joins(c, p)) vkm_end_compute(c);
    c->pass = p;
    c->passFormats = fmts;
    c->recs = [NSMutableData new];
    c->states = [NSMutableData new];
    c->fixes = [NSMutableData new];
    c->passZw = c->passSw = NO;
    c->rendering = YES;
    c->curDirty = YES;
}

static uint32_t snap(VkmCmd *c) {
    if (c->dsDirty) {
        c->cur.dss = (__bridge void *)vkm_dss(c.device, &c->ds);
        c->dsDirty = NO;
        c->curDirty = YES;
    }
    if (c->curDirty) {
        VkmRState s = c->cur;
        if (c->ds.ztest && c->ds.zwrite) c->passZw = YES;
        // (A stencil written: a mask, and an operation that is not KEEP on a face.)
        if (c->ds.stest && ((c->ds.fm[1] && (c->ds.f[0] | c->ds.f[1] | c->ds.f[2])) || (c->ds.bm[1] && (c->ds.b[0] | c->ds.b[1] | c->ds.b[2])))) c->passSw = YES;
        // (Metal's scissor inside the target.)
        if (s.sc.x >= c->passW || s.sc.y >= c->passH) {
            s.sc = (MTLScissorRect){0, 0, 0, 0};
        } else {
            s.sc.width = MIN(s.sc.width, c->passW - s.sc.x);
            s.sc.height = MIN(s.sc.height, c->passH - s.sc.y);
        }
        [c->states appendBytes:&s length:sizeof s];
        c->curDirty = NO;
    }
    return (uint32_t)(c->states.length / sizeof(VkmRState)) - 1;
}

static MTLPrimitiveType prim(VkmCmd *c) {
    if (c->gpipe.rect) return MTLPrimitiveTypeTriangle;
    switch (c->topology) {
    case VK_PRIMITIVE_TOPOLOGY_POINT_LIST: return MTLPrimitiveTypePoint;
    case VK_PRIMITIVE_TOPOLOGY_LINE_LIST: return MTLPrimitiveTypeLine;
    case VK_PRIMITIVE_TOPOLOGY_LINE_STRIP: return MTLPrimitiveTypeLineStrip;
    case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP: return MTLPrimitiveTypeTriangleStrip;
    case VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN: VKM_TODO("triangle fans"); return MTLPrimitiveTypeTriangle;
    default: return MTLPrimitiveTypeTriangle;
    }
}

// A draw's record: the pushed constants, the state, the kind.
// `VKM_LIVE=<file>` (diagnosis, read again while the game runs): `skip <lo> <hi>` leaves out the
// draws of the graphics pipelines numbered lo to hi (`VkmPipeline.gid`), `skip 0 0` none: a
// bisection of a wrong picture by pipeline in one run.
static _Atomic uint32_t live_lo, live_hi;
static BOOL live_skip(uint32_t gid) {
    static const char *path;
    static _Atomic uint64_t calls;
    static time_t seen;
    if (!path) {
        path = getenv("VKM_LIVE");
        if (!path) path = "";
    }
    if (!*path) return NO;
    if ((++calls & 1023) == 1) {
        struct stat st;
        if (stat(path, &st) == 0 && st.st_mtime != seen) {
            seen = st.st_mtime;
            FILE *f = fopen(path, "r");
            unsigned lo = 0, hi = 0;
            if (f) {
                if (fscanf(f, "skip %u %u", &lo, &hi) == 2) {
                    live_lo = lo;
                    live_hi = hi;
                    vkm_log("vkmtl: live: draws of pipelines %u-%u left out", lo, hi);
                }
                fclose(f);
            }
        }
    }
    uint32_t lo = live_lo, hi = live_hi;
    return lo && gid >= lo && gid <= hi;
}

static BOOL rec(VkmCmd *c, VkmRec *r) {
    if (!c->rendering || !c->gpipe) return NO;
    if (live_skip(c->gpipe.gid)) return NO;
    if (c->gpipe.drawid && r->kind != REC_DRAW_INDIRECT && r->kind != REC_DRAW_INDEXED_INDIRECT) set_draw_id(c, 0);
    vkm_push_upload(c);
    r->prim = prim(c);
    r->state = snap(c);
    [c->recs appendBytes:r length:sizeof *r];
    return YES;
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdDraw(VkCommandBuffer cb, uint32_t count, uint32_t inst, uint32_t first, uint32_t firstInst) {
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    if (!count || !inst) return;
    uint32_t k = c->gpipe.rect ? 2 : 1;
    VkmRec r = {.kind = REC_DRAW, .a32 = {count * k, inst, first * k, firstInst}};
    rec(c, &r);
}

static uint32_t index_size(VkmCmd *c) { return c->indexType == MTLIndexTypeUInt16 ? 2 : 4; }

VKAPI_ATTR void VKAPI_CALL vkm_CmdDrawIndexed(VkCommandBuffer cb, uint32_t count, uint32_t inst, uint32_t firstIndex, int32_t vertexOffset, uint32_t firstInst) {
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    if (!count || !inst) return;
    if (c->gpipe.rect) {
        VKM_TODO("indexed rect lists");
        return;
    }
    uint64_t at = (uint64_t)firstIndex * index_size(c);
    VkmRec r = {.kind = REC_DRAW_INDEXED, .a32 = {count, inst, (uint32_t)vertexOffset, firstInst}, .a64 = {c->indexAddr + at, c->indexLen > at ? c->indexLen - at : 0, c->indexType}};
    rec(c, &r);
}

// Indirect draws: as they are where Metal takes them (one draw at a time), else rewritten into the
// command buffer's ring before the pass (`VkmFix`).
static void indirect(VkmCmd *c, BOOL indexed, uint64_t src, uint64_t cnt, uint32_t max, uint32_t stride) {
    if (!c->rendering || !c->gpipe || !max) return;
    uint32_t words = indexed ? 5 : 4;
    if (indexed && c->gpipe.rect) {
        VKM_TODO("indexed rect lists");
        return;
    }
    if (max > 4096) {
        VKM_TODO("indirect draws past 4096 at a time (cut there)");
        max = 4096;
    }
    uint64_t base = src;
    uint32_t step = stride ? stride : words * 4;
    if (cnt || c->gpipe.rect) {
        id<MTLBuffer> rb;
        uint64_t ro;
        if (!vkm_ring(c, (size_t)max * words * 4, &rb, &ro)) return;
        VkmFix f = {src, cnt, rb.gpuAddress + ro, step, max, words, c->gpipe.rect};
        [c->fixes appendBytes:&f length:sizeof f];
        base = f.dst;
        step = words * 4;
    }
    for (uint32_t i = 0; i < max; i++) {
        VkmRec r = {.kind = indexed ? REC_DRAW_INDEXED_INDIRECT : REC_DRAW_INDIRECT, .a64 = {base + (uint64_t)i * step, c->indexAddr, c->indexLen, c->indexType}};
        if (c->gpipe.drawid) set_draw_id(c, i);
        rec(c, &r);
    }
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdDrawIndirect(VkCommandBuffer cb, VkBuffer b, VkDeviceSize off, uint32_t n, uint32_t stride) {
    indirect(VKM_GET(VkmCmd, cb), NO, vkm_buffer_address(VKM_GET(VkmBuffer, b)) + off, 0, n, stride);
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdDrawIndexedIndirect(VkCommandBuffer cb, VkBuffer b, VkDeviceSize off, uint32_t n, uint32_t stride) {
    indirect(VKM_GET(VkmCmd, cb), YES, vkm_buffer_address(VKM_GET(VkmBuffer, b)) + off, 0, n, stride);
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdDrawIndirectCount(VkCommandBuffer cb, VkBuffer b, VkDeviceSize off, VkBuffer cbuf, VkDeviceSize coff, uint32_t max, uint32_t stride) {
    indirect(VKM_GET(VkmCmd, cb), NO, vkm_buffer_address(VKM_GET(VkmBuffer, b)) + off, vkm_buffer_address(VKM_GET(VkmBuffer, cbuf)) + coff, max, stride);
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdDrawIndexedIndirectCount(VkCommandBuffer cb, VkBuffer b, VkDeviceSize off, VkBuffer cbuf, VkDeviceSize coff, uint32_t max, uint32_t stride) {
    indirect(VKM_GET(VkmCmd, cb), YES, vkm_buffer_address(VKM_GET(VkmBuffer, b)) + off, vkm_buffer_address(VKM_GET(VkmBuffer, cbuf)) + coff, max, stride);
}

VKAPI_ATTR void VKAPI_CALL vkm_CmdClearAttachments(VkCommandBuffer cb, uint32_t n, const VkClearAttachment *a, uint32_t nr, const VkClearRect *r) {
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    if (!c->rendering) return;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t asp = a[i].aspectMask & (VK_IMAGE_ASPECT_DEPTH_BIT | VK_IMAGE_ASPECT_STENCIL_BIT);
        if (a[i].aspectMask & VK_IMAGE_ASPECT_COLOR_BIT) VKM_TODO("colour clears inside a pass");
        if (!asp) continue;
        for (uint32_t k = 0; k < nr; k++) {
            float depth = a[i].clearValue.depthStencil.depth;
            uint32_t bits;
            memcpy(&bits, &depth, 4);
            const VkRect2D *q = &r[k].rect;
            VkmRec x = {.kind = REC_CLEAR_DS, .a32 = {asp, a[i].clearValue.depthStencil.stencil & 0xFF, bits},
                        .a64 = {(uint32_t)q->offset.x | ((uint64_t)(uint32_t)q->offset.y << 32), q->extent.width | ((uint64_t)q->extent.height << 32)}};
            [c->recs appendBytes:&x length:sizeof x];
        }
    }
}

// The in-pass clear's pipeline for the pass's colour formats (none written): a triangle over the
// viewport at depth 0, the viewport's depth range the clear value.
static id<MTLRenderPipelineState> clear_pipe(VkmDevice *d, NSArray *fmts) {
    @synchronized(d.clears) {
        id<MTLRenderPipelineState> p = d.clears[fmts];
        if (p) return p;
        static id<MTLLibrary> lib;
        if (!lib)
            lib = vkm_library(d, @"#include <metal_stdlib>\nusing namespace metal;\n"
                                  "struct O { float4 p [[position]]; };\n"
                                  "vertex O clr_vs(uint v [[vertex_id]]) { float2 q = float2((v << 1) & 2, v & 2); O o; o.p = float4(q * 2.0 - 1.0, 0.0, 1.0); return o; }\n");
        if (!lib) return nil;
        MTL4RenderPipelineDescriptor *pd = [MTL4RenderPipelineDescriptor new];
        pd.vertexFunctionDescriptor = fn(lib, @"clr_vs");
        pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
        for (NSUInteger i = 0; i < fmts.count; i++) {
            pd.colorAttachments[i].pixelFormat = [fmts[i] unsignedIntegerValue];
            pd.colorAttachments[i].writeMask = MTLColorWriteMaskNone;
        }
        NSError *e = nil;
        p = vkm_make_render(d, pd, &e);
        if (!p) vkm_log("vkmtl: clear pipeline: %s", e.localizedDescription.UTF8String);
        else d.clears[fmts] = p;
        return p;
    }
}

extern _Atomic int vkm_phase; // (cmd.m)
FILE *vkm_enc_log(void);
BOOL vkm_ab(const char *w);
void vkm_tiles(MTL4RenderPassDescriptor *p, id<MTL4RenderCommandEncoder> e); //~
BOOL vkm_vis(VkmCmd *c, id<MTL4RenderCommandEncoder> e, int what, const VkmRec *r, id<MTLRenderPipelineState> p); //~
static _Thread_local int fs_k; // (diagnosis, `VKM_FS_AB`: 1 and 2 the pixel programs' other forms)
static _Thread_local BOOL one_px; // (diagnosis, `vkm_ab`: this pass rasterizes one pixel)
static _Thread_local id<MTLDepthStencilState> __unsafe_unretained no_px; // (diagnosis: this pass's depth test never passes)

static void apply(id<MTL4RenderCommandEncoder> e, const VkmRState *s, const VkmRState *last) {
    if (!last || s->rps != last->rps) [e setRenderPipelineState:(__bridge id<MTLRenderPipelineState>)(fs_k ? fs_alt_of(s->rps, fs_k - 1) : s->rps)];
    if (!last || memcmp(&s->vp, &last->vp, sizeof s->vp)) [e setViewport:s->vp];
    if (!last || memcmp(&s->sc, &last->sc, sizeof s->sc)) [e setScissorRect:one_px ? (MTLScissorRect){0, 0, 1, 1} : s->sc];
    if (!last || s->cull != last->cull) [e setCullMode:(MTLCullMode)s->cull];
    if (!last || s->front != last->front) [e setFrontFacingWinding:(MTLWinding)s->front];
    if (!last || s->clamp != last->clamp) [e setDepthClipMode:s->clamp ? MTLDepthClipModeClamp : MTLDepthClipModeClip];
    if (!last || s->dss != last->dss) [e setDepthStencilState:no_px ? no_px : (__bridge id<MTLDepthStencilState>)s->dss];
    if (!last || s->refF != last->refF || s->refB != last->refB) [e setStencilFrontReferenceValue:s->refF backReferenceValue:s->refB];
    if (!last || memcmp(s->bias, last->bias, sizeof s->bias)) [e setDepthBias:s->bias[0] slopeScale:s->bias[1] clamp:s->bias[2]];
    if (!last || memcmp(s->blend, last->blend, sizeof s->blend)) [e setBlendColorRed:s->blend[0] green:s->blend[1] blue:s->blend[2] alpha:s->blend[3]];
}

static void encode_pass(VkmCmd *c);
// (Every encoder Metal makes is autoreleased: the recording threads are the game's, with no pool
// of their own that drains, so each pass's encoder lived on, ~5,000 a second, 2026-12-20: a pool
// around the pass's encoding.)
VKAPI_ATTR void VKAPI_CALL vkm_CmdEndRendering(VkCommandBuffer cb) {
    VkmCmd *__unsafe_unretained c = VKM_GET(VkmCmd, cb);
    if (!c->rendering) return;
    c->rendering = NO;
    if (!join_on()) {
        @autoreleasepool {
            if (c->pend.count) vkm_flush_passes(c);
            encode_pass(c);
        }
        return;
    }
    VkmSeg *s = [VkmSeg new];
    s->pass = c->pass;
    s->recs = c->recs;
    s->states = c->states;
    s->fixes = c->fixes;
    s->formats = c->passFormats;
    for (NSUInteger i = 0; i < 8; i++) s->fmts[i] = (uint16_t)c->pass.colorAttachments[i].texture.pixelFormat;
    s->zw = c->passZw;
    s->sw = c->passSw;
    if (!c->pend) c->pend = [NSMutableArray new];
    [c->pend addObject:s];
}

// Whether every draw of `s` has its pipeline for a pass of `f`: `out` those of its states.
static BOOL seg_ready(VkmDevice *d, VkmSeg *s, const uint16_t f[8], NSMutableData *out) {
    const VkmRState *st = s->states.bytes;
    NSUInteger n = s->states.length / sizeof(VkmRState);
    BOOL all = YES;
    void *lastPl = NULL, *lastV = NULL;
    for (NSUInteger i = 0; i < n; i++) {
        if (st[i].pl && st[i].pl != lastPl) {
            lastPl = st[i].pl;
            lastV = variant(d, (__bridge VkmPipeline *)lastPl, f);
            if (!lastV) all = NO; // (the others asked for all the same)
        }
        void *v = st[i].pl ? lastV : NULL;
        [out appendBytes:&v length:sizeof v];
    }
    return all;
}

static void encode_seg(VkmCmd *c, VkmSeg *s) {
    c->pass = s->pass;
    c->recs = s->recs;
    c->states = s->states;
    c->fixes = s->fixes;
    c->passFormats = s->formats;
    c->passZw = s->zw;
    c->passSw = s->sw;
    encode_pass(c);
}

static atomic_long joined_from, joined_to;

void vkm_flush_passes(VkmCmd *c) {
    NSArray<VkmSeg *> *all = c->pend;
    c->pend = nil;
    c->pendWrites = NO;
    // (What ran ahead of them ends here; the barrier recorded after it orders the first.)
    if (c.cenc) {
        [c.cenc endEncoding];
        c.cenc = nil;
    }
    c->hoist = NO;
    if (!all.count) return;
    // (The recording's own pass, when one is open, kept.)
    MTL4RenderPassDescriptor *pass = c->pass;
    NSMutableData *recs = c->recs, *states = c->states, *fixes = c->fixes;
    NSMutableArray *formats = c->passFormats;
    BOOL zw = c->passZw, sw = c->passSw;
    uint32_t w = c->passW, h = c->passH;
    c->passW = (uint32_t)all[0]->pass.renderTargetWidth;
    c->passH = (uint32_t)all[0]->pass.renderTargetHeight;
    @autoreleasepool {
        if (all.count == 1) {
            encode_seg(c, all[0]);
        } else {
            uint16_t f[8] = {0};
            VkmSeg *from[8] = {nil};
            for (VkmSeg *s in all)
                for (int i = 0; i < 8; i++)
                    if (s->fmts[i] && !f[i]) f[i] = s->fmts[i], from[i] = s;
            VkmSeg *g = nil; // the pass being joined
            for (VkmSeg *s in all) {
                NSMutableData *v = [NSMutableData new];
                BOOL ready = seg_ready(c.device, s, f, v);
                if (!ready) {
                    if (g) encode_seg(c, g);
                    g = nil;
                    encode_seg(c, s);
                    atomic_fetch_add(&joined_to, 1);
                    continue;
                }
                NSUInteger at = 0;
                if (!g) {
                    g = [VkmSeg new];
                    g->pass = [s->pass copy];
                    g->formats = [NSMutableArray new];
                    int top = 8;
                    while (top && !f[top - 1]) top--;
                    for (int i = 0; i < top; i++) {
                        [g->formats addObject:@(f[i])];
                        if (!f[i] || s->fmts[i]) continue;
                        MTLRenderPassColorAttachmentDescriptor *a = g->pass.colorAttachments[i];
                        a.texture = from[i]->pass.colorAttachments[i].texture;
                        a.loadAction = MTLLoadActionLoad;
                        a.storeAction = MTLStoreActionStore;
                    }
                    memcpy(g->fmts, f, sizeof f);
                    g->recs = [NSMutableData new];
                    g->states = [NSMutableData new];
                    g->fixes = [NSMutableData new];
                    atomic_fetch_add(&joined_to, 1);
                } else {
                    at = g->states.length / sizeof(VkmRState);
                }
                NSUInteger r0 = g->recs.length;
                [g->recs appendData:s->recs];
                VkmRec *r = (VkmRec *)((char *)g->recs.mutableBytes + r0);
                for (NSUInteger i = 0, n = s->recs.length / sizeof(VkmRec); i < n; i++) r[i].state += (uint32_t)at;
                [g->states appendData:s->states];
                VkmRState *st = (VkmRState *)g->states.mutableBytes + at;
                void *const *vs = v.bytes;
                for (NSUInteger i = 0, n = v.length / sizeof(void *); i < n; i++) st[i].rps = vs[i];
                [g->fixes appendData:s->fixes];
                g->zw |= s->zw;
                g->sw |= s->sw;
            }
            if (g) encode_seg(c, g);
            long k = atomic_fetch_add(&joined_from, (long)all.count) + (long)all.count;
            if (getenv_int("VKM_JOIN_STATS") && k / 20000 != (k - (long)all.count) / 20000) vkm_log("vkmtl: joined passes: %ld made %ld", k, (long)joined_to);
        }
    }
    c->pass = pass;
    c->recs = recs;
    c->states = states;
    c->fixes = fixes;
    c->passFormats = formats;
    c->passZw = zw;
    c->passSw = sw;
    c->passW = w;
    c->passH = h;
}

// (`VKM_COPY_STATS=1`: what each pass loads from its targets and stores to them, uncompressed, by
// target; `0 draws` a pass that only clears, `z kept` one whose draws leave the depth as it was.)
static BOOL has_clear_ds(VkmCmd *c) {
    const VkmRec *r = c->recs.bytes;
    for (NSUInteger i = 0, n = c->recs.length / sizeof(VkmRec); i < n; i++) if (r[i].kind == REC_CLEAR_DS) return YES;
    return NO;
}
// (`VKM_PASS_LIST=<n>`: the passes of the frame after the n-th present, in order: what came before
// (`+c` compute or a barrier), targets by address and load action, draws, the scissors' union.)
BOOL vkm_plog(void) {
    unsigned long long at = getenv_int("VKM_PASS_LIST");
    return at && vkm_presents == at;
}
static void pass_list(VkmCmd *c) {
    if (!vkm_plog()) return;
    const VkmRec *r = c->recs.bytes;
    NSUInteger draws = 0, ind = 0;
    for (NSUInteger i = 0, n = c->recs.length / sizeof(VkmRec); i < n; i++) {
        if (r[i].kind == REC_DRAW || r[i].kind == REC_DRAW_INDEXED) draws++;
        if (r[i].kind == REC_DRAW_INDIRECT || r[i].kind == REC_DRAW_INDEXED_INDIRECT) draws++, ind++;
    }
    const VkmRState *st = c->states.bytes;
    NSUInteger x0 = 1 << 20, y0 = 1 << 20, x1 = 0, y1 = 0;
    for (NSUInteger i = 0, n = c->states.length / sizeof(VkmRState); i < n; i++) {
        MTLScissorRect q = st[i].sc;
        if (!q.width || !q.height) continue;
        x0 = MIN(x0, q.x), y0 = MIN(y0, q.y), x1 = MAX(x1, q.x + q.width), y1 = MAX(y1, q.y + q.height);
    }
    NSMutableString *t = [NSMutableString stringWithFormat:@"pass cb %p%s%s %ux%u draws %lu (%lu indirect) sc %lu,%lu-%lu,%lu", c, c->ranSince ? " +c" : "", c->qpend ? " +b" : "", c->passW, c->passH, (unsigned long)draws, (unsigned long)ind, (unsigned long)x0, (unsigned long)y0, (unsigned long)x1, (unsigned long)y1];
    for (int i = 0; i < 8; i++) {
        id<MTLTexture> x = c->pass.colorAttachments[i].texture;
        if (x) [t appendFormat:@" c%d:%lx/f%lu%s", i, ((uintptr_t)(__bridge void *)x >> 4) & 0xFFFFF, (unsigned long)x.pixelFormat, c->pass.colorAttachments[i].loadAction == MTLLoadActionLoad ? "" : "*"];
    }
    if (c->pass.depthAttachment.texture) [t appendFormat:@" z:%lx%s%s", ((uintptr_t)(__bridge void *)c->pass.depthAttachment.texture >> 4) & 0xFFFFF, c->pass.depthAttachment.loadAction == MTLLoadActionLoad ? "" : "*", c->passZw ? " w" : ""];
    if (c->pass.stencilAttachment.texture) [t appendFormat:@" s%s%s", c->pass.stencilAttachment.loadAction == MTLLoadActionLoad ? "" : "*", c->passSw ? " w" : ""];
    vkm_log("vkmtl: %s", t.UTF8String);
}
static uint32_t texel_bytes(MTLPixelFormat f) {
    return f == MTLPixelFormatStencil8 || f == MTLPixelFormatX32_Stencil8 || f < 20 ? 1 : f == MTLPixelFormatDepth16Unorm || f < 53 ? 2 : f >= 123 && f <= 125 ? 16 : f >= 103 && f <= 115 ? 8 : 4;
}
static void pass_note(VkmCmd *c, NSString *kind, id<MTLTexture> t, MTLLoadAction l, BOOL kept) {
    if (!t) return;
    uint32_t bpp = texel_bytes(t.pixelFormat);
    uint64_t b = (uint64_t)MIN(c->passW, t.width) * MIN(c->passH, t.height) * bpp;
    vkm_copy_note([NSString stringWithFormat:@"pass %@ %s%s%s%s f%lu %ux%u", kind, t.usage & (MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView) ? "" : "lean ", l == MTLLoadActionLoad ? "load+store" : "store", kept ? " z kept" : "", c->states.length ? "" : " 0 draws", (unsigned long)t.pixelFormat, c->passW, c->passH], l == MTLLoadActionLoad ? 2 * b : b);
}
static void pass_census(VkmCmd *c) {
    MTL4RenderPassDescriptor *p = c->pass;
    for (NSUInteger i = 0; i < c->passFormats.count; i++) pass_note(c, @"colour", p.colorAttachments[i].texture, p.colorAttachments[i].loadAction, NO);
    pass_note(c, @"depth", p.depthAttachment.texture, p.depthAttachment.loadAction, !c->passZw && p.depthAttachment.loadAction == MTLLoadActionLoad);
    pass_note(c, @"stencil", p.stencilAttachment.texture, p.stencilAttachment.loadAction, !c->passSw && p.stencilAttachment.loadAction == MTLLoadActionLoad);
}

static void encode_pass(VkmCmd *c) {
    if (vkm_copy_stats()) pass_census(c);
    if (getenv_int("VKM_PASS_LIST")) pass_list(c);
    // (`VKM_STORE_DROP=1`, a measurement: a loaded depth or stencil no draw of the pass writes is
    // not stored again. Metal calls what is left undefined; the GPU leaves the memory as it was.)
    if (getenv_int("VKM_STORE_DROP")) {
        MTL4RenderPassDescriptor *p = c->pass;
        if (p.depthAttachment.texture && !c->passZw && p.depthAttachment.loadAction == MTLLoadActionLoad && !has_clear_ds(c)) p.depthAttachment.storeAction = MTLStoreActionDontCare;
        if (p.stencilAttachment.texture && !c->passSw && p.stencilAttachment.loadAction == MTLLoadActionLoad && !has_clear_ds(c)) p.stencilAttachment.storeAction = MTLStoreActionDontCare;
    }
    VkmDevice *__unsafe_unretained d = c.device;
    // The indirect arguments' rewrites first, on the compute encoder (its own table).
    NSUInteger nf = c->fixes.length / sizeof(VkmFix);
    if (nf) {
        if (!c->itable) {
            MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
            td.maxBufferBindCount = 1;
            c->itable = [d.dev newArgumentTableWithDescriptor:td error:nil];
        }
        id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
        [e setArgumentTable:c->itable];
        [e setComputePipelineState:d.fixup];
        const VkmFix *f = c->fixes.bytes;
        for (NSUInteger i = 0; i < nf; i++) {
            id<MTLBuffer> rb;
            uint64_t ro;
            memcpy(vkm_ring(c, sizeof f[i], &rb, &ro), &f[i], sizeof f[i]);
            [c->itable setAddress:rb.gpuAddress + ro atIndex:0];
            [e dispatchThreads:MTLSizeMake(f[i].max, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        }
        [e setArgumentTable:c.table];
        vkm_end_compute(c);
    }
    // (`VKM_TRACE=<n>[@<present>]`, diagnosis: the first n passes, from that present on, logged with their draws' states.)
    static long trace = -1, from;
    static atomic_long traced;
    if (trace < 0) {
        const char *at = getenv("VKM_TRACE") ? strchr(getenv("VKM_TRACE"), '@') : NULL;
        from = at ? atol(at + 1) : 0;
        trace = getenv("VKM_TRACE") ? atol(getenv("VKM_TRACE")) : 0;
    }
    if (trace > 0 && (long)vkm_presents >= from && atomic_fetch_add(&traced, 1) < trace) {
        NSMutableString *t = [NSMutableString stringWithFormat:@"pass %ux%u colors", c->passW, c->passH];
        for (int i = 0; i < 8; i++) {
            id<MTLTexture> x = c->pass.colorAttachments[i].texture;
            if (x) [t appendFormat:@" [%d] tex %p parent %p %lu %lux%lu load %lu", i, x, x.parentTexture, (unsigned long)x.pixelFormat, (unsigned long)x.width, (unsigned long)x.height, (unsigned long)c->pass.colorAttachments[i].loadAction];
        }
        if (c->pass.depthAttachment.texture) [t appendFormat:@" depth %lu", (unsigned long)c->pass.depthAttachment.texture.pixelFormat];
        const VkmRec *rr = c->recs.bytes;
        const VkmRState *ss = c->states.bytes;
        NSUInteger nr = c->recs.length / sizeof(VkmRec), shown = 0;
        for (NSUInteger i = 0; i < nr && shown < 6; i++) {
            if (rr[i].kind == REC_BIND || rr[i].kind == REC_TIMESTAMP) continue;
            shown++;
            if (rr[i].kind == REC_CLEAR_DS) { [t appendString:@"; clear ds"]; continue; }
            const VkmRState *x = &ss[rr[i].state];
            [t appendFormat:@"; draw k%u prim %u n %u inst %u first %u rps %p vp %.0f,%.0f %.0fx%.0f z %.2f-%.2f sc %lu,%lu %lux%lu cull %u", rr[i].kind, rr[i].prim, rr[i].a32[0], rr[i].a32[1], rr[i].a32[2], x->rps,
                x->vp.originX, x->vp.originY, x->vp.width, x->vp.height, x->vp.znear, x->vp.zfar, (unsigned long)x->sc.x, (unsigned long)x->sc.y, (unsigned long)x->sc.width, (unsigned long)x->sc.height, x->cull];
        }
        [t appendFormat:@"; records %lu, present %llu, layers %lu", (unsigned long)nr, (unsigned long long)vkm_presents, (unsigned long)c->pass.renderTargetArrayLength];
        vkm_log("vkmtl: %s", t.UTF8String);
    }
    // (`l<targets>`, `ls<targets>` of `vkm_ab`, diagnosis: such a pass's colours are not loaded; nor stored: a bound, the picture breaks.)
    if (vkm_phase) {
        int n = 0;
        for (int i = 0; i < 8; i++) n += c->pass.colorAttachments[i].texture != nil;
        char w[2][24];
        snprintf(w[0], sizeof w[0], "l%d", n);
        snprintf(w[1], sizeof w[1], "ls%d", n);
        BOOL l = vkm_ab(w[0]), ls = vkm_ab(w[1]);
        // (`g0`, `gg`: the first pass of five colours or more after a present, cleared to 0, to rubbish, and not loaded: what
        // it does not cover, does anything read it?)
        static unsigned long long at;
        if (n >= 5 && at != vkm_presents) {
            at = vkm_presents;
            BOOL g0 = vkm_ab("g0"), gg = vkm_ab("gg");
            if (g0 || gg) {
                MTL4RenderPassDescriptor *q = [c->pass copy];
                for (int i = 0; i < 8; i++) {
                    if (!q.colorAttachments[i].texture || q.colorAttachments[i].loadAction != MTLLoadActionLoad) continue;
                    q.colorAttachments[i].loadAction = MTLLoadActionClear;
                    BOOL u = q.colorAttachments[i].texture.pixelFormat == MTLPixelFormatR32Uint;
                    double x = !gg ? 0 : u ? 2779096485.0 : 0.37;
                    q.colorAttachments[i].clearColor = MTLClearColorMake(x, x, x, x);
                }
                c->pass = q;
            }
        }
        // (`k<targets>x<width>`: such a pass draws nothing and clears nothing: its targets keep what an earlier frame drew, the
        // price of drawing again what has not changed.)
        snprintf(w[0], sizeof w[0], "k%dx%u", n, c->passW);
        if (vkm_ab(w[0])) {
            MTL4RenderPassDescriptor *q = [c->pass copy];
            for (int i = 0; i < 8; i++) if (q.colorAttachments[i].texture) q.colorAttachments[i].loadAction = MTLLoadActionLoad;
            if (q.depthAttachment.texture) q.depthAttachment.loadAction = MTLLoadActionLoad;
            if (q.stencilAttachment.texture) q.stencilAttachment.loadAction = MTLLoadActionLoad;
            c->pass = q;
            c->recs.length = 0;
        }
        if (l || ls) {
            MTL4RenderPassDescriptor *q = [c->pass copy];
            for (int i = 0; i < 8; i++) {
                if (q.colorAttachments[i].loadAction == MTLLoadActionLoad) q.colorAttachments[i].loadAction = MTLLoadActionDontCare;
                if (ls) q.colorAttachments[i].storeAction = MTLStoreActionDontCare;
            }
            c->pass = q;
        }
    }
    vkm_tiles(c->pass, nil); //~
    vkm_vis(c, nil, 0, NULL, nil); //~
    id<MTL4RenderCommandEncoder> e = [c.cb renderCommandEncoderWithDescriptor:c->pass];
    if (e) vkm_tiles(c->pass, e); //~
    if (!e) { static atomic_int n; if (atomic_fetch_add(&n, 1) < 5) vkm_log("vkmtl: no render encoder for a %ux%u pass", c->passW, c->passH); }
    // (After the arguments' rewrites above always.)
    // (`VKM_RBAR=1`, a test: the pass's queue barrier by stages, as WinMac's: compute and copies
    // before both stages, earlier passes' stages before the fragments only, so this pass's
    // vertices may run while the last pass's fragments finish. A vertex stage reading what an
    // earlier pass's fragments wrote would then race.)
    static int rbar = -1;
    if (rbar < 0) rbar = getenv("VKM_RBAR") && !strcmp(getenv("VKM_RBAR"), "1");
    if (vkm_enc_log()) {
        int n = 0;
        for (int i = 0; i < 8; i++) n += c->pass.colorAttachments[i].texture != nil;
        e.label = [NSString stringWithFormat:@"P%dx%u r%lu k%d", n, c->passW, (unsigned long)(c->recs.length / sizeof(VkmRec)), (int)vkm_phase];
    }
    one_px = NO;
    no_px = nil;
    fs_k = 0;
    BOOL by_stage = rbar;
    if (vkm_phase) {
        int n = 0;
        for (int i = 0; i < 8; i++) n += c->pass.colorAttachments[i].texture != nil;
        char w[2][24];
        snprintf(w[0], sizeof w[0], "s%d", n);
        snprintf(w[1], sizeof w[1], "s%dx%u", n, c->passW);
        one_px = vkm_ab(w[0]) || vkm_ab(w[1]);
        w[0][0] = w[1][0] = 'n';
        if (vkm_ab(w[0]) || vkm_ab(w[1])) {
            static id<MTLDepthStencilState> never;
            static dispatch_once_t o;
            dispatch_once(&o, ^{
                MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
                dd.depthCompareFunction = MTLCompareFunctionNever;
                never = [c.device.dev newDepthStencilStateWithDescriptor:dd];
            });
            no_px = never;
        }
        if (n >= 5 && fs_ab()) fs_k = vkm_ab("f0") ? 1 : vkm_ab("ft") ? 2 : 0;
        by_stage |= vkm_ab("rb");
    }
    // (For the target alone the pixels wait for the pixels; the vertices need not.)
    BOOL again = vkm_target_again(c, c->pass), px = again && !nf && !(vkm_phase && vkm_ab("xf"));
    BOOL qb = vkm_qbar(c, nf > 0 || again);
    vkm_target_note(c, c->pass);
    vkm_bstat[qb ? 4 : 5]++;
    if (qb) {
        if (px) {
            [e barrierAfterQueueStages:MTLStageFragment | MTLStageTile beforeStages:MTLStageFragment | MTLStageTile visibilityOptions:MTL4VisibilityOptionDevice];
        } else if (by_stage) {
            [e barrierAfterQueueStages:MTLStageDispatch | MTLStageBlit beforeStages:MTLStageVertex | MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
            [e barrierAfterQueueStages:MTLStageVertex | MTLStageFragment beforeStages:MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
        } else {
            [e barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        }
    }
    [e setArgumentTable:c.table atStages:MTLRenderStageVertex | MTLRenderStageFragment];
    const VkmRState *states = c->states.bytes, *last = NULL;
    const void *lastRps = NULL;
    const VkmRec *r = c->recs.bytes;
    NSUInteger n = c->recs.length / sizeof(VkmRec);
    for (NSUInteger i = 0; i < n; i++) {
        switch (r[i].kind) {
        case REC_BIND:
            [c.table setAddress:r[i].a64[0] atIndex:r[i].a32[0]];
            continue;
        case REC_TIMESTAMP: // (the heap unretained: the query pool outlives the command buffer's execution)
            [e writeTimestampWithGranularity:MTL4TimestampGranularityPrecise afterStage:MTLRenderStageFragment intoHeap:(__bridge id<MTL4CounterHeap>)(void *)(uintptr_t)r[i].a64[0] atIndex:r[i].a32[0]];
            continue;
        case REC_CLEAR_DS: {
            id<MTLRenderPipelineState> p = clear_pipe(d, c->passFormats);
            if (!p) continue;
            uint32_t asp = r[i].a32[0];
            float depth;
            memcpy(&depth, &r[i].a32[2], 4);
            VkmDsKey k = {.ztest = 1, .zwrite = (asp & VK_IMAGE_ASPECT_DEPTH_BIT) != 0, .zop = VK_COMPARE_OP_ALWAYS, .stest = (asp & VK_IMAGE_ASPECT_STENCIL_BIT) != 0,
                          .f = {0, 2, 2, VK_COMPARE_OP_ALWAYS}, .b = {0, 2, 2, VK_COMPARE_OP_ALWAYS}, .fm = {0xFF, 0xFF}, .bm = {0xFF, 0xFF}};
            uint32_t x = (uint32_t)r[i].a64[0], y = (uint32_t)(r[i].a64[0] >> 32), w = (uint32_t)r[i].a64[1], h = (uint32_t)(r[i].a64[1] >> 32);
            if (x >= c->passW || y >= c->passH) continue;
            w = MIN(w, c->passW - x);
            h = MIN(h, c->passH - y);
            [e setRenderPipelineState:p];
            [e setDepthStencilState:vkm_dss(d, &k)];
            [e setStencilReferenceValue:r[i].a32[1]];
            [e setViewport:(MTLViewport){x, y, w, h, depth, depth}];
            [e setScissorRect:(MTLScissorRect){x, y, w, h}];
            [e setCullMode:MTLCullModeNone];
            [e setDepthClipMode:MTLDepthClipModeClamp];
            [e setDepthBias:0 slopeScale:0 clamp:0];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            last = NULL;
            continue;
        }
        default: break;
        }
        const VkmRState *s = &states[r[i].state];
        // (The switch read once: getenv at every draw was ~0.7 ms a flip of the recording thread.)
        static int nodraw = -1;
        if (nodraw < 0) nodraw = getenv("VKM_DEBUG_NODRAW") != NULL;
        if (!s->rps || nodraw) continue;
        apply(e, s, last);
        last = s;
        lastRps = s->rps;
        MTLPrimitiveType pt = (MTLPrimitiveType)r[i].prim;
        if (vkm_vis(c, e, 1, r + i, (__bridge id<MTLRenderPipelineState>)s->rps)) continue; //~
        switch (r[i].kind) {
        case REC_DRAW:
            [e drawPrimitives:pt vertexStart:r[i].a32[2] vertexCount:r[i].a32[0] instanceCount:r[i].a32[1] baseInstance:r[i].a32[3]];
            break;
        case REC_DRAW_INDEXED:
            [e drawIndexedPrimitives:pt indexCount:r[i].a32[0] indexType:(MTLIndexType)r[i].a64[2] indexBuffer:r[i].a64[0] indexBufferLength:r[i].a64[1] instanceCount:r[i].a32[1] baseVertex:(int32_t)r[i].a32[2] baseInstance:r[i].a32[3]];
            break;
        case REC_DRAW_INDIRECT:
            [e drawPrimitives:pt indirectBuffer:r[i].a64[0]];
            break;
        case REC_DRAW_INDEXED_INDIRECT:
            [e drawIndexedPrimitives:pt indexType:(MTLIndexType)r[i].a64[3] indexBuffer:r[i].a64[1] indexBufferLength:r[i].a64[2] indirectBuffer:r[i].a64[0]];
            break;
        }
    }
    [e endEncoding];
    vkm_vis(c, nil, 2, NULL, nil); //~
    c->lastC0 = (__bridge void *)c->pass.colorAttachments[0].texture;
    c->lastDepth = (__bridge void *)c->pass.depthAttachment.texture;
    c->ranSince = NO;
    {
        static atomic_long passes, fixed;
        static int on = -1;
        if (on < 0) on = getenv("VKM_PASS_STATS") != NULL;
        if (on) {
            long k = atomic_fetch_add(&passes, 1) + 1;
            if (nf) atomic_fetch_add(&fixed, 1);
            if (k % 5000 == 0) vkm_log("vkmtl: pass stats: %ld of %ld passes with indirect rewrites", (long)fixed, k);
        }
    }
    // (`VKM_PROBE=1`, diagnosis: each colour pass's attachment 0 centre texel copied to a
    // shared ring; the texel of 16 passes ago logged.)
    static int probe = -1;
    if (probe < 0) probe = getenv("VKM_PROBE") != NULL;
    id<MTLTexture> pt0 = c->pass.colorAttachments[0].texture;
    if (probe && pt0) {
        static id<MTLBuffer> ring;
        static atomic_uint k;
        static char names[64][96];
        VkmDevice *dv = c.device;
        if (!ring) { ring = [dv.dev newBufferWithLength:64 * 256 options:MTLResourceStorageModeShared]; vkm_resident_add(dv, ring); vkm_resident_commit(dv); }
        unsigned i = atomic_fetch_add(&k, 1);
        if (i >= 16 && i < 400) {
            const uint32_t *v = (const uint32_t *)((const char *)ring.contents + ((i - 16) % 64) * 256);
            vkm_log("vkmtl: probe %s: %08x %08x %08x %08x", names[(i - 16) % 64], v[0], v[1], v[2], v[3]);
        }
        snprintf(names[i % 64], 96, "#%u rps %p %lux%lu fmt %lu tex %p", i, lastRps, (unsigned long)pt0.width, (unsigned long)pt0.height, (unsigned long)pt0.pixelFormat, pt0);
        memset((char *)ring.contents + (i % 64) * 256, 0xAB, 16);
        id<MTL4ComputeCommandEncoder> ce = vkm_cenc(c);
        [ce copyFromTexture:pt0 sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(pt0.width / 2, pt0.height / 2, 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:ring destinationOffset:(i % 64) * 256 destinationBytesPerRow:256 destinationBytesPerImage:256];
        vkm_end_compute(c);
    }
    c->pass = nil;
    c->recs = nil;
    c->states = nil;
    c->fixes = nil;
    c->curDirty = YES;
}

// ---------------------------------------------------------------------------------------------
// Scaling blits.

static id<MTLRenderPipelineState> blit_pipe(VkmDevice *d, MTLPixelFormat pf) {
    NSNumber *key = @(100000 + pf);
    @synchronized(d.clears) {
        id<MTLRenderPipelineState> p = d.clears[key];
        if (p) return p;
        static id<MTLLibrary> lib;
        if (!lib)
            lib = vkm_library(d, @"#include <metal_stdlib>\nusing namespace metal;\n"
                                  "struct V { float4 p [[position]]; float2 uv; };\n"
                                  "struct P { float4 src; float lod; float pad[3]; };\n"
                                  "vertex V blit_vs(uint v [[vertex_id]], constant P& p [[buffer(0)]]) {\n"
                                  "  float2 q = float2((v << 1) & 2, v & 2); V o; o.p = float4(q.x * 2.0 - 1.0, 1.0 - q.y * 2.0, 0.0, 1.0);\n"
                                  "  o.uv = p.src.xy + (p.src.zw - p.src.xy) * q; return o; }\n"
                                  "fragment float4 blit_fs(V i [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant P& p [[buffer(0)]]) {\n"
                                  "  return t.sample(s, i.uv, level(p.lod)); }\n");
        if (!lib) return nil;
        MTL4RenderPipelineDescriptor *pd = [MTL4RenderPipelineDescriptor new];
        pd.vertexFunctionDescriptor = fn(lib, @"blit_vs");
        pd.fragmentFunctionDescriptor = fn(lib, @"blit_fs");
        pd.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
        pd.colorAttachments[0].pixelFormat = pf;
        NSError *e = nil;
        p = vkm_make_render(d, pd, &e);
        if (!p) vkm_log("vkmtl: blit pipeline: %s", e.localizedDescription.UTF8String);
        else d.clears[key] = p;
        return p;
    }
}

static id<MTLSamplerState> blit_sampler(VkmDevice *d, BOOL linear) {
    static id<MTLSamplerState> s[2];
    @synchronized(d.clears) {
        if (!s[linear]) {
            MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
            sd.minFilter = sd.magFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
            sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
            sd.supportArgumentBuffers = YES;
            s[linear] = [d.dev newSamplerStateWithDescriptor:sd];
        }
        return s[linear];
    }
}

static void blit_scaled(VkmCmd *c, VkmImage *src, VkmImage *dst, const VkImageBlit *r, VkFilter f);
void vkm_blit_scaled(VkmCmd *c, VkmImage *src, VkmImage *dst, const VkImageBlit *r, VkFilter f) {
    @autoreleasepool { blit_scaled(c, src, dst, r, f); }
}

static void blit_scaled(VkmCmd *c, VkmImage *src, VkmImage *dst, const VkImageBlit *r, VkFilter f) {
    VkmDevice *__unsafe_unretained d = c.device;
    if (src.type != VK_IMAGE_TYPE_2D || dst.type != VK_IMAGE_TYPE_2D || r->srcSubresource.baseArrayLayer || r->dstSubresource.baseArrayLayer) {
        VKM_TODO("scaling blits other than 2D layer 0");
        return;
    }
    id<MTLRenderPipelineState> p = blit_pipe(d, dst.tex.pixelFormat);
    if (!p) return;
    if (!c->btable) {
        MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
        td.maxBufferBindCount = 1;
        td.maxTextureBindCount = 1;
        td.maxSamplerStateBindCount = 1;
        c->btable = [d.dev newArgumentTableWithDescriptor:td error:nil];
    }
    uint32_t sl = r->srcSubresource.mipLevel, dlv = r->dstSubresource.mipLevel;
    float sw = MAX(1u, src.extent.width >> sl), sh = MAX(1u, src.extent.height >> sl);
    VkOffset3D s0 = r->srcOffsets[0], s1 = r->srcOffsets[1], d0 = r->dstOffsets[0], d1 = r->dstOffsets[1];
    // (A flipped destination: the source's corners swapped instead.)
    if (d1.x < d0.x) { int t = d0.x; d0.x = d1.x; d1.x = t; t = s0.x; s0.x = s1.x; s1.x = t; }
    if (d1.y < d0.y) { int t = d0.y; d0.y = d1.y; d1.y = t; t = s0.y; s0.y = s1.y; s1.y = t; }
    uint32_t dw = MAX(1u, dst.extent.width >> dlv), dh = MAX(1u, dst.extent.height >> dlv);
    if (d0.x >= (int)dw || d0.y >= (int)dh || d1.x <= d0.x || d1.y <= d0.y) return;
    struct {
        float src[4];
        float lod, pad[3];
    } k = {{s0.x / sw, s0.y / sh, s1.x / sw, s1.y / sh}, (float)sl, {0, 0, 0}};
    id<MTLBuffer> rb;
    uint64_t ro;
    memcpy(vkm_ring(c, sizeof k, &rb, &ro), &k, sizeof k);
    vkm_end_compute(c);
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = dst.tex;
    rp.colorAttachments[0].level = dlv;
    BOOL whole = !d0.x && !d0.y && d1.x >= (int)dw && d1.y >= (int)dh;
    rp.colorAttachments[0].loadAction = whole ? MTLLoadActionDontCare : dst->lazy ? MTLLoadActionClear : MTLLoadActionLoad;
    if (dst->lazy && !whole) rp.colorAttachments[0].clearColor = vkm_clear_color(dst.tex.pixelFormat, &dst->lazyCol);
    dst->lazy = NO; // (`vkm_CmdBlitImage` left one that this pass takes whole)
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.renderTargetWidth = dw;
    rp.renderTargetHeight = dh;
    id<MTL4RenderCommandEncoder> e = [c.cb renderCommandEncoderWithDescriptor:rp];
    if (!e) { static atomic_int n; if (atomic_fetch_add(&n, 1) < 5) vkm_log("vkmtl: no blit encoder %ux%u", (unsigned)dw, (unsigned)dh); }
    if (vkm_qbar(c, vkm_target_again(c, rp))) [e barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    vkm_target_note(c, rp);
    [c->btable setAddress:rb.gpuAddress + ro atIndex:0];
    [c->btable setTexture:src.tex.gpuResourceID atIndex:0];
    [c->btable setSamplerState:blit_sampler(d, f == VK_FILTER_LINEAR).gpuResourceID atIndex:0];
    [e setArgumentTable:c->btable atStages:MTLRenderStageVertex | MTLRenderStageFragment];
    [e setRenderPipelineState:p];
    uint32_t w = MIN((uint32_t)(d1.x - d0.x), dw - d0.x), h = MIN((uint32_t)(d1.y - d0.y), dh - d0.y);
    [e setViewport:(MTLViewport){d0.x, d0.y, d1.x - d0.x, d1.y - d0.y, 0, 1}];
    [e setScissorRect:(MTLScissorRect){(NSUInteger)d0.x, (NSUInteger)d0.y, w, h}];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}
#pragma clang attribute pop
