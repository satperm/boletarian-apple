// MetalFX's frame interpolation (Metal 4's `MTL4FXFrameInterpolator`, macOS 26): one picture made
// between every two of the game's, from both pictures and the newer one's depth and motion
// vectors. `vkm_fg_stage` keeps a frame's depth and vectors at its TAA (the executor's command
// buffer), `vkm_fg_frame` makes the picture in the presenter's command buffer, and the present
// (wsi.m) shows it first and the game's own half an interval later (`vkm_fg_take`).
// Off unless the runtime asks for it (`DS_FRAMEGEN=1`).
#import "vkm.h"
#import "cmd.h"
#import <MetalFX/MetalFX.h>
#include <pthread.h>

typedef struct VkmFgStage {
    VkImage depth, motion;
    uint32_t rw, rh; // the area drawn
    float jx, jy, mvx, mvy;
    float near, far, fovy; // (the angle in radians)
    uint32_t reset;
    uint64_t frame;
} VkmFgStage;

#define FG_SLOTS 4
static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;
static VkmFgStage st[FG_SLOTS];
static id<MTLTexture> sdepth[FG_SLOTS], smotion[FG_SLOTS];

static id<MTLTexture> tex_like(VkmDevice *d, id<MTLTexture> old, MTLPixelFormat f, NSUInteger w, NSUInteger h, MTLTextureUsage u, NSString *name) {
    if (old && old.pixelFormat == f && old.width == w && old.height == h && (old.usage & u) == u) return old;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    td.usage = u;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = [d.dev newTextureWithDescriptor:td];
    t.label = name;
    vkm_resident_add(d, t);
    return t;
}

// Frame `s->frame`'s depth and motion vectors copied into its slot (after every earlier command).
int vkm_fg_stage(VkCommandBuffer cbh, const VkmFgStage *s) {
    @autoreleasepool {
        VkmCmd *c = VKM_GET(VkmCmd, cbh);
        VkmDevice *d = c.device;
        id<MTLTexture> dep = VKM_GET(VkmImage, s->depth).tex, mot = VKM_GET(VkmImage, s->motion).tex;
        if (!dep || !mot || s->rw > dep.width || s->rh > dep.height || s->rw > mot.width || s->rh > mot.height) return -1;
        int i = s->frame % FG_SLOTS;
        pthread_mutex_lock(&lk);
        sdepth[i] = tex_like(d, sdepth[i], dep.pixelFormat, s->rw, s->rh, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, @"fg depth");
        smotion[i] = tex_like(d, smotion[i], mot.pixelFormat, s->rw, s->rh, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, @"fg motion");
        id<MTLTexture> td = sdepth[i], tm = smotion[i];
        st[i] = *s;
        pthread_mutex_unlock(&lk);
        id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
        [e barrierAfterEncoderStages:MTLStageDispatch | MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        MTLOrigin o = MTLOriginMake(0, 0, 0);
        MTLSize z = MTLSizeMake(s->rw, s->rh, 1);
        [e copyFromTexture:dep sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:z toTexture:td destinationSlice:0 destinationLevel:0 destinationOrigin:o];
        [e copyFromTexture:mot sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:z toTexture:tm destinationSlice:0 destinationLevel:0 destinationOrigin:o];
        c.barrier = YES;
        return 0;
    }
}

BOOL vkm_fg_used; // pictures are made
static id<MTL4FXFrameInterpolator> ip;
static id<MTLFence> fence;
static id<MTLTexture> prev, made[3];
// The interpolator gets the scene alone, the window's rectangle that depth and vectors cover, at the size they have (1080p at
// least): whole windows of 3456x2234 took it ~10 ms, and with bars above and below the vectors lay beside what they
// belong to (ghosts, until 2026-12-25). The HUD comes from the newest picture as it is, wherever it differs from the scene.
static id<MTLTexture> small[2], between;
static int sturn;
static id<MTLComputePipelineState> down_pipe, up_pipe;
static id<MTL4ArgumentTable> ct;
static id<MTLBuffer> cbuf;
typedef struct { float rect[4], small[2], pad[2]; } FgConst;
static const char *const SRC =
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct P { float4 rect; float2 size; float2 pad; };\n"
    "constexpr sampler ps(filter::linear, address::clamp_to_edge, coord::pixel);\n"
    "kernel void fg_down(texture2d<float> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]], constant P &p [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {\n"
    "  float2 k = p.rect.zw / p.size, c = p.rect.xy + (float2(g) + 0.5f) * k, o = 0.25f * k, lo = p.rect.xy + 0.5f, hi = p.rect.xy + p.rect.zw - 0.5f;\n"
    "  float3 x = src.sample(ps, clamp(c + float2(-o.x, -o.y), lo, hi)).rgb + src.sample(ps, clamp(c + float2(o.x, -o.y), lo, hi)).rgb\n"
    "    + src.sample(ps, clamp(c + float2(-o.x, o.y), lo, hi)).rgb + src.sample(ps, clamp(c + o, lo, hi)).rgb;\n"
    "  dst.write(float4(x * 0.25f, 1.0f), g);\n}\n"
    // (Catmull-Rom in five samples, the corners left out.)
    "static float3 cubic(texture2d<float> t, float2 c) {\n"
    "  float2 m = floor(c - 0.5f) + 0.5f, f = c - m;\n"
    "  float2 w0 = f * (-0.5f + f * (1.0f - 0.5f * f)), w1 = 1.0f + f * f * (-2.5f + 1.5f * f), w2 = f * (0.5f + f * (2.0f - 1.5f * f)), w3 = f * f * (-0.5f + 0.5f * f);\n"
    "  float2 w12 = w1 + w2, a = m - 1.0f, b = m + w2 / w12, d = m + 2.0f;\n"
    "  float4 x = float4(t.sample(ps, float2(b.x, a.y)).rgb, 1.0f) * (w12.x * w0.y) + float4(t.sample(ps, float2(a.x, b.y)).rgb, 1.0f) * (w0.x * w12.y)\n"
    "    + float4(t.sample(ps, b).rgb, 1.0f) * (w12.x * w12.y) + float4(t.sample(ps, float2(d.x, b.y)).rgb, 1.0f) * (w3.x * w12.y) + float4(t.sample(ps, float2(b.x, d.y)).rgb, 1.0f) * (w12.x * w3.y);\n"
    "  return saturate(x.rgb / x.w);\n}\n"
    "kernel void fg_up(texture2d<float> mid [[texture(0)]], texture2d<float> scene [[texture(1)]], texture2d<float> shown [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]], texture2d<float> cur [[texture(4)]], constant P &p [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {\n"
    "  float4 f = shown.read(g);\n"
    "  float2 at = float2(g) + 0.5f - p.rect.xy;\n"
    "  if (all(at > 0.0f) && all(at < p.rect.zw)) {\n"
    "    float3 h = scene.read(g).rgb, d = abs(f.rgb - h);\n"
    "    float a = saturate((max(d.r, max(d.g, d.b)) - 1.5f / 255.0f) * 12.0f);\n"
    // (Where nothing has moved, the newer scene's own fineness: with nothing moved at all this is that scene.)
    "    if (a < 1.0f) {\n"
    "      float2 q = at * p.size / p.rect.zw;\n"
    "      float3 m = cubic(mid, q), n = cubic(cur, q), e = abs(m - n);\n"
    "      float still = saturate(1.25f - max(e.r, max(e.g, e.b)) * 12.0f);\n"
    "      f.rgb = mix(saturate(m + (h - n) * still), f.rgb, a);\n"
    "    }\n"
    "  }\n"
    "  dst.write(f, g);\n}\n";

static BOOL pipes(VkmDevice *d) {
    static BOOL tried;
    if (tried) return up_pipe != nil;
    tried = YES;
    NSError *err = nil;
    id<MTLLibrary> lib = [d.dev newLibraryWithSource:@(SRC) options:nil error:&err];
    id<MTLFunction> f1 = [lib newFunctionWithName:@"fg_down"], f2 = [lib newFunctionWithName:@"fg_up"];
    down_pipe = f1 ? [d.dev newComputePipelineStateWithFunction:f1 error:&err] : nil;
    id<MTLComputePipelineState> u = f2 && down_pipe ? [d.dev newComputePipelineStateWithFunction:f2 error:&err] : nil;
    MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
    td.maxTextureBindCount = 5;
    td.maxBufferBindCount = 1;
    ct = [d.dev newArgumentTableWithDescriptor:td error:&err];
    cbuf = [d.dev newBufferWithLength:256 * 16 options:MTLResourceStorageModeShared];
    if (cbuf) vkm_resident_add(d, cbuf);
    if (ct && cbuf) up_pipe = u;
    if (!up_pipe) vkm_log("vkmtl: frame interpolation: its programs not made: %s", err.localizedDescription.UTF8String);
    return up_pipe != nil;
}
static uint64_t prev_frame;
static int turn;
static BOOL cut = YES;
static id<MTLTexture> pending;
static NSMutableArray *old_ips;
static MTLPixelFormat kc, kd, km;
static NSUInteger kiw, kih, kow, koh;

static BOOL ensure(VkmDevice *d, id<MTLTexture> col, id<MTLTexture> dep, id<MTLTexture> mot) {
    if (ip && kc == col.pixelFormat && kd == dep.pixelFormat && km == mot.pixelFormat && kiw == dep.width && kih == dep.height && kow == col.width && koh == col.height) return YES;
    static BOOL refused;
    if (refused) return NO;
    if (![MTLFXFrameInterpolatorDescriptor supportsMetal4FX:d.dev]) {
        vkm_log("vkmtl: MetalFX's frame interpolation is not offered on this device");
        refused = YES;
        return NO;
    }
    MTLFXFrameInterpolatorDescriptor *ds = [MTLFXFrameInterpolatorDescriptor new];
    ds.colorTextureFormat = col.pixelFormat;
    ds.outputTextureFormat = col.pixelFormat;
    ds.depthTextureFormat = dep.pixelFormat;
    ds.motionTextureFormat = mot.pixelFormat;
    ds.inputWidth = dep.width;
    ds.inputHeight = dep.height;
    ds.outputWidth = col.width;
    ds.outputHeight = col.height;
    // (Its own plain compiler, as the scaler's: mfx.m.)
    static id<MTL4Compiler> own;
    if (!own) own = [d.dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
    id<MTL4FXFrameInterpolator> n = [ds newFrameInterpolatorWithDevice:d.dev compiler:own];
    if (!n) {
        vkm_log("vkmtl: MetalFX's frame interpolator not made (colour %lu, depth %lu, motion %lu, %lux%lu to %lux%lu)", (unsigned long)col.pixelFormat, (unsigned long)dep.pixelFormat, (unsigned long)mot.pixelFormat, (unsigned long)dep.width, (unsigned long)dep.height, (unsigned long)col.width, (unsigned long)col.height);
        refused = YES;
        return NO;
    }
    MTLTextureUsage need[3] = {n.colorTextureUsage, n.depthTextureUsage, n.motionTextureUsage};
    id<MTLTexture> have[3] = {col, dep, mot};
    for (int i = 0; i < 3; i++)
        if ((have[i].usage & need[i]) != need[i]) {
            vkm_log("vkmtl: MetalFX's frame interpolator: input %d lacks usage 0x%lx (has 0x%lx)", i, (unsigned long)need[i], (unsigned long)have[i].usage);
            refused = YES;
            return NO;
        }
    if (!old_ips) old_ips = [NSMutableArray new];
    if (ip) [old_ips addObject:ip];
    while (old_ips.count > 3) [old_ips removeObjectAtIndex:0];
    if (!fence) fence = [d.dev newFence];
    ip = n;
    kc = col.pixelFormat, kd = dep.pixelFormat, km = mot.pixelFormat;
    kiw = dep.width, kih = dep.height, kow = col.width, koh = col.height;
    cut = YES;
    vkm_log("vkmtl: MetalFX's frame interpolator made: %lux%lu depth and vectors, pictures of %lux%lu", (unsigned long)kiw, (unsigned long)kih, (unsigned long)kow, (unsigned long)koh);
    return YES;
}

// In the presenter's command buffer, frame `frame`'s picture `final` made (the HUD and overlays
// on it) and the same without its HUD (`hudless`), the scene in the rectangle `x`, `y`, `w`, `h` of both: the picture
// between the last one and this recorded where both are the scene's in a row (1), else only kept for the next (0).
// `dt`: seconds between the two.
int vkm_fg_frame(VkCommandBuffer cbh, uint64_t frame, VkImage hudlessh, VkImage finalh, float dt, uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    @autoreleasepool {
        VkmCmd *c = VKM_GET(VkmCmd, cbh);
        VkmDevice *d = c.device;
        id<MTLTexture> hl = VKM_GET(VkmImage, hudlessh).tex, fin = VKM_GET(VkmImage, finalh).tex;
        if (!hl || !fin || !w || !h) return -1;
        int i = frame % FG_SLOTS;
        pthread_mutex_lock(&lk);
        VkmFgStage s = st[i];
        id<MTLTexture> dep = sdepth[i], mot = smotion[i];
        pthread_mutex_unlock(&lk);
        static unsigned nmade, nskip, ncut;
        BOOL staged = dep && mot && s.frame == frame;
        static int test = -1; // VKM_FG_TEST=1: the inputs alone, nothing made (what they cost); 2: no interpolator, the newer scene in its place
        static unsigned vw, vh; // VKM_FG_SIZE=<w>x<h>: the size worked at
        if (test < 0) {
            test = getenv("VKM_FG_TEST") ? atoi(getenv("VKM_FG_TEST")) : 0;
            if (getenv("VKM_FG_SIZE")) sscanf(getenv("VKM_FG_SIZE"), "%ux%u", &vw, &vh);
        }
        if (test == 1) return 0;
        if (!staged || !pipes(d)) {
            nskip++;
            cut = YES;
            prev_frame = 0;
            return 0;
        }
        NSUInteger sw = vw ? vw : MAX(dep.width, 1920), sh = vw ? vh : MAX(dep.height, sw * dep.height / dep.width);
        if (sw > w || sh > h) sw = w, sh = h;
        const MTLPixelFormat wf = MTLPixelFormatRGB10A2Unorm;
        const MTLTextureUsage su = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
        sturn ^= 1;
        id<MTLTexture> cur = small[sturn] = tex_like(d, small[sturn], wf, sw, sh, su, @"fg scene");
        if (!cur || !ensure(d, cur, dep, mot)) {
            nskip++;
            cut = YES;
            prev_frame = 0;
            return 0;
        }
        static unsigned cn;
        FgConst k = {{x, y, w, h}, {sw, sh}, {0, 0}};
        NSUInteger co = (cn++ % 16) * 256;
        memcpy((char *)cbuf.contents + co, &k, sizeof k);
        // (An encoder of its own after every earlier command of the queue.)
        vkm_end_compute(c);
        c->qpend = YES;
        id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
        [e setArgumentTable:ct];
        [e setComputePipelineState:down_pipe];
        [ct setTexture:hl.gpuResourceID atIndex:0];
        [ct setTexture:cur.gpuResourceID atIndex:1];
        [ct setAddress:cbuf.gpuAddress + co atIndex:0];
        [e dispatchThreads:MTLSizeMake(sw, sh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        BOOL follows = prev && prev != cur && prev.width == sw && prev.height == sh && prev_frame + 1 == frame && !s.reset;
        int r = 0;
        if (follows) {
            turn = (turn + 1) % 3;
            made[turn] = tex_like(d, made[turn], hl.pixelFormat, hl.width, hl.height, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead, @"fg picture");
            between = tex_like(d, between, wf, sw, sh, ip.outputTextureUsage | MTLTextureUsageShaderRead, @"fg scene between");
            [e updateFence:fence afterEncoderStages:MTLStageAll];
            vkm_end_compute(c);
            ip.colorTexture = cur;
            ip.prevColorTexture = prev;
            ip.depthTexture = dep;
            ip.motionTexture = mot;
            ip.outputTexture = between;
            ip.jitterOffsetX = s.jx;
            ip.jitterOffsetY = s.jy;
            ip.motionVectorScaleX = s.mvx;
            ip.motionVectorScaleY = s.mvy;
            ip.nearPlane = s.near;
            ip.farPlane = s.far;
            ip.fieldOfView = s.fovy * (180.0f / (float)M_PI);
            ip.aspectRatio = (float)s.rw / (float)s.rh;
            ip.deltaTime = dt;
            ip.depthReversed = YES;
            ip.shouldResetHistory = cut;
            ip.fence = fence;
            if (test != 2) [ip encodeToCommandBuffer:c.cb];
            // (The commands after it open after every earlier one of the queue, as after the scaler.)
            c->qpend = YES;
            e = vkm_cenc(c);
            [e setArgumentTable:ct];
            [e setComputePipelineState:up_pipe];
            [ct setTexture:(test == 2 ? cur : between).gpuResourceID atIndex:0];
            [ct setTexture:hl.gpuResourceID atIndex:1];
            [ct setTexture:fin.gpuResourceID atIndex:2];
            [ct setTexture:made[turn].gpuResourceID atIndex:3];
            [ct setTexture:cur.gpuResourceID atIndex:4];
            [e dispatchThreads:MTLSizeMake(hl.width, hl.height, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            cut = NO;
            pending = made[turn];
            r = 1;
            nmade++;
            vkm_fg_used = YES;
        } else {
            ncut++;
            cut = YES;
        }
        vkm_end_compute(c);
        c->qpend = YES;
        c.barrier = YES;
        prev = cur;
        prev_frame = frame;
        if ((nmade + nskip + ncut) % 600 == 0) vkm_log("vkmtl: frame interpolation: %u pictures made, %u game frames without depth and vectors, %u cuts", nmade, nskip, ncut);
        return r;
    }
}

// The picture made for the present that comes now (nil: none), taken once.
id<MTLTexture> vkm_fg_take(void) {
    id<MTLTexture> t = pending;
    pending = nil;
    return t;
}
