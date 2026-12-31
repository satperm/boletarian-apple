// Instances nobody sees left out of an indirect draw (`vkm_inst_cull`): each instance's box against the
// depth the title's own depth pass has already drawn. A leech boss of 36,000 instances is mostly leeches
// behind leeches, and the G-buffer's vertex work for them is a tenth of the frame.
#import "vkm.h"
#import "cmd.h"
#include <pthread.h>

static const char *SRC =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct Job {\n"
    "  ulong inst, list, dst, recIn, recOut;\n"
    "  uint stride, first, cap, flags;\n"
    "  packed_float4 row[4];\n"
    "  packed_float2 jit, wind;\n"
    "  packed_float4 lo, hi;\n"
    "  float vp[6];\n"
    "  ulong prev, cur, mark;\n"
    "  uint most, ids;\n"
    "  ulong view;\n"
    "};\n"
    // The instance's box on the screen: gone when it is beside the picture, or when each texel it could
    // touch holds something nearer than the box's nearest corner.
    "static bool seen(constant Job &j, depth2d<float> z, uint id) {\n"
    "  device const float4 *m = (device const float4 *)(j.inst + ulong(j.stride) * id);\n"
    "  float4 mx = m[0], my = m[1], mz = m[2];\n"
    "  uint col = ((device const uint *)m)[24];\n"
    "  float f = 1.0f / max(0.1f, float((col >> 16) & 255) / 255.0f);\n"
    "  float3 lo = float4(j.lo).xyz, hi = float4(j.hi).xyz;\n"
    "  float2 w = abs(float2(j.wind)) * f;\n"
    "  lo.xy -= w; hi.xy += w;\n"
    "  float2 a = 1e9f, b = -1e9f;\n"
    "  float n = 0;\n"
    // (The view's constants as the GPU's own work left them for this pass; `row` and `jit` without their address.)
    "  float4 row[4]; float2 jit = float2(j.jit);\n"
    "  for (uint k = 0; k < 4; k++) row[k] = j.view ? ((device const float4 *)(j.view + 0xc0))[k] : float4(j.row[k]);\n"
    "  if (j.view) jit = *(device const float2 *)(j.view + 0x1c0);\n"
    "  for (uint c = 0; c < 8; c++) {\n"
    "    float4 p = float4(c & 1 ? hi.x : lo.x, c & 2 ? hi.y : lo.y, c & 4 ? hi.z : lo.z, 1);\n"
    "    float4 q = float4(dot(mx, p), dot(my, p), dot(mz, p), 1);\n"
    "    float4 s = float4(dot(row[0], q), dot(row[1], q), dot(row[2], q), dot(row[3], q));\n"
    "    if (!(s.w > 0.05f)) return true;\n"
    "    s.xy += jit * s.w;\n"
    "    float3 d = s.xyz / s.w;\n"
    "    a = min(a, d.xy); b = max(b, d.xy); n = max(n, d.z);\n"
    "  }\n"
    "  if (!all(isfinite(a)) || !all(isfinite(b)) || !isfinite(n)) return true;\n"
    "  float2 o = float2(j.vp[0], j.vp[1]), e = float2(j.vp[2], j.vp[3]);\n"
    "  float2 p = o + (a * 0.5f + 0.5f) * e, q = o + (b * 0.5f + 0.5f) * e;\n"
    "  float2 l = floor(min(p, q) - 0.1f), h = ceil(max(p, q) + 0.1f);\n"
    "  float2 size = float2(z.get_width(), z.get_height());\n"
    "  if (h.x <= 0 || h.y <= 0 || l.x >= size.x || l.y >= size.y) return false;\n"
    "  l = max(l, 0.0f); h = min(h, size);\n"
    "  if (any(h - l > 40.0f)) return true;\n"
    "  n = j.vp[4] + n * (j.vp[5] - j.vp[4]);\n"
    "  n += n * 1e-4f + 1e-7f;\n"
    // (Four texels a look; an odd edge looks at one more, which can only keep an instance.)
    "  constexpr sampler near4(coord::normalized, filter::nearest, address::clamp_to_edge);\n"
    "  for (float y = l.y; y < h.y; y += 2)\n"
    "    for (float x = l.x; x < h.x; x += 2)\n"
    "      if (any(z.gather(near4, float2(x + 1, y + 1) / size) <= n)) return true;\n"
    "  return false;\n"
    "}\n"
    "kernel void inst_cull(constant Job &j [[buffer(0)]], depth2d<float> z [[texture(0)]], uint i [[thread_position_in_grid]]) {\n"
    "  device const uint *r = (device const uint *)j.recIn;\n"
    "  device uint *o = (device uint *)j.recOut;\n"
    "  uint n = min(r[1], j.most);\n"
    "  if (i == 0) {\n"
    "    o[0] = ulong(r[0]) * n > (1ul << 28) ? 0 : r[0];\n"
    "    o[2] = r[2]; o[3] = r[3]; o[4] = r[4];\n"
    "    o[5] = n;\n"
    "  }\n"
    // (`cap` threads, as many as the draw had instances lately: each takes every `cap`-th.)
    "  for (; i < n; i += j.cap) {\n"
    "    uint id = ((device const uint *)j.list)[j.first + i];\n"
    // (1: those seen in the last frame, before the depth; 2: the others, looked up in the depth the first
    // ones and all before them left, and who is seen now for the next frame. What `prev` holds only
    // tells which of the two draws an instance: `mark` keeps it for the second.)
    "    if (j.flags == 1) {\n"
    "      bool s = j.prev && id < j.ids && ((device const uchar *)j.prev)[id];\n"
    "      ((device uchar *)j.mark)[i] = s;\n"
    "      if (!s) continue;\n"
    "    } else {\n"
    "      bool s = seen(j, z, id);\n"
    "      if (j.flags == 2) {\n"
    "        if (id < j.ids) ((device uchar *)j.cur)[id] = s;\n"
    "        if (((device const uchar *)j.mark)[i]) continue;\n"
    "      }\n"
    "      if (!s) continue;\n"
    "    }\n"
    "    uint k = atomic_fetch_add_explicit((device atomic_uint *)(o + 1), 1, memory_order_relaxed);\n"
    "    ((device uint *)j.dst)[k] = id;\n"
    "  }\n"
    "}\n";

static id<MTLComputePipelineState> seen_pipe;
static id<MTL4ArgumentTable> table;
static pthread_mutex_t lk = PTHREAD_MUTEX_INITIALIZER;

// The kernel is there. The first call has it made on a thread of its own (from source: up to 100 ms the frame
// need not wait for).
int vkm_inst_cull_ready(VkDevice dv) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id<MTLDevice> dev = VKM_GET(VkmDevice, dv).dev;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                NSError *err = nil;
                id<MTLLibrary> lib = [dev newLibraryWithSource:@(SRC) options:nil error:&err];
                id<MTLFunction> f = [lib newFunctionWithName:@"inst_cull"];
                MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
                td.maxTextureBindCount = 1;
                td.maxBufferBindCount = 1;
                id<MTL4ArgumentTable> t = [dev newArgumentTableWithDescriptor:td error:&err];
                id<MTLComputePipelineState> p = f && t ? [dev newComputePipelineStateWithFunction:f error:&err] : nil;
                if (!p) vkm_log("vkmtl: the unseen instances' kernel not made: %s", err.localizedDescription.UTF8String);
                pthread_mutex_lock(&lk);
                table = t;
                seen_pipe = p;
                pthread_mutex_unlock(&lk);
            }
        });
    });
    pthread_mutex_lock(&lk);
    int r = seen_pipe != nil;
    pthread_mutex_unlock(&lk);
    return r;
}

// `n` jobs (their GPU addresses, the most instances of each) against the depth view `dv`, in an encoder of their own.
void vkm_inst_cull(VkCommandBuffer cbh, VkImageView dv, const uint64_t *jobs, const uint32_t *caps, uint32_t n) {
    @autoreleasepool {
        VkmCmd *c = VKM_GET(VkmCmd, cbh);
        id<MTLTexture> z = VKM_GET(VkmView, dv).tex;
        if (z.textureType != MTLTextureType2D) z = [z newTextureViewWithPixelFormat:z.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)];
        vkm_end_compute(c);
        c->qpend = YES;
        id<MTL4ComputeCommandEncoder> e = vkm_cenc(c);
        pthread_mutex_lock(&lk);
        [e setArgumentTable:table];
        [e setComputePipelineState:seen_pipe];
        [table setTexture:z.gpuResourceID atIndex:0];
        for (uint32_t i = 0; i < n; i++) {
            [table setAddress:jobs[i] atIndex:0];
            [e dispatchThreads:MTLSizeMake(caps[i], 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        }
        pthread_mutex_unlock(&lk);
        vkm_end_compute(c);
        c.barrier = YES;
        c->qpend = YES;
    }
}
