// MetalFX's temporal upscaler recorded into a vkmtl command buffer (the native upscalers' macOS
// backend, crates/native/src/upscale/mfx.rs): the inputs are Vulkan images of this driver, the
// scaler is MetalFX's Metal 4 one, encoded between the command buffer's own encoders.
#import "vkm.h"
#import "cmd.h"
#import <MetalFX/MetalFX.h>
#include <stdatomic.h>

typedef struct VkmMfxEval {
    VkImage color, depth, motion, output, exposure; // exposure: VK_NULL_HANDLE for auto exposure
    uint32_t rw, rh;                                // the inputs' area drawn
    float jx, jy;                                   // the jitter in render pixels
    float mvx, mvy;                                 // the motion vectors' scale to render pixels
    uint32_t reset, depthReversed;
    VkImage reactive; // the reactive mask at the render size (VK_NULL_HANDLE: none)
} VkmMfxEval;

// `VKM_MFX_REACTIVE=1`: the scaler takes the native upscalers' reactive mask (made from the title's
// TAA mask, as FSR's; WinMac gives MetalFX the title's), so that what the title's TAA treats as
// reactive (thin and dithered detail among it) favours the current frame. Off by default until
// the hair's sparkle is checked in play.
static BOOL reactive_on(void) {
    static int v = -1;
    if (v < 0) v = getenv("VKM_MFX_REACTIVE") && !strcmp(getenv("VKM_MFX_REACTIVE"), "1");
    return v == 1;
}

static id<MTLFXTemporalScalerBase> scaler; // an MTL4FX one, or (mode 7) a Metal 3 one
static MTLPixelFormat sc, sd, sm, so, sr;
static NSUInteger siw, sih, sow, soh;
static BOOL sauto;
static id<MTLFence> fence;
static NSMutableArray *retired; // scalers replaced: kept a few evaluations (the GPU may use them)
static id<MTLResidencySet> rs6; // the test of mode 6
static int mode = -1;           // VKM_MFX_SYNC: 1 MTL4FX in line with the fence (default since 2026-12-21: +0.44 FPS standing, no hang in 20 min), 7 Metal 3 apart, 0 without the fence, 2 no scaler, 5/6 tests

static int ensure(VkmDevice *d, id<MTLTexture> c, id<MTLTexture> dp, id<MTLTexture> m, id<MTLTexture> o, BOOL autoExp, id<MTLTexture> r) {
    MTLPixelFormat rf = r ? r.pixelFormat : MTLPixelFormatInvalid;
    if (scaler && sr == rf && sc == c.pixelFormat && sd == dp.pixelFormat && sm == m.pixelFormat && so == o.pixelFormat && siw == c.width && sih == c.height && sow == o.width && soh == o.height && sauto == autoExp) return 0;
    if (![MTLFXTemporalScalerDescriptor supportsDevice:d.dev]) {
        vkm_log("vkmtl: MetalFX's temporal scaler is not supported on this device");
        return -1;
    }
    MTLFXTemporalScalerDescriptor *ds = [MTLFXTemporalScalerDescriptor new];
    ds.colorTextureFormat = c.pixelFormat;
    ds.depthTextureFormat = dp.pixelFormat;
    ds.motionTextureFormat = m.pixelFormat;
    ds.outputTextureFormat = o.pixelFormat;
    ds.inputWidth = c.width;
    ds.inputHeight = c.height;
    ds.outputWidth = o.width;
    ds.outputHeight = o.height;
    ds.autoExposureEnabled = autoExp;
    if (r) {
        ds.reactiveMaskTextureEnabled = YES;
        ds.reactiveMaskTextureFormat = rf;
    }
    ds.inputContentPropertiesEnabled = YES;
    ds.inputContentMinScale = 1.0f;
    ds.inputContentMaxScale = 3.0f;
    // (Its own plain compiler: vkmtl's looks pipelines up in this session's archives.)
    static id<MTL4Compiler> own;
    if (!own && !getenv("VKM_MFX_SHARED_COMPILER")) own = [d.dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
    id<MTLFXTemporalScalerBase> s;
    if (mode == 7) {
        if ([ds respondsToSelector:@selector(setRequiresSynchronousInitialization:)]) [ds setValue:@YES forKey:@"requiresSynchronousInitialization"];
        s = (id<MTLFXTemporalScalerBase>)[ds newTemporalScalerWithDevice:d.dev];
    } else {
        s = (id<MTLFXTemporalScalerBase>)[ds newTemporalScalerWithDevice:d.dev compiler:own ? own : d.compiler];
    }
    if (!s) {
        vkm_log("vkmtl: MetalFX's temporal scaler was not made (colour %lu, depth %lu, motion %lu, output %lu, %lux%lu to %lux%lu)", (unsigned long)c.pixelFormat, (unsigned long)dp.pixelFormat, (unsigned long)m.pixelFormat, (unsigned long)o.pixelFormat, (unsigned long)c.width, (unsigned long)c.height, (unsigned long)o.width, (unsigned long)o.height);
        return -1;
    }
    MTLTextureUsage need[4] = {s.colorTextureUsage, s.depthTextureUsage, s.motionTextureUsage, s.outputTextureUsage};
    id<MTLTexture> have[4] = {c, dp, m, o};
    const char *names[4] = {"colour", "depth", "motion", "output"};
    for (int i = 0; i < 4; i++) {
        if ((have[i].usage & need[i]) != need[i]) {
            vkm_log("vkmtl: MetalFX's %s texture lacks usage 0x%lx (has 0x%lx)", names[i], (unsigned long)need[i], (unsigned long)have[i].usage);
            return -1;
        }
    }
    MTLTextureUsage ru = s.reactiveMaskTextureUsage;
    if (r && (r.usage & ru) != ru) {
        vkm_log("vkmtl: MetalFX's reactive mask lacks usage 0x%lx (has 0x%lx)", (unsigned long)ru, (unsigned long)r.usage);
        return -1;
    }
    if (r) vkm_log("vkmtl: MetalFX takes a reactive mask (fmt %lu %lux%lu)", (unsigned long)rf, (unsigned long)r.width, (unsigned long)r.height);
    if (!retired) retired = [NSMutableArray new];
    if (scaler) [retired addObject:scaler];
    while (retired.count > 4) [retired removeObjectAtIndex:0];
    if (!fence) fence = [d.dev newFence];
    scaler = s;
    sc = c.pixelFormat, sd = dp.pixelFormat, sm = m.pixelFormat, so = o.pixelFormat;
    siw = c.width, sih = c.height, sow = o.width, soh = o.height;
    sauto = autoExp;
    sr = rf;
    for (int i = 0; i < 4; i++) vkm_log("vkmtl: MetalFX %s: fmt %lu %lux%lu usage 0x%lx storage %lu heap %p type %lu sparse %d mips %lu samples %lu buffer %p", names[i], (unsigned long)have[i].pixelFormat, (unsigned long)have[i].width, (unsigned long)have[i].height, (unsigned long)have[i].usage, (unsigned long)have[i].storageMode, have[i].heap, (unsigned long)have[i].heap.type, (int)have[i].isSparse, (unsigned long)have[i].mipmapLevelCount, (unsigned long)have[i].sampleCount, have[i].buffer);
    vkm_log("vkmtl: MetalFX temporal scaler %lux%lu to %lux%lu (scale %.2f..%.2f)", (unsigned long)siw, (unsigned long)sih, (unsigned long)sow, (unsigned long)soh, s.inputContentMinScale, s.inputContentMaxScale);
    return 0;
}

static int mfx_eval(VkmCmd *c, const VkmMfxEval *e);

// The inputs cleaned before the scaler (mode 7; `VKM_MFX_CLEAN=0` leaves them raw). WinMac's
// finding (metal-bridge.sh, 2026-12): one +Inf texel in the HDR colour blackens MetalFX's
// frame, and a NaN in its history spreads as black blobs until a reset. Colour and motion
// are copied into textures of our own with non-finite values made 0 and the rest clamped to
// half's range; the title's exposure is copied into a 1x1 R16F, 1.0 when it is not finite or
// not above 0, else clamped to 1e-4..65504. A frame with a non-finite texel resets the next
// evaluation's history (the count comes back with the command buffer).
static id<MTLComputePipelineState> clean_pipe, expo_pipe;
static id<MTLTexture> cl_col, cl_mot, cl_exp;
static id<MTLBuffer> cbad;
static atomic_int creset;
static int clean_on = -1;

static BOOL clean_ready(VkmDevice *d, id<MTLTexture> col, id<MTLTexture> mot, BOOL withExp) {
    if (clean_on < 0) clean_on = !(getenv("VKM_MFX_CLEAN") && !strcmp(getenv("VKM_MFX_CLEAN"), "0"));
    if (!clean_on) return NO;
    if (!clean_pipe) {
        NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void clean(texture2d<float, access::read> ci [[texture(0)]], texture2d<float, access::write> co [[texture(1)]],\n"
            "                  texture2d<float, access::read> mi [[texture(2)]], texture2d<float, access::write> mo [[texture(3)]],\n"
            "                  device atomic_uint *bad [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
            "  if (p.x < ci.get_width() && p.y < ci.get_height()) {\n"
            "    float4 c = ci.read(p); bool4 f = isfinite(c);\n"
            "    if (!all(f)) atomic_fetch_add_explicit(&bad[0], 1u, memory_order_relaxed);\n"
            "    c = select(float4(0.0f), c, f);\n"
            "    co.write(float4(clamp(c.rgb, 0.0f, 65504.0f), clamp(c.a, -65504.0f, 65504.0f)), p);\n"
            "  }\n"
            "  if (p.x < mi.get_width() && p.y < mi.get_height()) {\n"
            "    float4 m = mi.read(p); bool4 f = isfinite(m);\n"
            "    if (!all(f.xy)) atomic_fetch_add_explicit(&bad[1], 1u, memory_order_relaxed);\n"
            "    mo.write(clamp(select(float4(0.0f), m, f), -65504.0f, 65504.0f), p);\n"
            "  }\n"
            "}\n"
            "kernel void expo(texture2d<float, access::read> s [[texture(0)]], texture2d<float, access::write> o [[texture(1)]],\n"
            "                 device atomic_uint *bad [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
            "  if (p.x != 0u || p.y != 0u) return;\n"
            "  float e = s.read(uint2(0u, 0u)).r;\n"
            "  if (!isfinite(e) || e <= 0.0f) { atomic_fetch_add_explicit(&bad[2], 1u, memory_order_relaxed); e = 1.0f; }\n"
            "  o.write(float4(clamp(e, 1e-4f, 65504.0f), 0.0f, 0.0f, 1.0f), uint2(0u, 0u));\n"
            "}\n";
        NSError *err = nil;
        id<MTLLibrary> lib = [d.dev newLibraryWithSource:src options:nil error:&err];
        id<MTLFunction> f1 = [lib newFunctionWithName:@"clean"], f2 = [lib newFunctionWithName:@"expo"];
        clean_pipe = f1 ? [d.dev newComputePipelineStateWithFunction:f1 error:&err] : nil;
        expo_pipe = f2 ? [d.dev newComputePipelineStateWithFunction:f2 error:&err] : nil;
        if (!clean_pipe || !expo_pipe) {
            vkm_log("vkmtl: MetalFX's input cleaning not made: %s", err.localizedDescription.UTF8String);
            clean_on = 0;
            return NO;
        }
        cbad = [d.dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
        memset(cbad.contents, 0, 16);
        vkm_resident_add(d, cbad);
        vkm_log("vkmtl: MetalFX's inputs cleaned (colour, motion, exposure; VKM_MFX_CLEAN=0 leaves them raw)");
    }
    id<MTLTexture> __strong *own[2] = {&cl_col, &cl_mot};
    id<MTLTexture> src[2] = {col, mot};
    for (int i = 0; i < 2; i++) {
        id<MTLTexture> t = *own[i];
        if (t && t.pixelFormat == src[i].pixelFormat && t.width == src[i].width && t.height == src[i].height) continue;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src[i].pixelFormat width:src[i].width height:src[i].height mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        *own[i] = [d.dev newTextureWithDescriptor:td];
        if (!*own[i]) { clean_on = 0; return NO; }
        vkm_resident_add(d, *own[i]); // (older ones stay in the set: a few small textures at most)
    }
    if (withExp && !cl_exp) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:1 height:1 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        cl_exp = [d.dev newTextureWithDescriptor:td];
        if (!cl_exp) { clean_on = 0; return NO; }
        vkm_resident_add(d, cl_exp);
    }
    return YES;
}

// The cleaning pass into `cb` (Metal 3, before the scaler's encode).
static void clean_encode(id<MTLCommandBuffer> cb, id<MTLTexture> col, id<MTLTexture> mot, id<MTLTexture> exp) {
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:clean_pipe];
    [ce setTexture:col atIndex:0];
    [ce setTexture:cl_col atIndex:1];
    [ce setTexture:mot atIndex:2];
    [ce setTexture:cl_mot atIndex:3];
    [ce setBuffer:cbad offset:0 atIndex:0];
    NSUInteger w = MAX(col.width, mot.width), h = MAX(col.height, mot.height);
    [ce dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    if (exp) {
        [ce setComputePipelineState:expo_pipe];
        [ce setTexture:exp atIndex:0];
        [ce setTexture:cl_exp atIndex:1];
        [ce dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    }
    [ce endEncoding];
}

// After the command buffer: the non-finite counts read and cleared, a reset asked for after one.
static void clean_done(void) {
    uint32_t *b = (uint32_t *)cbad.contents;
    uint32_t nc = b[0], nm = b[1], ne = b[2];
    if (nc || nm || ne) {
        b[0] = b[1] = b[2] = 0;
        if (nc || nm) atomic_store(&creset, 1);
        static atomic_int said;
        if (atomic_fetch_add(&said, 1) < 12) vkm_log("vkmtl: MetalFX's inputs: %u colour and %u motion texels not finite, exposure %s; cleaned%s", nc, nm, ne ? "not finite or not above 0" : "fine", (nc || nm) ? ", the next history reset" : "");
    }
}

// 0 when recorded, -1 when MetalFX cannot run with these images (said in the log).
int vkm_mfx_temporal(VkCommandBuffer cb, const VkmMfxEval *e) {
    @autoreleasepool {
        VkmCmd *c = VKM_GET(VkmCmd, cb);
        // (MetalFX's own CPU work under the platform's default float mode: the caller's thread
        // may run with the title's (flush to zero, alternate handling).)
#if defined(__aarch64__)
        uint64_t fpcr = __builtin_arm_rsr64("fpcr");
        static int said;
        if (!said++) vkm_log("vkmtl: MetalFX called with FPCR %#llx", (unsigned long long)fpcr);
        if (!getenv("VKM_MFX_KEEP_FPCR")) __builtin_arm_wsr64("fpcr", 0);
        int r = mfx_eval(c, e);
        __builtin_arm_wsr64("fpcr", fpcr);
        return r;
#else
        return mfx_eval(c, e);
#endif
    }
}

static int mfx_eval(VkmCmd *c, const VkmMfxEval *e) {
    {
        if (mode < 0) mode = getenv("VKM_MFX_SYNC") ? atoi(getenv("VKM_MFX_SYNC")) : 1;
        VkmDevice *d = c.device;
        id<MTLTexture> col = VKM_GET(VkmImage, e->color).tex, dep = VKM_GET(VkmImage, e->depth).tex, mot = VKM_GET(VkmImage, e->motion).tex, out = VKM_GET(VkmImage, e->output).tex;
        id<MTLTexture> exp = e->exposure && !getenv("VKM_MFX_AUTO") ? VKM_GET(VkmImage, e->exposure).tex : nil;
        if (!col || !dep || !mot || !out) return -1;
        if (getenv("VKM_MFX_OWN_TEX")) { // a test: textures of its own in the game's formats
            static id<MTLTexture> t[4];
            id<MTLTexture> g[4] = {col, dep, mot, out};
            for (int i = 0; i < 4; i++) {
                if (!t[i]) {
                    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:g[i].pixelFormat width:g[i].width height:g[i].height mipmapped:NO];
                    td.usage = g[i].usage; td.storageMode = MTLStorageModePrivate;
                    t[i] = [d.dev newTextureWithDescriptor:td];
                    if (mode == 6) {
                        if (!rs6) rs6 = [d.dev newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
                        [rs6 addAllocation:t[i]];
                        [rs6 commit];
                    } else vkm_resident_add(d, t[i]);
                }
            }
            col = t[0], dep = t[1], mot = t[2], out = t[3];
        }
        id<MTLTexture> rea = reactive_on() && e->reactive ? VKM_GET(VkmImage, e->reactive).tex : nil;
        if (ensure(d, col, dep, mot, out, exp == nil, rea)) return -1;
        // (After every earlier command: the compute encoder, opened with a queue barrier if
        // need be, signals the fence MetalFX waits for.)
        id<MTL4ComputeCommandEncoder> enc = vkm_cenc(c);
        BOOL creset_now = NO;
        if ((mode == 0 || mode == 1) && clean_ready(d, col, mot, exp != nil)) {
            // (The inputs cleaned in line, on this compute encoder, as mode 7 does on its Metal 3
            // buffer. The counts read here are an earlier frame's: a reset comes a frame later.)
            clean_done();
            creset_now = atomic_exchange(&creset, 0) != 0;
            static id<MTL4ArgumentTable> ct;
            if (!ct) {
                MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
                td.maxTextureBindCount = 4;
                td.maxBufferBindCount = 1;
                ct = [d.dev newArgumentTableWithDescriptor:td error:nil];
            }
            if (ct) {
                [enc barrierAfterEncoderStages:MTLStageDispatch | MTLStageBlit beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
                [enc setArgumentTable:ct];
                [enc setComputePipelineState:clean_pipe];
                [ct setTexture:col.gpuResourceID atIndex:0];
                [ct setTexture:cl_col.gpuResourceID atIndex:1];
                [ct setTexture:mot.gpuResourceID atIndex:2];
                [ct setTexture:cl_mot.gpuResourceID atIndex:3];
                [ct setAddress:cbad.gpuAddress atIndex:0];
                NSUInteger w = MAX(col.width, mot.width), h = MAX(col.height, mot.height);
                [enc dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                if (exp) {
                    [enc setComputePipelineState:expo_pipe];
                    [ct setTexture:exp.gpuResourceID atIndex:0];
                    [ct setTexture:cl_exp.gpuResourceID atIndex:1];
                    [enc dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                    exp = cl_exp;
                }
                [enc setArgumentTable:c.table];
                col = cl_col;
                mot = cl_mot;
                static int said;
                if (!said++) vkm_log("vkmtl: MetalFX in line (mode %d): its inputs cleaned on the compute encoder", mode);
            }
        }
        if (mode == 1) [enc updateFence:fence afterEncoderStages:MTLStageAll];
        vkm_end_compute(c);
        scaler.colorTexture = col;
        scaler.depthTexture = dep;
        scaler.motionTexture = mot;
        scaler.outputTexture = out;
        scaler.exposureTexture = exp;
        scaler.reactiveMaskTexture = rea;
        scaler.inputContentWidth = e->rw;
        scaler.inputContentHeight = e->rh;
        scaler.jitterOffsetX = e->jx;
        scaler.jitterOffsetY = e->jy;
        scaler.motionVectorScaleX = e->mvx;
        scaler.motionVectorScaleY = e->mvy;
        static int always = -1; // VKM_MFX_RESET=1: a new history every evaluation (a test)
        if (always < 0) always = getenv("VKM_MFX_RESET") && !strcmp(getenv("VKM_MFX_RESET"), "1");
        static int evals;
        if (++evals <= 4) vkm_log("vkmtl: MetalFX evaluation %d (reset %u, render %ux%u, jitter %.3f %.3f, vectors x%.1f x%.1f)", evals, e->reset, e->rw, e->rh, e->jx, e->jy, e->mvx, e->mvy);
        scaler.reset = e->reset != 0 || always || creset_now;
        scaler.depthReversed = e->depthReversed != 0;
        scaler.fence = mode == 1 ? fence : nil;
        if (mode == 7) {
            // (WinMac's way: a Metal 3 scaler in a command buffer of its own on a Metal 3 queue.
            // This command buffer is cut here: its part so far is committed at submit, the
            // queue signals an event, the scaler's command buffer waits for it, runs, signals
            // back, and the Metal 4 queue waits for that before the part after.)
            static id<MTLCommandQueue> lq;
            static id<MTLSharedEvent> lev;
            static uint64_t lv;
            if (!lq) {
                lq = [d.dev newCommandQueue];
                [lq addResidencySet:d.residency];
                lev = [d.dev newSharedEvent];
            }
            id<MTLFXTemporalScaler> ls = (id<MTLFXTemporalScaler>)scaler;
            VkmMfxEval ev = *e;
            BOOL rst = e->reset != 0 || always;
            BOOL cl = clean_ready(d, col, mot, exp != nil);
            id<MTLTexture> rcol = col, rmot = mot, rexp = exp;
            [c.cb endCommandBuffer];
            if (!c.segs) c.segs = [NSMutableArray new];
            [c.segs addObject:c.cb];
            [c.segs addObject:[^(id<MTL4CommandQueue> q) {
                id<MTLTexture> ucol = cl ? cl_col : rcol, umot = cl ? cl_mot : rmot, uexp = cl && rexp ? cl_exp : rexp;
                BOOL r2 = rst;
                if (cl && atomic_exchange(&creset, 0)) r2 = YES;
                ls.colorTexture = ucol;
                ls.depthTexture = dep;
                ls.motionTexture = umot;
                ls.outputTexture = out;
                ls.exposureTexture = uexp;
                ls.reactiveMaskTexture = rea;
                ls.inputContentWidth = ev.rw;
                ls.inputContentHeight = ev.rh;
                ls.jitterOffsetX = ev.jx;
                ls.jitterOffsetY = ev.jy;
                ls.motionVectorScaleX = ev.mvx;
                ls.motionVectorScaleY = ev.mvy;
                ls.reset = r2;
                ls.depthReversed = ev.depthReversed != 0;
                uint64_t v = ++lv;
                [q signalEvent:lev value:v];
                id<MTLCommandBuffer> lcb = [lq commandBufferWithUnretainedReferences];
                [lcb encodeWaitForEvent:lev value:v];
                if (cl) clean_encode(lcb, rcol, rmot, rexp);
                [ls encodeToCommandBuffer:lcb];
                [lcb encodeSignalEvent:lev value:++lv];
                [lcb addCompletedHandler:^(id<MTLCommandBuffer> b) {
                    if (cl) clean_done();
                    static atomic_int n;
                    if (b.error && atomic_fetch_add(&n, 1) < 8) vkm_log("vkmtl: MetalFX's command buffer: %s", b.error.localizedDescription.UTF8String);
                }];
                [lcb commit];
                [q waitForEvent:lev value:lv];
            } copy]];
            c.cb = [d.dev newCommandBuffer];
            [c.cb beginCommandBufferWithAllocator:c.allocator];
            [c.cb useResidencySet:d.residency];
            c.cenc = nil;
            c->qpend = YES;
            c->pushDirty = YES;
            return 0;
        }
        if (mode == 6) { // a test: a queue of its own with only its own textures resident (VKM_MFX_OWN_TEX=1)
            static id<MTL4CommandAllocator> al6;
            static id<MTL4CommandQueue> q6;
            if (!q6) { q6 = [d.dev newMTL4CommandQueue]; [q6 addResidencySet:rs6]; al6 = [d.dev newCommandAllocator]; }
            [al6 reset];
            id<MTL4CommandBuffer> own = [d.dev newCommandBuffer];
            [own beginCommandBufferWithAllocator:al6];
            [(id<MTL4FXTemporalScaler>)scaler encodeToCommandBuffer:own];
            [own endCommandBuffer];
            id<MTL4CommandBuffer> list[1] = {own};
            MTL4CommitOptions *co = [MTL4CommitOptions new];
            [co addFeedbackHandler:^(id<MTL4CommitFeedback> fb) { if (fb.error) vkm_log("vkmtl: MetalFX's own queue: %s", fb.error.localizedDescription.UTF8String); }];
            [q6 commit:list count:1 options:co];
        } else if (mode == 5) { // a test: its own command buffer on queue 3, committed at once (unordered)
            static id<MTL4CommandAllocator> al;
            if (!al) al = [d.dev newCommandAllocator];
            [al reset];
            id<MTL4CommandBuffer> own = [d.dev newCommandBuffer];
            [own beginCommandBufferWithAllocator:al];
            [own useResidencySet:d.residency];
            [(id<MTL4FXTemporalScaler>)scaler encodeToCommandBuffer:own];
            [own endCommandBuffer];
            id<MTL4CommandBuffer> list[1] = {own};
            [d.queues[3].q commit:list count:1];
        } else if (mode != 2) [(id<MTL4FXTemporalScaler>)scaler encodeToCommandBuffer:c.cb]; // 2: everything but the scaler (a test)
        // (The commands after it: the next encoder opens after every earlier one of the queue.)
        c->qpend = YES;
        c.barrier = YES;
        return 0;
    }
}
