// A command buffer's recording state, shared by cmd.m (compute, copies) and gfx.m (rendering).
#pragma once
#import "vkm.h"

// Graphics state as the draws see it (the Vulkan dynamic state, kept as Metal takes it).
typedef struct VkmRState {
    void *rps;          // id<MTLRenderPipelineState>, unretained (the pipeline holds it)
    void *pl;           // its VkmPipeline, unretained
    void *dss;          // id<MTLDepthStencilState>, unretained (the device's cache holds it)
    MTLViewport vp;
    MTLScissorRect sc;
    uint32_t cull, front, clamp;
    uint32_t refF, refB;
    float bias[3];
    float blend[4];
} VkmRState;

// A rendering instance's commands, encoded at vkCmdEndRendering (after the compute work its
// indirect draws need: Metal 4 has no indirect count).
enum { REC_BIND, REC_DRAW, REC_DRAW_INDEXED, REC_DRAW_INDIRECT, REC_DRAW_INDEXED_INDIRECT, REC_CLEAR_DS, REC_TIMESTAMP };
typedef struct VkmRec {
    uint32_t kind;
    uint32_t prim;   // MTLPrimitiveType
    uint32_t state;  // index into the instance's states
    uint32_t a32[4]; // counts and the like
    uint64_t a64[4]; // addresses, lengths
} VkmRec;

typedef struct VkmFix { // an indirect draw's arguments rewritten before the pass
    uint64_t src, cnt, dst;
    uint32_t stride, max, words, rect;
} VkmFix;

// The depth-stencil key (`vkm_dss`).
typedef struct VkmDsKey {
    uint8_t ztest, zwrite, zop, stest;
    uint8_t f[4], b[4];  // fail, pass, depth fail, compare
    uint8_t fm[2], bm[2]; // read and write masks
} VkmDsKey;

@interface VkmCmd () {
  @public
    uint8_t push[256];
    BOOL pushDirty;
    long allocBytes; // its allocator's size as last seen (`vkm_mem_report`)
    long allocUsual; // the most its first recordings took (`alloc_renew`)
    long allocBefore; // the same of the allocator before it
    int allocBegun; // recordings begun with this allocator, up to 200
    uint64_t addrs[31]; // the argument table's addresses as recorded

    // Rendering.
    BOOL rendering;
    NSMutableArray *pend; // passes ended and not encoded yet (`VkmSeg`, gfx.m: "Passes joined")
    BOOL ahead;           // the commands now recorded may run before those (`vkm_ahead`)
    BOOL hoist;           // `cenc` is an encoder of such commands
    NSMutableString *encTxt; // (`VKM_ENC_LOG`: what the open compute encoder holds)
    unsigned long long encNo;
    BOOL pendWrites;      // a draw of those passes writes memory: nothing runs before them
    id<MTL4ArgumentTable> htable; // the bindings of the commands run ahead: the passes' own stay as they were
    BOOL markClean; // nothing encoded since the last buffer marker's barrier (`vkm_CmdWriteBufferMarkerAMD`)
    BOOL ranSince; // compute work or a barrier since the last render pass ended (`VKM_PASS_STATS`)
    void *lastC0, *lastDepth; // the last pass's first colour and depth textures
    MTL4RenderPassDescriptor *pass;
    NSMutableData *recs;   // VkmRec
    NSMutableData *states; // VkmRState
    NSMutableData *fixes;  // VkmFix
    VkmRState cur;         // the state being recorded
    BOOL curDirty;         // `cur` not yet in `states`
    VkmDsKey ds;
    BOOL dsDirty;
    VkmPipeline *gpipe;
    uint32_t topology; // VkPrimitiveTopology
    uint64_t indexAddr, indexLen;
    uint32_t indexType; // MTLIndexType
    NSMutableArray *passFormats; // the colour formats of the instance (for in-pass clears)
    BOOL passZw, passSw; // the pass has a draw that writes depth, that tests stencil
    uint32_t passW, passH;
    BOOL biasOn;
    float biasRaw[3]; // constant, clamp, slope (Vulkan's order)
    id<MTL4ArgumentTable> itable; // the internal kernels' (indirect arguments' rewrite)
    id<MTL4ArgumentTable> btable; // the scaling blit's (a texture, a sampler, its constants)
    BOOL pbar;  
    BOOL tbar;  // a barrier after copies alone (`VKM_STAGE_BAR`: a Vulkan barrier from the transfer stage)  // a barrier for a pipeline change alone (`pre_dispatch`), no Vulkan barrier
    uint32_t nwrote; // the targets drawn into since the last queue barrier (`vkm_target_again`)
    struct { const void *tex; uint32_t level, slice; } wrote[24];
    BOOL qpend; // a Vulkan barrier since the last queue barrier (`vkm_qbar`), or the command buffer's start
}
@end

id<MTL4ComputeCommandEncoder> vkm_cenc(VkmCmd *c);
void vkm_end_compute(VkmCmd *c);
void vkm_flush_passes(VkmCmd *c); // the passes put off encoded (`VkmSeg`)
void vkm_set_addr(VkmCmd *c, uint32_t i, uint64_t a);
void vkm_push_upload(VkmCmd *c);
// A scaling blit: a triangle sampling `src` drawn over the destination rectangle.
void vkm_blit_scaled(VkmCmd *c, VkmImage *src, VkmImage *dst, const VkImageBlit *r, VkFilter f);

int vkm_trace_on(void);

// `VKM_PROF=1` (prof.m): the GPU's time by compute pipeline.
int vkm_prof_on(void);
uint32_t vkm_prof_begin(VkmCmd *c);
void vkm_prof_end(VkmCmd *c, uint32_t i, NSString *name);
NSArray *vkm_prof_take(NSArray<id<MTL4CommandBuffer>> *cbs);
void vkm_prof_resolve(NSArray *recs);
// Whether a new encoder begins with a queue barrier (after every earlier command of the queue):
// with `VKM_LAZY_BAR=0` always, else only when a Vulkan barrier came since the last one (Vulkan
// orders commands only across barriers) or `force`. Clears the pending barrier.
BOOL vkm_qbar(VkmCmd *c, BOOL force);
// Whether a pass draws into a target an earlier pass drew into with no queue barrier between them; its own targets noted
// by `vkm_target_note`, after its `vkm_qbar`.
BOOL vkm_target_again(VkmCmd *c, MTL4RenderPassDescriptor *p);
void vkm_target_note(VkmCmd *c, MTL4RenderPassDescriptor *p);
// The clear of `im` put off, recorded now (cmd.m).
void vkm_settle(VkmCmd *c, VkmImage *im);
MTLClearColor vkm_clear_color(MTLPixelFormat pf, const VkClearColorValue *col);
extern _Atomic long vkm_lazy_n[4]; // clears put off: made a pass's load, recorded after all, never needed

