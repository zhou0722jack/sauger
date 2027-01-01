/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Dyld image-table isolation, Guest Mach-O header presentation, and the
 * JIT-less dyld mmap workaround for Sauger LiveProcess.
 *
 * Streamlined from LiveContainer / Nyxian 0.11.4 (AGPL-3.0-or-later).
 * The `jitless_hook_dlopen` / `jitless_hook_mmap` / Mach exception server path
 * is ported from LiveContainer commit e852c6481882be5454e22e22cb58dfbb13cfa7ef
 * (LiveContainer/Tweaks/Dyld.m, LiveContainer/Tweaks/mach_excServer.{c,h}).
 */

#import "LCBootstrap.h"
#import "DyldHook.h"
#import "SGUtils.h"
#include "litehook.h"
#include "dyld_bypass_validation.h"
#include "mach_excServer.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <limits.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/ldsyms.h>
#include <pthread.h>
#include <ptrauth.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct {
    uint32_t platform;
    uint32_t version;
} sg_dyld_build_version_t;

uint32_t sgAppMainImageIndex = 0;
void *sgAppExecutableHandle = NULL;

static uint32_t gGuestAppSdkVersion = 0;
static uint32_t gGuestAppSdkVersionSet = 0;

/* Original dlopen captured before any global rebind is installed. */
static void *(*gOrigDlopen)(const char *path, int mode) = dlopen;
static bool gHookedDlopen = false;

/* Mach exception port used to intercept the dyld_mmap hardware breakpoint. */
static mach_port_t gExcPort = MACH_PORT_NULL;
static volatile unsigned long gTmpFileSeq = 0;

static void *sg_exception_handler(void *arg);
static void *sg_jitless_hook_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset);

static bool sg_is_host_image_path(const char *path)
{
    if (!path) {
        return false;
    }
    return strstr(path, "/Sauger.app/PlugIns/LiveProcess.appex/LiveProcess") != NULL ||
           strstr(path, "/PlugIns/LiveProcess.appex/LiveProcess") != NULL;
}

static void sg_overwrite_app_executable_filetype(void);
static bool sg_is_hidden_real_index(uint32_t realIndex);

DEFINE_HOOK(_dyld_image_count, uint32_t, (void))
{
    if (sgAppMainImageIndex == 0) {
        return ORIG_FUNC(_dyld_image_count)();
    }
    uint32_t real = ORIG_FUNC(_dyld_image_count)();
    uint32_t hidden = 0;
    for (uint32_t r = 0; r < real; r++) {
        if (sg_is_hidden_real_index(r)) {
            hidden++;
        }
    }
    return real > hidden ? (real - hidden) : 0;
}

static uint32_t sg_translate_image_index(uint32_t guestIndex)
{
    if (sgAppMainImageIndex == 0) {
        return guestIndex;
    }
    if (guestIndex == 0) {
        sg_overwrite_app_executable_filetype();
        return sgAppMainImageIndex;
    }

    uint32_t real = ORIG_FUNC(_dyld_image_count)();
    uint32_t seen = 0;
    for (uint32_t r = 0; r < real; r++) {
        if (r == sgAppMainImageIndex) {
            continue;
        }
        if (sg_is_hidden_real_index(r)) {
            continue;
        }
        if (++seen == guestIndex) {
            return r;
        }
    }
    return real ? (real - 1) : 0;
}

DEFINE_HOOK(_dyld_get_image_header, const struct mach_header *, (uint32_t image_index))
{
    return ORIG_FUNC(_dyld_get_image_header)(sg_translate_image_index(image_index));
}

DEFINE_HOOK(_dyld_get_image_vmaddr_slide, intptr_t, (uint32_t image_index))
{
    return ORIG_FUNC(_dyld_get_image_vmaddr_slide)(sg_translate_image_index(image_index));
}

DEFINE_HOOK(_dyld_get_image_name, const char *, (uint32_t image_index))
{
    return ORIG_FUNC(_dyld_get_image_name)(sg_translate_image_index(image_index));
}

static bool sg_is_hidden_real_index(uint32_t realIndex)
{
    if (realIndex == sgAppMainImageIndex) {
        return false;
    }
    return sg_is_host_image_path(ORIG_FUNC(_dyld_get_image_name)(realIndex));
}

DEFINE_HOOK(dlsym, void *, (void *handle, const char *symbol))
{
    if (handle == RTLD_MAIN_ONLY) {
        if (symbol && strcmp(symbol, MH_EXECUTE_SYM) == 0) {
            sg_overwrite_app_executable_filetype();
            return (void *)ORIG_FUNC(_dyld_get_image_header)(sgAppMainImageIndex);
        }
        if (sgAppExecutableHandle) {
            handle = sgAppExecutableHandle;
        }
    } else if (handle != RTLD_SELF && handle != RTLD_NEXT) {
        void *ans = ORIG_FUNC(dlsym)(handle, symbol);
        if (!ans) {
            return NULL;
        }
        for (uint32_t i = 0; i < gRebindCount; i++) {
            global_rebind rebind = gRebinds[i];
            if (ans == rebind.replacee) {
                return rebind.replacement;
            }
        }
        return ans;
    }

    return ORIG_FUNC(dlsym)(handle, symbol);
}

static void sg_overwrite_app_executable_filetype(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        struct mach_header_64 *header =
            (struct mach_header_64 *)ORIG_FUNC(_dyld_get_image_header)(sgAppMainImageIndex);
        if (!header || header->magic != MH_MAGIC_64) {
            return;
        }
        if (header->filetype == MH_EXECUTE) {
            return;
        }
        kern_return_t kr = builtin_vm_protect(
            mach_task_self(),
            (mach_vm_address_t)header,
            sizeof(struct mach_header_64),
            false,
            PROT_READ | PROT_WRITE | VM_PROT_COPY);
        if (kr != KERN_SUCCESS) {
            return;
        }
        header->filetype = MH_EXECUTE;
        builtin_vm_protect(
            mach_task_self(),
            (mach_vm_address_t)header,
            sizeof(struct mach_header_64),
            false,
            PROT_READ);
    });
}

static sg_dyld_build_version_t sg_get_image_build_version(const struct mach_header *mh)
{
    sg_dyld_build_version_t result = { .platform = 0xFFFFFFFFu, .version = 0 };
    if (!mh || mh->magic != MH_MAGIC_64) {
        return result;
    }

    const struct mach_header_64 *mh64 = (const struct mach_header_64 *)mh;
    uint32_t off = 0;
    for (uint32_t i = 0; i < mh64->ncmds && off + sizeof(struct load_command) <= mh64->sizeofcmds; i++) {
        const struct load_command *lc =
            (const struct load_command *)((uintptr_t)mh64 + sizeof(struct mach_header_64) + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > mh64->sizeofcmds) {
            break;
        }
        if (lc->cmd == LC_BUILD_VERSION && lc->cmdsize >= sizeof(struct build_version_command)) {
            const struct build_version_command *bvc = (const struct build_version_command *)lc;
            result.platform = bvc->platform;
            result.version = bvc->sdk;
            return result;
        }
        off += lc->cmdsize;
    }

    off = 0;
    for (uint32_t i = 0; i < mh64->ncmds && off + sizeof(struct load_command) <= mh64->sizeofcmds; i++) {
        const struct load_command *lc =
            (const struct load_command *)((uintptr_t)mh64 + sizeof(struct mach_header_64) + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > mh64->sizeofcmds) {
            break;
        }
        if ((lc->cmd == LC_VERSION_MIN_IPHONEOS || lc->cmd == LC_VERSION_MIN_MACOSX) &&
            lc->cmdsize >= sizeof(struct version_min_command)) {
            const struct version_min_command *vm = (const struct version_min_command *)lc;
            result.platform = 0xFFFFFFFFu;
            result.version = vm->sdk;
            return result;
        }
        off += lc->cmdsize;
    }

    return result;
}

static bool hook_dyld_program_sdk_at_least(void *dyldApiInstancePtr, sg_dyld_build_version_t version)
{
    (void)dyldApiInstancePtr;
    if (version.platform == 0xFFFFFFFFu) {
        return version.version <= gGuestAppSdkVersionSet;
    }
    if (version.platform == 1) {
        /* PLATFORM_MACOS: never claim macOS support inside an iOS process. */
        return false;
    }
    return version.version <= gGuestAppSdkVersion;
}

static uint32_t hook_dyld_get_program_sdk_version(void *dyldApiInstancePtr)
{
    (void)dyldApiInstancePtr;
    return gGuestAppSdkVersion;
}

static bool sg_init_guest_sdk_version_info(void)
{
    if (gGuestAppSdkVersion == 0) {
        return false;
    }

    void *dyldBase = SGGetDyldBase();
    if (!dyldBase) {
        return false;
    }

    const char *candidates[] = {
        "__ZN5dyld3L11sVersionMapE",
        "__ZN5dyld311sVersionMapE"
    };
    uint32_t *versionMapPtr = NULL;
    for (size_t i = 0; i < sizeof(candidates) / sizeof(*candidates); i++) {
        void *found = litehook_find_symbol((const mach_header_u *)dyldBase, candidates[i]);
        if (found) {
            versionMapPtr = (uint32_t *)found;
            break;
        }
        uintptr_t off = SGFindSymbolOffsetInFile("/usr/lib/dyld", candidates[i]);
        if (off != 0) {
            versionMapPtr = (uint32_t *)((uintptr_t)dyldBase + off);
            break;
        }
    }

    if (!versionMapPtr || !SGIsReadableAddress(versionMapPtr, sizeof(uint32_t) * 16)) {
        return false;
    }

    if (versionMapPtr[0] != 0x07db0901u || versionMapPtr[2] != 0x00050000u) {
        return false;
    }

    uint32_t stride = 0;
    for (uint32_t i = 1; i < 128; i++) {
        if (!SGIsReadableAddress(versionMapPtr + i, sizeof(uint32_t))) {
            break;
        }
        if (versionMapPtr[i] == 0x07dc0901u) {
            stride = i;
            break;
        }
    }
    if (stride == 0) {
        return false;
    }

    NSOperatingSystemVersion osVer = NSProcessInfo.processInfo.operatingSystemVersion;
    uint32_t maxVersion = ((uint32_t)osVer.majorVersion << 16) | ((uint32_t)osVer.minorVersion << 8);
    uint32_t candidateVersion = 0;
    uint32_t candidateVersionSet = 0;
    uint32_t currentVersion = 0;
    uint32_t *endPtr = versionMapPtr + 2560;

    for (uint32_t *item = versionMapPtr; item + 3 < endPtr; item += stride) {
        if (!SGIsReadableAddress(item, sizeof(uint32_t) * 3)) {
            break;
        }
        currentVersion = item[2];
        if (currentVersion > gGuestAppSdkVersion) {
            break;
        }
        candidateVersion = currentVersion;
        candidateVersionSet = item[0];
        if (currentVersion >= maxVersion) {
            break;
        }
    }

    if (currentVersion == 0xFFFFFFFFu && candidateVersion == 0) {
        candidateVersionSet = currentVersion;
    }

    gGuestAppSdkVersionSet = candidateVersionSet;
    return true;
}

#pragma mark - JIT-less dyld mmap workaround (`file system sandbox blocked mmap()`)

static void sg_ensure_breakpoint_exception_handler(void)
{
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    if (gExcPort != MACH_PORT_NULL) {
        return;
    }

    pthread_mutex_lock(&lock);
    if (gExcPort == MACH_PORT_NULL) {
        mach_port_t port = MACH_PORT_NULL;
        kern_return_t kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
        if (kr == KERN_SUCCESS) {
            kr = mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
        }
        if (kr == KERN_SUCCESS) {
            pthread_t thread;
            if (pthread_create(&thread, NULL, sg_exception_handler, (void *)(uintptr_t)port) == 0) {
                pthread_detach(thread);
                gExcPort = port;
            } else {
                SGLog("[DyldLVBypass] pthread_create for exception handler failed");
                mach_port_deallocate(mach_task_self(), port);
            }
        } else {
            SGLog("[DyldLVBypass] mach_port setup failed (%d)", kr);
        }
    }
    pthread_mutex_unlock(&lock);
}

static bool sg_ensure_directory(const char *path)
{
    if (!path || !path[0]) {
        return false;
    }
    struct stat st;
    if (stat(path, &st) == 0) {
        return S_ISDIR(st.st_mode);
    }
    if (mkdir(path, 0755) == 0) {
        return true;
    }
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

/* Directory inside the extension's own sandbox container that dyld is allowed
 * to mmap executable pages from. Never returns NULL unless HOME is missing. */
static const char *sg_scratch_directory(void)
{
    static char dir[PATH_MAX];
    const char *home = getenv("LP_HOME_PATH");
    if (!home || !home[0]) {
        home = getenv("HOME");
    }
    if (!home || !home[0]) {
        return NULL;
    }

    int n = snprintf(dir, sizeof(dir), "%s/Documents", home);
    if (n > 0 && (size_t)n < sizeof(dir) && sg_ensure_directory(dir)) {
        return dir;
    }
    n = snprintf(dir, sizeof(dir), "%s/tmp", home);
    if (n > 0 && (size_t)n < sizeof(dir) && sg_ensure_directory(dir)) {
        return dir;
    }
    n = snprintf(dir, sizeof(dir), "%s", home);
    if (n > 0 && (size_t)n < sizeof(dir) && sg_ensure_directory(dir)) {
        return dir;
    }
    return NULL;
}

static bool sg_copy_file(const char *srcPath, const char *dstPath)
{
    int src = open(srcPath, O_RDONLY | O_CLOEXEC);
    if (src < 0) {
        SGLog("[DyldLVBypass] open source for staged copy failed (errno=%d): %s", errno, srcPath);
        return false;
    }
    int dst = open(dstPath, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0755);
    if (dst < 0) {
        int dstErrno = errno;
        SGLog("[DyldLVBypass] open staged destination failed (errno=%d): %s", dstErrno, dstPath);
        close(src);
        errno = dstErrno;
        return false;
    }

    bool ok = true;
    char buffer[65536];
    for (;;) {
        ssize_t n = read(src, buffer, sizeof(buffer));
        if (n == 0) {
            break;
        }
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            ok = false;
            break;
        }
        ssize_t written = 0;
        while (written < n) {
            ssize_t w = write(dst, buffer + written, (size_t)(n - written));
            if (w < 0) {
                if (errno == EINTR) {
                    continue;
                }
                ok = false;
                break;
            }
            written += w;
        }
        if (!ok) {
            break;
        }
    }

    close(src);
    if (close(dst) != 0) {
        ok = false;
    }
    if (!ok) {
        unlink(dstPath);
    }
    return ok;
}

/* Called on the faulting thread with the original mmap argument registers. */
static void *sg_jitless_hook_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset)
{
    void *map = __mmap(addr, len, prot, flags, fd, offset);
    if (map != MAP_FAILED || !(prot & PROT_EXEC) || fd < 0) {
        return map;
    }
    int initialErrno = errno;

    char filePath[PATH_MAX];
    if (fcntl(fd, F_GETPATH, filePath) != 0) {
        SGLog("[DyldLVBypass] mmap failed (errno=%d) and F_GETPATH failed (errno=%d)",
              initialErrno, errno);
        errno = initialErrno;
        return map;
    }

    const char *scratch = sg_scratch_directory();
    if (!scratch) {
        SGLog("[DyldLVBypass] mmap failed (errno=%d) and no writable scratch directory is available",
              initialErrno);
        errno = initialErrno;
        return map;
    }

    unsigned long seq = __sync_fetch_and_add(&gTmpFileSeq, 1);
    char tmpPath[PATH_MAX];
    int n = snprintf(tmpPath, sizeof(tmpPath), "%s/.sauger-lp-%d-%lu.dylib",
                     scratch, (int)getpid(), seq);
    if (n <= 0 || (size_t)n >= sizeof(tmpPath)) {
        SGLog("[DyldLVBypass] mmap failed (errno=%d) and scratch path is too long", initialErrno);
        errno = initialErrno;
        return map;
    }

    /* Primary path (upstream LiveContainer): rename the existing vnode into the
     * extension's permitted container, map through the same fd (the code
     * signature stays attached), then rename it back. */
    if (rename(filePath, tmpPath) == 0) {
        map = __mmap(addr, len, prot, flags, fd, offset);
        int mmapErrno = errno;
        if (map == MAP_FAILED) {
            SGLog("[DyldLVBypass] __mmap after rename failed (errno=%d): %s", mmapErrno, filePath);
        }
        if (rename(tmpPath, filePath) != 0) {
            int restoreErrno = errno;
            SGLog("[DyldLVBypass] failed to restore %s from %s (errno=%d)",
                  filePath, scratch, restoreErrno);
            if (map == MAP_FAILED) {
                /* The file is still at tmpPath; never unlink the only remaining copy. */
                errno = mmapErrno;
                return MAP_FAILED;
            }
            SGLog("[DyldLVBypass] mmap recovered via rename, but restore failed: %s", filePath);
            errno = restoreErrno;
            return map;
        }
        if (map != MAP_FAILED) {
            SGLog("[DyldLVBypass] mmap recovered via rename: %s", filePath);
            return map;
        }
        errno = mmapErrno;
    } else {
        int renameErrno = errno;
        SGLog("[DyldLVBypass] rename %s into %s failed (errno=%d); trying staged copy",
              filePath, scratch, renameErrno);
    }

    /* Secondary path: if the bundle directory cannot be renamed, clone or copy
     * the file into the permitted container and map the copy. Failure must
     * return MAP_FAILED; there is no anonymous executable fallback. */
    int lastErrno = errno;
    bool staged = false;
    if (clonefile(filePath, tmpPath, 0) == 0) {
        staged = true;
    } else {
        int cloneErrno = errno;
        SGLog("[DyldLVBypass] clonefile failed (errno=%d): %s", cloneErrno, filePath);
        if (sg_copy_file(filePath, tmpPath)) {
            staged = true;
        } else {
            lastErrno = errno;
            SGLog("[DyldLVBypass] copy fallback failed (errno=%d): %s", lastErrno, filePath);
        }
    }

    if (staged) {
        int copyFd = open(tmpPath, O_RDONLY | O_CLOEXEC);
        if (copyFd >= 0) {
            map = __mmap(addr, len, prot, flags, copyFd, offset);
            int copyMapErrno = errno;
            close(copyFd);
            unlink(tmpPath);
            errno = copyMapErrno;
            if (map != MAP_FAILED) {
                SGLog("[DyldLVBypass] mmap recovered via staged copy: %s", filePath);
                return map;
            }
            lastErrno = copyMapErrno;
            SGLog("[DyldLVBypass] __mmap on staged copy failed (errno=%d): %s",
                  copyMapErrno, filePath);
        } else {
            lastErrno = errno;
            SGLog("[DyldLVBypass] open staged copy failed (errno=%d): %s", lastErrno, filePath);
            unlink(tmpPath);
        }
    }

    SGLog("[DyldLVBypass] mmap recovery failed for %s (errno=%d)", filePath, lastErrno);
    errno = lastErrno;
    return MAP_FAILED;
}

static void *sg_exception_handler(void *arg)
{
    mach_port_t port = (mach_port_t)(uintptr_t)arg;
    mach_msg_server(mach_exc_server,
                    sizeof(union __RequestUnion__catch_mach_exc_subsystem),
                    port,
                    MACH_MSG_OPTION_NONE);
    SGLog("[DyldLVBypass] mach_msg_server exited unexpectedly");
    abort();
}

static void *sg_resolve_loader_path(const char *path, char *buffer, size_t bufferSize, void *callerAddr)
{
    if (!path || strncmp(path, "@loader_path/", 13) != 0) {
        return (void *)path;
    }
    Dl_info info;
    memset(&info, 0, sizeof(info));
    if (dladdr(callerAddr, &info) == 0 || !info.dli_fname) {
        return (void *)path;
    }
    char callerCopy[PATH_MAX];
    snprintf(callerCopy, sizeof(callerCopy), "%s", info.dli_fname);
    char *dir = dirname(callerCopy);
    int n = snprintf(buffer, bufferSize, "%s/%s", dir, path + 13);
    if (n <= 0 || (size_t)n >= bufferSize) {
        return (void *)path;
    }
    return buffer;
}

void *jitless_hook_dlopen(const char *path, int mode)
{
    void *callerAddr = __builtin_return_address(0);
    searchDyldFunctions();
    if (!orig_dyld_mmap) {
        SGLog("[DyldLVBypass] orig_dyld_mmap unavailable; falling back to plain dlopen");
        return gOrigDlopen(path, mode);
    }

    sg_ensure_breakpoint_exception_handler();
    if (gExcPort == MACH_PORT_NULL) {
        return gOrigDlopen(path, mode);
    }

    mach_port_t thread = mach_thread_self();
    exception_mask_t savedMasks[32];
    mach_msg_type_number_t savedMaskCount = 0;
    exception_handler_t savedHandlers[32];
    exception_behavior_t savedBehaviors[32];
    thread_state_flavor_t savedFlavors[32];
    memset(savedMasks, 0, sizeof(savedMasks));
    memset(savedHandlers, 0, sizeof(savedHandlers));
    memset(savedBehaviors, 0, sizeof(savedBehaviors));
    memset(savedFlavors, 0, sizeof(savedFlavors));

    arm_debug_state64_t origDebugState;
    memset(&origDebugState, 0, sizeof(origDebugState));
    mach_msg_type_number_t debugCount = ARM_DEBUG_STATE64_COUNT;
    kern_return_t kr = thread_get_state(thread, ARM_DEBUG_STATE64,
                                        (thread_state_t)&origDebugState, &debugCount);
    if (kr != KERN_SUCCESS) {
        SGLog("[DyldLVBypass] thread_get_state(ARM_DEBUG_STATE64) failed (%d)", kr);
        mach_port_deallocate(mach_task_self(), thread);
        return gOrigDlopen(path, mode);
    }

    exception_behavior_t behavior = EXCEPTION_STATE | MACH_EXCEPTION_CODES;
    thread_state_flavor_t flavor = ARM_THREAD_STATE64;
    kr = thread_get_exception_ports(thread, EXC_MASK_BREAKPOINT,
                                    savedMasks, &savedMaskCount,
                                    savedHandlers, savedBehaviors, savedFlavors);
    if (kr != KERN_SUCCESS || savedMaskCount > 32) {
        SGLog("[DyldLVBypass] thread_get_exception_ports failed (%d, masks=%u)", kr, savedMaskCount);
        mach_port_deallocate(mach_task_self(), thread);
        return gOrigDlopen(path, mode);
    }
    kr = thread_set_exception_ports(thread, EXC_MASK_BREAKPOINT, gExcPort,
                                    behavior, flavor);
    if (kr != KERN_SUCCESS) {
        SGLog("[DyldLVBypass] thread_set_exception_ports failed (%d)", kr);
        mach_port_deallocate(mach_task_self(), thread);
        return gOrigDlopen(path, mode);
    }

    /* Hardware breakpoint on dyld's internal mmap wrapper (execute, EL0). */
    arm_debug_state64_t hookDebugState = origDebugState;
    hookDebugState.__bvr[0] = (uint64_t)ptrauth_strip((void *)orig_dyld_mmap, ptrauth_key_function_pointer);
    hookDebugState.__bcr[0] = 0x1e5;
    thread_set_state(thread, ARM_DEBUG_STATE64,
                     (thread_state_t)&hookDebugState, ARM_DEBUG_STATE64_COUNT);

    char resolvedPath[PATH_MAX];
    const char *effectivePath = (const char *)sg_resolve_loader_path(path, resolvedPath,
                                                                    sizeof(resolvedPath), callerAddr);
    void *result = gOrigDlopen(effectivePath, mode);

    thread_set_state(thread, ARM_DEBUG_STATE64,
                     (thread_state_t)&origDebugState, ARM_DEBUG_STATE64_COUNT);
    if (savedMaskCount == 0) {
        thread_set_exception_ports(thread, EXC_MASK_BREAKPOINT,
                                   MACH_PORT_NULL, EXCEPTION_DEFAULT, 0);
    } else {
        for (mach_msg_type_number_t i = 0; i < savedMaskCount; i++) {
            if (savedMasks[i] & EXC_MASK_BREAKPOINT) {
                thread_set_exception_ports(thread, savedMasks[i],
                                           savedHandlers[i], savedBehaviors[i], savedFlavors[i]);
                break;
            }
        }
    }
    for (mach_msg_type_number_t i = 0; i < savedMaskCount; i++) {
        if (MACH_PORT_VALID(savedHandlers[i])) {
            mach_port_deallocate(mach_task_self(), savedHandlers[i]);
        }
    }
    mach_port_deallocate(mach_task_self(), thread);

    return result;
}

/* Entry used by LCBootstrap for the Guest main executable: the LiveProcess
 * image itself is excluded from global dlopen rebinds, so call the hook
 * explicitly when enabled. */
void *SGDlopenGuestExecutable(const char *path, int mode)
{
    if (gHookedDlopen) {
        return jitless_hook_dlopen(path, mode);
    }
    return gOrigDlopen(path, mode);
}

void *SGGetGuestAppHeader(void)
{
    if (sgAppMainImageIndex == 0) {
        return NULL;
    }
    return (void *)ORIG_FUNC(_dyld_get_image_header)(sgAppMainImageIndex);
}

#pragma mark - Mach exception callbacks

kern_return_t catch_mach_exception_raise_state(mach_port_t exception_port,
                                               exception_type_t exception,
                                               const mach_exception_data_t code,
                                               mach_msg_type_number_t codeCnt,
                                               int *flavor,
                                               const thread_state_t old_state,
                                               mach_msg_type_number_t old_stateCnt,
                                               thread_state_t new_state,
                                               mach_msg_type_number_t *new_stateCnt)
{
    (void)exception_port;
    (void)exception;
    (void)code;
    (void)codeCnt;
    (void)flavor;

    arm_thread_state64_t *old = (arm_thread_state64_t *)old_state;
    arm_thread_state64_t *new = (arm_thread_state64_t *)new_state;
    uint64_t pc = (uint64_t)ptrauth_strip((void *)(uintptr_t)arm_thread_state64_get_pc(*old),
                                          ptrauth_key_function_pointer);
    uint64_t mmapAddr = (uint64_t)ptrauth_strip((void *)orig_dyld_mmap, ptrauth_key_function_pointer);

    if (orig_dyld_mmap && pc == mmapAddr) {
        if (*new_stateCnt < old_stateCnt) {
            return KERN_FAILURE;
        }
        *new = *old;
        *new_stateCnt = old_stateCnt;
        arm_thread_state64_set_pc_fptr(*new, (void *)sg_jitless_hook_mmap);
        return KERN_SUCCESS;
    }

    SGLog("[DyldLVBypass] Unknown breakpoint at pc: %p", (void *)(uintptr_t)pc);
    return KERN_FAILURE;
}

kern_return_t catch_mach_exception_raise(mach_port_t exception_port,
                                         mach_port_t thread,
                                         mach_port_t task,
                                         exception_type_t exception,
                                         mach_exception_data_t code,
                                         mach_msg_type_number_t codeCnt)
{
    (void)exception_port;
    (void)thread;
    (void)task;
    (void)exception;
    (void)code;
    (void)codeCnt;
    abort();
}

kern_return_t catch_mach_exception_raise_state_identity(mach_port_t exception_port,
                                                        mach_port_t thread,
                                                        mach_port_t task,
                                                        exception_type_t exception,
                                                        mach_exception_data_t code,
                                                        mach_msg_type_number_t codeCnt,
                                                        int *flavor,
                                                        thread_state_t old_state,
                                                        mach_msg_type_number_t old_stateCnt,
                                                        thread_state_t new_state,
                                                        mach_msg_type_number_t *new_stateCnt)
{
    (void)exception_port;
    (void)thread;
    (void)task;
    (void)exception;
    (void)code;
    (void)codeCnt;
    (void)flavor;
    (void)old_state;
    (void)old_stateCnt;
    (void)new_state;
    (void)new_stateCnt;
    abort();
}

#pragma mark - Dyld hooks installation

static void sg_dyld_hooks_init_once(bool hookDlopen, uint32_t spoofSDKVersion)
{
    static bool installed = false;
    if (installed) {
        return;
    }
    installed = true;

    DO_HOOK_GLOBAL(dlsym);
    DO_HOOK_GLOBAL(_dyld_image_count);
    DO_HOOK_GLOBAL(_dyld_get_image_header);
    DO_HOOK_GLOBAL(_dyld_get_image_vmaddr_slide);
    DO_HOOK_GLOBAL(_dyld_get_image_name);

    gHookedDlopen = hookDlopen;
    if (hookDlopen) {
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)dlopen,
                               (void *)jitless_hook_dlopen, NULL);
    }

    if (spoofSDKVersion != 0) {
        gGuestAppSdkVersion = spoofSDKVersion;
        if (sg_init_guest_sdk_version_info()) {
            if (!performHookDyldApi("dyld_program_sdk_at_least", 1, NULL,
                                    (void *)hook_dyld_program_sdk_at_least)) {
                SGLog("DyldHooksInit: optional dyld_program_sdk_at_least hook skipped");
            }
            if (!performHookDyldApi("dyld_get_program_sdk_version", 0, NULL,
                                    (void *)hook_dyld_get_program_sdk_version)) {
                SGLog("DyldHooksInit: optional dyld_get_program_sdk_version hook skipped");
            }
        }
    }
}

void DyldHooksInit(bool hookDlopen, uint32_t spoofSDKVersion)
{
    sg_dyld_hooks_init_once(hookDlopen, spoofSDKVersion);
}

/* Called once the Guest Mach-O image is loaded: reads its LC_BUILD_VERSION
 * and installs dyld's SDK reporting hooks so dyld reports the Guest SDK. */
void DyldGuestLoadedInit(void)
{
    static bool done = false;
    if (done) {
        return;
    }
    done = true;

    if (sgAppMainImageIndex == 0) {
        return;
    }
    const struct mach_header *guestHeader =
        ORIG_FUNC(_dyld_get_image_header)(sgAppMainImageIndex);
    sg_dyld_build_version_t build = sg_get_image_build_version(guestHeader);
    if (build.version == 0) {
        return;
    }
    gGuestAppSdkVersion = build.version;

    if (gGuestAppSdkVersion != 0 && sg_init_guest_sdk_version_info()) {
        if (!performHookDyldApi("dyld_program_sdk_at_least", 1, NULL,
                                (void *)hook_dyld_program_sdk_at_least)) {
            SGLog("DyldGuestLoadedInit: optional dyld_program_sdk_at_least hook skipped");
        }
        if (!performHookDyldApi("dyld_get_program_sdk_version", 0, NULL,
                                (void *)hook_dyld_get_program_sdk_version)) {
            SGLog("DyldGuestLoadedInit: optional dyld_get_program_sdk_version hook skipped");
        }
    }
}
