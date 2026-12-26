// The MSL kept across runs (ISS's shader cache's form: keyed on the translator's build). SPIR-V
// to MSL took 85-95% of a pipeline's making on 2026-12-15 (SPIRV-Cross on the translated
// programs, ~100 ms a large compute one: 61 of 79 s for 700 compute pipelines, 7.7 of 8.7 s for
// 400 graphics ones; Metal's own cache serves the libraries and pipelines), and every run did it
// all again: the waits for pipelines in play, 0.7-3.6 s stalls.
//
// One pack a pair of translators, `<dir>/msl-<build>-<tag>.pack` (`ds_msl_build`, a hash of
// SPIRV-Cross's and the shim's sources; the tag: the host's hash of the SPIR-V's translator, and
// `TEXT_REV`): records appended, each "VKMS", the key, a second hash of the input,
// the MSL's length, its LZ4 form's length and a hash of that form, then the form. Read at the
// first lookup through a map of the file; a torn or damaged tail cut off; other builds' packs
// removed (`VKM_KEEP_PACKS=1` keeps them, for comparing builds). By the first hash alone the pack
// kept what every earlier SPIR-V translator had made: 23,000 libraries made at each start, of them
// ~4,000 used, 1 GB of the process's memory and 2 GB of disk (2026-12-22). The key: the SPIR-V, the flags and the switches the shim reads (`VKM_PV`). This
// session's translations are also held in memory (a stage is converted again for each pipeline
// using it). `vkm_set_cache_dir` (the host's shaders folder) turns it on; `VKM_MSL_CACHE=0` off.

#import "vkm.h"
#include <compression.h>
#include <fcntl.h>
#include <os/lock.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

unsigned long long ds_msl_build(void);

#define REC_MAGIC 0x534d4b56u // "VKMS": a translation
#define LIB_MAGIC 0x4c4d4b56u // "VKML": a library's source, of the warm-up that was (before 2026-12-23): passed over

typedef struct {
    uint32_t magic;
    uint32_t raw;   // the MSL's length
    uint64_t key;
    uint64_t check; // a second hash of the input
    uint32_t len;   // the LZ4 form's length
    uint32_t sum;   // its hash
} Rec;

// The text passes over SPIRV-Cross's MSL (`vkm_msl`): one more when what they write changes.
#define TEXT_REV 1

static char *dir_path, *tag_;
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static int fd = -1;
static const uint8_t *map;
static size_t map_len;
// key -> @[check, offset of the form in the map, len, raw, sum] (from the file) or the MSL (made now).
static NSMutableDictionary<NSNumber *, id> *index_;
static _Atomic uint64_t hits, misses;
static uint64_t kept, at_start;

void vkm_set_cache_dir(const char *dir, const char *tag) {
    if (dir && !dir_path) tag_ = strdup(tag ? tag : ""), dir_path = strdup(dir);
}

NSString *vkm_cache_dir(void) { return dir_path ? @(dir_path) : nil; }

static uint32_t sum32(const uint8_t *p, size_t n) {
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < n; i++) h = (h ^ p[i]) * 16777619u;
    return h;
}

// Two 64-bit hashes of the input, eight bytes a step (SPIR-V is words: its length a multiple of 4).
static void key_of(NSData *spirv, uint32_t flags, const char *pv, uint64_t *key, uint64_t *check) {
    uint64_t a = 0xcbf29ce484222325ull ^ ds_msl_build(), b = 0x9e3779b97f4a7c15ull;
    const uint8_t *p = spirv.bytes;
    size_t n = spirv.length, i = 0;
    for (; i + 8 <= n; i += 8) {
        uint64_t w;
        memcpy(&w, p + i, 8);
        a = (a ^ w) * 0x100000001b3ull;
        b = (b ^ w) * 0xff51afd7ed558ccdull;
        b ^= b >> 29;
    }
    for (; i < n; i++) a = (a ^ p[i]) * 0x100000001b3ull, b = (b ^ p[i]) * 0xc4ceb9fe1a85ec53ull;
    a = (a ^ flags) * 0x100000001b3ull, b = (b ^ flags) * 0xff51afd7ed558ccdull;
    a = (a ^ n) * 0x100000001b3ull, b ^= n;
    for (; pv && *pv; pv++) a = (a ^ (uint8_t)*pv) * 0x100000001b3ull, b = (b ^ (uint8_t)*pv) * 0xc4ceb9fe1a85ec53ull;
    *key = a;
    *check = b ^ (b >> 31);
}

// The pack read and opened for appending, once (under the lock).
static BOOL open_pack(void) {
    static int state; // 0 not yet, 1 open, 2 off
    if (state) return state == 1;
    state = 2;
    index_ = [NSMutableDictionary new];
    const char *off = getenv("VKM_MSL_CACHE");
    if (!dir_path || (off && !strcmp(off, "0"))) return NO;
    NSString *dir = @(dir_path);
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *name = [NSString stringWithFormat:@"msl-%016llx-%s-%d.pack", ds_msl_build(), tag_, TEXT_REV];
    BOOL keep = getenv("VKM_KEEP_PACKS") && !strcmp(getenv("VKM_KEEP_PACKS"), "1");
    // (Other builds' packs: never read again.)
    int removed = 0;
    for (NSString *f in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil])
        if (!keep && [f hasPrefix:@"msl-"] && [f hasSuffix:@".pack"] && ![f isEqualToString:name])
            removed += [[NSFileManager defaultManager] removeItemAtPath:[dir stringByAppendingPathComponent:f] error:nil];
    NSString *path = [dir stringByAppendingPathComponent:name];
    fd = open(path.fileSystemRepresentation, O_RDWR | O_CREAT, 0644);
    if (fd < 0) {
        vkm_log("vkmtl: the MSL cache %s: not opened (%s)", path.UTF8String, strerror(errno));
        return NO;
    }
    struct stat st;
    fstat(fd, &st);
    size_t good = 0;
    if (st.st_size > 0) {
        void *m = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
        if (m != MAP_FAILED) {
            map = m, map_len = (size_t)st.st_size;
            // (The headers alone, record to record; a form's hash is checked when it is read, `text_at`,
            // and the last one's here, where a killed run cuts: all of them hashed at the start were 4 s
            // of 3 GB, 2026-12-23.)
            size_t last = 0;
            Rec r = {0}, q = {0};
            while (good + sizeof(Rec) <= map_len) {
                memcpy(&r, map + good, sizeof r);
                size_t at = good + sizeof r;
                if ((r.magic != REC_MAGIC && r.magic != LIB_MAGIC) || r.len > map_len - at) break;
                if (r.magic == REC_MAGIC) index_[@(r.key)] = @[@(r.check), @(at), @(r.len), @(r.raw), @(r.sum)];
                last = good, q = r;
                good = at + r.len;
            }
            if (q.magic && sum32(map + last + sizeof q, q.len) != q.sum) {
                if (q.magic == REC_MAGIC) [index_ removeObjectForKey:@(q.key)];
                good = last;
            }
        }
    }
    if (good < (size_t)st.st_size) {
        vkm_log("vkmtl: the MSL cache: a damaged tail cut off (%llu of %llu bytes kept)", (unsigned long long)good, (unsigned long long)st.st_size);
        ftruncate(fd, (off_t)good);
    }
    lseek(fd, (off_t)good, SEEK_SET);
    at_start = index_.count;
    vkm_log("vkmtl: the MSL cache %s: %llu translations at the start (%.0f MiB)%s", path.UTF8String, (unsigned long long)at_start, good / 1048576.0,
            removed ? [NSString stringWithFormat:@"; %d packs of other builds removed", removed].UTF8String : "");
    state = 1;
    return YES;
}

// A record's bytes: its header and the LZ4 form of `text` (nil when it does not compress).
static NSData *record(uint32_t magic, uint64_t key, uint64_t check, NSData *text) {
    size_t cap = text.length + text.length / 8 + 1024;
    NSMutableData *rec = [NSMutableData dataWithLength:sizeof(Rec) + cap];
    size_t len = compression_encode_buffer((uint8_t *)rec.mutableBytes + sizeof(Rec), cap, text.bytes, text.length, NULL, COMPRESSION_LZ4);
    if (!len) return nil;
    Rec r = {magic, (uint32_t)text.length, key, check, (uint32_t)len, sum32((uint8_t *)rec.mutableBytes + sizeof(Rec), len)};
    memcpy(rec.mutableBytes, &r, sizeof r);
    rec.length = sizeof(Rec) + len;
    return rec;
}

// A record's text from the map.
static NSString *text_at(size_t at, size_t len, size_t raw, uint32_t sum) {
    // (Not autoreleased: the warm-up reads ~8,500 of these on the device's maker's thread, which
    // has no pool that drains: 1.9 GB kept for the whole game before, 2026-12-20.)
    // (A record written this run lies past the map: read from the file.)
    const uint8_t *src = map + at;
    NSMutableData *tmp = nil;
    if (!map || at + len > map_len) {
        tmp = [[NSMutableData alloc] initWithLength:len];
        if (fd < 0 || pread(fd, tmp.mutableBytes, len, (off_t)at) != (ssize_t)len) return nil;
        src = tmp.bytes;
    }
    if (sum32(src, len) != sum) {
        vkm_log("vkmtl: the MSL cache: a damaged record at %zu, made again", at);
        return nil;
    }
    NSMutableData *buf = [[NSMutableData alloc] initWithLength:raw];
    if (compression_decode_buffer(buf.mutableBytes, raw, src, len, NULL, COMPRESSION_LZ4) != raw) return nil;
    return [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding];
}

// `VKM_MSL_KEEP=1`: the MSL of every module met kept in memory once read or made, as before
// 2026-12-21 (24,000 strings, 730 MB of the process's footprint in a standing run: `heap`'s
// CFString). Without it the index keeps the record's place and the text is read again (LZ4, a
// few microseconds) the next time a pipeline of the module is made.
static BOOL msl_keep(void) {
    static int v = -1;
    if (v < 0) v = getenv("VKM_MSL_KEEP") && !strcmp(getenv("VKM_MSL_KEEP"), "1");
    return v == 1;
}

static void tally(BOOL hit) {
    if (hit) hits++;
    else misses++;
    uint64_t n = hits + misses;
    if (n % 500 == 0) vkm_log("vkmtl: the MSL cache: %llu found, %llu made (%llu kept this run)", (unsigned long long)hits, (unsigned long long)misses, (unsigned long long)kept);
}

NSString *vkm_msl_cached(NSData *spirv, uint32_t flags, NSString *(*make)(NSData *, uint32_t)) {
    static const char *pv;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ pv = getenv("VKM_PV"); });
    uint64_t key, check;
    key_of(spirv, flags, pv, &key, &check);
    os_unfair_lock_lock(&lock);
    BOOL on = open_pack();
    id e = index_[@(key)];
    os_unfair_lock_unlock(&lock);
    if ([e isKindOfClass:[NSString class]]) {
        tally(YES);
        return e;
    }
    if ([e isKindOfClass:[NSArray class]] && [e[0] unsignedLongLongValue] == check) {
        NSArray *a = e;
        NSString *s = text_at([a[1] unsignedLongValue], [a[2] unsignedIntValue], [a[3] unsignedIntValue], [a[4] unsignedIntValue]);
        if (s) {
            if (msl_keep()) {
                os_unfair_lock_lock(&lock);
                index_[@(key)] = s;
                os_unfair_lock_unlock(&lock);
            }
            tally(YES);
            return s;
        }
    }
    NSString *s = make(spirv, flags);
    tally(NO);
    if (!s) return nil;
    NSData *text = [s dataUsingEncoding:NSUTF8StringEncoding];
    NSData *rec = on ? record(REC_MAGIC, key, check, text) : nil;
    os_unfair_lock_lock(&lock);
    off_t at = rec ? lseek(fd, 0, SEEK_CUR) : -1;
    if (rec && at >= 0 && write(fd, rec.bytes, rec.length) == (ssize_t)rec.length) {
        kept++;
        index_[@(key)] = msl_keep() ? s : @[@(check), @((unsigned long)at + sizeof(Rec)), @((unsigned int)(rec.length - sizeof(Rec))), @((unsigned int)text.length), @(((const Rec *)rec.bytes)->sum)];
    } else {
        index_[@(key)] = s;
    }
    os_unfair_lock_unlock(&lock);
    return s;
}

// ---- The names of the stages' libraries, by their SPIR-V ----
// What the metallib store calls a stage's library is a hash of its MSL, so every pipeline had its stages' MSL unpacked, passed
// through `vkm_msl`'s rewritings and hashed, only to load a library that was there: 13 of a graphics pipeline's 16 ms, and
// ~11,000 of them are made in the first minute of a session, at 37 FPS for 53 (1-3, 2026-12-25). `names-<text>-<env>.map` keeps
// the name by the SPIR-V's hash (a vertex stage's with its pixel stage's: `pad_outputs`), 64 bytes each, appended as they are met.
// `<text>`: the sources that write the texts (build.rs); `<env>`: the variables they ask. `VKM_NAMES=0`: off.
typedef struct {
    uint64_t k[2];
    char name[44];
    uint32_t sum;
} NameRec;
static os_unfair_lock nlock = OS_UNFAIR_LOCK_INIT;
static NameRec *nt; // open addressing, `k` zero: free
static size_t ncap, ncount;
static int nfd = -1;

static void name_place(const NameRec *r) {
    if ((ncount + 1) * 2 > ncap) {
        size_t old = ncap;
        NameRec *o = nt;
        ncap = ncap ? ncap * 2 : 1 << 17;
        nt = calloc(ncap, sizeof *nt);
        ncount = 0;
        for (size_t i = 0; i < old; i++)
            if (o[i].k[0] | o[i].k[1]) name_place(&o[i]);
        free(o);
    }
    size_t i = r->k[0] & (ncap - 1);
    while ((nt[i].k[0] | nt[i].k[1]) && (nt[i].k[0] != r->k[0] || nt[i].k[1] != r->k[1])) i = (i + 1) & (ncap - 1);
    if (!(nt[i].k[0] | nt[i].k[1])) ncount++;
    nt[i] = *r;
}

BOOL vkm_names_on(void) {
    static dispatch_once_t once;
    static BOOL on;
    dispatch_once(&once, ^{
        static const char *const off[] = {"VKM_FS_DIR", "VKM_SRC_DIR", "VKM_FS_AB", "VKM_LABEL", "VKM_SALT", "VKM_TG_HINT"};
        const char *e = getenv("VKM_NAMES");
        if (!dir_path || (e && !strcmp(e, "0"))) return;
        if ((e = getenv("VKM_METALLIB")) && !strcmp(e, "0")) return;
        for (size_t i = 0; i < sizeof off / sizeof *off; i++)
            if (getenv(off[i])) return;
        static const char *const asks[] = {"VKM_ROG", "VKM_PV", "VKM_FUSE", "VKM_CVT", "VKM_REC_BASE", "VKM_REC_CONST", "VKM_MATH", "VKM_MATHFN"};
        uint32_t env = 2166136261u;
        for (size_t i = 0; i < sizeof asks / sizeof *asks; i++) {
            const char *v = getenv(asks[i]);
            for (env = (env ^ (v ? 1 : 2)) * 16777619u; v && *v; v++) env = (env ^ (uint8_t)*v) * 16777619u;
        }
        NSString *dir = @(dir_path), *name = [NSString stringWithFormat:@"names-%016llx-%08x.map", (unsigned long long)(ds_msl_build() * 3 ^ VKM_TEXT_SRC), env];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        // (Other builds' maps, not written to for a week.)
        for (NSString *f in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil]) {
            NSString *p = [dir stringByAppendingPathComponent:f];
            struct stat st;
            if ([f hasPrefix:@"names-"] && [f hasSuffix:@".map"] && ![f isEqualToString:name] && !stat(p.fileSystemRepresentation, &st) && time(NULL) - st.st_mtime > 7 * 86400) unlink(p.fileSystemRepresentation);
        }
        nfd = open([dir stringByAppendingPathComponent:name].fileSystemRepresentation, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
        if (nfd < 0) return;
        struct stat st;
        fstat(nfd, &st);
        size_t n = (size_t)st.st_size / sizeof(NameRec), bad = 0;
        if (st.st_size % (off_t)sizeof(NameRec)) ftruncate(nfd, (off_t)(n * sizeof(NameRec)));
        NameRec *all = n ? malloc(n * sizeof *all) : NULL;
        if (all && pread(nfd, all, n * sizeof *all, 0) == (ssize_t)(n * sizeof *all))
            for (size_t i = 0; i < n; i++) {
                if (sum32((const uint8_t *)&all[i], offsetof(NameRec, sum)) == all[i].sum && !all[i].name[43]) name_place(&all[i]);
                else bad++;
            }
        free(all);
        vkm_log("vkmtl: the libraries' names %s: %zu kept%s", name.UTF8String, ncount, bad ? ", some damaged" : "");
        on = YES;
    });
    return on;
}

void vkm_text_key(NSData *spirv, uint32_t flags, const uint64_t *with, uint64_t k[2]) {
    key_of(spirv, flags, NULL, &k[0], &k[1]);
    if (with) k[0] = (k[0] ^ with[0]) * 0x100000001b3ull, k[1] = (k[1] ^ with[1]) * 0xff51afd7ed558ccdull;
    if (!(k[0] | k[1])) k[0] = 1;
}

NSString *vkm_name_get(const uint64_t k[2]) {
    NSString *s = nil;
    os_unfair_lock_lock(&nlock);
    if (ncap)
        for (size_t i = k[0] & (ncap - 1); nt[i].k[0] | nt[i].k[1]; i = (i + 1) & (ncap - 1))
            if (nt[i].k[0] == k[0] && nt[i].k[1] == k[1]) {
                s = [[NSString alloc] initWithUTF8String:nt[i].name];
                break;
            }
    os_unfair_lock_unlock(&nlock);
    return s;
}

void vkm_name_put(const uint64_t k[2], NSString *name) {
    NameRec r = {{k[0], k[1]}, {0}, 0};
    const char *u = name.UTF8String;
    if (!u || !*u || strlen(u) >= sizeof r.name || nfd < 0) return;
    strcpy(r.name, u);
    r.sum = sum32((const uint8_t *)&r, offsetof(NameRec, sum));
    os_unfair_lock_lock(&nlock);
    name_place(&r);
    if (write(nfd, &r, sizeof r) != (ssize_t)sizeof r) close(nfd), nfd = -1;
    os_unfair_lock_unlock(&nlock);
}
