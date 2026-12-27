/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Dyld image-table isolation and Guest Mach-O header presentation for Sauger
 * LiveProcess. Streamlined from LiveContainer / Nyxian 0.11.4 (AGPL-3.0-or-later)
 * with all external syscall/patchcache dependencies removed.
 */

#import "LCBootstrap.h"
#import "DyldHook.h"
#import "SGUtils.h"
#include "litehook.h"

#include <dlfcn.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/ldsyms.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

typedef struct {
    uint32_t platform;
    uint32_t version;
} sg_dyld_build_version_t;

uint32_t sgAppMainImageIndex = 0;
void *sgAppExecutableHandle = NULL;

static uint32_t gGuestAppSdkVersion = 0;
static uint32_t gGuestAppSdkVersionSet = 0;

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
    switch (version.platform) {
        case 0xFFFFFFFFu:
            return version.version <= gGuestAppSdkVersionSet;
        case 2: /* PLATFORM_IOS */
            return version.version <= gGuestAppSdkVersion;
        default:
            return false;
    }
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

void DyldHooksInit(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        DO_HOOK_GLOBAL(dlsym);
        DO_HOOK_GLOBAL(_dyld_image_count);
        DO_HOOK_GLOBAL(_dyld_get_image_header);
        DO_HOOK_GLOBAL(_dyld_get_image_vmaddr_slide);
        DO_HOOK_GLOBAL(_dyld_get_image_name);

        const struct mach_header *guestHeader = ORIG_FUNC(_dyld_get_image_header)(sgAppMainImageIndex);
        gGuestAppSdkVersion = sg_get_image_build_version(guestHeader).version;

        if (gGuestAppSdkVersion != 0 && sg_init_guest_sdk_version_info()) {
            if (!performHookDyldApi("dyld_program_sdk_at_least", 0, NULL, (void *)hook_dyld_program_sdk_at_least)) {
                SGLog("DyldHooksInit: optional dyld_program_sdk_at_least hook skipped");
            }
            if (!performHookDyldApi("dyld_get_program_sdk_version", 0, NULL, (void *)hook_dyld_get_program_sdk_version)) {
                SGLog("DyldHooksInit: optional dyld_get_program_sdk_version hook skipped");
            }
        }
    });
}
