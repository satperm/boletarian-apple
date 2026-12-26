// vkGetInstanceProcAddr / vkGetDeviceProcAddr: the subset's entry points by name. The table is
// made by build.rs from the `vkm_` functions of the sources; a name not in it gives NULL (ash
// then panics naming the call, which is how a missing one shows).
#import "vkm.h"
#include <string.h>

#define VKM_PROC(n) void vkm_##n(void);
#include "procs.inc"
#undef VKM_PROC

typedef struct {
    const char *name;
    PFN_vkVoidFunction fn;
} Proc;

static const Proc PROCS[] = {
#define VKM_PROC(n) {"vk" #n, (PFN_vkVoidFunction)vkm_##n},
#include "procs.inc"
#undef VKM_PROC
};

static PFN_vkVoidFunction find(const char *name) {
    if (!name) return NULL;
    for (size_t i = 0; i < sizeof PROCS / sizeof PROCS[0]; i++)
        if (!strcmp(PROCS[i].name, name)) return PROCS[i].fn;
    // (Core 1.1-1.3 names of extension functions: the same entry points.)
    size_t n = strlen(name);
    static const char *const sfx[] = {"KHR", "EXT"};
    for (int k = 0; k < 2; k++)
        if (n > 3 && !strcmp(name + n - 3, sfx[k])) {
            char core[256];
            if (n - 3 >= sizeof core) return NULL;
            memcpy(core, name, n - 3);
            core[n - 3] = 0;
            for (size_t i = 0; i < sizeof PROCS / sizeof PROCS[0]; i++)
                if (!strcmp(PROCS[i].name, core)) return PROCS[i].fn;
        }
    return NULL;
}

VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vkm_GetDeviceProcAddr(VkDevice d, const char *name) {
    (void)d;
    return find(name);
}

VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vkm_GetInstanceProcAddr(VkInstance i, const char *name) {
    (void)i;
    if (name && !strcmp(name, "vkGetInstanceProcAddr")) return (PFN_vkVoidFunction)vkm_GetInstanceProcAddr;
    if (name && !strcmp(name, "vkGetDeviceProcAddr")) return (PFN_vkVoidFunction)vkm_GetDeviceProcAddr;
    return find(name);
}
