// Formats, memory, buffers, images, views and samplers.
#import "vkm.h"
#import <objc/runtime.h>

@implementation VkmMemory
@end
@implementation VkmBuffer
@end
// Images destroyed and not gone, for the report: a view nobody destroyed keeps its image, that one's texture, and that
// one the whole heap it lies in.
_Atomic long vkm_dead_n;
static pthread_mutex_t dead_lock = PTHREAD_MUTEX_INITIALIZER;
static NSHashTable<VkmImage *> *dead_tab;
@implementation VkmImage
- (void)dealloc {
    if (deadAt) vkm_dead_n--;
}
@end
@implementation VkmView
- (void)dealloc {
    if (self.image) self.image->views--;
}
@end
void vkm_dead_images(char *o, size_t n) {
    double now = vkm_now_ms();
    uint64_t b = 0;
    long k = 0;
    int said = 0;
    size_t at = 0;
    char w[600] = "";
    pthread_mutex_lock(&dead_lock);
    for (VkmImage *im in dead_tab) {
        if (now - im->deadAt < 30000) continue;
        uint64_t s = im.tex.allocatedSize;
        k++, b += s;
        if (said++ < 8 && at < sizeof w - 80) at += (size_t)snprintf(w + at, sizeof w - at, "; %ux%ux%u f%d l%u, %d views, %.0f s", im.extent.width, im.extent.height, im.layers, im.format, im.levels, (int)im->views, (now - im->deadAt) / 1000);
    }
    pthread_mutex_unlock(&dead_lock);
    snprintf(o, n, "images destroyed over 30 s ago and still held %ld, %.0f MiB%s", k, b / 1048576.0, w);
}
@implementation VkmSampler
@end

// ---------------------------------------------------------------------------------------------
// Formats: those the guest's formats map to (`gpu::images::vk_format`), the exports and the
// presenter's. Apple GPUs have no 24-bit depth: D24 kinds become 32-bit float depth (METAL.md).

typedef struct {
    VkFormat vk;
    MTLPixelFormat mtl;
    uint8_t bytes; // per texel, or per 4x4 block
    uint8_t kind;  // 0 colour, 1 block, 2 depth, 3 depth+stencil, 4 stencil
} Fmt;

static const Fmt FMTS[] = {
    {VK_FORMAT_R8_UNORM, MTLPixelFormatR8Unorm, 1, 0},
    {VK_FORMAT_R8_SNORM, MTLPixelFormatR8Snorm, 1, 0},
    {VK_FORMAT_R8_UINT, MTLPixelFormatR8Uint, 1, 0},
    {VK_FORMAT_R8_SINT, MTLPixelFormatR8Sint, 1, 0},
    {VK_FORMAT_R8_SRGB, MTLPixelFormatR8Unorm_sRGB, 1, 0},
    {VK_FORMAT_R16_UNORM, MTLPixelFormatR16Unorm, 2, 0},
    {VK_FORMAT_R16_SNORM, MTLPixelFormatR16Snorm, 2, 0},
    {VK_FORMAT_R16_UINT, MTLPixelFormatR16Uint, 2, 0},
    {VK_FORMAT_R16_SINT, MTLPixelFormatR16Sint, 2, 0},
    {VK_FORMAT_R16_SFLOAT, MTLPixelFormatR16Float, 2, 0},
    {VK_FORMAT_R8G8_UNORM, MTLPixelFormatRG8Unorm, 2, 0},
    {VK_FORMAT_R8G8_SNORM, MTLPixelFormatRG8Snorm, 2, 0},
    {VK_FORMAT_R8G8_UINT, MTLPixelFormatRG8Uint, 2, 0},
    {VK_FORMAT_R8G8_SINT, MTLPixelFormatRG8Sint, 2, 0},
    {VK_FORMAT_R8G8_SRGB, MTLPixelFormatRG8Unorm_sRGB, 2, 0},
    {VK_FORMAT_B5G6R5_UNORM_PACK16, MTLPixelFormatB5G6R5Unorm, 2, 0},
    {VK_FORMAT_R32_UINT, MTLPixelFormatR32Uint, 4, 0},
    {VK_FORMAT_R32_SINT, MTLPixelFormatR32Sint, 4, 0},
    {VK_FORMAT_R32_SFLOAT, MTLPixelFormatR32Float, 4, 0},
    {VK_FORMAT_R16G16_UNORM, MTLPixelFormatRG16Unorm, 4, 0},
    {VK_FORMAT_R16G16_SNORM, MTLPixelFormatRG16Snorm, 4, 0},
    {VK_FORMAT_R16G16_UINT, MTLPixelFormatRG16Uint, 4, 0},
    {VK_FORMAT_R16G16_SINT, MTLPixelFormatRG16Sint, 4, 0},
    {VK_FORMAT_R16G16_SFLOAT, MTLPixelFormatRG16Float, 4, 0},
    {VK_FORMAT_B10G11R11_UFLOAT_PACK32, MTLPixelFormatRG11B10Float, 4, 0},
    {VK_FORMAT_E5B9G9R9_UFLOAT_PACK32, MTLPixelFormatRGB9E5Float, 4, 0},
    {VK_FORMAT_A2B10G10R10_UNORM_PACK32, MTLPixelFormatRGB10A2Unorm, 4, 0},
    {VK_FORMAT_A2B10G10R10_UINT_PACK32, MTLPixelFormatRGB10A2Uint, 4, 0},
    {VK_FORMAT_A2R10G10B10_UNORM_PACK32, MTLPixelFormatBGR10A2Unorm, 4, 0},
    {VK_FORMAT_R8G8B8A8_UNORM, MTLPixelFormatRGBA8Unorm, 4, 0},
    {VK_FORMAT_R8G8B8A8_SNORM, MTLPixelFormatRGBA8Snorm, 4, 0},
    {VK_FORMAT_R8G8B8A8_UINT, MTLPixelFormatRGBA8Uint, 4, 0},
    {VK_FORMAT_R8G8B8A8_SINT, MTLPixelFormatRGBA8Sint, 4, 0},
    {VK_FORMAT_R8G8B8A8_SRGB, MTLPixelFormatRGBA8Unorm_sRGB, 4, 0},
    {VK_FORMAT_B8G8R8A8_UNORM, MTLPixelFormatBGRA8Unorm, 4, 0},
    {VK_FORMAT_B8G8R8A8_SRGB, MTLPixelFormatBGRA8Unorm_sRGB, 4, 0},
    {VK_FORMAT_R32G32_UINT, MTLPixelFormatRG32Uint, 8, 0},
    {VK_FORMAT_R32G32_SINT, MTLPixelFormatRG32Sint, 8, 0},
    {VK_FORMAT_R32G32_SFLOAT, MTLPixelFormatRG32Float, 8, 0},
    {VK_FORMAT_R16G16B16A16_UNORM, MTLPixelFormatRGBA16Unorm, 8, 0},
    {VK_FORMAT_R16G16B16A16_SNORM, MTLPixelFormatRGBA16Snorm, 8, 0},
    {VK_FORMAT_R16G16B16A16_UINT, MTLPixelFormatRGBA16Uint, 8, 0},
    {VK_FORMAT_R16G16B16A16_SINT, MTLPixelFormatRGBA16Sint, 8, 0},
    {VK_FORMAT_R16G16B16A16_SFLOAT, MTLPixelFormatRGBA16Float, 8, 0},
    {VK_FORMAT_R32G32B32A32_UINT, MTLPixelFormatRGBA32Uint, 16, 0},
    {VK_FORMAT_R32G32B32A32_SINT, MTLPixelFormatRGBA32Sint, 16, 0},
    {VK_FORMAT_R32G32B32A32_SFLOAT, MTLPixelFormatRGBA32Float, 16, 0},
    {VK_FORMAT_BC1_RGB_UNORM_BLOCK, MTLPixelFormatBC1_RGBA, 8, 1},
    {VK_FORMAT_BC1_RGBA_UNORM_BLOCK, MTLPixelFormatBC1_RGBA, 8, 1},
    {VK_FORMAT_BC1_RGBA_SRGB_BLOCK, MTLPixelFormatBC1_RGBA_sRGB, 8, 1},
    {VK_FORMAT_BC2_UNORM_BLOCK, MTLPixelFormatBC2_RGBA, 16, 1},
    {VK_FORMAT_BC2_SRGB_BLOCK, MTLPixelFormatBC2_RGBA_sRGB, 16, 1},
    {VK_FORMAT_BC3_UNORM_BLOCK, MTLPixelFormatBC3_RGBA, 16, 1},
    {VK_FORMAT_BC3_SRGB_BLOCK, MTLPixelFormatBC3_RGBA_sRGB, 16, 1},
    {VK_FORMAT_BC4_UNORM_BLOCK, MTLPixelFormatBC4_RUnorm, 8, 1},
    {VK_FORMAT_BC4_SNORM_BLOCK, MTLPixelFormatBC4_RSnorm, 8, 1},
    {VK_FORMAT_BC5_UNORM_BLOCK, MTLPixelFormatBC5_RGUnorm, 16, 1},
    {VK_FORMAT_BC5_SNORM_BLOCK, MTLPixelFormatBC5_RGSnorm, 16, 1},
    {VK_FORMAT_BC6H_UFLOAT_BLOCK, MTLPixelFormatBC6H_RGBUfloat, 16, 1},
    {VK_FORMAT_BC6H_SFLOAT_BLOCK, MTLPixelFormatBC6H_RGBFloat, 16, 1},
    {VK_FORMAT_BC7_UNORM_BLOCK, MTLPixelFormatBC7_RGBAUnorm, 16, 1},
    {VK_FORMAT_BC7_SRGB_BLOCK, MTLPixelFormatBC7_RGBAUnorm_sRGB, 16, 1},
    {VK_FORMAT_D16_UNORM, MTLPixelFormatDepth16Unorm, 2, 2},
    {VK_FORMAT_D32_SFLOAT, MTLPixelFormatDepth32Float, 4, 2},
    {VK_FORMAT_X8_D24_UNORM_PACK32, MTLPixelFormatDepth32Float, 4, 2},
    {VK_FORMAT_D24_UNORM_S8_UINT, MTLPixelFormatDepth32Float_Stencil8, 4, 3},
    {VK_FORMAT_D16_UNORM_S8_UINT, MTLPixelFormatDepth32Float_Stencil8, 4, 3},
    {VK_FORMAT_D32_SFLOAT_S8_UINT, MTLPixelFormatDepth32Float_Stencil8, 4, 3},
    {VK_FORMAT_S8_UINT, MTLPixelFormatStencil8, 1, 4},
};

static const Fmt *fmt_of(VkFormat f) {
    for (size_t i = 0; i < sizeof FMTS / sizeof FMTS[0]; i++)
        if (FMTS[i].vk == f) return &FMTS[i];
    return NULL;
}

MTLPixelFormat vkm_format(VkFormat f) {
    const Fmt *x = fmt_of(f);
    return x ? x->mtl : MTLPixelFormatInvalid;
}
uint32_t vkm_format_bytes(VkFormat f) {
    const Fmt *x = fmt_of(f);
    return x ? x->bytes : 0;
}
BOOL vkm_format_block(VkFormat f) {
    const Fmt *x = fmt_of(f);
    return x && x->kind == 1;
}
BOOL vkm_format_depth(VkFormat f) {
    const Fmt *x = fmt_of(f);
    return x && (x->kind == 2 || x->kind == 3);
}
BOOL vkm_format_stencil(VkFormat f) {
    const Fmt *x = fmt_of(f);
    return x && (x->kind == 3 || x->kind == 4);
}

// ---------------------------------------------------------------------------------------------
// Memory.

// (`VKM_SLOW_CALLS=<ms>`, diagnosis: a call of Metal's memory that took longer, with the thread's own
// time on a CPU: a call that waits and a thread that was not run look the same otherwise.)
static uint64_t slow_ns(void) {
    static int64_t v = -1;
    if (v < 0) v = getenv("VKM_SLOW_CALLS") ? (int64_t)(atof(getenv("VKM_SLOW_CALLS")) * 1e6) : 0;
    return (uint64_t)v;
}
Tick vkm_tick(void) {
    return slow_ns() ? (Tick){clock_gettime_nsec_np(CLOCK_UPTIME_RAW), clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)} : (Tick){0, 0};
}
Tick vkm_note_slow(Tick t, const char *what, uint64_t size) {
    if (!t.wall) return t;
    Tick n = vkm_tick();
    if (n.wall - t.wall > slow_ns())
        vkm_log("vkmtl: slow: %s of %.1f MiB took %.1f ms, %.1f on a CPU", what, size / 1048576.0, (n.wall - t.wall) / 1e6, (n.cpu - t.cpu) / 1e6);
    return n;
}

static const uint64_t PAGE = 64 << 10;
static uint64_t up(uint64_t x, uint64_t a) { return (x + a - 1) / a * a; }
static BOOL host_type(uint32_t t) { return t != 0; }

void *objc_autoreleasePoolPush(void);
void objc_autoreleasePoolPop(void *);
static BOOL pools_on(void) {
    static int on = -1;
    if (on < 0) on = !(getenv("VKM_POOLS") && !strcmp(getenv("VKM_POOLS"), "0"));
    return on;
}
void *vkm_pool_push(void) { return pools_on() ? objc_autoreleasePoolPush() : NULL; }
void vkm_pool_pop(void **p) {
    if (*p) objc_autoreleasePoolPop(*p);
}

// A heap's mark, gone when Metal lets the heap go: the memory freed here that something still holds, for the report.
_Atomic long vkm_mem_ghosts, vkm_mem_ghost_b;
@interface VkmHeapMark : NSObject {
@public
    long size;
    BOOL freed;
}
@end
@implementation VkmHeapMark
- (void)dealloc {
    if (freed) vkm_mem_ghosts--, vkm_mem_ghost_b -= size;
}
@end
static const char heap_mark;

VKAPI_ATTR VkResult VKAPI_CALL vkm_AllocateMemory(VkDevice dv, const VkMemoryAllocateInfo *ai, const VkAllocationCallbacks *a, VkDeviceMemory *out) {
    VKM_POOL
    (void)a;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    @autoreleasepool {
        VkmMemory *m = [VkmMemory new];
        m.size = ai->allocationSize;
        m.type = ai->memoryTypeIndex;
        BOOL host = host_type(ai->memoryTypeIndex);
        for (const VkBaseInStructure *x = ai->pNext; x; x = x->pNext) {
            if (x->sType != VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT) continue;
            // (Host memory in place: VK_EXT_external_memory_host, 16 KiB aligned.)
            const VkImportMemoryHostPointerInfoEXT *im = (const void *)x;
            if (!host || ((uintptr_t)im->pHostPointer & 16383) || (ai->allocationSize & 16383)) return VK_ERROR_INVALID_EXTERNAL_HANDLE;
            m.buf = [d.dev newBufferWithBytesNoCopy:im->pHostPointer length:ai->allocationSize options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked deallocator:nil];
            if (!m.buf) return VK_ERROR_INVALID_EXTERNAL_HANDLE;
            vkm_resident_add(d, m.buf);
            *out = VKM_NEW(VkDeviceMemory, m);
            return VK_SUCCESS;
        }
        uint64_t size = up(ai->allocationSize ? ai->allocationSize : 1, PAGE);
        MTLResourceOptions storage = host ? MTLResourceStorageModeShared : MTLResourceStorageModePrivate;
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypePlacement;
        hd.storageMode = host ? MTLStorageModeShared : MTLStorageModePrivate;
        hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        hd.size = size;
        hd.maxCompatiblePlacementSparsePageSize = MTLSparsePageSize64;
        Tick t = vkm_tick();
        m.heap = [d.dev newHeapWithDescriptor:hd];
        t = vkm_note_slow(t, "a heap", size);
        if (m.heap) {
            m.buf = [m.heap newBufferWithLength:size options:storage | MTLResourceHazardTrackingModeUntracked offset:0];
            t = vkm_note_slow(t, "a heap's buffer", size);
            if (m.buf) {
                VkmHeapMark *mk = [VkmHeapMark new];
                mk->size = (long)size;
                objc_setAssociatedObject(m.heap, &heap_mark, mk, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                vkm_resident_add(d, m.heap);
            }
            t = vkm_note_slow(t, "the residency set's addition", size);
        }
        if (!m.buf) {
            // (Host memory a heap would not take: a plain shared buffer.)
            m.heap = nil;
            m.buf = [d.dev newBufferWithLength:size options:storage | MTLResourceHazardTrackingModeUntracked];
            if (!m.buf) return VK_ERROR_OUT_OF_DEVICE_MEMORY;
            vkm_resident_add(d, m.buf);
        }
        *out = VKM_NEW(VkDeviceMemory, m);
        return VK_SUCCESS;
    }
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetMemoryHostPointerPropertiesEXT(VkDevice dv, VkExternalMemoryHandleTypeFlagBits t, const void *p, VkMemoryHostPointerPropertiesEXT *out) {
    (void)dv;
    if (t != VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT || ((uintptr_t)p & 16383)) return VK_ERROR_INVALID_EXTERNAL_HANDLE;
    out->memoryTypeBits = 0xE; // (the host-visible kinds)
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_FreeMemory(VkDevice dv, VkDeviceMemory mem, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)a;
    if (!mem) return;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmMemory *m = VKM_GET(VkmMemory, mem);
    if (m.heap) {
        VkmHeapMark *mk = objc_getAssociatedObject(m.heap, &heap_mark);
        if (mk) mk->freed = YES, vkm_mem_ghosts++, vkm_mem_ghost_b += mk->size;
        vkm_resident_remove(d, m.heap);
    } else
        vkm_resident_remove(d, m.buf);
    VKM_FREE(mem);
}

// A piece of memory out of the residency set (`on` NO) for as long as no work names it: its pages are the system's to pack or
// swap out. In it again before work that does (a submission waits for that).
void vkm_memory_resident(VkDevice dv, VkDeviceMemory mem, BOOL on) {
    VKM_POOL
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmMemory *m = VKM_GET(VkmMemory, mem);
    id<MTLAllocation> a = m.heap ?: (id<MTLAllocation>)m.buf;
    if (on) vkm_resident_add(d, a);
    else vkm_resident_remove(d, a);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_MapMemory(VkDevice dv, VkDeviceMemory mem, VkDeviceSize off, VkDeviceSize size, VkMemoryMapFlags f, void **out) {
    VKM_POOL
    (void)dv, (void)size, (void)f;
    VkmMemory *m = VKM_GET(VkmMemory, mem);
    if (!host_type(m.type)) return VK_ERROR_MEMORY_MAP_FAILED;
    *out = (char *)m.buf.contents + off;
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_MapMemory2(VkDevice dv, const VkMemoryMapInfo *i, void **out) {
    VKM_POOL
    return vkm_MapMemory(dv, i->memory, i->offset, i->size, i->flags, out);
}

VKAPI_ATTR void VKAPI_CALL vkm_UnmapMemory(VkDevice dv, VkDeviceMemory mem) { (void)dv, (void)mem; }

VKAPI_ATTR VkResult VKAPI_CALL vkm_UnmapMemory2(VkDevice dv, const VkMemoryUnmapInfo *i) {
    (void)dv, (void)i;
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_FlushMappedMemoryRanges(VkDevice dv, uint32_t n, const VkMappedMemoryRange *r) {
    (void)dv, (void)n, (void)r;
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_InvalidateMappedMemoryRanges(VkDevice dv, uint32_t n, const VkMappedMemoryRange *r) {
    (void)dv, (void)n, (void)r;
    return VK_SUCCESS;
}

// ---------------------------------------------------------------------------------------------
// Buffers.

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateBuffer(VkDevice dv, const VkBufferCreateInfo *ci, const VkAllocationCallbacks *a, VkBuffer *out) {
    VKM_POOL
    (void)a;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmBuffer *b = [VkmBuffer new];
    b.size = ci->size;
    b.usage = ci->usage;
    if (ci->flags & VK_BUFFER_CREATE_SPARSE_BINDING_BIT) {
        b.sparse = YES;
        // (A page more than asked, never bound: a shader's load that begins at the last dwords of the mirror ends there,
        // `gpu_smem`.)
        b.sparseBuf = [d.dev newBufferWithLength:up(ci->size, PAGE) + (64 << 10) options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked placementSparsePageSize:MTLSparsePageSize64];
        if (!b.sparseBuf) {
            vkm_log("vkmtl: sparse buffer of %llu bytes refused", (unsigned long long)ci->size);
            return VK_ERROR_OUT_OF_DEVICE_MEMORY;
        }
        vkm_resident_add(d, b.sparseBuf);
    }
    *out = VKM_NEW(VkBuffer, b);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyBuffer(VkDevice dv, VkBuffer buf, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)a;
    if (!buf) return;
    VkmBuffer *b = VKM_GET(VkmBuffer, buf);
    if (b.sparseBuf) vkm_resident_remove(VKM_GET(VkmDevice, dv), b.sparseBuf);
    VKM_FREE(buf);
}

static void buffer_reqs(VkmBuffer *b, VkMemoryRequirements *r) {
    r->alignment = b.sparse ? PAGE : 256;
    r->size = up(b.size, b.sparse ? PAGE : 16);
    r->memoryTypeBits = b.sparse ? 0x1 : 0xF;
}

VKAPI_ATTR void VKAPI_CALL vkm_GetBufferMemoryRequirements(VkDevice dv, VkBuffer buf, VkMemoryRequirements *r) {
    VKM_POOL
    (void)dv;
    buffer_reqs(VKM_GET(VkmBuffer, buf), r);
}

static void dedicated_no(void *pnext) {
    for (VkBaseOutStructure *s = pnext; s; s = s->pNext)
        if (s->sType == VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS) {
            ((VkMemoryDedicatedRequirements *)s)->prefersDedicatedAllocation = VK_FALSE;
            ((VkMemoryDedicatedRequirements *)s)->requiresDedicatedAllocation = VK_FALSE;
        }
}

VKAPI_ATTR void VKAPI_CALL vkm_GetBufferMemoryRequirements2(VkDevice dv, const VkBufferMemoryRequirementsInfo2 *i, VkMemoryRequirements2 *r) {
    VKM_POOL
    (void)dv;
    buffer_reqs(VKM_GET(VkmBuffer, i->buffer), &r->memoryRequirements);
    dedicated_no(r->pNext);
}

VKAPI_ATTR void VKAPI_CALL vkm_GetDeviceBufferMemoryRequirements(VkDevice dv, const VkDeviceBufferMemoryRequirements *i, VkMemoryRequirements2 *r) {
    VKM_POOL
    (void)dv;
    VkmBuffer *b = [VkmBuffer new];
    b.size = i->pCreateInfo->size;
    b.sparse = (i->pCreateInfo->flags & VK_BUFFER_CREATE_SPARSE_BINDING_BIT) != 0;
    buffer_reqs(b, &r->memoryRequirements);
    dedicated_no(r->pNext);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_BindBufferMemory(VkDevice dv, VkBuffer buf, VkDeviceMemory mem, VkDeviceSize off) {
    VKM_POOL
    (void)dv;
    VkmBuffer *b = VKM_GET(VkmBuffer, buf);
    b.mem = VKM_GET(VkmMemory, mem);
    b.memOff = off;
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_BindBufferMemory2(VkDevice dv, uint32_t n, const VkBindBufferMemoryInfo *i) {
    VKM_POOL
    for (uint32_t k = 0; k < n; k++) vkm_BindBufferMemory(dv, i[k].buffer, i[k].memory, i[k].memoryOffset);
    return VK_SUCCESS;
}

id<MTLBuffer> vkm_buffer_mtl(VkmBuffer *b, uint64_t *base) {
    if (b.sparse) {
        *base = 0;
        return b.sparseBuf;
    }
    *base = b.memOff;
    return b.mem.buf;
}

uint64_t vkm_buffer_address(VkmBuffer *b) {
    uint64_t base;
    id<MTLBuffer> m = vkm_buffer_mtl(b, &base);
    return m ? m.gpuAddress + base : 0;
}

VKAPI_ATTR VkDeviceAddress VKAPI_CALL vkm_GetBufferDeviceAddress(VkDevice dv, const VkBufferDeviceAddressInfo *i) {
    VKM_POOL
    (void)dv;
    return vkm_buffer_address(VKM_GET(VkmBuffer, i->buffer));
}

// ---------------------------------------------------------------------------------------------
// Images.

static MTLTextureDescriptor *image_desc(const VkImageCreateInfo *ci) {
    MTLTextureDescriptor *t = [MTLTextureDescriptor new];
    t.pixelFormat = vkm_format(ci->format);
    t.width = ci->extent.width;
    t.height = ci->extent.height;
    t.depth = ci->extent.depth;
    t.mipmapLevelCount = ci->mipLevels;
    t.sampleCount = ci->samples;
    t.storageMode = ci->tiling == VK_IMAGE_TILING_LINEAR ? MTLStorageModeShared : MTLStorageModePrivate;
    t.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    switch (ci->imageType) {
    case VK_IMAGE_TYPE_1D:
        t.textureType = ci->arrayLayers > 1 ? MTLTextureType1DArray : MTLTextureType1D;
        t.arrayLength = ci->arrayLayers;
        break;
    case VK_IMAGE_TYPE_3D:
        t.textureType = MTLTextureType3D;
        break;
    default:
        if (ci->samples > 1)
            t.textureType = MTLTextureType2DMultisample;
        else
            t.textureType = ci->arrayLayers > 1 ? MTLTextureType2DArray : MTLTextureType2D;
        t.arrayLength = ci->arrayLayers;
        break;
    }
    // (Views of another format and writes by shaders each turn the GPU's own lossless compression off:
    // a colour target is then stored in 2-4 times the time and read in 2-5 times (M3 Max, 2160p, a
    // smooth picture, 2026-12-23). The executor asks for them only where an image has needed them.)
    MTLTextureUsage u = MTLTextureUsageShaderRead;
    if ((ci->flags & VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT) || (ci->usage & VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT)) u |= MTLTextureUsagePixelFormatView;
    if (ci->usage & VK_IMAGE_USAGE_STORAGE_BIT) u |= MTLTextureUsageShaderWrite;
    if (ci->usage & (VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT)) u |= MTLTextureUsageRenderTarget;
    // (Clears are render passes: every colour or depth image may be a target.)
    if (ci->usage & VK_IMAGE_USAGE_TRANSFER_DST_BIT) u |= MTLTextureUsageRenderTarget;
    t.usage = u;
    return t;
}

// A sparse image's tiles: of one layer's level `l` (the tail's for its first level).
static uint64_t level_tiles(VkmImage *im, uint32_t l) {
    if (l >= im.tex.firstMipmapInTail) return (im.tex.tailSizeInBytes + PAGE - 1) / PAGE;
    uint64_t w = MAX(im.extent.width >> l, 1u), h = MAX(im.extent.height >> l, 1u);
    return ((w + im.tile.width - 1) / im.tile.width) * ((h + im.tile.height - 1) / im.tile.height);
}

VKAPI_ATTR void VKAPI_CALL vkm_GetImageSparseMemoryRequirements(VkDevice dv, VkImage img, uint32_t *count, VkSparseImageMemoryRequirements *out) {
    VKM_POOL
    (void)dv;
    VkmImage *im = VKM_GET(VkmImage, img);
    if (!im.tile.width) {
        *count = 0;
        return;
    }
    if (out && *count) {
        // (A tail a layer; its offsets name the layer only, `vkQueueBindSparse`.)
        uint32_t first = (uint32_t)MIN(im.tex.firstMipmapInTail, im.levels);
        uint64_t tail = first < im.levels ? level_tiles(im, first) * PAGE : 0;
        out[0] = (VkSparseImageMemoryRequirements){{VK_IMAGE_ASPECT_COLOR_BIT, {(uint32_t)im.tile.width, (uint32_t)im.tile.height, 1}, 0}, first, tail, 0, tail};
    }
    *count = 1;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateImage(VkDevice dv, const VkImageCreateInfo *ci, const VkAllocationCallbacks *a, VkImage *out) {
    VKM_POOL
    (void)dv, (void)a;
    if (vkm_format(ci->format) == MTLPixelFormatInvalid) {
        vkm_log("vkmtl: image format %d has no Metal format", ci->format);
        return VK_ERROR_FORMAT_NOT_SUPPORTED;
    }
    VkmImage *im = [VkmImage new];
    im.desc = image_desc(ci);
    im.format = ci->format;
    im.type = ci->imageType;
    im.extent = ci->extent;
    im.levels = ci->mipLevels;
    im.layers = ci->arrayLayers;
    im.flags = ci->flags;
    if (ci->flags & VK_IMAGE_CREATE_SPARSE_RESIDENCY_BIT) {
        VkmDevice *d = VKM_GET(VkmDevice, dv);
        MTLTextureDescriptor *t = im.desc;
        t.placementSparsePageSize = MTLSparsePageSize64;
        im.tile = [d.dev sparseTileSizeWithTextureType:t.textureType pixelFormat:t.pixelFormat sampleCount:1 sparsePageSize:MTLSparsePageSize64];
        if (im.tile.width) im.tex = [d.dev newTextureWithDescriptor:t];
        if (!im.tex) {
            vkm_log("vkmtl: sparse texture %ux%u fmt %d not made", ci->extent.width, ci->extent.height, ci->format);
            return VK_ERROR_FORMAT_NOT_SUPPORTED;
        }
        vkm_resident_add(d, im.tex);
    }
    *out = VKM_NEW(VkImage, im);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyImage(VkDevice dv, VkImage img, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)a;
    if (!img) return;
    VkmImage *im = VKM_GET(VkmImage, img);
    // (A texture of its own, not in a heap, was resident by itself.)
    if (im.tex && !im.tex.heap) vkm_resident_remove(VKM_GET(VkmDevice, dv), im.tex);
    pthread_mutex_lock(&dead_lock);
    if (!dead_tab) dead_tab = [NSHashTable weakObjectsHashTable];
    im->deadAt = vkm_now_ms();
    if (im->views > 0) [dead_tab addObject:im];
    pthread_mutex_unlock(&dead_lock);
    vkm_dead_n++;
    VKM_FREE(img);
}

static void image_reqs(VkmDevice *d, VkmImage *im, VkMemoryRequirements *r) {
    if (im.tile.width) {
        uint64_t n = 0;
        for (uint32_t l = 0; l < im.levels && l <= im.tex.firstMipmapInTail; l++) n += level_tiles(im, l);
        *r = (VkMemoryRequirements){n * im.layers * PAGE, PAGE, 0x1};
        return;
    }
    Tick t = vkm_tick();
    MTLSizeAndAlign sa = [d.dev heapTextureSizeAndAlignWithDescriptor:im.desc];
    vkm_note_slow(t, "a texture's size asked", sa.size);
    r->size = sa.size;
    r->alignment = sa.align;
    r->memoryTypeBits = im.desc.storageMode == MTLStorageModeShared ? 0xE : 0x1;
}

VKAPI_ATTR void VKAPI_CALL vkm_GetImageMemoryRequirements(VkDevice dv, VkImage img, VkMemoryRequirements *r) {
    VKM_POOL
    image_reqs(VKM_GET(VkmDevice, dv), VKM_GET(VkmImage, img), r);
}

VKAPI_ATTR void VKAPI_CALL vkm_GetImageMemoryRequirements2(VkDevice dv, const VkImageMemoryRequirementsInfo2 *i, VkMemoryRequirements2 *r) {
    VKM_POOL
    image_reqs(VKM_GET(VkmDevice, dv), VKM_GET(VkmImage, i->image), &r->memoryRequirements);
    dedicated_no(r->pNext);
}

VKAPI_ATTR void VKAPI_CALL vkm_GetDeviceImageMemoryRequirements(VkDevice dv, const VkDeviceImageMemoryRequirements *i, VkMemoryRequirements2 *r) {
    VKM_POOL
    VkmImage *im = [VkmImage new];
    im.desc = image_desc(i->pCreateInfo);
    image_reqs(VKM_GET(VkmDevice, dv), im, &r->memoryRequirements);
    dedicated_no(r->pNext);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_BindImageMemory(VkDevice dv, VkImage img, VkDeviceMemory mem, VkDeviceSize off) {
    VKM_POOL
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmImage *im = VKM_GET(VkmImage, img);
    VkmMemory *m = VKM_GET(VkmMemory, mem);
    MTLTextureDescriptor *desc = [im.desc copy];
    desc.storageMode = m.heap ? m.heap.storageMode : (host_type(m.type) ? MTLStorageModeShared : MTLStorageModePrivate);
    Tick t = vkm_tick();
    if (m.heap) im.tex = [m.heap newTextureWithDescriptor:desc offset:off];
    vkm_note_slow(t, "a heap's texture", im.tex.allocatedSize);
    // (An allocation of its own named by its picture, for `VKM_MEM_LIST`.)
    if (im.tex && m.heap && !m.heap.label && m.heap.size >= (8 << 20) && im.tex.allocatedSize * 2 > m.heap.size)
        m.heap.label = [NSString stringWithFormat:@"%lux%lux%lu f%lu u%lx", (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long)MAX(desc.arrayLength, desc.depth), (unsigned long)desc.pixelFormat, (unsigned long)desc.usage];
    if (!im.tex && !m.heap) { static atomic_int n; if (atomic_fetch_add(&n, 1) < 20) vkm_log("vkmtl: image %lux%lu fmt %lu bound to heapless memory (%llu bytes) at %llu: a texture of its own", (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long)desc.pixelFormat, (unsigned long long)m.buf.length, (unsigned long long)off); }
    if (!im.tex) {
        im.tex = [d.dev newTextureWithDescriptor:desc];
        if (im.tex) vkm_resident_add(d, im.tex);
    }
    if (!im.tex) {
        vkm_log("vkmtl: texture %lux%lu fmt %lu not made", (unsigned long)desc.width, (unsigned long)desc.height, (unsigned long)desc.pixelFormat);
        return VK_ERROR_OUT_OF_DEVICE_MEMORY;
    }
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_BindImageMemory2(VkDevice dv, uint32_t n, const VkBindImageMemoryInfo *i) {
    VKM_POOL
    for (uint32_t k = 0; k < n; k++) {
        VkResult r = vkm_BindImageMemory(dv, i[k].image, i[k].memory, i[k].memoryOffset);
        if (r) return r;
    }
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_GetImageSubresourceLayout(VkDevice dv, VkImage img, const VkImageSubresource *s, VkSubresourceLayout *l) {
    VKM_POOL
    (void)dv, (void)s;
    VkmImage *im = VKM_GET(VkmImage, img);
    uint32_t bpp = vkm_format_bytes(im.format);
    memset(l, 0, sizeof *l);
    l->rowPitch = (VkDeviceSize)im.extent.width * bpp;
    l->size = l->rowPitch * im.extent.height;
    l->arrayPitch = l->size;
    l->depthPitch = l->size;
}

static MTLTextureSwizzle swz(VkComponentSwizzle s, MTLTextureSwizzle ident) {
    switch (s) {
    case VK_COMPONENT_SWIZZLE_ZERO: return MTLTextureSwizzleZero;
    case VK_COMPONENT_SWIZZLE_ONE: return MTLTextureSwizzleOne;
    case VK_COMPONENT_SWIZZLE_R: return MTLTextureSwizzleRed;
    case VK_COMPONENT_SWIZZLE_G: return MTLTextureSwizzleGreen;
    case VK_COMPONENT_SWIZZLE_B: return MTLTextureSwizzleBlue;
    case VK_COMPONENT_SWIZZLE_A: return MTLTextureSwizzleAlpha;
    default: return ident;
    }
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateImageView(VkDevice dv, const VkImageViewCreateInfo *ci, const VkAllocationCallbacks *a, VkImageView *out) {
    VKM_POOL
    (void)dv, (void)a;
    VkmImage *im = VKM_GET(VkmImage, ci->image);
    if (!im.tex) return VK_ERROR_INITIALIZATION_FAILED;
    MTLTextureType tt;
    BOOL ms = im.tex.sampleCount > 1;
    switch (ci->viewType) {
    case VK_IMAGE_VIEW_TYPE_1D: tt = MTLTextureType1D; break;
    case VK_IMAGE_VIEW_TYPE_1D_ARRAY: tt = MTLTextureType1DArray; break;
    case VK_IMAGE_VIEW_TYPE_2D_ARRAY: tt = ms ? MTLTextureType2DMultisampleArray : MTLTextureType2DArray; break;
    case VK_IMAGE_VIEW_TYPE_CUBE: tt = MTLTextureTypeCube; break;
    case VK_IMAGE_VIEW_TYPE_CUBE_ARRAY: tt = MTLTextureTypeCubeArray; break;
    case VK_IMAGE_VIEW_TYPE_3D: tt = MTLTextureType3D; break;
    default: tt = ms ? MTLTextureType2DMultisample : MTLTextureType2D; break;
    }
    MTLPixelFormat pf = vkm_format(ci->format);
    const VkImageSubresourceRange *r = &ci->subresourceRange;
    if (r->aspectMask == VK_IMAGE_ASPECT_STENCIL_BIT) {
        if (pf == MTLPixelFormatDepth32Float_Stencil8) pf = MTLPixelFormatX32_Stencil8;
    }
    uint32_t levels = r->levelCount == VK_REMAINING_MIP_LEVELS ? im.levels - r->baseMipLevel : r->levelCount;
    uint32_t layers = r->layerCount == VK_REMAINING_ARRAY_LAYERS ? im.layers - r->baseArrayLayer : r->layerCount;
    if (im.type == VK_IMAGE_TYPE_3D) layers = 1;
    MTLTextureSwizzleChannels sw = MTLTextureSwizzleChannelsMake(swz(ci->components.r, MTLTextureSwizzleRed), swz(ci->components.g, MTLTextureSwizzleGreen), swz(ci->components.b, MTLTextureSwizzleBlue), swz(ci->components.a, MTLTextureSwizzleAlpha));
    BOOL plain = sw.red == MTLTextureSwizzleRed && sw.green == MTLTextureSwizzleGreen && sw.blue == MTLTextureSwizzleBlue && sw.alpha == MTLTextureSwizzleAlpha;
    id<MTLTexture> t = nil;
    if (plain && pf == im.tex.pixelFormat && tt == im.tex.textureType && r->baseMipLevel == 0 && levels == im.levels && r->baseArrayLayer == 0 && layers == (im.type == VK_IMAGE_TYPE_3D ? 1 : im.layers))
        t = im.tex;
    else if (plain)
        t = [im.tex newTextureViewWithPixelFormat:pf textureType:tt levels:NSMakeRange(r->baseMipLevel, levels) slices:NSMakeRange(r->baseArrayLayer, layers)];
    else
        t = [im.tex newTextureViewWithPixelFormat:pf textureType:tt levels:NSMakeRange(r->baseMipLevel, levels) slices:NSMakeRange(r->baseArrayLayer, layers) swizzle:sw];
    if (!t) {
        vkm_log("vkmtl: view of format %d type %d not made", ci->format, ci->viewType);
        return VK_ERROR_FORMAT_NOT_SUPPORTED;
    }
    VkmView *v = [VkmView new];
    v.tex = t;
    v.image = im;
    im->views++;
    *out = VKM_NEW(VkImageView, v);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyImageView(VkDevice dv, VkImageView v, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)dv, (void)a;
    VKM_FREE(v);
}

// ---------------------------------------------------------------------------------------------
// Samplers.

static MTLSamplerAddressMode addr_mode(VkSamplerAddressMode m) {
    switch (m) {
    case VK_SAMPLER_ADDRESS_MODE_MIRRORED_REPEAT: return MTLSamplerAddressModeMirrorRepeat;
    case VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE: return MTLSamplerAddressModeClampToEdge;
    case VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_BORDER: return MTLSamplerAddressModeClampToBorderColor;
    case VK_SAMPLER_ADDRESS_MODE_MIRROR_CLAMP_TO_EDGE: return MTLSamplerAddressModeMirrorClampToEdge;
    default: return MTLSamplerAddressModeRepeat;
    }
}

MTLCompareFunction vkm_compare(VkCompareOp op) {
    switch (op) {
    case VK_COMPARE_OP_NEVER: return MTLCompareFunctionNever;
    case VK_COMPARE_OP_LESS: return MTLCompareFunctionLess;
    case VK_COMPARE_OP_EQUAL: return MTLCompareFunctionEqual;
    case VK_COMPARE_OP_LESS_OR_EQUAL: return MTLCompareFunctionLessEqual;
    case VK_COMPARE_OP_GREATER: return MTLCompareFunctionGreater;
    case VK_COMPARE_OP_NOT_EQUAL: return MTLCompareFunctionNotEqual;
    case VK_COMPARE_OP_GREATER_OR_EQUAL: return MTLCompareFunctionGreaterEqual;
    default: return MTLCompareFunctionAlways;
    }
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateSampler(VkDevice dv, const VkSamplerCreateInfo *ci, const VkAllocationCallbacks *a, VkSampler *out) {
    VKM_POOL
    (void)a;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    MTLSamplerDescriptor *s = [MTLSamplerDescriptor new];
    s.minFilter = ci->minFilter == VK_FILTER_LINEAR ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    s.magFilter = ci->magFilter == VK_FILTER_LINEAR ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
    s.mipFilter = ci->mipmapMode == VK_SAMPLER_MIPMAP_MODE_LINEAR ? MTLSamplerMipFilterLinear : MTLSamplerMipFilterNearest;
    s.sAddressMode = addr_mode(ci->addressModeU);
    s.tAddressMode = addr_mode(ci->addressModeV);
    s.rAddressMode = addr_mode(ci->addressModeW);
    s.maxAnisotropy = ci->anisotropyEnable ? (NSUInteger)(ci->maxAnisotropy < 1 ? 1 : ci->maxAnisotropy > 16 ? 16 : ci->maxAnisotropy) : 1;
    s.lodMinClamp = ci->minLod;
    s.lodMaxClamp = ci->maxLod;
    s.lodBias = ci->mipLodBias;
    s.normalizedCoordinates = !ci->unnormalizedCoordinates;
    if (ci->compareEnable) s.compareFunction = vkm_compare(ci->compareOp);
    switch (ci->borderColor) {
    case VK_BORDER_COLOR_FLOAT_OPAQUE_BLACK:
    case VK_BORDER_COLOR_INT_OPAQUE_BLACK: s.borderColor = MTLSamplerBorderColorOpaqueBlack; break;
    case VK_BORDER_COLOR_FLOAT_OPAQUE_WHITE:
    case VK_BORDER_COLOR_INT_OPAQUE_WHITE: s.borderColor = MTLSamplerBorderColorOpaqueWhite; break;
    default: s.borderColor = MTLSamplerBorderColorTransparentBlack; break;
    }
    s.supportArgumentBuffers = YES;
    VkmSampler *x = [VkmSampler new];
    x.s = [d.dev newSamplerStateWithDescriptor:s];
    if (!x.s) return VK_ERROR_OUT_OF_DEVICE_MEMORY;
    *out = VKM_NEW(VkSampler, x);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroySampler(VkDevice dv, VkSampler s, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)dv, (void)a;
    VKM_FREE(s);
}
