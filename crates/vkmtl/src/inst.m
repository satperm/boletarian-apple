// Instance, the one physical device (the system's Metal 4 GPU) and the device with its queues.
#import "vkm.h"
#import <AppKit/AppKit.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <mach/mach.h>
#include <stdarg.h>
#include <sys/sysctl.h>

@implementation VkmInstance
@end
@implementation VkmPhys
@end
@implementation VkmQueue
@end
@implementation VkmDevice
@end

static void (*log_fn)(const char *);
void vkm_set_log(void (*f)(const char *)) { log_fn = f; }

void vkm_log(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (log_fn)
        log_fn(buf);
    else
        fprintf(stderr, "%s\n", buf);
}

static VkmPhys *the_phys(void) {
    static VkmPhys *p;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id<MTLDevice> d = MTLCreateSystemDefaultDevice();
        if (d && [d supportsFamily:MTLGPUFamilyMetal4]) {
            p = [VkmPhys new];
            p.dev = d;
        }
    });
    return p;
}

// The device extensions offered.
static const char *const DEV_EXTS[] = {
    "VK_KHR_fragment_shader_barycentric",
    "VK_EXT_external_memory_host", // (host memory as a buffer, newBufferWithBytesNoCopy)
    "VK_KHR_swapchain",            // (on a CAMetalLayer, wsi.m)
    "VK_EXT_memory_budget",        // (only with `VKM_MEMORY_BUDGET=1`: vkm_budget)
    "VK_AMD_buffer_marker",        // (the executor's labels, cmd.m; only with `VKM_MARKER=1`)
};

VKAPI_ATTR VkResult VKAPI_CALL vkm_EnumerateInstanceVersion(uint32_t *v) {
    *v = VK_API_VERSION_1_3;
    return VK_SUCCESS;
}

static VkResult fill_props(const char *const *names, uint32_t n, uint32_t *count, VkExtensionProperties *out) {
    if (!out) {
        *count = n;
        return VK_SUCCESS;
    }
    uint32_t k = *count < n ? *count : n;
    for (uint32_t i = 0; i < k; i++) {
        memset(&out[i], 0, sizeof out[i]);
        snprintf(out[i].extensionName, sizeof out[i].extensionName, "%s", names[i]);
        out[i].specVersion = 1;
    }
    *count = k;
    return k < n ? VK_INCOMPLETE : VK_SUCCESS;
}

// The instance extensions offered: surfaces on a CAMetalLayer. VK_KHR_win32_surface is offered so
// the renderer's window code runs as it is: on macOS its "HWND" is the window's CAMetalLayer
// (`macwin`; wsi.m).
static const char *const INST_EXTS[] = {
    "VK_KHR_surface",
    "VK_KHR_win32_surface",
    "VK_EXT_metal_surface",
};

VKAPI_ATTR VkResult VKAPI_CALL vkm_EnumerateInstanceExtensionProperties(const char *layer, uint32_t *count, VkExtensionProperties *out) {
    (void)layer;
    return fill_props(INST_EXTS, sizeof INST_EXTS / sizeof INST_EXTS[0], count, out);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_EnumerateInstanceLayerProperties(uint32_t *count, VkLayerProperties *out) {
    (void)out;
    *count = 0;
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateInstance(const VkInstanceCreateInfo *ci, const VkAllocationCallbacks *a, VkInstance *out) {
    (void)a;
    for (uint32_t i = 0; i < ci->enabledExtensionCount; i++) {
        BOOL ok = NO;
        for (size_t k = 0; k < sizeof INST_EXTS / sizeof INST_EXTS[0]; k++) ok |= strcmp(ci->ppEnabledExtensionNames[i], INST_EXTS[k]) == 0;
        if (!ok) {
            vkm_log("vkmtl: instance extension %s not offered", ci->ppEnabledExtensionNames[i]);
            return VK_ERROR_EXTENSION_NOT_PRESENT;
        }
    }
    if (!the_phys()) return VK_ERROR_INCOMPATIBLE_DRIVER;
    *out = VKM_NEW(VkInstance, [VkmInstance new]);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyInstance(VkInstance i, const VkAllocationCallbacks *a) {
    (void)a;
    VKM_FREE(i);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_EnumeratePhysicalDevices(VkInstance i, uint32_t *count, VkPhysicalDevice *out) {
    (void)i;
    if (!out) {
        *count = 1;
        return VK_SUCCESS;
    }
    if (*count < 1) return VK_INCOMPLETE;
    out[0] = (__bridge VkPhysicalDevice)the_phys();
    *count = 1;
    return VK_SUCCESS;
}

static void fill_properties(VkmPhys *p, VkPhysicalDeviceProperties *pr) {
    memset(pr, 0, sizeof *pr);
    pr->apiVersion = VK_API_VERSION_1_3;
    pr->driverVersion = VK_MAKE_VERSION(0, 1, 0);
    pr->vendorID = 0x106B;
    pr->deviceID = 0x0001;
    pr->deviceType = VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU;
    snprintf(pr->deviceName, sizeof pr->deviceName, "%s (vkmtl, Metal 4)", p.dev.name.UTF8String);
    VkPhysicalDeviceLimits *l = &pr->limits;
    l->maxImageDimension1D = 16384;
    l->maxImageDimension2D = 16384;
    l->maxImageDimension3D = 2048;
    l->maxImageDimensionCube = 16384;
    l->maxImageArrayLayers = 2048;
    l->maxTexelBufferElements = 1u << 26;
    l->maxUniformBufferRange = 1u << 16;
    l->maxStorageBufferRange = 0xFFFFFFFFu;
    l->maxPushConstantsSize = 256;
    l->maxMemoryAllocationCount = 1u << 20;
    l->maxSamplerAllocationCount = 500000;
    l->bufferImageGranularity = 1;
    l->sparseAddressSpaceSize = 1ull << 40;
    l->maxBoundDescriptorSets = 8;
    l->maxPerStageDescriptorSamplers = 1u << 20;
    l->maxPerStageDescriptorUniformBuffers = 1u << 20;
    l->maxPerStageDescriptorStorageBuffers = 1u << 20;
    l->maxPerStageDescriptorSampledImages = 1u << 20;
    l->maxPerStageDescriptorStorageImages = 1u << 20;
    l->maxPerStageDescriptorInputAttachments = 8;
    l->maxPerStageResources = 1u << 22;
    l->maxDescriptorSetSamplers = 1u << 20;
    l->maxDescriptorSetUniformBuffers = 1u << 20;
    l->maxDescriptorSetUniformBuffersDynamic = 16;
    l->maxDescriptorSetStorageBuffers = 1u << 20;
    l->maxDescriptorSetStorageBuffersDynamic = 16;
    l->maxDescriptorSetSampledImages = 1u << 20;
    l->maxDescriptorSetStorageImages = 1u << 20;
    l->maxDescriptorSetInputAttachments = 8;
    l->maxVertexInputAttributes = 31;
    l->maxVertexInputBindings = 31;
    l->maxVertexInputAttributeOffset = 2047;
    l->maxVertexInputBindingStride = 2048;
    l->maxVertexOutputComponents = 124;
    l->maxGeometryShaderInvocations = 32;
    l->maxGeometryInputComponents = 124;
    l->maxGeometryOutputComponents = 124;
    l->maxGeometryOutputVertices = 256;
    l->maxGeometryTotalOutputComponents = 1024;
    l->maxFragmentInputComponents = 124;
    l->maxFragmentOutputAttachments = 8;
    l->maxFragmentCombinedOutputResources = 1u << 20;
    l->maxComputeSharedMemorySize = (uint32_t)p.dev.maxThreadgroupMemoryLength;
    l->maxComputeWorkGroupCount[0] = l->maxComputeWorkGroupCount[1] = l->maxComputeWorkGroupCount[2] = 65535;
    l->maxComputeWorkGroupInvocations = 1024;
    l->maxComputeWorkGroupSize[0] = 1024;
    l->maxComputeWorkGroupSize[1] = 1024;
    l->maxComputeWorkGroupSize[2] = 1024;
    l->subPixelPrecisionBits = 8;
    l->subTexelPrecisionBits = 8;
    l->mipmapPrecisionBits = 8;
    l->maxDrawIndexedIndexValue = 0xFFFFFFFFu;
    l->maxDrawIndirectCount = 1u << 30;
    l->maxSamplerLodBias = 16;
    l->maxSamplerAnisotropy = 16;
    l->maxViewports = 16;
    l->maxViewportDimensions[0] = l->maxViewportDimensions[1] = 16384;
    l->viewportBoundsRange[0] = -32768;
    l->viewportBoundsRange[1] = 32767;
    l->viewportSubPixelBits = 8;
    l->minMemoryMapAlignment = 64;
    l->minTexelBufferOffsetAlignment = 16;
    l->minUniformBufferOffsetAlignment = 16;
    l->minStorageBufferOffsetAlignment = 16;
    l->minTexelOffset = -8;
    l->maxTexelOffset = 7;
    l->minTexelGatherOffset = -32;
    l->maxTexelGatherOffset = 31;
    l->minInterpolationOffset = -0.5f;
    l->maxInterpolationOffset = 0.4375f;
    l->subPixelInterpolationOffsetBits = 4;
    l->maxFramebufferWidth = 16384;
    l->maxFramebufferHeight = 16384;
    l->maxFramebufferLayers = 2048;
    l->framebufferColorSampleCounts = VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_4_BIT;
    l->framebufferDepthSampleCounts = VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_4_BIT;
    l->framebufferStencilSampleCounts = VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_4_BIT;
    l->framebufferNoAttachmentsSampleCounts = VK_SAMPLE_COUNT_1_BIT;
    l->maxColorAttachments = 8;
    l->sampledImageColorSampleCounts = VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_4_BIT;
    l->sampledImageIntegerSampleCounts = VK_SAMPLE_COUNT_1_BIT;
    l->sampledImageDepthSampleCounts = VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_4_BIT;
    l->sampledImageStencilSampleCounts = VK_SAMPLE_COUNT_1_BIT;
    l->storageImageSampleCounts = VK_SAMPLE_COUNT_1_BIT;
    l->maxSampleMaskWords = 1;
    l->timestampComputeAndGraphics = VK_TRUE;
    // (Nanoseconds per tick of the counter heaps' timestamps.)
    { uint64_t hz = [p.dev queryTimestampFrequency]; l->timestampPeriod = hz ? (float)(1e9 / (double)hz) : 1.0f; }
    l->maxClipDistances = 8;
    l->maxCullDistances = 8;
    l->maxCombinedClipAndCullDistances = 8;
    l->discreteQueuePriorities = 2;
    l->pointSizeRange[0] = 1;
    l->pointSizeRange[1] = 511;
    l->lineWidthRange[0] = 1;
    l->lineWidthRange[1] = 1;
    l->pointSizeGranularity = 1;
    l->lineWidthGranularity = 1;
    l->strictLines = VK_FALSE;
    l->standardSampleLocations = VK_TRUE;
    l->optimalBufferCopyOffsetAlignment = 16;
    l->optimalBufferCopyRowPitchAlignment = 16;
    l->nonCoherentAtomSize = 64;
    pr->sparseProperties.residencyStandard2DBlockShape = VK_FALSE;
    pr->sparseProperties.residencyNonResidentStrict = VK_FALSE;
}

VKAPI_ATTR void VKAPI_CALL vkm_GetPhysicalDeviceProperties(VkPhysicalDevice pd, VkPhysicalDeviceProperties *pr) {
    fill_properties(VKM_GET(VkmPhys, pd), pr);
}

static const VkSubgroupFeatureFlags SG_OPS = VK_SUBGROUP_FEATURE_BASIC_BIT | VK_SUBGROUP_FEATURE_VOTE_BIT | VK_SUBGROUP_FEATURE_ARITHMETIC_BIT | VK_SUBGROUP_FEATURE_BALLOT_BIT | VK_SUBGROUP_FEATURE_SHUFFLE_BIT | VK_SUBGROUP_FEATURE_SHUFFLE_RELATIVE_BIT | VK_SUBGROUP_FEATURE_QUAD_BIT;
static const VkShaderStageFlags SG_STAGES = VK_SHADER_STAGE_COMPUTE_BIT | VK_SHADER_STAGE_FRAGMENT_BIT | VK_SHADER_STAGE_VERTEX_BIT;

VKAPI_ATTR void VKAPI_CALL vkm_GetPhysicalDeviceProperties2(VkPhysicalDevice pd, VkPhysicalDeviceProperties2 *p2) {
    VkmPhys *p = VKM_GET(VkmPhys, pd);
    fill_properties(p, &p2->properties);
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)p2->pNext; s; s = s->pNext) {
        switch (s->sType) {
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES: {
            VkPhysicalDeviceVulkan11Properties *v = (void *)s;
            v->subgroupSize = 32;
            v->subgroupSupportedStages = SG_STAGES;
            v->subgroupSupportedOperations = SG_OPS;
            v->subgroupQuadOperationsInAllStages = VK_TRUE;
            v->maxMultiviewViewCount = 1;
            v->maxMultiviewInstanceIndex = 1u << 27;
            v->maxPerSetDescriptors = 1u << 22;
            v->maxMemoryAllocationSize = p.dev.maxBufferLength;
            break;
        }
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_MEMORY_HOST_PROPERTIES_EXT:
            ((VkPhysicalDeviceExternalMemoryHostPropertiesEXT *)s)->minImportedHostPointerAlignment = 16384;
            break;
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES: {
            VkPhysicalDeviceSubgroupProperties *v = (void *)s;
            v->subgroupSize = 32;
            v->supportedStages = SG_STAGES;
            v->supportedOperations = SG_OPS;
            v->quadOperationsInAllStages = VK_TRUE;
            break;
        }
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_PROPERTIES: {
            VkPhysicalDeviceVulkan12Properties *v = (void *)s;
            v->driverID = VK_DRIVER_ID_MOLTENVK;
            snprintf(v->driverName, sizeof v->driverName, "vkmtl");
            snprintf(v->driverInfo, sizeof v->driverInfo, "Regaliant's Metal 4 subset");
            v->conformanceVersion = (VkConformanceVersion){1, 3, 0, 0};
            v->maxUpdateAfterBindDescriptorsInAllPools = 1u << 22;
            v->shaderSampledImageArrayNonUniformIndexingNative = VK_TRUE;
            v->shaderStorageImageArrayNonUniformIndexingNative = VK_TRUE;
            v->maxPerStageDescriptorUpdateAfterBindSamplers = 1u << 20;
            v->maxPerStageDescriptorUpdateAfterBindStorageBuffers = 1u << 20;
            v->maxPerStageDescriptorUpdateAfterBindSampledImages = 1u << 20;
            v->maxPerStageDescriptorUpdateAfterBindStorageImages = 1u << 20;
            v->maxPerStageUpdateAfterBindResources = 1u << 22;
            v->maxDescriptorSetUpdateAfterBindSamplers = 1u << 20;
            v->maxDescriptorSetUpdateAfterBindStorageBuffers = 1u << 20;
            v->maxDescriptorSetUpdateAfterBindSampledImages = 1u << 20;
            v->maxDescriptorSetUpdateAfterBindStorageImages = 1u << 20;
            v->maxTimelineSemaphoreValueDifference = UINT64_MAX;
            v->supportedDepthResolveModes = VK_RESOLVE_MODE_SAMPLE_ZERO_BIT;
            v->supportedStencilResolveModes = VK_RESOLVE_MODE_SAMPLE_ZERO_BIT;
            v->filterMinmaxSingleComponentFormats = VK_FALSE;
            break;
        }
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES: {
            VkPhysicalDeviceDriverProperties *v = (void *)s;
            v->driverID = VK_DRIVER_ID_MOLTENVK;
            snprintf(v->driverName, sizeof v->driverName, "vkmtl");
            snprintf(v->driverInfo, sizeof v->driverInfo, "Regaliant's Metal 4 subset");
            v->conformanceVersion = (VkConformanceVersion){1, 3, 0, 0};
            break;
        }
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES: {
            VkPhysicalDeviceVulkan13Properties *v = (void *)s;
            v->minSubgroupSize = 32;
            v->maxSubgroupSize = 32;
            v->maxComputeWorkgroupSubgroups = 32;
            v->requiredSubgroupSizeStages = VK_SHADER_STAGE_COMPUTE_BIT;
            v->maxInlineUniformBlockSize = 256;
            v->maxBufferSize = 1ull << 40;
            break;
        }
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_4_PROPERTIES: {
            ((VkPhysicalDeviceMaintenance4Properties *)s)->maxBufferSize = 1ull << 40;
            break;
        }
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_3_PROPERTIES: {
            VkPhysicalDeviceMaintenance3Properties *v = (void *)s;
            v->maxPerSetDescriptors = 1u << 22;
            v->maxMemoryAllocationSize = p.dev.maxBufferLength;
            break;
        }
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_SIZE_CONTROL_PROPERTIES: {
            VkPhysicalDeviceSubgroupSizeControlProperties *v = (void *)s;
            v->minSubgroupSize = 32;
            v->maxSubgroupSize = 32;
            v->maxComputeWorkgroupSubgroups = 32;
            v->requiredSubgroupSizeStages = VK_SHADER_STAGE_COMPUTE_BIT;
            break;
        }
        default:
            break;
        }
    }
}

static void fill_features(VkPhysicalDeviceFeatures *f) {
    memset(f, 0, sizeof *f);
    f->robustBufferAccess = VK_FALSE;
    f->fullDrawIndexUint32 = VK_TRUE;
    f->imageCubeArray = VK_TRUE;
    f->independentBlend = VK_TRUE;
    f->geometryShader = VK_TRUE; // rect lists only, as a vertex-function wrapper (`crates/msl`)
    f->sampleRateShading = VK_TRUE;
    f->dualSrcBlend = VK_TRUE;
    f->multiDrawIndirect = VK_TRUE;
    f->drawIndirectFirstInstance = VK_TRUE;
    f->depthClamp = VK_TRUE;
    f->depthBiasClamp = VK_TRUE;
    f->fillModeNonSolid = VK_TRUE;
    f->samplerAnisotropy = VK_TRUE;
    f->textureCompressionBC = VK_TRUE;
    f->occlusionQueryPrecise = VK_TRUE;
    f->vertexPipelineStoresAndAtomics = VK_TRUE;
    f->fragmentStoresAndAtomics = VK_TRUE;
    f->shaderImageGatherExtended = VK_TRUE;
    f->shaderStorageImageExtendedFormats = VK_TRUE;
    f->shaderStorageImageReadWithoutFormat = VK_TRUE;
    f->shaderStorageImageWriteWithoutFormat = VK_TRUE;
    f->shaderUniformBufferArrayDynamicIndexing = VK_TRUE;
    f->shaderSampledImageArrayDynamicIndexing = VK_TRUE;
    f->shaderStorageBufferArrayDynamicIndexing = VK_TRUE;
    f->shaderStorageImageArrayDynamicIndexing = VK_TRUE;
    f->shaderClipDistance = VK_TRUE;
    f->shaderInt64 = VK_TRUE;
    f->shaderInt16 = VK_TRUE;
    f->sparseBinding = VK_TRUE;
    f->sparseResidencyBuffer = VK_TRUE;
    // (Textures of 64 KiB tiles, `sync.m`: what is not mapped reads as zero and costs no memory.)
    f->sparseResidencyImage2D = vkm_sparse_images();
}

VKAPI_ATTR void VKAPI_CALL vkm_GetPhysicalDeviceFeatures(VkPhysicalDevice pd, VkPhysicalDeviceFeatures *f) {
    (void)pd;
    fill_features(f);
}

VKAPI_ATTR void VKAPI_CALL vkm_GetPhysicalDeviceFeatures2(VkPhysicalDevice pd, VkPhysicalDeviceFeatures2 *f2) {
    (void)pd;
    fill_features(&f2->features);
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)f2->pNext; s; s = s->pNext) {
        switch (s->sType) {
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES: {
            VkPhysicalDeviceVulkan11Features *v = (void *)s;
            v->storageBuffer16BitAccess = VK_TRUE;
            v->uniformAndStorageBuffer16BitAccess = VK_TRUE;
            v->shaderDrawParameters = VK_TRUE;
            break;
        }
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES: {
            VkPhysicalDeviceVulkan12Features *v = (void *)s;
            v->samplerMirrorClampToEdge = VK_TRUE;
            v->shaderFloat16 = VK_TRUE;
            v->shaderInt8 = VK_TRUE;
            v->descriptorIndexing = VK_TRUE;
            v->shaderSampledImageArrayNonUniformIndexing = VK_TRUE;
            v->shaderStorageImageArrayNonUniformIndexing = VK_TRUE;
            v->shaderStorageBufferArrayNonUniformIndexing = VK_TRUE;
            v->descriptorBindingSampledImageUpdateAfterBind = VK_TRUE;
            v->descriptorBindingStorageImageUpdateAfterBind = VK_TRUE;
            v->descriptorBindingStorageBufferUpdateAfterBind = VK_TRUE;
            v->descriptorBindingUpdateUnusedWhilePending = VK_TRUE;
            v->descriptorBindingPartiallyBound = VK_TRUE;
            v->runtimeDescriptorArray = VK_TRUE;
            v->scalarBlockLayout = VK_TRUE;
            v->separateDepthStencilLayouts = VK_TRUE;
            v->timelineSemaphore = VK_TRUE;
            v->bufferDeviceAddress = VK_TRUE;
            v->drawIndirectCount = VK_FALSE; // step 4 (no Metal counterpart: METAL.md)
            break;
        }
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES: {
            VkPhysicalDeviceVulkan13Features *v = (void *)s;
            v->dynamicRendering = VK_TRUE;
            v->synchronization2 = VK_TRUE;
            v->maintenance4 = VK_TRUE;
            v->pipelineCreationCacheControl = VK_TRUE;
            v->subgroupSizeControl = VK_TRUE;
            v->computeFullSubgroups = VK_TRUE;
            v->shaderDemoteToHelperInvocation = VK_TRUE;
            break;
        }
        case VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FRAGMENT_SHADER_BARYCENTRIC_FEATURES_KHR:
            ((VkPhysicalDeviceFragmentShaderBarycentricFeaturesKHR *)s)->fragmentShaderBarycentric = VK_TRUE;
            break;
        default:
            break;
        }
    }
}

// Memory: one device-local heap (the GPU's working set) and the same memory seen as host
// memory (unified memory): type 0 device-local, 1 and 2 host-visible device-local, 3 host-visible
// alone (the executor's "system memory" kind).
static void fill_memory(VkmPhys *p, VkPhysicalDeviceMemoryProperties *m) {
    memset(m, 0, sizeof *m);
    uint64_t ram = 0;
    size_t len = sizeof ram;
    sysctlbyname("hw.memsize", &ram, &len, NULL, 0);
    m->memoryHeapCount = 2;
    m->memoryHeaps[0].size = p.dev.recommendedMaxWorkingSetSize;
    m->memoryHeaps[0].flags = VK_MEMORY_HEAP_DEVICE_LOCAL_BIT;
    m->memoryHeaps[1].size = ram / 4;
    m->memoryHeaps[1].flags = 0;
    m->memoryTypeCount = 4;
    m->memoryTypes[0] = (VkMemoryType){VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0};
    m->memoryTypes[1] = (VkMemoryType){VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0};
    m->memoryTypes[2] = (VkMemoryType){VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT | VK_MEMORY_PROPERTY_HOST_CACHED_BIT, 0};
    m->memoryTypes[3] = (VkMemoryType){VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT | VK_MEMORY_PROPERTY_HOST_CACHED_BIT, 1};
}

// The budget on unified memory (VK_EXT_memory_budget): the executor's eviction was built for a
// PC's own video memory, and Metal's `currentAllocatedSize` against `recommendedMaxWorkingSetSize`
// (~15 of 28.7 GB) never felt the process grow (the title's memory, the mirror, the caches beside
// Metal's: 23 to 32 GB in the Nexus, 2026-12-20). Here the budget is a share of the RAM
// (`VKM_BUDGET_PCT`, 80 by default, at most Metal's own figure) and the use the whole process's
// footprint (`phys_footprint`, what Activity Monitor shows), so the eviction rounds start when the
// process grows past ~90% of it (WinMac: 45% of the RAM for Metal on Macs of 32 GB or less;
// nps5launcher stops a run at ~77%). `VKM_BUDGET=metal`: Metal's figures, as before.
BOOL vkm_sparse_images(void) {
    static int on = -1;
    if (on < 0) { const char *v = getenv("VKM_SPARSE_IMAGES"); on = !(v && !strcmp(v, "0")); }
    return on;
}

static void vkm_budget(id<MTLDevice> dev, VkDeviceSize *budget, VkDeviceSize *usage) {
    static int metal = -1;
    static unsigned long long cap;
    if (metal < 0) {
        const char *e = getenv("VKM_BUDGET");
        metal = e && !strcmp(e, "metal");
        const char *pc = getenv("VKM_BUDGET_PCT");
        double pct = pc ? atof(pc) : 80.0;
        cap = (unsigned long long)((double)[NSProcessInfo processInfo].physicalMemory * pct / 100.0);
        if (cap > dev.recommendedMaxWorkingSetSize && !pc) cap = dev.recommendedMaxWorkingSetSize;
        if (!metal) vkm_log("vkmtl: the memory budget: %.1f GiB (%.0f%% of the RAM), the use the process's footprint (VKM_BUDGET=metal: Metal's alone)", cap / 1073741824.0, pct);
    }
    if (metal) {
        *budget = dev.recommendedMaxWorkingSetSize;
        *usage = dev.currentAllocatedSize;
        return;
    }
    task_vm_info_data_t vi;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    *budget = cap;
    *usage = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) == KERN_SUCCESS ? vi.phys_footprint : dev.currentAllocatedSize;
    // (The title's memory the GPU has let go of is the system's to pack or swap out: not counted.)
    *usage -= MIN(vkm_alias_cold(), *usage);
}

VKAPI_ATTR void VKAPI_CALL vkm_GetPhysicalDeviceMemoryProperties(VkPhysicalDevice pd, VkPhysicalDeviceMemoryProperties *m) {
    fill_memory(VKM_GET(VkmPhys, pd), m);
}

VKAPI_ATTR void VKAPI_CALL vkm_GetPhysicalDeviceMemoryProperties2(VkPhysicalDevice pd, VkPhysicalDeviceMemoryProperties2 *m) {
    VkmPhys *p = VKM_GET(VkmPhys, pd);
    fill_memory(p, &m->memoryProperties);
    for (VkBaseOutStructure *s = (VkBaseOutStructure *)m->pNext; s; s = s->pNext) {
        if (s->sType == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_BUDGET_PROPERTIES_EXT) {
            VkPhysicalDeviceMemoryBudgetPropertiesEXT *b = (void *)s;
            vkm_budget(p.dev, &b->heapBudget[0], &b->heapUsage[0]);
            b->heapBudget[1] = m->memoryProperties.memoryHeaps[1].size; // (counted in heap 0: one memory)
            b->heapUsage[1] = 0;
        }
    }
}

// (Two families: the graphics one, and a compute and transfer one (`d.queues` 2-3), Metal 4 queues
// of their own whose work runs beside the first's: the native executor's lanes take it
// (`DS_NATIVE_SHARE_COMPUTE=1 DS_NATIVE_LANES=1`), the title's compute queues' work there.)
static const VkQueueFamilyProperties FAMILIES[2] = {
    {VK_QUEUE_GRAPHICS_BIT | VK_QUEUE_COMPUTE_BIT | VK_QUEUE_TRANSFER_BIT | VK_QUEUE_SPARSE_BINDING_BIT, 2, 64, {1, 1, 1}},
    {VK_QUEUE_COMPUTE_BIT | VK_QUEUE_TRANSFER_BIT, 2, 64, {1, 1, 1}},
};

VKAPI_ATTR void VKAPI_CALL vkm_GetPhysicalDeviceQueueFamilyProperties(VkPhysicalDevice pd, uint32_t *count, VkQueueFamilyProperties *out) {
    (void)pd;
    if (!out) {
        *count = 2;
        return;
    }
    uint32_t n = *count < 2 ? *count : 2;
    for (uint32_t i = 0; i < n; i++) out[i] = FAMILIES[i];
    *count = n;
}

VKAPI_ATTR void VKAPI_CALL vkm_GetPhysicalDeviceQueueFamilyProperties2(VkPhysicalDevice pd, uint32_t *count, VkQueueFamilyProperties2 *out) {
    (void)pd;
    if (!out) {
        *count = 2;
        return;
    }
    uint32_t n = *count < 2 ? *count : 2;
    for (uint32_t i = 0; i < n; i++) out[i].queueFamilyProperties = FAMILIES[i];
    *count = n;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_EnumerateDeviceExtensionProperties(VkPhysicalDevice pd, const char *layer, uint32_t *count, VkExtensionProperties *out) {
    (void)pd;
    (void)layer;
    // (VK_AMD_buffer_marker, the last, offered only with `VKM_MARKER=1` (a test): the executor's
    // labels as markers took the full barriers 1127 -> 757 a flip and changed nothing, 24.50
    // against 24.37 FPS, the GPU 37.9 ms both (MetalFX 720p s30, 2026-12-20).)
    // (VK_EXT_memory_budget, the one before, only with `VKM_MEMORY_BUDGET=1`: the executor's
    // eviction against the footprint cost 30.03 -> 29.17 FPS on the route, a 479 ms frame, and kept
    // nothing (25.2 -> 25.8 GB at the end): its images are 3 GB of the 25 (2026-12-21).)
    const char *list[sizeof DEV_EXTS / sizeof DEV_EXTS[0]];
    uint32_t n = 0;
    for (size_t k = 0; k < sizeof DEV_EXTS / sizeof DEV_EXTS[0]; k++) {
        if (!strcmp(DEV_EXTS[k], "VK_AMD_buffer_marker") && !(getenv("VKM_MARKER") && !strcmp(getenv("VKM_MARKER"), "1"))) continue;
        if (!strcmp(DEV_EXTS[k], "VK_EXT_memory_budget") && !(getenv("VKM_MEMORY_BUDGET") && !strcmp(getenv("VKM_MEMORY_BUDGET"), "1"))) continue;
        list[n++] = DEV_EXTS[k];
    }
    return fill_props(list, n, count, out);
}

VKAPI_ATTR void VKAPI_CALL vkm_GetPhysicalDeviceFormatProperties(VkPhysicalDevice pd, VkFormat f, VkFormatProperties *out) {
    (void)pd;
    memset(out, 0, sizeof *out);
    if (vkm_format(f) == MTLPixelFormatInvalid) return;
    VkFormatFeatureFlags x = VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT | VK_FORMAT_FEATURE_TRANSFER_SRC_BIT | VK_FORMAT_FEATURE_TRANSFER_DST_BIT | VK_FORMAT_FEATURE_BLIT_SRC_BIT;
    if (vkm_format_depth(f) || vkm_format_stencil(f)) {
        x |= VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT | VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT;
    } else if (vkm_format_block(f)) {
        x |= VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT;
    } else {
        x |= VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT | VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT | VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT | VK_FORMAT_FEATURE_BLIT_DST_BIT | VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT;
    }
    out->optimalTilingFeatures = x;
    out->linearTilingFeatures = x;
    out->bufferFeatures = VK_FORMAT_FEATURE_UNIFORM_TEXEL_BUFFER_BIT | VK_FORMAT_FEATURE_STORAGE_TEXEL_BUFFER_BIT | VK_FORMAT_FEATURE_VERTEX_BUFFER_BIT;
}

VKAPI_ATTR void VKAPI_CALL vkm_GetPhysicalDeviceFormatProperties2(VkPhysicalDevice pd, VkFormat f, VkFormatProperties2 *out) {
    vkm_GetPhysicalDeviceFormatProperties(pd, f, &out->formatProperties);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetPhysicalDeviceImageFormatProperties(VkPhysicalDevice pd, VkFormat f, VkImageType t, VkImageTiling til, VkImageUsageFlags u, VkImageCreateFlags fl, VkImageFormatProperties *out) {
    (void)pd;
    (void)til;
    (void)u;
    (void)fl;
    if (vkm_format(f) == MTLPixelFormatInvalid) return VK_ERROR_FORMAT_NOT_SUPPORTED;
    memset(out, 0, sizeof *out);
    out->maxExtent = (VkExtent3D){16384, t == VK_IMAGE_TYPE_1D ? 1 : 16384, t == VK_IMAGE_TYPE_3D ? 2048 : 1};
    out->maxMipLevels = 15;
    out->maxArrayLayers = t == VK_IMAGE_TYPE_3D ? 1 : 2048;
    out->sampleCounts = VK_SAMPLE_COUNT_1_BIT | VK_SAMPLE_COUNT_4_BIT;
    out->maxResourceSize = 1ull << 34;
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetPhysicalDeviceImageFormatProperties2(VkPhysicalDevice pd, const VkPhysicalDeviceImageFormatInfo2 *i, VkImageFormatProperties2 *out) {
    return vkm_GetPhysicalDeviceImageFormatProperties(pd, i->format, i->type, i->tiling, i->usage, i->flags, &out->imageFormatProperties);
}

VKAPI_ATTR void VKAPI_CALL vkm_GetPhysicalDeviceSparseImageFormatProperties(VkPhysicalDevice pd, VkFormat f, VkImageType t, VkSampleCountFlagBits s, VkImageUsageFlags u, VkImageTiling til, uint32_t *count, VkSparseImageFormatProperties *out) {
    (void)til;
    VkmPhys *p = VKM_GET(VkmPhys, pd);
    MTLPixelFormat mf = vkm_format(f);
    MTLSize ts = {0, 0, 0};
    if (vkm_sparse_images() && t == VK_IMAGE_TYPE_2D && s == VK_SAMPLE_COUNT_1_BIT && mf != MTLPixelFormatInvalid && !(u & VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT))
        ts = [p.dev sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:mf sampleCount:1 sparsePageSize:MTLSparsePageSize64];
    if (!ts.width || !ts.height) {
        *count = 0;
        return;
    }
    if (out && *count) out[0] = (VkSparseImageFormatProperties){VK_IMAGE_ASPECT_COLOR_BIT, {(uint32_t)ts.width, (uint32_t)ts.height, 1}, 0};
    *count = 1;
}

// ---------------------------------------------------------------------------------------------

void vkm_fill_init(VkmDevice *d);

// (The process's activity, as WinMac's `WINMAC_METAL_NO_APP_NAP`: latency-critical and user
// initiated, so App Nap and timer coalescing leave the game's threads alone (WinMac: 2 of 2 runs
// without it fell from 25.7 to 23.5 and 18.2 FPS), and the display does not sleep while a pad
// plays. `VKM_ACTIVITY=0` off.)
static void vkm_activity(void) {
    static id token;
    if (token || (getenv("VKM_ACTIVITY") && !strcmp(getenv("VKM_ACTIVITY"), "0"))) return;
    token = [[NSProcessInfo processInfo] beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical | NSActivityIdleDisplaySleepDisabled reason:@"game"];
    vkm_log("vkmtl: the process's activity begun (latency critical, the display kept awake)");
    // (Told every 30 s that somebody is there while the game is the program in front: with no key pressed macOS began its work for
    // an idle Mac beside it, photos looked through and files indexed at 100 % of a core each. Not measured how much this holds off.)
    static dispatch_source_t t;
    t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(t, DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(t, ^{
        static IOPMAssertionID there;
        if ([NSRunningApplication currentApplication].active) IOPMAssertionDeclareUserActivity(CFSTR("a game is being played"), kIOPMUserActiveLocal, &there);
    });
    dispatch_resume(t);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateDevice(VkPhysicalDevice pd, const VkDeviceCreateInfo *ci, const VkAllocationCallbacks *a, VkDevice *out) {
    vkm_activity();
    (void)a;
    VkmPhys *p = VKM_GET(VkmPhys, pd);
    for (uint32_t i = 0; i < ci->enabledExtensionCount; i++) {
        BOOL ok = NO;
        for (size_t k = 0; k < sizeof DEV_EXTS / sizeof DEV_EXTS[0]; k++) ok |= strcmp(ci->ppEnabledExtensionNames[i], DEV_EXTS[k]) == 0;
        if (!ok) {
            vkm_log("vkmtl: device extension %s not offered", ci->ppEnabledExtensionNames[i]);
            return VK_ERROR_EXTENSION_NOT_PRESENT;
        }
    }
    VkmDevice *d = [VkmDevice new];
    d.phys = p;
    d.dev = p.dev;
    MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
    rd.label = @"vkmtl";
    NSError *e = nil;
    d.residency = [p.dev newResidencySetWithDescriptor:rd error:&e];
    // (Metal compiles on fewer CPUs than there are unless asked: 6 of 14 busy on a first start with
    // 10 threads asking for pipelines, 2026-12-22. `VKM_MAX_COMPILE=0`: as it does by itself.)
    if (!(getenv("VKM_MAX_COMPILE") && !strcmp(getenv("VKM_MAX_COMPILE"), "0")) && [d.dev respondsToSelector:@selector(setShouldMaximizeConcurrentCompilation:)]) {
        NSUInteger was = d.dev.maximumConcurrentCompilationTaskCount;
        d.dev.shouldMaximizeConcurrentCompilation = YES;
        vkm_log("vkmtl: Metal's compiles at once: %lu, before %lu", (unsigned long)d.dev.maximumConcurrentCompilationTaskCount, (unsigned long)was);
    }
    MTL4CompilerDescriptor *cd = [MTL4CompilerDescriptor new];
    cd.label = @"vkmtl";
    vkm_archive_setup(p.dev);
    d.compiler = [p.dev newCompilerWithDescriptor:cd error:&e];
    if (!d.residency || !d.compiler) {
        vkm_log("vkmtl: device: %s", e ? e.localizedDescription.UTF8String : "no residency set or compiler");
        return VK_ERROR_INITIALIZATION_FAILED;
    }
    d.queues = [NSMutableArray new];
    for (uint32_t i = 0; i < 4; i++) {
        VkmQueue *q = [VkmQueue new];
        q.device = d;
        q.q = [p.dev newMTL4CommandQueue];
        [q.q addResidencySet:d.residency];
        [d.queues addObject:q];
    }
    vkm_fill_init(d);
    vkm_end_setup(d);
    *out = VKM_NEW(VkDevice, d);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyDevice(VkDevice dv, const VkAllocationCallbacks *a) {
    (void)a;
    VKM_FREE(dv);
}

VKAPI_ATTR void VKAPI_CALL vkm_GetDeviceQueue(VkDevice dv, uint32_t family, uint32_t index, VkQueue *out) {
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    NSUInteger k = (family ? 2 : 0) + (index < 2 ? index : 0);
    *out = (__bridge VkQueue)d.queues[k < d.queues.count ? k : 0];
}

VKAPI_ATTR void VKAPI_CALL vkm_GetDeviceQueue2(VkDevice dv, const VkDeviceQueueInfo2 *i, VkQueue *out) {
    vkm_GetDeviceQueue(dv, i->queueFamilyIndex, i->queueIndex, out);
}

// The memory the GPU may use, one residency set. Its commit takes the system up to 40 ms where a heap
// is new (its pages are given then), and under one lock with the additions it held up every thread
// that made memory or an image: 1.6 s in 20 level loads (2026-12-23). So additions and removals wait
// in a list of their own, which a thread of this applies and commits at once; a submission waits
// only for what was added before it and is not committed yet.
// (`VKM_RESIDENT_ASYNC=0`: committed by the submissions alone, as before.)
static pthread_mutex_t res_list = PTHREAD_MUTEX_INITIALIZER, res_commit = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray *res_ops; // (an allocation to add, or [allocation] to remove, in order)
static uint64_t res_added;      // (under res_list: additions so far)
static _Atomic uint64_t res_done; // (additions the last finished commit covers)

static void resident_apply(VkmDevice *d) { // (under res_commit)
    pthread_mutex_lock(&res_list);
    NSMutableArray *ops = res_ops;
    res_ops = nil;
    uint64_t upto = res_added;
    pthread_mutex_unlock(&res_list);
    if (ops.count) {
        double warm = 0;
        uint32_t packed = 0, heaps = vkm_alias_warm(&warm, &packed);
        Tick t = vkm_tick();
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (id o in ops) {
            if ([o isKindOfClass:NSArray.class]) [d.residency removeAllocation:((NSArray *)o)[0]];
            else [d.residency addAllocation:o];
        }
        [d.residency commit];
        vkm_note_slow(t, "the residency set's commit", d.residency.allocatedSize);
        static int say = -1;
        if (say < 0) { const char *v = getenv("DS_PAGE_WHO"); say = v && strcmp(v, "0"); }
        if (say && ops.count >= 32) vkm_log("vkmtl: the residency set: %lu changes, %u shared heaps made ready in %.1f ms (%u packed pages), committed in %.1f ms", (unsigned long)ops.count, heaps, warm, packed, (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6);
    }
    atomic_store(&res_done, upto);
}

static void resident_kick(VkmDevice *d) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    static BOOL async;
    dispatch_once(&once, ^{
        async = !(getenv("VKM_RESIDENT_ASYNC") && !strcmp(getenv("VKM_RESIDENT_ASYNC"), "0"));
        q = dispatch_queue_create("vkmtl-residency", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    });
    if (!async) return;
    dispatch_async(q, ^{
        @autoreleasepool {
            pthread_mutex_lock(&res_commit);
            resident_apply(d);
            pthread_mutex_unlock(&res_commit);
        }
    });
}

static void resident_op(VkmDevice *d, id o, BOOL add) {
    pthread_mutex_lock(&res_list);
    BOOL first = !res_ops;
    if (first) res_ops = [NSMutableArray new];
    [res_ops addObject:o];
    if (add) res_added++;
    pthread_mutex_unlock(&res_list);
    if (first) resident_kick(d); // (the list taken with it holds what came after too)
}

void vkm_resident_add(VkmDevice *d, id<MTLAllocation> a) { resident_op(d, a, YES); }

void vkm_resident_remove(VkmDevice *d, id<MTLAllocation> a) { resident_op(d, @[a], NO); }

void vkm_resident_commit(VkmDevice *d) {
    pthread_mutex_lock(&res_list);
    uint64_t want = res_added;
    BOOL any = res_ops != nil;
    pthread_mutex_unlock(&res_list);
    static int async = -1;
    if (async < 0) async = !(getenv("VKM_RESIDENT_ASYNC") && !strcmp(getenv("VKM_RESIDENT_ASYNC"), "0"));
    if (atomic_load(&res_done) >= want && (async || !any)) return;
    @autoreleasepool {
        pthread_mutex_lock(&res_commit);
        if (atomic_load(&res_done) < want || !async) resident_apply(d);
        pthread_mutex_unlock(&res_commit);
    }
}

int vkm_set0_buffer(uint32_t b) {
    if (b < 24) return (int)b;
    if (b >= 32 && b < 35) return (int)(24 + b - 32);
    return -1;
}
