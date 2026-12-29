// Submissions, semaphores and fences on shared events, sparse binding.
#import "cmd.h"
#include <sys/sysctl.h>

@implementation VkmSemaphore
@end
@implementation VkmFence
@end

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateSemaphore(VkDevice dv, const VkSemaphoreCreateInfo *ci, const VkAllocationCallbacks *a, VkSemaphore *out) {
    VKM_POOL
    (void)a;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmSemaphore *s = [VkmSemaphore new];
    s.ev = [d.dev newSharedEvent];
    for (const VkBaseInStructure *x = ci->pNext; x; x = x->pNext)
        if (x->sType == VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO) {
            const VkSemaphoreTypeCreateInfo *t = (const void *)x;
            s.timeline = t->semaphoreType == VK_SEMAPHORE_TYPE_TIMELINE;
            if (s.timeline) s.ev.signaledValue = t->initialValue;
        }
    *out = VKM_NEW(VkSemaphore, s);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroySemaphore(VkDevice dv, VkSemaphore s, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)dv, (void)a;
    VKM_FREE(s);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetSemaphoreCounterValue(VkDevice dv, VkSemaphore s, uint64_t *v) {
    VKM_POOL
    (void)dv;
    *v = VKM_GET(VkmSemaphore, s).ev.signaledValue;
    return VK_SUCCESS;
}

static uint64_t now_ms(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000; }

VKAPI_ATTR VkResult VKAPI_CALL vkm_WaitSemaphores(VkDevice dv, const VkSemaphoreWaitInfo *wi, uint64_t timeout) {
    VKM_POOL
    (void)dv;
    BOOL any = wi->flags & VK_SEMAPHORE_WAIT_ANY_BIT;
    uint64_t end = timeout == UINT64_MAX ? UINT64_MAX : now_ms() + timeout / 1000000;
    for (;;) {
        uint32_t done = 0;
        for (uint32_t i = 0; i < wi->semaphoreCount; i++)
            done += VKM_GET(VkmSemaphore, wi->pSemaphores[i]).ev.signaledValue >= wi->pValues[i];
        if (done == wi->semaphoreCount || (any && done)) return VK_SUCCESS;
        uint64_t t = now_ms();
        if (t >= end) return VK_TIMEOUT;
        if (!any) {
            // (One at a time: the first not reached, until it is or the time is up.)
            for (uint32_t i = 0; i < wi->semaphoreCount; i++) {
                VkmSemaphore *s = VKM_GET(VkmSemaphore, wi->pSemaphores[i]);
                if (s.ev.signaledValue < wi->pValues[i]) {
                    uint64_t left = end == UINT64_MAX ? UINT64_MAX : end - t;
                    if (![s.ev waitUntilSignaledValue:wi->pValues[i] timeoutMS:left]) return VK_TIMEOUT;
                    break;
                }
            }
        } else {
            usleep(50);
        }
    }
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_SignalSemaphore(VkDevice dv, const VkSemaphoreSignalInfo *si) {
    VKM_POOL
    (void)dv;
    VKM_GET(VkmSemaphore, si->semaphore).ev.signaledValue = si->value;
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_CreateFence(VkDevice dv, const VkFenceCreateInfo *ci, const VkAllocationCallbacks *a, VkFence *out) {
    VKM_POOL
    (void)a;
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    VkmFence *f = [VkmFence new];
    f.ev = [d.dev newSharedEvent];
    f.signaled = (ci->flags & VK_FENCE_CREATE_SIGNALED_BIT) != 0;
    *out = VKM_NEW(VkFence, f);
    return VK_SUCCESS;
}

VKAPI_ATTR void VKAPI_CALL vkm_DestroyFence(VkDevice dv, VkFence f, const VkAllocationCallbacks *a) {
    VKM_POOL
    (void)dv, (void)a;
    VKM_FREE(f);
}

static BOOL fence_done(VkmFence *f) { return f.signaled || (f.target && f.ev.signaledValue >= f.target); }

VKAPI_ATTR VkResult VKAPI_CALL vkm_GetFenceStatus(VkDevice dv, VkFence f) {
    VKM_POOL
    (void)dv;
    return fence_done(VKM_GET(VkmFence, f)) ? VK_SUCCESS : VK_NOT_READY;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_ResetFences(VkDevice dv, uint32_t n, const VkFence *fs) {
    VKM_POOL
    (void)dv;
    for (uint32_t i = 0; i < n; i++) {
        VkmFence *f = VKM_GET(VkmFence, fs[i]);
        f.signaled = NO;
        f.target = 0;
    }
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_WaitForFences(VkDevice dv, uint32_t n, const VkFence *fs, VkBool32 all, uint64_t timeout) {
    VKM_POOL
    (void)dv;
    uint64_t end = timeout == UINT64_MAX ? UINT64_MAX : now_ms() + timeout / 1000000;
    for (;;) {
        uint32_t done = 0;
        for (uint32_t i = 0; i < n; i++) done += fence_done(VKM_GET(VkmFence, fs[i]));
        if (done == n || (!all && done)) return VK_SUCCESS;
        uint64_t t = now_ms();
        if (t >= end) return VK_TIMEOUT;
        if (all) {
            for (uint32_t i = 0; i < n; i++) {
                VkmFence *f = VKM_GET(VkmFence, fs[i]);
                if (fence_done(f)) continue;
                if (!f.target) {
                    usleep(100); // (not submitted yet)
                    break;
                }
                uint64_t left = end == UINT64_MAX ? UINT64_MAX : end - t;
                if (![f.ev waitUntilSignaledValue:f.target timeoutMS:left]) return VK_TIMEOUT;
                break;
            }
        } else {
            usleep(50);
        }
    }
}

// ---------------------------------------------------------------------------------------------

// (`VKM_SUBLOG=<file>`, diagnosis: the queues' submissions as they are made, a line each, times in
// ms of the host clock the GPU's times are in: `W`/`S` a wait on or a signal of an event with its
// value, `C` a commit with its number and count of command buffers, `F` a commit's start and end on
// the GPU, `P` a present's wait for its drawable, `B` a sparse bind.)
static FILE *sublog(void) {
    static FILE *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *p = getenv("VKM_SUBLOG");
        if (p && *p) f = fopen(p, "w");
    });
    return f;
}

static double host_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }

void vkm_sublog(char what, id q, id ev, uint64_t v) {
    FILE *f = sublog();
    if (f) fprintf(f, "%c\t%p\t%p\t%llu\t%.4f\n", what, q, ev, (unsigned long long)v, host_ms());
}

// (The runtime's own lines: `h` a submission handed over by the title, `w` walked, `e` executed, with its queue
// and dwords; `l` a submission's end reached by the lister, with its value.)
void vkm_sublog_note(int what, uint64_t a, uint64_t b) {
    FILE *f = sublog();
    if (f) fprintf(f, "%c\t%llx\t%llu\t%.4f\n", what, (unsigned long long)a, (unsigned long long)b, host_ms());
}

void vkm_wait_sem(id<MTL4CommandQueue> q, VkSemaphore h, uint64_t v) {
    VkmSemaphore *s = VKM_GET(VkmSemaphore, h);
    vkm_sublog('W', q, s.ev, s.timeline ? v : s.next);
    [q waitForEvent:s.ev value:s.timeline ? v : s.next];
}

void vkm_signal_sem(id<MTL4CommandQueue> q, VkSemaphore h, uint64_t v) {
    VkmSemaphore *s = VKM_GET(VkmSemaphore, h);
    if (!s.timeline) {
        s.next = s.next + 1;
        v = s.next;
    }
    vkm_sublog('S', q, s.ev, v);
    [q signalEvent:s.ev value:v];
}

void vkm_signal_fence(id<MTL4CommandQueue> q, VkFence h) {
    if (!h) return;
    VkmFence *f = VKM_GET(VkmFence, h);
    uint64_t v = MAX(f.target, f.ev.signaledValue) + 1;
    f.target = v;
    [q signalEvent:f.ev value:v];
}

static void commit(id<MTL4CommandQueue> q, NSMutableArray<id<MTL4CommandBuffer>> *cbs);

// A command buffer's parts (`VkmCmd.segs`, then `cb`): the steps between them run in order.
static void gather(id<MTL4CommandQueue> q, VkmCmd *c, NSMutableArray<id<MTL4CommandBuffer>> *cbs) {
    for (id s in c.segs) {
        if ([s conformsToProtocol:@protocol(MTL4CommandBuffer)]) {
            [cbs addObject:s];
        } else {
            commit(q, cbs);
            ((void (^)(id<MTL4CommandQueue>))s)(q);
        }
    }
    [cbs addObject:c.cb];
}

double vkm_refused_ms(void);

// The halt breaker (as WinMac's): 3 failed submissions within 15 s mean a GPU that faults or
// times out again and again, which stalls WindowServer for everyone; the process logs it and quits
// (exit 70) rather than going on. `VKM_HALT=0` off.
static void (*fatal_cb)(const char *);
void vkm_set_fatal(void (*f)(const char *)) { fatal_cb = f; }

// The system's own word on memory: 1 normal, 2 short, 4 critical.
static int pressure(void) {
    int l = 0;
    size_t n = sizeof l;
    sysctlbyname("kern.memorystatus_vm_pressure_level", &l, &n, NULL, 0);
    return l;
}

// The game ends here, its reason written for the player (the runtime's crash.txt, which the launcher shows).
static void end_game(BOOL memory) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (fatal_cb) fatal_cb(memory ? "this Mac ran out of memory for the graphics. Close other programs, or restart the Mac, and play again"
                                      : "the graphics chip stopped taking the game's work. Please report it");
        fflush(NULL);
        _exit(70);
    });
}

static void halt_note(void) {
    static int on = -1;
    if (on < 0) on = !(getenv("VKM_HALT") && !strcmp(getenv("VKM_HALT"), "0"));
    if (!on) return;
    static double at[3];
    static atomic_int k, tripped;
    double now = vkm_now_ms();
    int i = atomic_fetch_add(&k, 1);
    at[i % 3] = now;
    if (i < 2 || now - at[(i + 1) % 3] > 15000 || atomic_exchange(&tripped, 1)) return;
    vkm_log("vkmtl: halt: %d failed GPU submissions, the last 3 within 15 s: quitting (VKM_HALT=0 keeps going)", i + 1);
    // (Under memory pressure a submission can also hang for seconds, and the system then ignores all that
    // follow: no word of memory in the errors, 12 GiB held by another program, 2026-12-26.)
    end_game(pressure() >= 2 || (vkm_refused_ms() >= 0 && vkm_refused_ms() < 60000));
}

// Whether a submission failed for want of memory: Metal wraps the queue's own error in one or more.
static BOOL out_of_memory(NSError *e, int deep) {
    if (!e || deep > 4) return NO;
    if ([e.domain isEqualToString:MTL4CommandQueueErrorDomain] && e.code == MTL4CommandQueueErrorOutOfMemory) return YES;
    for (NSError *u in e.underlyingErrors)
        if (out_of_memory(u, deep + 1)) return YES;
    return NO;
}

// The GPU refused memory: not a fault or a hang, so the breaker above has no say. The system had
// too little left to wire what the submission needs (a 24 GB Mac 40 minutes into play, 2026-12-26: five
// refusals in 4.5 s, frames drawn between them, and the breaker ended the game). The executor gives
// memory back at once (`vkm_refused_ms`); only refusals for 20 s on end, none further than 3 s from
// the one before, end the game, with the reason written for the player.
// (`VKM_FAKE_OOM=<s>`, test: refusals told of from that second on, for `VKM_FAKE_OOM_FOR` s, 5 by default.)
static _Atomic double oom_last, oom_first;
static atomic_ullong oom_n;
double vkm_refused_ms(void) { double t = atomic_load(&oom_last); return t > 0 ? vkm_now_ms() - t : -1; }
uint64_t vkm_refused_count(void) { return atomic_load(&oom_n); }

static void oom_note(void) {
    static atomic_int tripped;
    double now = vkm_now_ms(), last = atomic_exchange(&oom_last, now);
    unsigned long long n = atomic_fetch_add(&oom_n, 1) + 1;
    if (last <= 0 || now - last > 3000) atomic_store(&oom_first, now);
    double on = now - atomic_load(&oom_first);
    if (n <= 5 || n % 100 == 0) vkm_log("vkmtl: the GPU had no memory for a submission (%llu so far): the memory it has not used lately is given back", n);
    if (on < 20000 || atomic_exchange(&tripped, 1)) return;
    vkm_log("vkmtl: halt: no memory for the GPU for %.0f s on end: quitting", on / 1000);
    end_game(YES);
}

// A submission's error on the GPU: logged, the first few, and told apart. (Every submission has this: one of
// the presenting's without it failed unseen, and only those the system ignored after it were logged.)
void vkm_submission_failed(NSError *e, const char *what) {
    static atomic_int n;
    if (atomic_fetch_add(&n, 1) < 10) vkm_log("vkmtl: %s failed on the GPU (memory pressure %d): %s", what, pressure(), e.description.UTF8String);
    if (out_of_memory(e, 0)) oom_note();
    else halt_note();
}
MTL4CommitOptions *vkm_commit_options(const char *what) {
    MTL4CommitOptions *o = [MTL4CommitOptions new];
    [o addFeedbackHandler:^(id<MTL4CommitFeedback> fb) { if (fb.error) vkm_submission_failed(fb.error, what); }];
    return o;
}

static void fake_oom(void) {
    static double at = -1, len;
    static double t0;
    if (at < 0) {
        at = getenv("VKM_FAKE_OOM") ? atof(getenv("VKM_FAKE_OOM")) * 1000 : 0;
        len = getenv("VKM_FAKE_OOM_FOR") ? atof(getenv("VKM_FAKE_OOM_FOR")) * 1000 : 5000;
        t0 = vkm_now_ms();
    }
    double t = vkm_now_ms() - t0;
    if (at > 0 && t > at && t < at + len) oom_note();
}

// A submission the GPU began 40 ms or more after it was handed over, or worked on for as long: a line, at most one in 50 ms.
// The longest frames of a long play on a 24 GB Mac (100-490 ms, 2026-12-27) were waits for a GPU that had 20-30 ms of work
// in them: this tells a late start (the kernel getting its memory ready, or a wait for another queue) from slow work.
// (`VKM_SLOW_SUBMIT=0`: none.)
static void slow_submission(double handed, double start, double end) {
    static int on = -1;
    if (on < 0) on = !(getenv("VKM_SLOW_SUBMIT") && !strcmp(getenv("VKM_SLOW_SUBMIT"), "0"));
    if (!on || start <= 0 || (start - handed < 40 && end - start < 40)) return;
    static _Atomic double last;
    static atomic_int n;
    double now = host_ms();
    if (now - atomic_load(&last) < 50 || atomic_fetch_add(&n, 1) > 4000) return;
    atomic_store(&last, now);
    vkm_log("vkmtl: a slow submission: handed over %.0f ms ago, begun by the GPU %.0f ms after that, done in %.0f ms (memory pressure %d)", now - handed, start - handed, end - start, pressure());
}

extern _Atomic int vkm_phase; // (cmd.m)
static void commit(id<MTL4CommandQueue> q, NSMutableArray<id<MTL4CommandBuffer>> *cbs) {
    if (!cbs.count) return;
    id<MTL4CommandBuffer> list[cbs.count];
    for (NSUInteger i = 0; i < cbs.count; i++) list[i] = cbs[i];
    // (A command buffer's error on the GPU: logged, the first few.)
    MTL4CommitOptions *o = [MTL4CommitOptions new];
    NSArray *prof = vkm_prof_take(cbs);
    static atomic_ullong subs;
    FILE *sl = sublog();
    unsigned long long sub = 0;
    if (sl) {
        sub = atomic_fetch_add(&subs, 1) + 1;
        fprintf(sl, "C\t%p\t%lu\t%llu\t%.4f\t%d\n", q, (unsigned long)cbs.count, sub, host_ms(), vkm_phase);
    }
    double handed = host_ms();
    [o addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        if (fb.error) vkm_submission_failed(fb.error, "a submission");
        slow_submission(handed, fb.GPUStartTime * 1e3, fb.GPUEndTime * 1e3);
        fake_oom();
        if (sl) fprintf(sl, "F\t%llu\t%.4f\t%.4f\t%.4f\n", sub, fb.GPUStartTime * 1e3, fb.GPUEndTime * 1e3, host_ms());
        if (prof) vkm_prof_resolve(prof);
    }];
    [q commit:list count:cbs.count options:o];
    [cbs removeAllObjects];
}

// (`VKM_SLOW_Q1=<n>`, measurement: a spin dispatch (`vkm_spin_pipe`) at the first submission
// after each present on any queue but the device's first: whether that queue's chain is the flip's
// path.)
static void slow_q1(VkmQueue *qq, NSMutableArray *cbs) {
    static long n = -1;
    static id<MTLComputePipelineState> p;
    static unsigned long long last;
    if (n < 0) {
        n = getenv("VKM_SLOW_Q1") ? atol(getenv("VKM_SLOW_Q1")) : 0;
        if (n > 0) p = vkm_spin_pipe(qq.device, n);
    }
    if (!p || qq == qq.device.queues[0]) return;
    unsigned long long now = vkm_presents;
    if (now == last) return;
    last = now;
    id<MTL4CommandAllocator> al = [qq.device.dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [qq.device.dev newCommandBuffer];
    [cb beginCommandBufferWithAllocator:al];
    @autoreleasepool {
    id<MTL4ComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:p];
    [e dispatchThreadgroups:MTLSizeMake(256, 1, 1) threadsPerThreadgroup:MTLSizeMake(MIN(1024, p.maxTotalThreadsPerThreadgroup), 1, 1)];
    [e endEncoding];
    }
    [cb endCommandBuffer];
    [cbs addObject:cb];
}

static VkResult QueueSubmit_(VkQueue qh, uint32_t n, const VkSubmitInfo *si, VkFence fence);
// (A pool: what the submission's work autoreleases, MetalFX's encoders among it, freed here: the
// submitting threads are the game's, with no pool that drains.)
VKAPI_ATTR VkResult VKAPI_CALL vkm_QueueSubmit(VkQueue qh, uint32_t n, const VkSubmitInfo *si, VkFence fence) {
    @autoreleasepool { return QueueSubmit_(qh, n, si, fence); }
}

static VkResult QueueSubmit_(VkQueue qh, uint32_t n, const VkSubmitInfo *si, VkFence fence) {
    vkm_end_gate();
    VkmQueue *qq = VKM_GET(VkmQueue, qh);
    id<MTL4CommandQueue> q = qq.q;
    vkm_resident_commit(qq.device);
    NSMutableArray *cbs = [NSMutableArray new];
    slow_q1(qq, cbs);
    for (uint32_t i = 0; i < n; i++) {
        const VkTimelineSemaphoreSubmitInfo *tl = NULL;
        for (const VkBaseInStructure *x = si[i].pNext; x; x = x->pNext)
            if (x->sType == VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO) tl = (const void *)x;
        for (uint32_t k = 0; k < si[i].waitSemaphoreCount; k++)
            vkm_wait_sem(q, si[i].pWaitSemaphores[k], tl && k < tl->waitSemaphoreValueCount ? tl->pWaitSemaphoreValues[k] : 0);
        for (uint32_t k = 0; k < si[i].commandBufferCount; k++) gather(q, VKM_GET(VkmCmd, si[i].pCommandBuffers[k]), cbs);
        commit(q, cbs);
        for (uint32_t k = 0; k < si[i].signalSemaphoreCount; k++)
            vkm_signal_sem(q, si[i].pSignalSemaphores[k], tl && k < tl->signalSemaphoreValueCount ? tl->pSignalSemaphoreValues[k] : 0);
    }
    vkm_signal_fence(q, fence);
    return VK_SUCCESS;
}

static VkResult QueueSubmit2_(VkQueue qh, uint32_t n, const VkSubmitInfo2 *si, VkFence fence);
// (A pool: what the submission's work autoreleases, MetalFX's encoders among it, freed here: the
// submitting threads are the game's, with no pool that drains.)
VKAPI_ATTR VkResult VKAPI_CALL vkm_QueueSubmit2(VkQueue qh, uint32_t n, const VkSubmitInfo2 *si, VkFence fence) {
    @autoreleasepool { return QueueSubmit2_(qh, n, si, fence); }
}

static VkResult QueueSubmit2_(VkQueue qh, uint32_t n, const VkSubmitInfo2 *si, VkFence fence) {
    vkm_end_gate();
    VkmQueue *qq = VKM_GET(VkmQueue, qh);
    id<MTL4CommandQueue> q = qq.q;
    vkm_resident_commit(qq.device);
    NSMutableArray *cbs = [NSMutableArray new];
    slow_q1(qq, cbs);
    for (uint32_t i = 0; i < n; i++) {
        for (uint32_t k = 0; k < si[i].waitSemaphoreInfoCount; k++) vkm_wait_sem(q, si[i].pWaitSemaphoreInfos[k].semaphore, si[i].pWaitSemaphoreInfos[k].value);
        for (uint32_t k = 0; k < si[i].commandBufferInfoCount; k++) gather(q, VKM_GET(VkmCmd, si[i].pCommandBufferInfos[k].commandBuffer), cbs);
        commit(q, cbs);
        for (uint32_t k = 0; k < si[i].signalSemaphoreInfoCount; k++) vkm_signal_sem(q, si[i].pSignalSemaphoreInfos[k].semaphore, si[i].pSignalSemaphoreInfos[k].value);
    }
    vkm_signal_fence(q, fence);
    return VK_SUCCESS;
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_QueueWaitIdle(VkQueue qh) {
    VkmQueue *qq = VKM_GET(VkmQueue, qh);
    id<MTLSharedEvent> e = [qq.device.dev newSharedEvent];
    [qq.q signalEvent:e value:1];
    return [e waitUntilSignaledValue:1 timeoutMS:60000] ? VK_SUCCESS : VK_ERROR_DEVICE_LOST;
}

// The process ends: whoever hands the GPU more work from here on stays here, and the queues get up to `ms` to finish. (A process
// killed with work on its queues leaves, one time in fifty, all its sparse mappings' memory in the kernel until a restart, 4-15 GB:
// `ioclasscount IOGPUSubMemoryDescriptor`, 5 of 231 benches, 2026-12-26.)
static _Atomic int ending;
static VkmDevice *end_dev;

void vkm_end_gate(void) {
    if (atomic_load_explicit(&ending, memory_order_relaxed)) for (;;) sleep(1);
}

void vkm_end(uint32_t ms) {
    if (atomic_exchange(&ending, 1)) return;
    VkmDevice *d = end_dev;
    if (!d) return;
    usleep(2000); // (a submission under way gets out)
    double t0 = vkm_now_ms();
    int left = 0;
    NSMutableArray<id<MTLSharedEvent>> *es = [NSMutableArray new];
    for (VkmQueue *q in d.queues) {
        id<MTLSharedEvent> e = [d.dev newSharedEvent];
        [q.q signalEvent:e value:1];
        [es addObject:e];
    }
    for (id<MTLSharedEvent> e in es) {
        double gone = vkm_now_ms() - t0;
        if (![e waitUntilSignaledValue:1 timeoutMS:gone < ms ? (uint64_t)(ms - gone) : 0]) left++;
    }
    vkm_log("vkmtl: the end: the queues waited for %.0f ms, %d of %lu not done", vkm_now_ms() - t0, left, (unsigned long)es.count);
}

// (`kill` is an end like the others.)
void vkm_end_setup(VkmDevice *d) {
    end_dev = d;
    static dispatch_source_t s;
    if (s) return;
    signal(SIGTERM, SIG_IGN);
    s = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_source_set_event_handler(s, ^{ vkm_end(300); _exit(143); });
    dispatch_resume(s);
}

VKAPI_ATTR VkResult VKAPI_CALL vkm_DeviceWaitIdle(VkDevice dv) {
    VkmDevice *d = VKM_GET(VkmDevice, dv);
    for (VkmQueue *q in d.queues) {
        VkResult r = vkm_QueueWaitIdle((VkQueue)(__bridge void *)q);
        if (r) return r;
    }
    return VK_SUCCESS;
}

// Sparse binding: the sparse buffer's 64 KiB tiles mapped to the memory's placement heap.
VKAPI_ATTR VkResult VKAPI_CALL vkm_QueueBindSparse(VkQueue qh, uint32_t n, const VkBindSparseInfo *bi, VkFence fence) {
    VKM_POOL
    vkm_end_gate();
    VkmQueue *qq = VKM_GET(VkmQueue, qh);
    id<MTL4CommandQueue> q = qq.q;
    vkm_resident_commit(qq.device);
    vkm_sublog('B', q, nil, n);
    for (uint32_t i = 0; i < n; i++) {
        const VkTimelineSemaphoreSubmitInfo *tl = NULL;
        for (const VkBaseInStructure *x = bi[i].pNext; x; x = x->pNext)
            if (x->sType == VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO) tl = (const void *)x;
        for (uint32_t k = 0; k < bi[i].waitSemaphoreCount; k++)
            vkm_wait_sem(q, bi[i].pWaitSemaphores[k], tl && k < tl->waitSemaphoreValueCount ? tl->pWaitSemaphoreValues[k] : 0);
        for (uint32_t b = 0; b < bi[i].bufferBindCount; b++) {
            const VkSparseBufferMemoryBindInfo *sb = &bi[i].pBufferBinds[b];
            VkmBuffer *buf = VKM_GET(VkmBuffer, sb->buffer);
            if (!buf.sparse) return VK_ERROR_FEATURE_NOT_PRESENT;
            const uint64_t tile = 65536; // (the placement sparse page size, `vkCreateBuffer`)
            for (uint32_t k = 0; k < sb->bindCount; k++) {
                const VkSparseMemoryBind *m = &sb->pBinds[k];
                if (m->resourceOffset % tile || m->size % tile || m->memoryOffset % tile) {
                    vkm_log("vkmtl: sparse bind not in 64 KiB tiles (%#llx + %#llx at %#llx)", m->resourceOffset, m->size, m->memoryOffset);
                    return VK_ERROR_VALIDATION_FAILED_EXT;
                }
                if (m->memory) {
                    VkmMemory *mem = VKM_GET(VkmMemory, m->memory);
                    if (!mem.heap) return VK_ERROR_FEATURE_NOT_PRESENT;
                    MTL4UpdateSparseBufferMappingOperation op = {MTLSparseTextureMappingModeMap, NSMakeRange(m->resourceOffset / tile, m->size / tile), m->memoryOffset / tile};
                    if (!vkm_alias_on() || buf.size < (32ull << 30)) {
                        [q updateBufferMappings:buf.sparseBuf heap:mem.heap operations:&op count:1];
                        continue;
                    }
                    // (The mirror, `alias.m`: a tile whose guest block is in a shared heap gets that
                    // memory, the guest's own; the others theirs as asked.)
                    uint64_t base = vkm_alias_base();
                    vkm_alias_binder(qq.device, q, buf.sparseBuf);
                    uint64_t tiles = m->size / tile, at = m->resourceOffset / tile, from = m->memoryOffset / tile;
                    for (uint64_t x = 0; x < tiles;) {
                        uint64_t t0 = 0, y = x + 1, t = 0;
                        id<MTLHeap> h = vkm_alias_block(qq.device, base + (at + x) * tile, &t0);
                        if (!h && t0 == UINT64_MAX) { x++; continue; } // (mapped when the title commits there)
                        while (y < tiles && vkm_alias_block(qq.device, base + (at + y) * tile, &t) == h && (h ? t == t0 + (y - x) : t == 0)) y++;
                        MTL4UpdateSparseBufferMappingOperation o = {MTLSparseTextureMappingModeMap, NSMakeRange(at + x, y - x), h ? t0 : from + x};
                        [q updateBufferMappings:buf.sparseBuf heap:h ?: mem.heap operations:&o count:1];
                        x = y;
                    }
                    vkm_resident_commit(qq.device);
                } else {
                    if (vkm_alias_on() && buf.size >= (32ull << 30)) vkm_alias_unmapped(vkm_alias_base() + m->resourceOffset, m->size);
                    MTL4UpdateSparseBufferMappingOperation op = {MTLSparseTextureMappingModeUnmap, NSMakeRange(m->resourceOffset / tile, m->size / tile), 0};
                    [q updateBufferMappings:buf.sparseBuf heap:nil operations:&op count:1];
                }
            }
        }
        for (uint32_t b = 0; b < bi[i].imageOpaqueBindCount; b++) {
            const VkSparseImageOpaqueMemoryBindInfo *sb = &bi[i].pImageOpaqueBinds[b];
            VkmImage *im = VKM_GET(VkmImage, sb->image);
            if (!im.tile.width) return VK_ERROR_FEATURE_NOT_PRESENT;
            NSUInteger first = im.tex.firstMipmapInTail, n = (im.tex.tailSizeInBytes + 65535) / 65536;
            for (uint32_t k = 0; k < sb->bindCount; k++) {
                const VkSparseMemoryBind *m = &sb->pBinds[k];
                VkmMemory *mem = m->memory ? VKM_GET(VkmMemory, m->memory) : nil;
                if (first >= im.levels || (mem && !mem.heap)) return VK_ERROR_FEATURE_NOT_PRESENT;
                MTL4UpdateSparseTextureMappingOperation op = {mem ? MTLSparseTextureMappingModeMap : MTLSparseTextureMappingModeUnmap,
                                                              MTLRegionMake3D(0, 0, 0, n, 1, 1), first, m->resourceOffset / (n * 65536), m->memoryOffset / 65536};
                [q updateTextureMappings:im.tex heap:mem.heap operations:&op count:1];
            }
        }
        for (uint32_t b = 0; b < bi[i].imageBindCount; b++) {
            const VkSparseImageMemoryBindInfo *sb = &bi[i].pImageBinds[b];
            VkmImage *im = VKM_GET(VkmImage, sb->image);
            MTLSize ts = im.tile;
            if (!ts.width) return VK_ERROR_FEATURE_NOT_PRESENT;
            for (uint32_t k = 0; k < sb->bindCount; k++) {
                const VkSparseImageMemoryBind *m = &sb->pBinds[k];
                VkmMemory *mem = m->memory ? VKM_GET(VkmMemory, m->memory) : nil;
                if (mem && !mem.heap) return VK_ERROR_FEATURE_NOT_PRESENT;
                MTLRegion r = MTLRegionMake3D(m->offset.x / ts.width, m->offset.y / ts.height, 0, (m->extent.width + ts.width - 1) / ts.width, (m->extent.height + ts.height - 1) / ts.height, 1);
                MTL4UpdateSparseTextureMappingOperation op = {mem ? MTLSparseTextureMappingModeMap : MTLSparseTextureMappingModeUnmap, r, m->subresource.mipLevel, m->subresource.arrayLayer, m->memoryOffset / 65536};
                [q updateTextureMappings:im.tex heap:mem.heap operations:&op count:1];
            }
        }
        for (uint32_t k = 0; k < bi[i].signalSemaphoreCount; k++)
            vkm_signal_sem(q, bi[i].pSignalSemaphores[k], tl && k < tl->signalSemaphoreValueCount ? tl->pSignalSemaphoreValues[k] : 0);
    }
    vkm_signal_fence(q, fence);
    return VK_SUCCESS;
}
