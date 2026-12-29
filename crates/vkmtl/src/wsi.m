// Surfaces and swapchains on a CAMetalLayer. The swapchain's images are textures of their own;
// a present copies the image into the layer's next drawable on the queue and presents it (one
// copy of the picture, so the images stay the same objects the renderer recorded with).
#import "vkm.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/CAMetalLayer.h>
// (vulkan_win32.h's Windows types, as handles.)
typedef void *HINSTANCE, *HWND, *HANDLE, *HMONITOR;
typedef unsigned long DWORD;
typedef const wchar_t *LPCWSTR;
typedef struct SECURITY_ATTRIBUTES SECURITY_ATTRIBUTES;
#include <vulkan/vulkan_win32.h>
#include <vulkan/vulkan_metal.h>

@interface VkmSurface : NSObject
@property(nonatomic, direct, strong) CAMetalLayer *layer;
@end
@implementation VkmSurface
@end

#define SWAP_ALLOCS 3

@interface VkmSwapchain : NSObject
@property(nonatomic, direct, strong) VkmSurface *surface;
@property(nonatomic, direct, unsafe_unretained) VkmDevice *device;
@property(nonatomic, direct, strong) NSMutableArray<VkmImage *> *images;
@property(nonatomic, direct) VkExtent2D extent;
@property(nonatomic, direct) uint32_t next;
@property(nonatomic, direct, strong) id<MTLSharedEvent> done; // the presents' copies, by count
@property(nonatomic, direct) uint64_t presents;
@property(nonatomic, direct, strong) NSMutableArray<id<MTL4CommandAllocator>> *allocs;
@property(nonatomic, direct, strong) NSMutableSet *queues; // the queues the layer's residency set was added to
@end
@implementation VkmSwapchain
@end

id<MTLTexture> vkm_fg_take(void); // fg.m
extern BOOL vkm_fg_used;

static VkmSurface *surface_of(void *layer) {
    if (!layer) return nil;
    id obj = (__bridge id)layer;
    if (![obj isKindOfClass:[CAMetalLayer class]]) return nil;
    VkmSurface *s = [VkmSurface new];
    s.layer = obj;
    return s;
}

// (macOS: the window handle is the window's CAMetalLayer, `macwin`.)
VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateWin32SurfaceKHR(VkInstance i, const VkWin32SurfaceCreateInfoKHR *ci, const VkAllocationCallbacks *a, VkSurfaceKHR *out) {
    (void)i, (void)a;
    VkmSurface *s = surface_of((void *)ci->hwnd);
    if (!s) return VK_ERROR_INITIALIZATION_FAILED;
    *out = VKM_NEW(VkSurfaceKHR, s);
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateMetalSurfaceEXT(VkInstance i, const VkMetalSurfaceCreateInfoEXT *ci, const VkAllocationCallbacks *a, VkSurfaceKHR *out) {
    (void)i, (void)a;
    VkmSurface *s = surface_of((__bridge void *)ci->pLayer);
    if (!s) return VK_ERROR_INITIALIZATION_FAILED;
    *out = VKM_NEW(VkSurfaceKHR, s);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroySurfaceKHR(VkInstance i, VkSurfaceKHR s, const VkAllocationCallbacks *a) {
    (void)i, (void)a;
    VKM_FREE(s);
}

VKAPI_ATTR VkBool32 VKAPI_CALL vkm_GetPhysicalDeviceWin32PresentationSupportKHR(VkPhysicalDevice pd, uint32_t family) {
    (void)pd, (void)family;
    return VK_TRUE;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetPhysicalDeviceSurfaceSupportKHR(VkPhysicalDevice pd, uint32_t family, VkSurfaceKHR s, VkBool32 *out) {
    (void)pd, (void)family, (void)s;
    *out = VK_TRUE;
    return VK_SUCCESS;
}

static VkExtent2D layer_extent(CAMetalLayer *l) {
    CGSize s = l.drawableSize;
    return (VkExtent2D){(uint32_t)MAX(0.0, s.width), (uint32_t)MAX(0.0, s.height)};
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetPhysicalDeviceSurfaceCapabilitiesKHR(VkPhysicalDevice pd, VkSurfaceKHR sh, VkSurfaceCapabilitiesKHR *c) {
    (void)pd;
    VkmSurface *s = VKM_GET(VkmSurface, sh);
    memset(c, 0, sizeof *c);
    c->minImageCount = 2;
    c->maxImageCount = 3;
    c->currentExtent = layer_extent(s.layer);
    c->minImageExtent = (VkExtent2D){1, 1};
    c->maxImageExtent = (VkExtent2D){16384, 16384};
    c->maxImageArrayLayers = 1;
    c->supportedTransforms = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR;
    c->currentTransform = VK_SURFACE_TRANSFORM_IDENTITY_BIT_KHR;
    c->supportedCompositeAlpha = VK_COMPOSITE_ALPHA_OPAQUE_BIT_KHR;
    c->supportedUsageFlags = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT;
    return VK_SUCCESS;
}

static const VkFormat SURFACE_FORMATS[] = {VK_FORMAT_B8G8R8A8_UNORM, VK_FORMAT_B8G8R8A8_SRGB, VK_FORMAT_A2B10G10R10_UNORM_PACK32, VK_FORMAT_R16G16B16A16_SFLOAT};

// HDR10 (BT.2020, ST 2084) is offered where the player asked for it, `DS_HDR=1`, and the screen shows more than white:
// the title is told its output is HDR only then (`present.rs`, `hdr10_offered`), and draws its pictures so itself.
static BOOL hdr_offered(void) {
    static int ask = -1;
    if (ask < 0) ask = getenv("DS_HDR") && !strcmp(getenv("DS_HDR"), "1");
    if (!ask) return NO;
    double most = 1;
    for (NSScreen *s in NSScreen.screens) most = MAX(most, s.maximumPotentialExtendedDynamicRangeColorComponentValue);
    static _Atomic int said;
    if (!said++) vkm_log("vkmtl: HDR asked for: the screens show up to %.1f times white", most);
    return most > 1.01;
}

// The layer's colours: as they were for an SDR swapchain; BT.2020 with ST 2084's curve for an HDR10 one, brighter than
// white allowed.
static void layer_colours(CAMetalLayer *l, BOOL hdr) {
    static BOOL was;
    if (hdr == was) return;
    was = hdr;
    CGColorSpaceRef c = hdr ? CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ) : NULL;
    l.colorspace = c;
    if (c) CGColorSpaceRelease(c);
    l.wantsExtendedDynamicRangeContent = hdr;
    l.EDRMetadata = hdr ? [CAEDRMetadata HDR10MetadataWithMinLuminance:0.001 maxLuminance:1000 opticalOutputScale:100] : nil;
    vkm_log("vkmtl: the window shows %s", hdr ? "HDR10" : "SDR");
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetPhysicalDeviceSurfaceFormatsKHR(VkPhysicalDevice pd, VkSurfaceKHR s, uint32_t *count, VkSurfaceFormatKHR *out) {
    (void)pd, (void)s;
    const uint32_t sdr = sizeof SURFACE_FORMATS / sizeof SURFACE_FORMATS[0], n = sdr + (hdr_offered() ? 1 : 0);
    if (!out) {
        *count = n;
        return VK_SUCCESS;
    }
    uint32_t k = MIN(*count, n);
    for (uint32_t i = 0; i < k; i++)
        out[i] = i < sdr ? (VkSurfaceFormatKHR){SURFACE_FORMATS[i], VK_COLOR_SPACE_SRGB_NONLINEAR_KHR} : (VkSurfaceFormatKHR){VK_FORMAT_A2B10G10R10_UNORM_PACK32, VK_COLOR_SPACE_HDR10_ST2084_EXT};
    *count = k;
    return k < n ? VK_INCOMPLETE : VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetPhysicalDeviceSurfacePresentModesKHR(VkPhysicalDevice pd, VkSurfaceKHR s, uint32_t *count, VkPresentModeKHR *out) {
    (void)pd, (void)s;
    static const VkPresentModeKHR M[] = {VK_PRESENT_MODE_FIFO_KHR, VK_PRESENT_MODE_IMMEDIATE_KHR};
    uint32_t n = 2;
    if (!out) {
        *count = n;
        return VK_SUCCESS;
    }
    uint32_t k = MIN(*count, n);
    memcpy(out, M, k * sizeof M[0]);
    *count = k;
    return k < n ? VK_INCOMPLETE : VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateSwapchainKHR(VkDevice dv, const VkSwapchainCreateInfoKHR *ci, const VkAllocationCallbacks *a, VkSwapchainKHR *out) {
    VKM_POOL
    (void)a;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmSurface *s = VKM_GET(VkmSurface, ci->surface);
    MTLPixelFormat pf = vkm_format(ci->imageFormat);
    if (pf == MTLPixelFormatInvalid) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    CAMetalLayer *l = s.layer;
    l.device = d.dev;
    l.pixelFormat = pf;
    layer_colours(l, ci->imageColorSpace == VK_COLOR_SPACE_HDR10_ST2084_EXT);
    l.framebufferOnly = NO;
    l.displaySyncEnabled = ci->presentMode != VK_PRESENT_MODE_IMMEDIATE_KHR;
    l.maximumDrawableCount = 3;
    VkmSwapchain *sc = [VkmSwapchain new];
    sc.surface = s;
    sc.device = d;
    sc.extent = ci->imageExtent;
    sc.images = [NSMutableArray new];
    sc.done = [d.dev newSharedEvent];
    sc.allocs = [NSMutableArray new];
    sc.queues = [NSMutableSet new];
    for (int i = 0; i < SWAP_ALLOCS; i++) [sc.allocs addObject:[d.dev newCommandAllocator]];
    uint32_t n = MAX(2u, MIN(3u, ci->minImageCount));
    for (uint32_t i = 0; i < n; i++) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:ci->imageExtent.width height:ci->imageExtent.height mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
        td.storageMode = MTLStorageModePrivate;
        td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        id<MTLTexture> t = [d.dev newTextureWithDescriptor:td];
        if (!t) return VK_ERROR_OUT_OF_DEVICE_MEMORY;
        t.label = [NSString stringWithFormat:@"swapchain image %u", i];
        vkm_resident_add(d, t);
        VkmImage *im = [VkmImage new];
        im.desc = td;
        im.format = ci->imageFormat;
        im.type = VK_IMAGE_TYPE_2D;
        im.extent = (VkExtent3D){ci->imageExtent.width, ci->imageExtent.height, 1};
        im.levels = 1;
        im.layers = 1;
        im.tex = t;
        [sc.images addObject:im];
    }
    *out = VKM_NEW(VkSwapchainKHR, sc);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroySwapchainKHR(VkDevice dv, VkSwapchainKHR h, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)a;
    if (!h) return;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmSwapchain *sc = VKM_GET(VkmSwapchain, h);
    if (sc.presents) [sc.done waitUntilSignaledValue:sc.presents timeoutMS:2000];
    for (VkmImage *im in sc.images) vkm_resident_remove(d, im.tex);
    VKM_FREE(h);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetSwapchainImagesKHR(VkDevice dv, VkSwapchainKHR h, uint32_t *count, VkImage *out) {
    VKM_POOL
    (void)dv;
    VkmSwapchain *sc = VKM_GET(VkmSwapchain, h);
    uint32_t n = (uint32_t)sc.images.count;
    if (!out) {
        *count = n;
        return VK_SUCCESS;
    }
    uint32_t k = MIN(*count, n);
    // (The swapchain holds the images; the handles are theirs, unretained.)
    for (uint32_t i = 0; i < k; i++) out[i] = (VkImage)(__bridge void *)sc.images[i];
    *count = k;
    return k < n ? VK_INCOMPLETE : VK_SUCCESS;
}

static BOOL resized(VkmSwapchain *sc) {
    VkExtent2D e = layer_extent(sc.surface.layer);
    return e.width != sc.extent.width || e.height != sc.extent.height;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_AcquireNextImageKHR(VkDevice dv, VkSwapchainKHR h, uint64_t timeout, VkSemaphore sem, VkFence fence, uint32_t *index) {
    VKM_POOL
    (void)timeout;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmSwapchain *sc = VKM_GET(VkmSwapchain, h);
    uint32_t n = (uint32_t)sc.images.count;
    uint32_t i = sc.next % n;
    sc.next = sc.next + 1;
    // (Free once the present that last copied it out is done: the copy is on the queue, the
    // semaphore signalled after it there; at most n presents in flight.)
    if (sc.presents >= n) [sc.done waitUntilSignaledValue:sc.presents - n + 1 timeoutMS:1000];
    id<MTL4CommandQueue> q = d.queues[0].q;
    if (sem) vkm_signal_sem(q, sem, 0);
    if (fence) vkm_signal_fence(q, fence);
    *index = i;
    return resized(sc) ? VK_SUBOPTIMAL_KHR : VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_AcquireNextImage2KHR(VkDevice dv, const VkAcquireNextImageInfoKHR *i, uint32_t *index) {
    VKM_POOL
    return vkm_AcquireNextImageKHR(dv, i->swapchain, i->timeout, i->semaphore, i->fence, index);
}

_Atomic unsigned long long vkm_presents;

// (A spin kernel of `n` thousand iterations a thread over 256 groups of 1024: the slack tests'
// GPU time, `VKM_SLOW_US`, `VKM_SLOW_Q1`.)
id<MTLComputePipelineState> vkm_spin_pipe(VkmDevice *d, long n) {
    NSString *src = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void spin(uint t [[thread_position_in_threadgroup]]) {\n"
        "  threadgroup volatile float x[1024]; x[t] = float(t);\n"
        "  for (uint i = 0; i < %ldu * 1000u; i++) x[t] = x[t] * 1.0001f + 1.0f;\n}\n", n];
    NSError *err = nil;
    id<MTLLibrary> lib = [d.dev newLibraryWithSource:src options:nil error:&err];
    id<MTLFunction> fn = [lib newFunctionWithName:@"spin"];
    id<MTLComputePipelineState> p = fn ? [d.dev newComputePipelineStateWithFunction:fn error:&err] : nil;
    vkm_log("vkmtl: a spin dispatch of %ld: %s", n, p ? "ready" : err.localizedDescription.UTF8String);
    return p;
}

_Atomic unsigned long long vkm_presents;
/// How evenly the frames reach the screen: every 600 presents a line in the log, from the times the
/// display itself gives for each (`presentedTime`; 0 for a drawable never shown). The title's flips
/// say less: a flip waits for the display's next refresh, or is replaced before it.
static void note_shown(CFTimeInterval at) {
    static pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
    static double last, sum, sq, step, before;
    static unsigned n, never, by[10];
    pthread_mutex_lock(&m);
    if (at <= 0) {
        never++;
    } else {
        double d = (at - last) * 1e3;
        if (last > 0 && d > 0 && d < 1000) {
            sum += d;
            sq += d * d;
            if (before > 0) step += fabs(d - before);
            before = d;
            by[MIN(9, (int)(d / (1000.0 / 120) + 0.5))]++;
            n++;
        }
        last = at;
    }
    if (n + never >= 600) {
        char t[160] = "";
        int k = 0;
        for (int i = 0; i < 10; i++)
            if (by[i]) k += snprintf(t + k, sizeof t - k, " %d%s:%u", i, i == 9 ? "+" : "", by[i]);
        double mean = n ? sum / n : 0;
        vkm_log("vkmtl: shown: %u frames, %.1f ms apart, deviation %.1f, from one to the next %.1f; by 120 Hz refreshes%s; never shown %u",
                n, mean, n ? sqrt(MAX(0, sq / n - mean * mean)) : 0, n ? step / n : 0, t, never);
        sum = sq = step = 0;
        n = never = 0;
        memset(by, 0, sizeof by);
    }
    pthread_mutex_unlock(&m);
}

// The picture made between two and the game's own: shown half an interval apart, on a clock of
// their own. The clock's step is the pictures' mean interval; its phase follows when the made
// picture can be ready (the time from its commit to its showing, mostly the GPU's), slowly, so
// that a single late picture does not shift the ones after it.
static pthread_mutex_t bm = PTHREAD_MUTEX_INITIALIZER;
static double late = 0.012; // from a commit to the GPU's end of it, smoothed upwards
static void between_present(id<CAMetalDrawable> made, id<CAMetalDrawable> own, double at) {
    static double last, mean = 1.0 / 30, next;
    double gap = at - last;
    last = at;
    if (gap > 0.004 && gap < 0.1) mean += (gap - mean) * 0.05;
    pthread_mutex_lock(&bm);
    double ready = at + late;
    pthread_mutex_unlock(&bm);
    next += mean;
    if (fabs(next - ready) > mean) next = ready; // (the start, a long frame)
    else next += (ready - next) * (ready > next ? 0.1 : 0.02);
    [made addPresentedHandler:^(id<MTLDrawable> shown) { note_shown(shown.presentedTime); }];
    [made presentAtTime:next];
    [own presentAtTime:next + mean * 0.5];
}

// `VKM_EVEN=0|1|60`: at the title's cap a frame is shown at a refresh of its own, two of a 120 Hz screen's after the last one's, not
// at the first one after the GPU is done with it: near a refresh's edge one frame stood for three of them and the next for
// one. The refreshes' times come from the display (`presentedTime`). Below the cap: at once, as ever.
static double seen_at; // when the last picture came on the screen (`bm`)
static double due_at; // when the last one was to (`bm`)
static unsigned slow_n, off_n; // frames the GPU ended after their time; shown at another refresh than theirs (`bm`)
static BOOL even_on(void) {
    static int on = -1;
    if (on < 0) { const char *v = getenv("VKM_EVEN"); on = !(v && !strcmp(v, "0")); }
    return on;
}
static void even_present(id<CAMetalDrawable> dr, double at) {
    static double last, mean = 1.0 / 60, next, waits, R = 1.0 / 120;
    static unsigned n, timed, moved;
    double gap = at - last;
    last = at;
    if (gap > 0.004 && gap < 0.1) mean += (gap - mean) * 0.03;
    pthread_mutex_lock(&bm);
    double ready = at + late + 0.0005, seen = seen_at;
    pthread_mutex_unlock(&bm);
    if (n % 600 == 0) {
        NSInteger hz = NSScreen.mainScreen.maximumFramesPerSecond;
        if (hz >= 30 && hz <= 500) R = 1.0 / hz;
    }
    double step = MAX(1, round(mean / R)) * R;
    // (At a cap of 30 too: there 7 frames in 100 came a refresh early, 2026-12-28. `VKM_EVEN=60`: at 60 alone.)
    static int only60 = -1;
    if (only60 < 0) only60 = getenv("VKM_EVEN") && !strcmp(getenv("VKM_EVEN"), "60");
    BOOL steady = (mean < 0.0171 || (!only60 && fabs(mean - 1.0 / 30) < 0.0005)) && seen > 0 && at - seen < 0.2 && fabs(step - mean) < 0.001;
    next += step;
    next = seen + round((next - seen) / R) * R; // (on the display's own refreshes)
    if (next < ready || next > ready + 1.5 * R) next = seen + ceil((ready - seen) / R) * R, moved++;
    if (steady) {
        double due = next, r = R;
        timed++, waits += next - ready;
        [dr addPresentedHandler:^(id<MTLDrawable> shown) {
            pthread_mutex_lock(&bm);
            off_n += fabs(shown.presentedTime - due) > 0.5 * r;
            pthread_mutex_unlock(&bm);
        }];
        [dr presentAtTime:next - 0.4 * R];
    } else [dr present];
    pthread_mutex_lock(&bm);
    due_at = steady ? next : 0;
    pthread_mutex_unlock(&bm);
    if (++n % 600 == 0) {
        vkm_log("vkmtl: even: %u of 600 frames at a refresh of their own (%.0f Hz), %u of them moved to another, %.1f ms after the GPU's usual end, that %.1f ms after the commit; %u ended later than that, %u shown at another", timed, 1 / R, moved, timed ? waits / timed * 1e3 : 0, (ready - at) * 1e3, slow_n, off_n);
        timed = moved = 0, waits = 0, slow_n = off_n = 0;
    }
}

// The same two shown by a thread of their own (`VKM_FG_THREAD=0`: from the present, as before 2026-12-25). A layer has three
// drawables at most; a present that takes two at once waits for the last one's second to be shown, so the title drew 31
// frames a second where it can draw 52. Here a present copies its picture (and the made one) aside and goes on; the thread
// takes each drawable a few milliseconds before its time.
#define SHOW_SLOTS 4
#define SHOW_LEAD 0.005
typedef struct { uint64_t n; int slot, two; double at, half; } VkmShow;
static struct {
    id<MTL4CommandQueue> q;
    id<MTLSharedEvent> ready, shown; // the pictures laid aside, by present; the copies into drawables, by count
    id<MTLTexture> own[SHOW_SLOTS], made[SHOW_SLOTS];
    uint64_t used[SHOW_SLOTS]; // the last copy out of a slot
    id<MTL4CommandAllocator> al[6];
    CAMetalLayer *layer;
    VkmDevice *dev;
    VkmShow item[SHOW_SLOTS];
    uint64_t put;
    dispatch_semaphore_t room, work;
} show;

static void show_until(double t) {
    double d = t - CACurrentMediaTime();
    if (d > 0 && d < 0.2) usleep((useconds_t)(d * 1e6));
}

static void *show_loop(void *x) {
    (void)x;
    pthread_setname_np("vkmtl-show");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    uint64_t k = 0;
    for (uint64_t i = 0;; i++) {
        dispatch_semaphore_wait(show.work, DISPATCH_TIME_FOREVER);
        @autoreleasepool {
            VkmShow it = show.item[i % SHOW_SLOTS];
            for (int p = it.two ? 0 : 1; p < 2; p++) {
                double at = it.two && p ? it.at + it.half : it.at;
                show_until(at - SHOW_LEAD);
                CAMetalLayer *l = show.layer;
                id<CAMetalDrawable> dr = [l nextDrawable];
                id<MTLTexture> from = p ? show.own[it.slot] : show.made[it.slot], to = dr.texture;
                if (!dr || from.pixelFormat != to.pixelFormat) continue;
                k++;
                id<MTL4CommandAllocator> al = show.al[k % 6];
                if (k > 6) [show.shown waitUntilSignaledValue:k - 6 timeoutMS:1000];
                [al reset];
                id<MTL4CommandBuffer> cb = [show.dev.dev newCommandBuffer];
                [cb beginCommandBufferWithAllocator:al];
                [cb useResidencySet:show.dev.residency];
                [cb useResidencySet:l.residencySet];
                id<MTL4ComputeCommandEncoder> e = [cb computeCommandEncoder];
                [e copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(MIN(from.width, to.width), MIN(from.height, to.height), 1) toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [e endEncoding];
                [cb endCommandBuffer];
                [show.q waitForEvent:show.ready value:it.n];
                [show.q waitForDrawable:dr];
                [show.q commit:&cb count:1 options:vkm_commit_options("a shown picture's copy")];
                [show.q signalDrawable:dr];
                [show.q signalEvent:show.shown value:k];
                [dr addPresentedHandler:^(id<MTLDrawable> d) { note_shown(d.presentedTime); }];
                [dr presentAtTime:at];
                show.used[it.slot] = k;
            }
        }
        dispatch_semaphore_signal(show.room);
    }
    return NULL;
}

static BOOL show_on(void) {
    static int on = -1;
    if (on < 0) on = !getenv("VKM_FG_THREAD") || atoi(getenv("VKM_FG_THREAD"));
    return on && vkm_fg_used;
}

static id<MTLTexture> show_tex(VkmDevice *d, id<MTLTexture> t, id<MTLTexture> like) {
    if (t && t.width == like.width && t.height == like.height && t.pixelFormat == like.pixelFormat) return t;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:like.pixelFormat width:like.width height:like.height mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModePrivate;
    td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    if (t) vkm_resident_remove(d, t);
    t = [d.dev newTextureWithDescriptor:td];
    t.label = @"a picture to be shown";
    if (t) vkm_resident_add(d, t);
    return t;
}

// A slot for a present's pictures, free of the copies out of it.
static int show_slot(VkmDevice *d, CAMetalLayer *l) {
    if (!show.q) {
        show.dev = d;
        show.q = [d.dev newMTL4CommandQueue];
        [show.q addResidencySet:d.residency];
        show.ready = [d.dev newSharedEvent];
        show.shown = [d.dev newSharedEvent];
        for (int i = 0; i < 6; i++) show.al[i] = [d.dev newCommandAllocator];
        show.room = dispatch_semaphore_create(SHOW_SLOTS - 1);
        show.work = dispatch_semaphore_create(0);
        pthread_t t;
        pthread_create(&t, NULL, show_loop, NULL);
        pthread_detach(t);
        vkm_log("vkmtl: frame interpolation: the pictures are shown by a thread of their own");
    }
    dispatch_semaphore_wait(show.room, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
    if (show.layer != l) {
        [show.q addResidencySet:l.residencySet];
        show.layer = l;
    }
    int s = (int)(show.put % SHOW_SLOTS);
    if (show.used[s]) [show.shown waitUntilSignaledValue:show.used[s] timeoutMS:1000];
    return s;
}

// The pictures of slot `s`, committed at `at`, handed to the thread with their times (`between_present`'s clock).
static void show_put(int s, BOOL two, double at) {
    static double last, mean = 1.0 / 50, next;
    double gap = at - last;
    last = at;
    if (gap > 0.004 && gap < 0.1) mean += (gap - mean) * 0.05;
    pthread_mutex_lock(&bm);
    double ready = at + late + SHOW_LEAD;
    pthread_mutex_unlock(&bm);
    next += mean;
    if (fabs(next - ready) > mean) next = ready;
    else next += (ready - next) * (ready > next ? 0.1 : 0.02);
    show.item[show.put % SHOW_SLOTS] = (VkmShow){show.put + 1, s, two, next, mean * 0.5};
    show.put++;
    dispatch_semaphore_signal(show.work);
}

// (`VKM_DUMP_EVERY`, diagnosis: picture `v` of kind `name` written to `VKM_DUMP_DIR` as a PPM.)
static void write_ppm(const char *name, uint64_t v, id<MTLBuffer> dump, NSUInteger W, NSUInteger H) {
    const char *dir = getenv("VKM_DUMP_DIR") ? getenv("VKM_DUMP_DIR") : "/tmp";
    char path[1024];
    snprintf(path, sizeof path, "%s/%s-%05llu.ppm", dir, name, (unsigned long long)v);
    FILE *fp = fopen(path, "wb");
    if (!fp) return;
    fprintf(fp, "P6\n%lu %lu\n255\n", (unsigned long)W, (unsigned long)H);
    const uint8_t *px = dump.contents;
    uint8_t *row = malloc(W * 3);
    for (NSUInteger y = 0; y < H; y++) {
        for (NSUInteger x = 0; x < W; x++) {
            const uint8_t *q = px + (y * W + x) * 4;
            row[x * 3] = q[2], row[x * 3 + 1] = q[1], row[x * 3 + 2] = q[0];
        }
        fwrite(row, 1, W * 3, fp);
    }
    free(row);
    fclose(fp);
    vkm_log("vkmtl: %s %llu written to %s", name, (unsigned long long)v, path);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_QueuePresentKHR(VkQueue qh, const VkPresentInfoKHR *pi) {
    vkm_end_gate();
    VkmQueue *qq = VKM_GET(VkmQueue, qh);
    id<MTL4CommandQueue> q = qq.q;
    VkmDevice *d = qq.device;
    for (uint32_t k = 0; k < pi->waitSemaphoreCount; k++) vkm_wait_sem(q, pi->pWaitSemaphores[k], 0);
    VkResult all = VK_SUCCESS;
    for (uint32_t s = 0; s < pi->swapchainCount; s++) {
        @autoreleasepool {
            VkmSwapchain *sc = VKM_GET(VkmSwapchain, pi->pSwapchains[s]);
            VkmImage *im = sc.images[pi->pImageIndices[s] % sc.images.count];
            CAMetalLayer *l = sc.surface.layer;
            if (![sc.queues containsObject:q]) {
                [q addResidencySet:l.residencySet];
                [sc.queues addObject:q];
            }
            VkResult r = resized(sc) ? VK_SUBOPTIMAL_KHR : VK_SUCCESS;
            // (Frame interpolation: the pictures laid aside for `show_loop`.)
            const int slot = show_on() ? show_slot(d, l) : -1;
            id<CAMetalDrawable> dr = slot < 0 ? [l nextDrawable] : nil;
            if (!dr && slot < 0) {
                if (pi->pResults) pi->pResults[s] = VK_SUBOPTIMAL_KHR;
                continue;
            }
            uint64_t v = sc.presents + 1;
            id<MTL4CommandAllocator> al = sc.allocs[v % SWAP_ALLOCS];
            if (v > SWAP_ALLOCS) [sc.done waitUntilSignaledValue:v - SWAP_ALLOCS timeoutMS:1000];
            [al reset];
            id<MTL4CommandBuffer> cb = [d.dev newCommandBuffer];
            [cb beginCommandBufferWithAllocator:al];
            [cb useResidencySet:d.residency];
            [cb useResidencySet:l.residencySet];
            id<MTL4ComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
            if (slot >= 0) show.own[slot] = show_tex(d, show.own[slot], im.tex);
            id<MTLTexture> dst = slot < 0 ? dr.texture : show.own[slot];
            NSUInteger w = MIN(dst.width, im.tex.width), h = MIN(dst.height, im.tex.height);
            if (dst.pixelFormat == im.tex.pixelFormat)
                [e copyFromTexture:im.tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toTexture:dst destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            // (Frame interpolation, fg.m: the picture made between the last one and this shown first,
            // this one half an interval after it. No drawable for it: this one alone.)
            id<MTLTexture> between = vkm_fg_take();
            id<CAMetalDrawable> dr0 = nil;
            const BOOL two = slot >= 0 && between && between.pixelFormat == dst.pixelFormat;
            if (two) {
                show.made[slot] = show_tex(d, show.made[slot], between);
                [e copyFromTexture:between sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(between.width, between.height, 1) toTexture:show.made[slot] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            } else if (slot < 0 && between && between.pixelFormat == dst.pixelFormat) {
                dr0 = dr;
                dr = [l nextDrawable];
                if (dr) {
                    [e copyFromTexture:im.tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toTexture:dr.texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [e barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
                    [e copyFromTexture:between sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(MIN(w, between.width), MIN(h, between.height), 1) toTexture:dst destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                } else {
                    dr = dr0;
                    dr0 = nil;
                }
            }
            // (`VKM_SLOW_US=<iterations in thousands>`, measurement: a spin dispatch over the
            // whole GPU at every present, to see whether added GPU time lengthens the flip.)
            static long slow = -1;
            static id<MTLComputePipelineState> spin = nil;
            if (slow < 0) {
                slow = getenv("VKM_SLOW_US") ? atol(getenv("VKM_SLOW_US")) : 0;
                if (slow > 0) spin = vkm_spin_pipe(d, slow);
            }
            atomic_fetch_add(&vkm_presents, 1);
            vkm_mem_report(d);
            if (spin) {
                [e barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionNone];
                [e setComputePipelineState:spin];
                [e dispatchThreadgroups:MTLSizeMake(256, 1, 1) threadsPerThreadgroup:MTLSizeMake(MIN(1024, spin.maxTotalThreadsPerThreadgroup), 1, 1)];
            }
            // (`VKM_DUMP_EVERY=<n>`, diagnosis: every nth present's picture written to
            // `VKM_DUMP_DIR` as a PPM.)
            static long every = -1;
            if (every < 0) every = getenv("VKM_DUMP_EVERY") ? atol(getenv("VKM_DUMP_EVERY")) : 0;
            id<MTLBuffer> dump = nil;
            id<MTLBuffer> dump2 = nil; // (the picture made before it, and the last one's present too)
            if (every > 0 && (v % every == 0 || (vkm_fg_used && v % every == every - 1)) && im.tex.pixelFormat == MTLPixelFormatBGRA8Unorm) {
                if (dr0 || two) {
                    dump2 = [d.dev newBufferWithLength:im.tex.width * im.tex.height * 4 options:MTLResourceStorageModeShared];
                    vkm_resident_add(d, dump2);
                    [e barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
                    [e copyFromTexture:between sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(im.tex.width, im.tex.height, 1) toBuffer:dump2 destinationOffset:0 destinationBytesPerRow:im.tex.width * 4 destinationBytesPerImage:0];
                }
                dump = [d.dev newBufferWithLength:im.tex.width * im.tex.height * 4 options:MTLResourceStorageModeShared];
                vkm_resident_add(d, dump);
                [e barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
                [e copyFromTexture:im.tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(im.tex.width, im.tex.height, 1) toBuffer:dump destinationOffset:0 destinationBytesPerRow:im.tex.width * 4 destinationBytesPerImage:0];
            }
            [e endEncoding];
            [cb endCommandBuffer];
            vkm_resident_commit(d);
            vkm_sublog('P', q, nil, v);
            if (dr0) [q waitForDrawable:dr0];
            if (dr) [q waitForDrawable:dr];
            id<MTL4CommandBuffer> list[1] = {cb};
            if (dr0 || slot >= 0 || even_on()) {
                double from = CACurrentMediaTime();
                MTL4CommitOptions *co = [MTL4CommitOptions new];
                [co addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
                    if (fb.error) vkm_submission_failed(fb.error, "a present's copies");
                    double l = fb.GPUEndTime - from;
                    if (l <= 0 || l > 0.1) return;
                    pthread_mutex_lock(&bm);
                    late += (l - late) * (l > late ? 0.3 : 0.02);
                    slow_n += due_at > 0 && fb.GPUEndTime > due_at && fb.GPUEndTime < due_at + 0.05;
                    pthread_mutex_unlock(&bm);
                }];
                [q commit:list count:1 options:co];
            } else [q commit:list count:1 options:vkm_commit_options("a present's copy")];
            if (dr0) [q signalDrawable:dr0];
            double at = CACurrentMediaTime();
            if (slot >= 0) {
                [q signalEvent:show.ready value:show.put + 1];
                show_put(slot, two, at);
            } else {
                [q signalDrawable:dr];
                [dr addPresentedHandler:^(id<MTLDrawable> shown) {
                    double seen = shown.presentedTime;
                    note_shown(seen);
                    pthread_mutex_lock(&bm);
                    if (seen > seen_at) seen_at = seen;
                    pthread_mutex_unlock(&bm);
                }];
                if (dr0) between_present(dr0, dr, at);
                else if (even_on()) even_present(dr, at);
                else [dr present];
            }
            [q signalEvent:sc.done value:v];
            sc.presents = v;
            vkm_presents = v;
            if (vkm_copy_stats() && v % 250 == 0) vkm_copy_report(250.0);
            static int bst = -1;
            if (bst < 0) bst = getenv("VKM_BAR_STATS") != NULL;
            if (bst && v % 250 == 0) {
                static unsigned long long last[6];
                unsigned long long d[6];
                for (int i = 0; i < 6; i++) { unsigned long long x = vkm_bstat[i]; d[i] = x - last[i]; last[i] = x; }
                vkm_log("vkmtl: barriers a present (last 250): compute encoders %.1f with a queue barrier, %.1f without; in-encoder %.1f, pipeline changes %.1f; render passes %.1f with a queue barrier, %.1f without", d[0] / 250.0, d[1] / 250.0, d[2] / 250.0, d[3] / 250.0, d[4] / 250.0, d[5] / 250.0);
                vkm_bar_report(250.0);
            }
            if (dump) {
                [sc.done waitUntilSignaledValue:v timeoutMS:5000];
                write_ppm("present", v, dump, im.tex.width, im.tex.height);
                vkm_resident_remove(d, dump);
                if (dump2) {
                    write_ppm("between", v, dump2, im.tex.width, im.tex.height);
                    vkm_resident_remove(d, dump2);
                }
            }
            if (pi->pResults) pi->pResults[s] = r;
            if (r != VK_SUCCESS) all = r;
        }
    }
    return all;
}
