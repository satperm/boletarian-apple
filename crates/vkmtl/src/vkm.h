// vkmtl: the Vulkan calls Regaliant's native renderer makes, implemented on Metal 4
// (docs/macos/METAL.md, F2c). Not a general Vulkan: the subset `crates/native` and
// `native_rt` use, with their conventions built in (the binding model of `crates/msl`,
// the bindless heap as argument buffers, the mirror as a placement sparse buffer).
//
// Handles are retained Objective-C objects (`VKM_NEW` / `VKM_GET` / `VKM_FREE`); ash calls the
// entry points `vkGetInstanceProcAddr` resolves (`proc.m`) with no loader in between.
#pragma once

#define VK_NO_PROTOTYPES
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <pthread.h>
#include <stdatomic.h>
#include <vulkan/vulkan.h>

#define VKM_NEW(T, obj) ((T)(__bridge_retained void *)(obj))
#define VKM_GET(Cls, h) ((__bridge Cls *)(void *)(h))
#define VKM_FREE(h)                                  \
    do {                                             \
        if (h) CFBridgingRelease((const void *)(h)); \
    } while (0)

// A pool around a call. The runtime's threads are Rust's and have none of their own: what Metal hands out "autoreleased" there
// stayed held for as long as the thread lived, 1.2 million small objects in the first 100 seconds of a play (2026-12-29).
// `VKM_POOLS=0`: none, as before.
void *vkm_pool_push(void);
void vkm_pool_pop(void **p);
#define VKM_POOL __attribute__((cleanup(vkm_pool_pop), unused)) void *pool_ = vkm_pool_push();

// The log line the runtime's logger shows (`vkm_log` in lib.rs; stderr before it is set).
void vkm_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
// (`VKM_BAR_STATS=1`, diagnosis: barriers by kind, logged every 250 presents: 0 compute encoders
// opened with a queue barrier, 1 without, 2 in-encoder barriers, 3 pipeline-change barriers,
// 4 render passes with a queue barrier, 5 without.)
extern _Atomic unsigned long long vkm_bstat[6];
int vkm_bar_stats(void);
void vkm_bar_note(VkPipelineStageFlags s, VkPipelineStageFlags d, uint32_t ni);
void vkm_bar_report(double per);
@class VkmDevice;
id<MTLComputePipelineState> vkm_spin_pipe(VkmDevice *d, long n);
extern _Atomic unsigned long long vkm_presents;
// A call the subset does not do: logged once per site.
#define VKM_TODO(what)                                   \
    do {                                                 \
        static atomic_bool said_;                        \
        if (!atomic_exchange(&said_, true)) vkm_log("vkmtl: not done yet: %s", what); \
    } while (0)

// From `crates/msl` (linked into the same binary).
int ds_spv_to_msl(const uint32_t *words, size_t n, uint32_t flags, char **out, char **err);
void ds_msl_free(char *p);
#define DS_MSL_V4 1u
#define DS_MSL_RECT 2u
#define DS_MSL_FLIP_Y 4u
#define DS_MSL_POINTS 8u
// Its buffer indices.
#define VKM_PUSH_BUFFER 27
#define VKM_HEAP_BUFFER0 28
int vkm_set0_buffer(uint32_t binding);

// ---------------------------------------------------------------------------------------------

@interface VkmInstance : NSObject
@end

@interface VkmPhys : NSObject
@property(nonatomic, direct, strong) id<MTLDevice> dev;
@end

@class VkmDevice;

@interface VkmQueue : NSObject
@property(nonatomic, direct, unsafe_unretained) VkmDevice *device;
@property(nonatomic, direct, strong) id<MTL4CommandQueue> q;
@end

@interface VkmDevice : NSObject
@property(nonatomic, direct, strong) VkmPhys *phys;
@property(nonatomic, direct, strong) id<MTLDevice> dev;
@property(nonatomic, direct, strong) id<MTLResidencySet> residency;
@property(nonatomic, direct, strong) id<MTL4Compiler> compiler;
@property(nonatomic, direct, strong) NSMutableArray<VkmQueue *> *queues;
@property(nonatomic, direct, strong) id<MTLComputePipelineState> fill32; // vkCmdFillBuffer's word pattern
@property(nonatomic, direct, strong) NSArray<id<MTLComputePipelineState>> *clearKs; // a 2D image set to one value: float, uint, int (cmd.m)
@property(nonatomic, direct, strong) id<MTLComputePipelineState> texels; // single texels set to one value (cmd.m, buf_img)
@property(nonatomic, direct, strong) id<MTLComputePipelineState> fixup; // indirect draws' arguments (count, rects)
@property(nonatomic, direct, strong) NSMapTable *libs;                   // libraries by their MSL's hash, held weakly (desc.m, `lib_hold`)
@property(nonatomic, direct, strong) NSMapTable *cps;                    // compute pipeline states by their MSL's hash, held weakly
@property(nonatomic, direct, strong) NSMutableDictionary *dss;           // depth-stencil states by key
@property(nonatomic, direct, strong) NSMutableDictionary *clears;        // in-pass clear pipelines by colour formats
@end

// Residency: every allocation the GPU may reach through an address is in the device's set; the
// set is committed before a submission when it changed.
typedef struct { uint64_t wall, cpu; } Tick;
Tick vkm_tick(void); // (mem.m, `VKM_SLOW_CALLS`)
Tick vkm_note_slow(Tick t, const char *what, uint64_t size);
void vkm_resident_add(VkmDevice *d, id<MTLAllocation> a);
void vkm_resident_remove(VkmDevice *d, id<MTLAllocation> a);
void vkm_resident_commit(VkmDevice *d);
void vkm_end_gate(void); // the process ends: does not come back
void vkm_end_setup(VkmDevice *d);

// Memory: a placement heap (sparse-compatible, 64 KiB pages) with one buffer over all of it, at
// whose offsets buffers are bound; host-visible kinds are shared and mapped through that buffer.
@interface VkmMemory : NSObject
@property(nonatomic, direct, strong) id<MTLHeap> heap;
@property(nonatomic, direct, strong) id<MTLBuffer> buf;
@property(nonatomic, direct) uint64_t size;
@property(nonatomic, direct) uint32_t type;
@end

@interface VkmBuffer : NSObject
@property(nonatomic, direct) uint64_t size;
@property(nonatomic, direct) VkBufferUsageFlags usage;
@property(nonatomic, direct) BOOL sparse;
@property(nonatomic, direct, strong) id<MTLBuffer> sparseBuf; // the sparse kind's own
@property(nonatomic, direct, strong) VkmMemory *mem;          // the bound memory (not sparse)
@property(nonatomic, direct) uint64_t memOff;
@end
// The Metal buffer a buffer's bytes are in and the offset of its byte 0 there.
id<MTLBuffer> vkm_buffer_mtl(VkmBuffer *b, uint64_t *base);
uint64_t vkm_buffer_address(VkmBuffer *b);

@interface VkmImage : NSObject {
  @public
    // A clear put off (`vkm_image_hint`, cmd.m), and whether the next clear may be.
    BOOL lazy, lazyDs, lazyNext;
    VkClearColorValue lazyCol;
    VkClearDepthStencilValue lazyDsv;
    VkImageSubresourceRange lazyRange;
    uint64_t lazyMask; // its layers still to clear (0: more than 64 layers, or a 3D image: all)
    // Destroyed (when, ms) and its views alive: what is left of it then is held by one of them (`vkm_dead_images`).
    double deadAt;
    _Atomic int views;
}
@property(nonatomic, direct, strong) MTLTextureDescriptor *desc;
@property(nonatomic, direct) VkFormat format;
@property(nonatomic, direct) VkImageType type;
@property(nonatomic, direct) VkExtent3D extent;
@property(nonatomic, direct) uint32_t levels, layers;
@property(nonatomic, direct) VkImageCreateFlags flags;
@property(nonatomic, direct) MTLSize tile; // a sparse image's tile in texels (0: a whole image)
@property(nonatomic, direct, strong) id<MTLTexture> tex;
@end

@interface VkmView : NSObject
@property(nonatomic, direct, strong) id<MTLTexture> tex;
@property(nonatomic, direct, strong) VkmImage *image;
@end

@interface VkmSampler : NSObject
@property(nonatomic, direct, strong) id<MTLSamplerState> s;
@end

typedef struct VkmBinding {
    uint32_t binding;
    VkDescriptorType type;
    uint32_t count;
} VkmBinding;

@interface VkmSetLayout : NSObject
@property(nonatomic, direct, strong) NSData *bindings; // VkmBinding[]
@property(nonatomic, direct) BOOL heap;                // the bindless heap's layout (image and sampler arrays)
@end

@interface VkmSet : NSObject {
  @public
    // Its buffers' (argument index, address) as the bind sets them; made at the first bind after a change (cmd.m): the
    // dictionaries below read at every bind were ~6% of the recording thread.
    BOOL flatOk;
    uint32_t nflat;
    struct {
        uint32_t at;
        uint64_t a;
    } flat[40];
}
@property(nonatomic, direct, strong) VkmSetLayout *layout;
// The heap's arrays by binding (0 sampled, 1 storage, 2 samplers): 8-byte resource ids.
@property(nonatomic, direct, strong) NSMutableDictionary<NSNumber *, id<MTLBuffer>> *arrays;
// Buffer bindings: binding -> GPU address.
@property(nonatomic, direct, strong) NSMutableDictionary<NSNumber *, NSNumber *> *addrs;
@property(nonatomic, direct, strong) NSMutableDictionary<NSNumber *, NSNumber *> *texs; // a set without a heap: binding -> texture resource id
@property(nonatomic, direct, strong) NSMutableDictionary<NSNumber *, NSNumber *> *smps; // binding -> sampler resource id
@end

@interface VkmPipeLayout : NSObject
@property(nonatomic, direct, strong) NSArray<VkmSetLayout *> *sets;
@end

@interface VkmShader : NSObject
@property(nonatomic, direct, strong) NSData *spirv;
@end

@interface VkmPipeline : NSObject {
  @public
    // Graphics, for the passes joined (gfx.m): its attachments' formats, what it was made of, the
    // same pipeline for passes with attachments more.
    uint16_t fmts[8];
    MTL4RenderPipelineDescriptor *desc;
    NSString *fsText; // (`VKM_FS_AB`)
    _Atomic(struct VkmVariant *) variants;
}
@property(nonatomic, direct) BOOL compute;
@property(nonatomic, direct, strong) id<MTLComputePipelineState> cps;
@property(nonatomic, direct, strong) NSArray<id<MTLComputePipelineState>> *alts; // its other texts' (`VKM_ALT_DIR`)
@property(nonatomic, direct, strong) NSString *name; // compute: "cs<FNV-1a of its SPIR-V>" (encoder labels, VKM_CS_DIR)
@property(nonatomic, direct) MTLSize local;
@property(nonatomic, direct, strong) id<MTLRenderPipelineState> rps;
@property(nonatomic, direct) BOOL rect;  // a rect list's: 6 vertices for each 3 (`DS_MSL_RECT`)
@property(nonatomic, direct) BOOL clamp; // depth clamp
@property(nonatomic, direct) BOOL drawid; // graphics: its vertex stage reads gl_DrawID (push constants' word 63)
@property(nonatomic, direct) uint32_t gid;
@property(nonatomic, direct) uint64_t bytes; // Metal's own count of its size (`vkm_mem_report`)
@property(nonatomic, direct) uint32_t cid; // a compute pipeline's number in this run (`VKM_LIVE`'s `bar`) // graphics: its number in order of creation (`VKM_LIVE`, `VKM_SRC_DIR`)
@end

// SPIR-V with specialization constants written in as defaults.
NSMutableData *vkm_specialize(NSData *spirv, const VkSpecializationInfo *si);
// MSL of a module, its library (cached by module and flags), compute pipeline states.
NSString *vkm_msl(NSData *spirv, uint32_t flags);
// The stages' libraries by their SPIR-V, without its MSL (cache.m).
BOOL vkm_names_on(void);
void vkm_text_key(NSData *spirv, uint32_t flags, const uint64_t *with, uint64_t k[2]);
NSString *vkm_name_get(const uint64_t k[2]);
void vkm_name_put(const uint64_t k[2], NSString *name);
id<MTLLibrary> vkm_metallib_named(id<MTLDevice> dev, NSString *n);
id<MTLLibrary> vkm_library_named(VkmDevice *d, NSString *name);
NSString *vkm_msl_cached(NSData *spirv, uint32_t flags, NSString *(*make)(NSData *, uint32_t));
NSString *vkm_entry(void);
BOOL vkm_copy_stats(void);
extern _Atomic unsigned long long vkm_presents; // presents made so far
BOOL vkm_plog(void); // the frame `VKM_PASS_LIST` names is being recorded: its commands are logged
void vkm_copy_note(NSString *kind, uint64_t bytes);
void vkm_copy_report(double presents);
void vkm_set_cache_dir(const char *dir, const char *tag);
BOOL vkm_alias_on(void);
uint64_t vkm_alias_base(void);
id<MTLHeap> vkm_alias_block(VkmDevice *d, uint64_t g, uint64_t *tile);
uint32_t vkm_alias_warm(double *ms, uint32_t *pages); // the heaps about to enter the set: their packed pages brought back first
void vkm_alias_binder(VkmDevice *d, id<MTL4CommandQueue> q, id<MTLBuffer> buf);
void vkm_alias_unmapped(uint64_t g, uint64_t n);
uint64_t vkm_alias_cold(void);
BOOL vkm_small_mac(void);
MTL4CommitOptions *vkm_commit_options(const char *what);
void vkm_submission_failed(NSError *e, const char *what);
NSString *vkm_cache_dir(void);
id<MTLLibrary> vkm_metallib_build(id<MTLDevice> dev, NSString *src, NSString *name, char *const *flags);
id<MTLLibrary> vkm_metallib_load(id<MTLDevice> dev, NSString *src, const char *opts, NSString **name);
void vkm_metallib_make(NSString *src, NSString *name, char *const *flags);
void vkm_metallib_keep(id<MTLLibrary> lib, NSString *name); // (a library compiled in the process, where there is no compiler to run)
BOOL vkm_library_write(id<MTLLibrary> lib, NSString *path); // libkeep.m
BOOL vkm_tools_there(void);
void vkm_archive_setup(id<MTLDevice> dev);
// A pipeline from the archives, else compiled and kept for the next session (`metallib.m`).
id<MTLComputePipelineState> vkm_make_compute(VkmDevice *d, MTL4ComputePipelineDescriptor *pd, NSError **e);
id<MTLRenderPipelineState> vkm_make_render(VkmDevice *d, MTL4PipelineDescriptor *pd, NSError **e);
id<MTLLibrary> vkm_source_library(VkmDevice *d, NSString *src);
void vkm_pipe_count(VkmPipeline *p);
void vkm_mem_report(VkmDevice *d);
extern _Atomic long vkm_mem_cmds, vkm_mem_allocs, vkm_mem_rings; // command buffers, their allocators' and upload rings' bytes
id<MTLLibrary> vkm_library(VkmDevice *d, NSString *src);
double vkm_now_ms(void);
extern __thread double vkm_t_msl, vkm_t_lib;
void vkm_pipe_times(BOOL compute, double msl, double lib, double pipe, double all);
id<MTLLibrary> vkm_module_library(VkmDevice *d, NSData *spirv, uint32_t flags);
id<MTLComputePipelineState> vkm_compute_state(VkmDevice *d, id<MTLLibrary> lib, NSString *entry);
id<MTLComputePipelineState> vkm_compute_state_sized(VkmDevice *d, id<MTLLibrary> lib, NSString *entry, MTLSize local);
int vkm_req_tpg(void);

// A command buffer: one MTL4 command buffer recorded at once (Metal 4's are made apart from any
// queue, like Vulkan's), its compute encoder opened on demand.
@interface VkmCmd : NSObject
@property(nonatomic, direct, unsafe_unretained) VkmDevice *device;
@property(nonatomic, direct, strong) id<MTL4CommandAllocator> allocator;
@property(nonatomic, direct, strong) id<MTL4CommandBuffer> cb;
@property(nonatomic, direct, strong) id<MTL4ComputeCommandEncoder> cenc;
@property(nonatomic, direct, strong) id<MTL4ArgumentTable> table;
@property(nonatomic, direct, strong) VkmPipeline *pipe;
@property(nonatomic, direct, strong) NSMutableArray<id<MTLBuffer>> *ring; // upload ring blocks (push constants, updates)
@property(nonatomic, direct) NSUInteger ringBlock, ringOff;
@property(nonatomic, direct) BOOL barrier; // a barrier recorded since the encoder's last command
@property(nonatomic, direct) BOOL recording;
// Earlier parts of this command buffer, committed before `cb` (an id<MTL4CommandBuffer>), and
// steps run on the queue between them at submit (`void (^)(id<MTL4CommandQueue>)`): mfx.m.
@property(nonatomic, direct, strong) NSMutableArray *segs;
@end
// `n` bytes of the command buffer's upload ring (16-byte aligned): its CPU pointer, buffer and offset.
void *vkm_ring(VkmCmd *c, size_t n, id<MTLBuffer> *buf, uint64_t *off);

@interface VkmSemaphore : NSObject
@property(nonatomic, direct, strong) id<MTLSharedEvent> ev;
@property(nonatomic, direct) BOOL timeline;
@property(nonatomic, direct) uint64_t next; // a binary one's: the value its next signal sets
@property(nonatomic, direct) uint64_t wait; // a binary one's: the value its next wait waits for
@end

@interface VkmFence : NSObject
@property(nonatomic, direct, strong) id<MTLSharedEvent> ev;
@property(nonatomic, direct) uint64_t target; // reached when signalled; 0: unsignalled and not submitted
@property(nonatomic, direct) BOOL signaled;   // made signalled
@end

#define VKM_TS_HEAP 4096u // (the most a Metal timestamp heap holds)
@interface VkmQueryPool : NSObject
@property(nonatomic, direct) uint32_t count;
@property(nonatomic, direct, strong) NSArray<id<MTL4CounterHeap>> *heaps; // timestamp pools: VKM_TS_HEAP entries each
@end

// Queue-side semaphore waits and signals (a binary semaphore's value its own), a fence's signal.
void vkm_sublog(char what, id q, id ev, uint64_t v);
void vkm_wait_sem(id<MTL4CommandQueue> q, VkSemaphore s, uint64_t v);
void vkm_signal_sem(id<MTL4CommandQueue> q, VkSemaphore s, uint64_t v);
void vkm_signal_fence(id<MTL4CommandQueue> q, VkFence f);

// Formats.
MTLPixelFormat vkm_format(VkFormat f);
BOOL vkm_sparse_images(void); // textures of 64 KiB tiles (`VKM_SPARSE_IMAGES=0`: none)
uint32_t vkm_format_bytes(VkFormat f); // bytes per texel or per 4x4 block
BOOL vkm_format_block(VkFormat f);
BOOL vkm_format_depth(VkFormat f);
BOOL vkm_format_stencil(VkFormat f);
