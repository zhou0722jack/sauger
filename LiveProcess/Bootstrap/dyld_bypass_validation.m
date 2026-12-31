/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * dyld library-validation bypass and dyld-internal mmap/fcntl signature scanner.
 * Ported from LiveContainer commit e852c6481882be5454e22e22cb58dfbb13cfa7ef
 * (LiveContainer/dyld_bypass_validation.m, AGPL-3.0-or-later).
 * Original approach: https://blog.xpnsec.com/restoring-dyld-memory-loading
 *
 * Sauger adjustments:
 * - Reuses SGUtils' `builtin_vm_protect` instead of emitting a duplicate symbol.
 * - Uses SGGetDyldBase() instead of the upstream LCMachOUtils helper.
 * - Adds null/region checks and refuses to patch on iOS 26+ where dyld text
 *   patching is unavailable; the jitless mmap path in Dyld.m handles that case.
 */

#import <Foundation/Foundation.h>
#import <TargetConditionals.h>

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/mman.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach/mach.h>
#include <mach/vm_region.h>
#include <unistd.h>

#include "dyld_bypass_validation.h"
#include "SGUtils.h"
#include "litehook.h"

/* arm64 instruction signatures inside dyld's own syscall wrappers. */
static const char sg_mmapSig[] = { 0xB0, 0x18, 0x80, 0xD2, 0x01, 0x10, 0x00, 0xD4 };
static const char sg_fcntlSig[] = { 0x90, 0x0B, 0x80, 0xD2, 0x01, 0x10, 0x00, 0xD4 };
static const char sg_syscallSig[] = { 0x01, 0x10, 0x00, 0xD4 };

#define SG_CS_DEBUGGED 0x10000000
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

static bool sg_process_allows_dyld_text_patch(void)
{
    if (access("/var/mobile", R_OK) == 0) {
        return true; /* jailbroken */
    }
    int flags = 0;
    if (csops(getpid(), 0, &flags, sizeof(flags)) == 0 && (flags & SG_CS_DEBUGGED) != 0) {
        return true;
    }
    return false;
}

SGMMapFn orig_dyld_mmap = NULL;
SGFcntlFn orig_dyld_fcntl = NULL;
static SGFcntlFn sg_orig_fcntl = NULL;

static bool sg_redirect_function(const char *name, void *patchAddr, void *target)
{
    kern_return_t kr = litehook_hook_function(patchAddr, target);
    SGLog("[DyldLVBypass] hook %s %s (%d)", name, kr == KERN_SUCCESS ? "succeeded" : "failed", kr);
    return kr == KERN_SUCCESS;
}

static bool sg_has_protection(vm_address_t regionAddress, vm_prot_t requiredProtection)
{
    vm_size_t regionSize = 0;
    natural_t depth = 0;
    vm_region_submap_short_info_data_64_t regionInfo;
    mach_msg_type_number_t infoCount = VM_REGION_SUBMAP_SHORT_INFO_COUNT_64;
    kern_return_t kr = vm_region_recurse_64(mach_task_self(), &regionAddress, &regionSize,
                                            &depth, (vm_region_recurse_info_t)&regionInfo,
                                            &infoCount);
    if (kr != KERN_SUCCESS || regionSize == 0 ||
        (regionInfo.protection & requiredProtection) != requiredProtection ||
        (regionInfo.max_protection & requiredProtection) != requiredProtection) {
        return false;
    }
    return true;
}

void *SGDyldBypassMmapExecFallback(void *addr, size_t len, int prot, int flags, int fd, off_t offset)
{
    if (fd < 0) {
        return MAP_FAILED;
    }
    void *anon = __mmap(addr, len, PROT_READ | PROT_WRITE,
                        flags | MAP_PRIVATE | MAP_ANON, -1, 0);
    if (anon == MAP_FAILED) {
        return MAP_FAILED;
    }
    void *fileMap = __mmap(NULL, len, PROT_READ, MAP_PRIVATE, fd, offset);
    if (fileMap == MAP_FAILED) {
        munmap(anon, len);
        return MAP_FAILED;
    }
    memcpy(anon, fileMap, len);
    munmap(fileMap, len);
    if (mprotect(anon, len, prot) != 0) {
        munmap(anon, len);
        return MAP_FAILED;
    }
    return anon;
}

static void *sg_hooked_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset)
{
    void *map = __mmap(addr, len, prot, flags, fd, offset);
    if (fd >= 0 && (prot & PROT_EXEC) &&
        (map == MAP_FAILED || !sg_has_protection((vm_address_t)map, PROT_EXEC))) {
        void *fallback = SGDyldBypassMmapExecFallback(addr, len, prot, flags, fd, offset);
        if (fallback != MAP_FAILED) {
            return fallback;
        }
    }
    return map;
}

static int sg_hooked_fcntl(int fildes, int cmd, void *param)
{
    if (cmd == F_ADDFILESIGS_RETURN) {
#if !(TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR)
        /* Attach the code signature on iOS only; unsigned macOS binaries would crash. */
        if (sg_orig_fcntl) {
            sg_orig_fcntl(fildes, cmd, param);
        }
#endif
        fsignatures_t *fsig = (fsignatures_t *)param;
        if (fsig) {
            /* Make the certificate cover the whole file. */
            fsig->fs_file_start = 0xFFFFFFFF;
        }
        return 0;
    } else if (cmd == F_CHECK_LV) {
        /* Library Validation sanity check: report success. */
        return 0;
    }
    return sg_orig_fcntl ? sg_orig_fcntl(fildes, cmd, param) : -1;
}

char *searchDyldFunction(char *base, const char *signature, int length)
{
    if (!base || !signature || length <= 0) {
        return NULL;
    }
    for (int i = 0; i < 0x80000; i += 4) {
        if (base[i] == signature[0] && memcmp(base + i, signature, (size_t)length) == 0) {
            return base + i;
        }
    }
    return NULL;
}

void searchDyldFunctions(void)
{
    if (orig_dyld_fcntl && orig_dyld_mmap) {
        return;
    }

    char *dyldBase = (char *)SGGetDyldBase();
    if (!dyldBase) {
        SGLog("[DyldLVBypass] dyld base unavailable");
        return;
    }

    if (!orig_dyld_fcntl) {
        orig_dyld_fcntl = (SGFcntlFn)searchDyldFunction(dyldBase, sg_fcntlSig, (int)sizeof(sg_fcntlSig));
    }
    if (!orig_dyld_mmap) {
        orig_dyld_mmap = (SGMMapFn)searchDyldFunction(dyldBase, sg_mmapSig, (int)sizeof(sg_mmapSig));
    }

    /* A jailbreak (Dopamine) may already have hooked dyld's fcntl. In that case
     * locate the branch right before the `svc #0x80` and follow its target. */
    if (!orig_dyld_fcntl) {
        char *fcntlAddr = NULL;
        for (int i = 0; i < 0x80000; i += 4) {
            if (dyldBase[i] == sg_syscallSig[0] &&
                memcmp(dyldBase + i, sg_syscallSig, sizeof(sg_syscallSig)) == 0) {
                char *syscallAddr = dyldBase + i;
                uint32_t *prev = (uint32_t *)(syscallAddr - 4);
                if ((*prev >> 26) == 0x5) {
                    fcntlAddr = (char *)prev;
                    break;
                }
            }
        }
        if (fcntlAddr) {
            uint32_t *inst = (uint32_t *)fcntlAddr;
            int32_t offset = ((int32_t)((*inst) << 6)) >> 4;
            SGLog("[DyldLVBypass] Dopamine hook offset = %x", offset);
            sg_orig_fcntl = (SGFcntlFn)(fcntlAddr + offset);
            orig_dyld_fcntl = (SGFcntlFn)fcntlAddr;
        } else {
            SGLog("[DyldLVBypass] Dopamine hook not found");
        }
    }

    SGLog("[DyldLVBypass] dyld=%p mmap=%p fcntl=%p", dyldBase, (void *)orig_dyld_mmap, (void *)orig_dyld_fcntl);
}

void init_bypassDyldLibValidation(void)
{
    static BOOL bypassed = NO;
    if (bypassed) {
        return;
    }
    bypassed = YES;

    /* On iOS 26+ dyld text patching is unavailable for third-party apps; the
     * hardware-breakpoint + permitted-path mmap path in Dyld.m replaces it.
     * Uses NSProcessInfo instead of @available so no compiler-rt helper is
     * required in the LiveProcess link. */
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26) {
        SGLog("[DyldLVBypass] skipped on iOS 26+ (jitless mmap path active)");
        return;
    }
    if (!sg_process_allows_dyld_text_patch()) {
        SGLog("[DyldLVBypass] skipped: process has neither JIT nor CS_DEBUGGED");
        return;
    }

    SGLog("[DyldLVBypass] init");
    sg_orig_fcntl = __fcntl;
    searchDyldFunctions();

    if (orig_dyld_fcntl) {
        sg_redirect_function("dyld_fcntl", (void *)orig_dyld_fcntl, (void *)sg_hooked_fcntl);
    } else {
        SGLog("[DyldLVBypass] dyld_fcntl signature not found");
    }
    if (orig_dyld_mmap) {
        sg_redirect_function("dyld_mmap", (void *)orig_dyld_mmap, (void *)sg_hooked_mmap);
    } else {
        SGLog("[DyldLVBypass] dyld_mmap signature not found");
    }
}
