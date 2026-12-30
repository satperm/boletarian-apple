// The libraries compiled ahead of Metal: a library's MSL compiled once by the Metal Toolchain's
// compiler (`xcrun metal`) into a metallib kept in `<shaders>/vkmtl/metallib/`, named by the
// source's and the options' hashes, then loaded from there (~0.2 ms against ~1 s for a large
// library's front end). Metal's own cache of front-end results is 1 GB shared by every app and
// evicts: a warm-up after it lost the game's libraries took 83 s. A library not kept yet is
// compiled in the process as before, and handed to the compiler beside the game for the next
// runs (`VKM_METALLIB_JOBS` at a time, 4 by default; natively, not under Rosetta). Without the
// toolchain nothing is kept and nothing changes. `VKM_METALLIB=0`: off.

#import "vkm.h"
#include <errno.h>
#include <fcntl.h>
#include <mach/machine.h>
#include <os/lock.h>
#include <pthread.h>
#include <sys/wait.h>
#include <spawn.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <unistd.h>

extern char **environ;

static NSString *lib_dir;        // the store's folder, or nil: off
static char *metal_path;         // the compiler, `xcrun -f metal`
static dispatch_queue_t jobs_q;
static dispatch_semaphore_t jobs_sem;
static NSMutableSet<NSString *> *pending;
static os_unfair_lock pending_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic long loaded, made, failed;

#define popen(c, m) (vkm_tools_there() ? popen(c, m) : NULL) //~
static BOOL ml_on(void) {
    static dispatch_once_t once;
    static BOOL on;
    dispatch_once(&once, ^{
        const char *e = getenv("VKM_METALLIB");
        NSString *base = vkm_cache_dir();
        if ((e && !strcmp(e, "0")) || !base) return;
        lib_dir = [base stringByAppendingPathComponent:@"metallib"];
        [[NSFileManager defaultManager] createDirectoryAtPath:lib_dir withIntermediateDirectories:YES attributes:nil error:nil];
        // (The compiler's place: the toolchain is a mounted asset whose path changes with it.)
        FILE *p = popen("/usr/bin/xcrun -f metal 2>/dev/null", "r");
        char buf[1024] = {0};
        if (p) {
            if (fgets(buf, sizeof buf, p)) buf[strcspn(buf, "\n")] = 0;
            pclose(p);
        }
        if (buf[0] && access(buf, X_OK) == 0) metal_path = strdup(buf);
        const char *j = getenv("VKM_METALLIB_JOBS");
        long n = j ? atol(j) : 4;
        jobs_sem = dispatch_semaphore_create(n > 0 ? n : 1);
        jobs_q = dispatch_queue_create("vkmtl.metallib", DISPATCH_QUEUE_CONCURRENT);
        dispatch_set_target_queue(jobs_q, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        pending = [NSMutableSet new];
        NSUInteger kept = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:lib_dir error:nil].count;
        vkm_log("vkmtl: the metallib store %s: %lu kept; the compiler %s", lib_dir.UTF8String, (unsigned long)kept, metal_path ? metal_path : "not found (none made)");
        on = YES;
    });
    return on;
}

// The file's name: two 64-bit hashes of the source and the options.
static NSString *lib_name(NSData *text, const char *opts) {
    uint64_t a = 0xcbf29ce484222325ull, b = 0x9e3779b97f4a7c15ull;
    const uint8_t *p = text.bytes;
    for (size_t i = 0; i < text.length; i++) {
        a = (a ^ p[i]) * 0x100000001b3ull;
        b = (b + p[i]) * 0xff51afd7ed558ccdull;
        b ^= b >> 29;
    }
    for (const char *o = opts; *o; o++) a = (a ^ (uint8_t)*o) * 0x100000001b3ull;
    return [NSString stringWithFormat:@"%016llx%016llx-%zx", a, b ^ text.length, (size_t)text.length];
}

// The library in the file at `path`, from its bytes: a library made from a file's URL keeps the file
// open for as long as it lives, and with thousands of them (and the title's own files) opening one
// more failed ("Too many open files"). `*gone`: the file's bytes were read and are no library.
static id<MTLLibrary> lib_from(id<MTLDevice> dev, NSString *path, BOOL *gone, NSError **e) {
    *gone = NO;
    for (int i = 0; i < 6; i++) {
        int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
        if (fd < 0) {
            int er = errno;
            *e = [NSError errorWithDomain:NSPOSIXErrorDomain code:er userInfo:nil];
            if (er != EMFILE && er != ENFILE && er != EINTR) return nil;
            usleep(1000 << i);
            continue;
        }
        struct stat st;
        void *m = fstat(fd, &st) == 0 && st.st_size > 0 ? mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0) : MAP_FAILED;
        close(fd);
        if (m == MAP_FAILED) return nil;
        size_t n = (size_t)st.st_size;
        dispatch_data_t d = dispatch_data_create(m, n, NULL, ^{ munmap(m, n); });
        id<MTLLibrary> lib = [dev newLibraryWithData:d error:e];
        *gone = !lib;
        return lib;
    }
    return nil;
}

// (`VKM_ARCHIVE_COMPACT=1`: the library kept in `metallib.new` too.)
static void keep_new(NSString *path) {
    static NSString *to;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *e = getenv("VKM_ARCHIVE_COMPACT");
        if (!e || strcmp(e, "1")) return;
        to = [[lib_dir stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"metallib.new"];
        [[NSFileManager defaultManager] createDirectoryAtPath:to withIntermediateDirectories:YES attributes:nil error:nil];
    });
    if (to) link(path.fileSystemRepresentation, [to stringByAppendingPathComponent:path.lastPathComponent].fileSystemRepresentation);
}

// The store's library called `n`, or nil.
id<MTLLibrary> vkm_metallib_named(id<MTLDevice> dev, NSString *n) {
    if (!ml_on()) return nil;
    NSString *path = [lib_dir stringByAppendingPathComponent:[n stringByAppendingString:@".metallib"]];
    if (access(path.fileSystemRepresentation, R_OK) != 0) return nil;
    NSError *e = nil;
    BOOL gone;
    id<MTLLibrary> lib = lib_from(dev, path, &gone, &e);
    if (!lib) {
        vkm_log("vkmtl: a kept metallib not loaded (%s): %s; made again", n.UTF8String, e.localizedDescription.UTF8String);
        if (gone) unlink(path.fileSystemRepresentation);
        return nil;
    }
    keep_new(path);
    long k = ++loaded;
    if (k == 1 || k % 1000 == 0) vkm_log("vkmtl: %ld libraries loaded from the metallib store", k);
    return lib;
}

id<MTLLibrary> vkm_metallib_load(id<MTLDevice> dev, NSString *src, const char *opts, NSString **name) {
    *name = nil;
    if (!ml_on()) return nil;
    NSData *text = [src dataUsingEncoding:NSUTF8StringEncoding];
    NSString *n = lib_name(text, opts);
    *name = n;
    return vkm_metallib_named(dev, n);
}

static BOOL run_metal(const char *in, const char *out, char *const *flags) {
    char *argv[16];
    int k = 0;
    argv[k++] = metal_path;
    for (; *flags && k < 12; flags++) argv[k++] = *flags;
    argv[k++] = (char *)in;
    argv[k++] = "-o";
    argv[k++] = (char *)out;
    argv[k] = NULL;
    posix_spawnattr_t at;
    posix_spawnattr_init(&at);
    // (Natively: the game runs under Rosetta, the compiler is universal.)
    cpu_type_t pref = CPU_TYPE_ARM64;
    size_t got = 0;
    posix_spawnattr_setbinpref_np(&at, 1, &pref, &got);
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0);
    pid_t pid;
    int r = posix_spawn(&pid, metal_path, &fa, &at, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&at);
    if (r != 0) return NO;
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(st) && WEXITSTATUS(st) == 0;
}

// `src` through the compiler into the store, the caller waiting, and the library from there; nil
// without the toolchain or when it fails (the caller compiles in the process).
// (Before, a new library was compiled in the process, then again beside the game for the store: on
// a first start the compiles are bound by the CPUs, 2026-12-22. `VKM_METALLIB_FIRST=0`: as before.)
id<MTLLibrary> vkm_metallib_build(id<MTLDevice> dev, NSString *src, NSString *name, char *const *flags) {
    static int first = -1;
    if (first < 0) first = !(getenv("VKM_METALLIB_FIRST") && !strcmp(getenv("VKM_METALLIB_FIRST"), "0"));
    if (!first || !name || !ml_on() || !metal_path) return nil;
    static _Atomic long seq;
    NSString *base = [lib_dir stringByAppendingPathComponent:name];
    NSString *part = [base stringByAppendingFormat:@".%d-%ld", getpid(), ++seq];
    NSString *in = [part stringByAppendingString:@".metal"], *tmp = [part stringByAppendingString:@".tmp"], *out = [base stringByAppendingString:@".metallib"];
    BOOL ok = [[src dataUsingEncoding:NSUTF8StringEncoding] writeToFile:in atomically:NO] && run_metal(in.fileSystemRepresentation, tmp.fileSystemRepresentation, flags) && rename(tmp.fileSystemRepresentation, out.fileSystemRepresentation) == 0;
    unlink(in.fileSystemRepresentation);
    if (!ok) unlink(tmp.fileSystemRepresentation);
    NSError *e = nil;
    BOOL gone;
    id<MTLLibrary> lib = ok ? lib_from(dev, out, &gone, &e) : nil;
    if (lib) keep_new(out);
    long k = lib ? ++made : ++failed;
    if (!lib && failed <= 8) vkm_log("vkmtl: the Metal compiler failed on a library (%s)", name.UTF8String);
    if (lib && (k == 1 || k % 250 == 0)) vkm_log("vkmtl: %ld libraries compiled into the metallib store (%ld failed)", k, (long)failed);
    return lib;
}

// (A player's Mac has no compiler to run: the library compiled in the process gives its own bytes, libkeep.m.) //~
void vkm_metallib_keep(id<MTLLibrary> lib, NSString *name) { //~
    if (!name || !ml_on() || metal_path) return; //~
    NSString *out = [[lib_dir stringByAppendingPathComponent:name] stringByAppendingString:@".metallib"]; //~
    BOOL ok = vkm_library_write(lib, out); //~
    if (ok) keep_new(out); //~
    long k = ok ? ++made : ++failed; //~
    if (!ok && failed <= 8) vkm_log("vkmtl: a library not kept (%s)", name.UTF8String); //~
    if (ok && (k == 1 || k % 1000 == 0)) vkm_log("vkmtl: %ld libraries kept in the metallib store (%ld failed)", k, (long)failed); //~
} //~
//~
void vkm_metallib_make(NSString *src, NSString *name, char *const *flags) {
    if (!name || !ml_on() || !metal_path) return;
    os_unfair_lock_lock(&pending_lock);
    BOOL fresh = ![pending containsObject:name];
    if (fresh) [pending addObject:name];
    os_unfair_lock_unlock(&pending_lock);
    if (!fresh) return;
    NSData *text = [src dataUsingEncoding:NSUTF8StringEncoding];
    // (The flags are static strings: kept by pointer.)
    dispatch_async(jobs_q, ^{
        dispatch_semaphore_wait(jobs_sem, DISPATCH_TIME_FOREVER);
        @autoreleasepool {
        NSString *base = [lib_dir stringByAppendingPathComponent:name];
        NSString *in = [base stringByAppendingFormat:@".%d.metal", getpid()];
        NSString *tmp = [base stringByAppendingFormat:@".%d.tmp", getpid()];
        NSString *out = [base stringByAppendingString:@".metallib"];
        BOOL ok = [text writeToFile:in atomically:NO] && run_metal(in.fileSystemRepresentation, tmp.fileSystemRepresentation, flags) && rename(tmp.fileSystemRepresentation, out.fileSystemRepresentation) == 0;
        unlink(in.fileSystemRepresentation);
        if (!ok) unlink(tmp.fileSystemRepresentation);
        long k = ok ? ++made : ++failed;
        if (!ok && failed <= 8) vkm_log("vkmtl: the Metal compiler failed on a library (%s)", name.UTF8String);
        if (ok && (k == 1 || k % 250 == 0)) vkm_log("vkmtl: %ld libraries compiled into the metallib store beside the game (%ld failed)", k, (long)failed);
        }
        dispatch_semaphore_signal(jobs_sem);
    });
}

// ---------------------------------------------------------------------------------------------
// The pipelines' GPU binaries kept too (Metal 4's archives): the compiler captures what it makes
// (`MTL4PipelineDataSetSerializer`), each session writes its own archive into
// `<shaders>/vkmtl/archive/` (after the warm-up and at the end: a save holds the pipelines'
// making back, 2-5 s, so none in play), and every
// compile looks in the archives kept before (`lookupArchives`). Metal's own cache of GPU binaries
// evicts too; a binary from an archive needs no back-end compile. `VKM_ARCHIVE=0`: off.

// (Since 2026-12-22 a pipeline found in an archive is taken from it and not captured again, and the
// new ones are captured by a compiler of their own (`VkmBox`), changed for a fresh one every
// `BOX_MAX` pipelines or `BOX_IDLE` seconds after its last: the old one's are then written with
// nothing waiting. Before, a session captured all it met again: past ~1.5 GiB the write failed
// (MDB_MAP_FULL) and all the session made was lost, with every new pipeline held for its 20 s.)

#define BOX_MAX 400
#define BOX_IDLE 20.0

// A compiler and what it captured. `users`: compiles in flight.
@interface VkmBox : NSObject {
    @public
    int users;
    long made;
    double last;
}
@property(nonatomic, direct, strong) id<MTL4Compiler> compiler;
@property(nonatomic, direct, strong) id<MTL4PipelineDataSetSerializer> serializer;
@property(nonatomic, direct, strong) NSMutableData *keys; // its pipelines' (`pipe_key`), for the index
@property(nonatomic, direct, strong) NSMutableArray<NSString *> *names; // (`VKM_ARCHIVE_NAMES=1`, diagnosis: what each is, written beside before the save)
@end
@implementation VkmBox
@end

static NSArray<id<MTL4Archive>> *arch_all;
static NSArray<NSString *> *arch_paths;
static _Atomic char *arch_used;      // an archive that gave a pipeline this session
static id<MTLDevice> arch_dev;
static NSString *arch_base;          // this session's archives' name, a part a save
static int arch_part;
// Under `box_lock`, with every box's `users` and `made`. Two in a preparation (`compact`): the pipelines
// made from an archive in the first, the compiled in the second. macOS 27.3.1 faults (a retain of
// nothing in libdispatch) in the save of a set that holds both kinds (2026-12-23); 27.3 did not.
static VkmBox *boxes[2];
static pthread_mutex_t box_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t box_free = PTHREAD_COND_INITIALIZER;
static dispatch_queue_t box_q;       // the writes, one after another
static _Atomic long arch_hits, arch_miss;
static _Atomic long long arch_look_ns;

static void gpa_stale(void);

// The index: which archive holds a pipeline (`archive/index.bin`, records appended). Without it a
// pipeline was asked of every archive in turn, 300 of them after two days: 4.5-6.4 ms a look, 33,000
// looks at a start (2026-12-23). An archive written with all its pipelines in the index is marked
// whole there, and a pipeline the index does not know is not asked of it.
typedef struct {
    uint64_t a, b, file; // the pipeline's key (0, 0: the archive is whole), the hash of the archive's name
} IxRec;
static NSMutableDictionary<NSData *, NSNumber *> *ix;  // under `ix_lock`: key -> the archive's place
static os_unfair_lock ix_lock = OS_UNFAIR_LOCK_INIT;
static int ix_fd = -1;
static int *arch_loose, arch_loose_n;                  // the archives not whole in the index
static _Atomic long ix_hits;
static BOOL compact;

static void mix(uint64_t k[2], uint64_t v) {
    k[0] = (k[0] ^ v) * 0x100000001b3ull, k[0] ^= k[0] >> 29;
    k[1] = (k[1] + v) * 0xff51afd7ed558ccdull, k[1] ^= k[1] >> 32;
}
static void mix_text(uint64_t k[2], NSString *t) {
    for (const char *c = t.UTF8String; c && *c; c++) mix(k, (uint8_t)*c);
    mix(k, 0x100);
}
static uint64_t file_hash(NSString *path) {
    uint64_t k[2] = {0xcbf29ce484222325ull, 0};
    mix_text(k, path.lastPathComponent);
    return k[0];
}

static BOOL mix_function(uint64_t k[2], MTL4FunctionDescriptor *f) {
    if (!f) return mix(k, 0), YES;
    if (![f isKindOfClass:[MTL4LibraryFunctionDescriptor class]]) return NO;
    MTL4LibraryFunctionDescriptor *l = (id)f;
    // (The library's label is its text's and options' name in the store, `vkm_library`.)
    if (!l.library.label.length) return NO;
    mix_text(k, l.library.label), mix_text(k, l.name);
    return YES;
}

// What decides a pipeline, of its descriptor as this layer fills it; NO: not known by its parts.
static BOOL pipe_key(id desc, uint64_t k[2]) {
    k[0] = 0xcbf29ce484222325ull, k[1] = 0x9e3779b97f4a7c15ull;
    if ([desc isKindOfClass:[MTL4ComputePipelineDescriptor class]]) {
        MTL4ComputePipelineDescriptor *c = desc;
        mix(k, 1);
        if (!mix_function(k, c.computeFunctionDescriptor)) return NO;
        MTLSize r = c.requiredThreadsPerThreadgroup;
        mix(k, r.width), mix(k, r.height), mix(k, r.depth);
        mix(k, c.maxTotalThreadsPerThreadgroup), mix(k, c.threadGroupSizeIsMultipleOfThreadExecutionWidth);
        for (int i = 0; i < 2; i++) {
            const char *e = getenv(i ? "VKM_CONTENTION" : "VKM_FWD_PROGRESS");
            mix(k, e ? (uint64_t)atoll(e) : 0);
        }
        return YES;
    }
    if ([desc isKindOfClass:[MTL4RenderPipelineDescriptor class]]) {
        MTL4RenderPipelineDescriptor *r = desc;
        mix(k, 2);
        if (!mix_function(k, r.vertexFunctionDescriptor) || !mix_function(k, r.fragmentFunctionDescriptor)) return NO;
        mix(k, r.rasterizationEnabled), mix(k, r.rasterSampleCount), mix(k, r.inputPrimitiveTopology);
        for (int i = 0; i < 8; i++) {
            MTL4RenderPipelineColorAttachmentDescriptor *c = r.colorAttachments[i];
            mix(k, c.pixelFormat), mix(k, c.writeMask), mix(k, c.blendingState);
            mix(k, c.sourceRGBBlendFactor), mix(k, c.destinationRGBBlendFactor), mix(k, c.rgbBlendOperation);
            mix(k, c.sourceAlphaBlendFactor), mix(k, c.destinationAlphaBlendFactor), mix(k, c.alphaBlendOperation);
        }
        return YES;
    }
    return NO;
}
static NSData *key_data(const uint64_t k[2]) { return [NSData dataWithBytes:k length:16]; }

static void ix_write(const void *recs, size_t bytes) {
    if (ix_fd >= 0 && write(ix_fd, recs, bytes) != (ssize_t)bytes) vkm_log("vkmtl: the pipeline archives' index: a write failed (%s)", strerror(errno));
}

static void ix_open(NSString *dir) {
    NSMutableDictionary<NSNumber *, NSNumber *> *place = [NSMutableDictionary new];
    for (NSUInteger i = 0; i < arch_paths.count; i++) place[@(file_hash(arch_paths[i]))] = @(i);
    ix = [NSMutableDictionary new];
    char *whole = calloc(arch_paths.count + 1, 1);
    NSData *d = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"index.bin"]];
    const IxRec *r = d.bytes;
    for (size_t i = 0; i < d.length / sizeof *r; i++) {
        NSNumber *at = place[@(r[i].file)];
        if (!at) continue;
        if (!r[i].a && !r[i].b) whole[at.intValue] = 1;
        else ix[key_data(&r[i].a)] = at;
    }
    arch_loose = calloc(arch_paths.count + 1, sizeof *arch_loose);
    for (NSUInteger i = 0; i < arch_paths.count; i++)
        if (!whole[i]) arch_loose[arch_loose_n++] = (int)i;
    free(whole);
    vkm_log("vkmtl: the pipeline archives' index: %lu pipelines; %d archives not whole in it", (unsigned long)ix.count, arch_loose_n);
}

static VkmBox *box_new(void) {
    VkmBox *b = [VkmBox new];
    MTL4PipelineDataSetSerializerDescriptor *sd = [MTL4PipelineDataSetSerializerDescriptor new];
    sd.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
    b.serializer = [arch_dev newPipelineDataSetSerializerWithDescriptor:sd];
    MTL4CompilerDescriptor *cd = [MTL4CompilerDescriptor new];
    cd.label = @"vkmtl archive";
    cd.pipelineDataSetSerializer = b.serializer;
    NSError *e = nil;
    b.compiler = [arch_dev newCompilerWithDescriptor:cd error:&e];
    b.keys = [NSMutableData new];
    static int names = -1;
    if (names < 0) names = getenv("VKM_ARCHIVE_NAMES") && !strcmp(getenv("VKM_ARCHIVE_NAMES"), "1");
    if (names) b.names = [NSMutableArray new];
    if (!b.serializer || !b.compiler) {
        vkm_log("vkmtl: no compiler for the pipeline archive: %s", e.localizedDescription.UTF8String);
        return nil;
    }
    return b;
}

static void box_tick(void);

void vkm_archive_setup(id<MTLDevice> dev) {
    const char *e = getenv("VKM_ARCHIVE");
    NSString *base = vkm_cache_dir();
    if ((e && !strcmp(e, "0")) || !base) return;
    gpa_stale();
    NSString *dir = [base stringByAppendingPathComponent:@"archive"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    // (The archives used last kept within `VKM_ARCHIVE_MIB`, default 4096: one that gives a pipeline
    // has its date set at the session's writes, `used_note`.)
    const char *mib = getenv("VKM_ARCHIVE_MIB");
    unsigned long long budget = (unsigned long long)(mib ? atoll(mib) : 4096) << 20, bytes = 0;
    NSMutableArray<NSArray *> *found = [NSMutableArray new];
    for (NSString *f in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        NSString *path = [dir stringByAppendingPathComponent:f];
        if ([f isEqualToString:@"index.bin"]) continue;
        if (![f.pathExtension isEqualToString:@"mtl4archive"]) {
            [fm removeItemAtPath:path error:nil]; // (a write cut short)
            continue;
        }
        NSDictionary *at = [fm attributesOfItemAtPath:path error:nil];
        [found addObject:@[at.fileModificationDate ?: [NSDate distantPast], path, @(at.fileSize)]];
    }
    [found sortUsingComparator:^NSComparisonResult(NSArray *x, NSArray *y) { return [y[0] compare:x[0]]; }];
    NSMutableArray<id<MTL4Archive>> *archives = [NSMutableArray new];
    NSMutableArray<NSString *> *paths = [NSMutableArray new];
    for (NSArray *f in found) {
        NSString *path = f[1];
        unsigned long long z = [f[2] unsignedLongLongValue];
        if (bytes + z > budget) {
            [fm removeItemAtPath:path error:nil];
            continue;
        }
        NSError *err = nil;
        id<MTL4Archive> a = [dev newArchiveWithURL:[NSURL fileURLWithPath:path] error:&err];
        if (a) {
            [archives addObject:a], [paths addObject:path];
            bytes += z;
        } else {
            vkm_log("vkmtl: an archive not loaded, removed (%s): %s", path.lastPathComponent.UTF8String, err.localizedDescription.UTF8String);
            [fm removeItemAtPath:path error:nil];
        }
    }
    arch_all = archives, arch_paths = paths;
    arch_used = calloc(archives.count + 1, 1);
    arch_dev = dev;
    ix_open(dir);
    // (`VKM_ARCHIVE_COMPACT=1`, a preparation's: every pipeline met, those of the archives too, goes
    // into new archives in `archive.new`, and every library into `metallib.new`: the stores without what nothing asks for.)
    compact = getenv("VKM_ARCHIVE_COMPACT") && !strcmp(getenv("VKM_ARCHIVE_COMPACT"), "1");
    if (compact) {
        dir = [base stringByAppendingPathComponent:@"archive.new"];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    ix_fd = open([dir stringByAppendingPathComponent:@"index.bin"].fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    arch_base = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"s%.0f_%d", [NSDate date].timeIntervalSince1970, getpid()]];
    box_q = dispatch_queue_create("vkmtl.archive", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    boxes[0] = box_new();
    if (compact) boxes[1] = box_new();
    vkm_log("vkmtl: %lu pipeline archives kept (%.0f MiB); this session's new pipelines into %s-N", (unsigned long)archives.count, bytes / 1048576.0, arch_base.lastPathComponent.UTF8String);
    if (boxes[0]) box_tick();
}

// A pipeline of `pd` from the archives, or nil: from the one the index names, else asked of those not
// whole in it, the one that gave the last first (a place's pipelines lie together). `from`: its place.
static id arch_find(const uint64_t *key, int *from, id (^ask)(id<MTL4Archive>)) {
    static _Atomic int hint;
    if (!arch_all.count) return nil;
    unsigned long long t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    id p = nil;
    int at = -1;
    if (key) {
        NSData *kd = key_data(key);
        os_unfair_lock_lock(&ix_lock);
        NSNumber *n = ix[kd];
        os_unfair_lock_unlock(&ix_lock);
        if (n && (p = ask(arch_all[n.unsignedIntegerValue]))) at = n.intValue, ix_hits++;
    }
    int n = key ? arch_loose_n : (int)arch_all.count, h = hint;
    for (int k = 0; k < n && !p; k++) {
        int j = (h + k) % n, i = key ? arch_loose[j] : j;
        p = ask(arch_all[i]);
        if (!p) continue;
        hint = j, at = i;
        if (key) {
            IxRec r = {key[0], key[1], file_hash(arch_paths[i])};
            os_unfair_lock_lock(&ix_lock);
            ix[key_data(key)] = @(i);
            if (!compact) ix_write(&r, sizeof r);
            os_unfair_lock_unlock(&ix_lock);
        }
    }
    if (p) arch_used[at] = 1;
    *from = at;
    arch_look_ns += clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t;
    if (p) arch_hits++; else arch_miss++;
    return p;
}

// Whether a pipeline found is to be captured again (`compact`), once a session.
static BOOL again(const uint64_t *key) {
    static NSMutableSet<NSData *> *seen;
    if (!compact) return NO;
    os_unfair_lock_lock(&ix_lock);
    if (!seen) seen = [NSMutableSet new];
    NSData *k = key_data(key);
    BOOL fresh = ![seen containsObject:k];
    if (fresh) [seen addObject:k];
    os_unfair_lock_unlock(&ix_lock);
    return fresh;
}

static VkmBox *box_take(int which) {
    pthread_mutex_lock(&box_lock);
    VkmBox *b = boxes[which];
    if (b) b->users++;
    pthread_mutex_unlock(&box_lock);
    return b;
}

static void box_write(VkmBox *b, const char *why);

// The box changed for a fresh one, its pipelines written behind.
static void box_turn(VkmBox *b, const char *why) {
    VkmBox *fresh = box_new();
    pthread_mutex_lock(&box_lock);
    int at = boxes[0] == b ? 0 : boxes[1] == b ? 1 : -1;
    BOOL mine = fresh && at >= 0;
    if (mine) boxes[at] = fresh;
    pthread_mutex_unlock(&box_lock);
    if (mine) dispatch_async(box_q, ^{ box_write(b, why); });
}

static void box_give(VkmBox *b, BOOL made, const uint64_t *key) {
    pthread_mutex_lock(&box_lock);
    b->users--;
    if (made) b->made++, b->last = vkm_now_ms();
    if (made && key) [b.keys appendBytes:key length:16];
    // (`VKM_ARCHIVE_BOX=<n>`: pipelines an archive.)
    static int most;
    if (!most) most = getenv("VKM_ARCHIVE_BOX") ? MAX(1, atoi(getenv("VKM_ARCHIVE_BOX"))) : compact ? 2000 : BOX_MAX;
    BOOL full = (b == boxes[0] || b == boxes[1]) && b->made == most && made;
    if (!b->users) pthread_cond_broadcast(&box_free);
    pthread_mutex_unlock(&box_lock);
    if (full) box_turn(b, "full");
}

static void box_tick(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (int i = 0; i < 2; i++) {
            pthread_mutex_lock(&box_lock);
            VkmBox *b = boxes[i];
            BOOL idle = b && b->made > 0 && !b->users && vkm_now_ms() - b->last > BOX_IDLE * 1000;
            pthread_mutex_unlock(&box_lock);
            if (idle) box_turn(b, "idle");
        }
        box_tick();
    });
}

// A pipeline of `pd`: from the archives, else compiled, captured for them.
static id make(VkmDevice *d, id pd, id (^ask)(id<MTL4Archive>), id (^compile)(id<MTL4Compiler>, MTL4CompilerTaskOptions *)) {
    uint64_t kv[2];
    const uint64_t *key = pipe_key(pd, kv) ? kv : NULL;
    int from = -1;
    id p = arch_find(key, &from, ask);
    if (p && !(key && again(key))) return p;
    MTL4CompilerTaskOptions *o = nil;
    if (p) {
        // (Made again from the archive that has it, no compile, for the box to capture.)
        o = [MTL4CompilerTaskOptions new];
        o.lookupArchives = @[arch_all[from]];
    } else if (compact && key) {
        again(key);
    }
    VkmBox *b = box_take(compact && !p);
    id q = compile(b ? b.compiler : d.compiler, o);
    if (b && b.names && q) {
        NSString *what = @"";
        if ([pd isKindOfClass:[MTL4RenderPipelineDescriptor class]]) {
            MTL4RenderPipelineDescriptor *r = pd;
            MTL4LibraryFunctionDescriptor *vf = (id)r.vertexFunctionDescriptor, *ff = (id)r.fragmentFunctionDescriptor;
            what = [NSString stringWithFormat:@"render vs %@ %@ fs %@ %@ raster %d samples %lu topology %lu formats", vf.name, vf.library.label, ff.name, ff.library.label, r.rasterizationEnabled, (unsigned long)r.rasterSampleCount, (unsigned long)r.inputPrimitiveTopology];
            for (int i = 0; i < 8; i++) what = [what stringByAppendingFormat:@" %lu/%lx", (unsigned long)r.colorAttachments[i].pixelFormat, (unsigned long)r.colorAttachments[i].writeMask];
        } else if ([pd isKindOfClass:[MTL4ComputePipelineDescriptor class]]) {
            MTL4LibraryFunctionDescriptor *f = (id)((MTL4ComputePipelineDescriptor *)pd).computeFunctionDescriptor;
            what = [NSString stringWithFormat:@"compute %@ %@", f.name, f.library.label];
        }
        NSString *n = [NSString stringWithFormat:@"%016llx%016llx %s %@", key ? key[0] : 0, key ? key[1] : 0, p ? "of an archive" : "compiled", what];
        pthread_mutex_lock(&box_lock);
        [b.names addObject:[n stringByReplacingOccurrencesOfString:@"\n" withString:@" "]];
        pthread_mutex_unlock(&box_lock);
    }
    if (b) box_give(b, q != nil, key);
    return q ?: p;
}

id<MTLComputePipelineState> vkm_make_compute(VkmDevice *d, MTL4ComputePipelineDescriptor *pd, NSError **e) {
    __block NSError *x = nil;
    id p = make(d, pd, ^id(id<MTL4Archive> a) { return [a newComputePipelineStateWithDescriptor:pd error:nil]; },
                ^id(id<MTL4Compiler> c, MTL4CompilerTaskOptions *o) { return [c newComputePipelineStateWithDescriptor:pd compilerTaskOptions:o error:&x]; });
    if (!p && e) *e = x;
    return p;
}

_Atomic long vkm_rps_shared; //~
id<MTLRenderPipelineState> vkm_make_render(VkmDevice *d, MTL4PipelineDescriptor *pd, NSError **e) {
    // (Variants of the runtime's that come to the same pipeline share its state: `VKM_RPS_SHARE=0`, each its own.) //~
    static NSMutableDictionary<NSData *, id> *have; //~
    static os_unfair_lock hl = OS_UNFAIR_LOCK_INIT; //~
    static int share = -1; //~
    if (share < 0) share = !(getenv("VKM_RPS_SHARE") && !strcmp(getenv("VKM_RPS_SHARE"), "0")) && !getenv("VKM_LABEL"); //~
    uint64_t sk[2]; //~
    NSData *hk = share && !pd.label.length && pipe_key(pd, sk) ? key_data(sk) : nil; //~
    if (hk) { //~
        os_unfair_lock_lock(&hl); //~
        id<MTLRenderPipelineState> was = have[hk]; //~
        os_unfair_lock_unlock(&hl); //~
        if (was) { vkm_rps_shared++; return was; } //~
    } //~
    __block NSError *x = nil;
    id p = make(d, pd, ^id(id<MTL4Archive> a) { return [a newRenderPipelineStateWithDescriptor:pd error:nil]; },
                ^id(id<MTL4Compiler> c, MTL4CompilerTaskOptions *o) { return [c newRenderPipelineStateWithDescriptor:pd compilerTaskOptions:o error:&x]; });
    if (!p && e) *e = x;
    if (p && hk) { //~
        os_unfair_lock_lock(&hl); //~
        if (!have) have = [NSMutableDictionary new]; //~
        have[hk] = p; //~
        os_unfair_lock_unlock(&hl); //~
    } //~
    return p;
}

// (Each save leaves the system's work folder of its conversion behind, in the user's cache folder
// under com.apple.gpuarchiver: ~380 MiB at the warm-up's save, never removed by the system: ~200
// of them in a day of benchmarks, 95 GB, 2026-12-20. The written archive needs none of it (the
// next run loads it without them). The folders that appeared in our session are removed at its end
// (not after each write: one may be the next box's, whose write then failed, 2026-12-22), those of a
// killed run at a later start (`gpa_stale`); `VKM_ARCHIVE_TIDY=0` keeps them.)
static NSString *gpa_dir(void) {
    char b[1024];
    if (!confstr(_CS_DARWIN_USER_CACHE_DIR, b, sizeof b)) return nil;
    return [@(b) stringByAppendingPathComponent:@"com.apple.gpuarchiver"];
}
static NSSet<NSString *> *gpa_list(NSString *g) {
    NSArray *a = g ? [[NSFileManager defaultManager] contentsOfDirectoryAtPath:g error:nil] : nil;
    return [NSSet setWithArray:a ?: @[]];
}
static BOOL gpa_tidy(void) {
    static int v = -1;
    if (v < 0) v = !(getenv("VKM_ARCHIVE_TIDY") && !strcmp(getenv("VKM_ARCHIVE_TIDY"), "0"));
    return v;
}

// (A run killed in its save leaves its conversion folder: those over an hour old removed at the
// start, 39 of them, 6.7 GB, on 2026-12-20, the saves after them taking minutes.)
static NSSet<NSString *> *gpa_before;
static void gpa_stale(void) {
    NSString *g = gpa_tidy() ? gpa_dir() : nil;
    if (!g) return;
    gpa_before = gpa_list(g);
    NSFileManager *fm = [NSFileManager defaultManager];
    int gone = 0;
    for (NSString *f in gpa_list(g)) {
        if (![f hasPrefix:@"gpuarchiver-"]) continue;
        NSString *path = [g stringByAppendingPathComponent:f];
        NSDate *m = [[fm attributesOfItemAtPath:path error:nil] fileModificationDate];
        if (m && -m.timeIntervalSinceNow > 3600 && [fm removeItemAtPath:path error:nil]) gone++;
    }
    if (gone) vkm_log("vkmtl: the archive's conversion folders of earlier runs removed: %d", gone);
}

// The dates of the archives that gave pipelines: what was used last is kept.
static void used_note(void) {
    for (NSUInteger i = 0; i < arch_paths.count; i++) {
        char one = 1;
        if (atomic_compare_exchange_strong(&arch_used[i], &one, 2))
            [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate : [NSDate date]} ofItemAtPath:arch_paths[i] error:nil];
    }
}

static void box_write(VkmBox *b, const char *why) {
    pthread_mutex_lock(&box_lock);
    while (b->users) pthread_cond_wait(&box_free, &box_lock);
    long n = b->made;
    pthread_mutex_unlock(&box_lock);
    if (n) @autoreleasepool {
        double t = vkm_now_ms();
        NSString *path = [arch_base stringByAppendingFormat:@"-%d.mtl4archive", ++arch_part];
        NSString *tmp = [path stringByAppendingString:@".tmp"];
        NSError *e = nil;
        if (b.names) [[b.names componentsJoinedByString:@"\n"] writeToFile:[path stringByAppendingString:@".names"] atomically:NO encoding:NSUTF8StringEncoding error:nil];
        BOOL ok = [b.serializer serializeAsArchiveAndFlushToURL:[NSURL fileURLWithPath:tmp] error:&e] && rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) == 0;
        if (ok) {
            unsigned long long sz = [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil] fileSize];
            const uint64_t *ks = b.keys.bytes;
            size_t nk = b.keys.length / 16;
            uint64_t fh = file_hash(path);
            NSMutableData *recs = [NSMutableData new];
            for (size_t i = 0; i < nk; i++) [recs appendBytes:&(IxRec){ks[2 * i], ks[2 * i + 1], fh} length:sizeof(IxRec)];
            if ((long)nk == n) [recs appendBytes:&(IxRec){0, 0, fh} length:sizeof(IxRec)];
            os_unfair_lock_lock(&ix_lock);
            ix_write(recs.bytes, recs.length);
            os_unfair_lock_unlock(&ix_lock);
            vkm_log("vkmtl: pipeline archive part %d written (%s): %ld pipelines, %.0f MiB, %.0f ms; so far %ld found in the archives (%ld by the index), %ld not, %.2f ms a look", arch_part, why, n,
                    sz / 1048576.0, vkm_now_ms() - t, (long)arch_hits, (long)ix_hits, (long)arch_miss, arch_look_ns / 1e6 / MAX(1, arch_hits + arch_miss));
        } else {
            unlink(tmp.fileSystemRepresentation);
            vkm_log("vkmtl: the pipeline archive not written: %s", e ? e.localizedDescription.UTF8String : "rename");
        }
    }
    b.compiler = nil, b.serializer = nil;
    used_note();
}

// (At the end: what the box holds, and the writes before it, waited for.)
void vkm_save_caches(void) {
    if (!box_q) return;
    pthread_mutex_lock(&box_lock);
    VkmBox *b = boxes[0], *b1 = boxes[1];
    boxes[0] = boxes[1] = nil;
    pthread_mutex_unlock(&box_lock);
    dispatch_sync(box_q, ^{
        if (b) box_write(b, "at the end"); else used_note();
        if (b1) box_write(b1, "at the end, the compiled");
    });
    NSString *g = gpa_tidy() ? gpa_dir() : nil;
    for (NSString *f in gpa_list(g))
        if ([f hasPrefix:@"gpuarchiver-"] && ![gpa_before containsObject:f]) [[NSFileManager defaultManager] removeItemAtPath:[g stringByAppendingPathComponent:f] error:nil];
}
