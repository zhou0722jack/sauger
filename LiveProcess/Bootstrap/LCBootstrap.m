/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Guest bundle, executable path, and Mach-O dylib bootstrap for Sauger LiveProcess.
 * Streamlined from LiveContainer / Nyxian 0.11.4 (AGPL-3.0-or-later).
 */

#import "LCBootstrap.h"
#import "DyldHook.h"
#import "SGUtils.h"
#include "dyld_bypass_validation.h"
#include "litehook.h"

#include <dlfcn.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <objc/runtime.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

static NSString *gGuestDataContainerPath = nil;

void SGSetGuestDataContainerPath(NSString *dataContainerPath)
{
    gGuestDataContainerPath = [dataContainerPath copy];
}

NSString *SGGetGuestDataContainerPath(void)
{
    if (gGuestDataContainerPath.length > 0) {
        return gGuestDataContainerPath;
    }
    const char *home = getenv("HOME");
    if (home && home[0]) {
        return [NSString stringWithUTF8String:home];
    }
    return nil;
}

static bool sg_candidate_looks_like_exec_path(const char *candidate, bool requireLiveProcessNeedle)
{
    if (!SGIsReadableAddress(candidate, 2)) {
        return false;
    }
    if (candidate[0] != '/') {
        return false;
    }
    char buf[512];
    vm_size_t outSize = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(),
                                         (vm_address_t)candidate,
                                         sizeof(buf) - 1,
                                         (vm_address_t)buf,
                                         &outSize);
    if (kr != KERN_SUCCESS || outSize < 2) {
        /* Shorter readable string near page boundary: fall back to 64 bytes */
        kr = vm_read_overwrite(mach_task_self(),
                               (vm_address_t)candidate,
                               63,
                               (vm_address_t)buf,
                               &outSize);
        if (kr != KERN_SUCCESS || outSize < 2) {
            return false;
        }
    }
    buf[outSize] = '\0';
    if (requireLiveProcessNeedle) {
        return strstr(buf, "LiveProcess.appex/LiveProcess") != NULL;
    }
    return buf[0] == '/' && strlen(buf) > 1;
}

static BOOL gExecPathOverwriteSucceeded = NO;

static int hook__NSGetExecutablePath_overwriteExecPath(char ***dyldApiInstancePtr,
                                                       char *newPath,
                                                       uint32_t *bufsize)
{
    (void)bufsize;
    gExecPathOverwriteSucceeded = NO;

    if (!dyldApiInstancePtr || !newPath || !newPath[0]) {
        SGLog("overwriteExecPath: invalid arguments");
        return -1;
    }
    if (!SGIsReadableAddress(dyldApiInstancePtr, sizeof(void *) * 2)) {
        SGLog("overwriteExecPath: unreadable dyldApiInstancePtr");
        return -1;
    }

    char **dyldConfig = dyldApiInstancePtr[1];
    if (!dyldConfig || !SGIsReadableAddress(dyldConfig, sizeof(char *) * 13)) {
        SGLog("overwriteExecPath: unreadable dyldConfig pointer");
        return -1;
    }

    char **mainExecutablePathPtr = NULL;

    /* Known ABI offsets: index 2 (0x10) on iOS 15-18.3, index 4 (0x20) on iOS 18.4-26/27. */
    const size_t preferredIndices[] = { 2, 4 };
    for (size_t i = 0; i < sizeof(preferredIndices) / sizeof(*preferredIndices); i++) {
        size_t idx = preferredIndices[i];
        if (sg_candidate_looks_like_exec_path(dyldConfig[idx], true)) {
            mainExecutablePathPtr = dyldConfig + idx;
            break;
        }
    }

    /* Bounded fallback scan across indices 1..12 looking for LiveProcess.appex/LiveProcess. */
    if (!mainExecutablePathPtr) {
        for (size_t idx = 1; idx <= 12; idx++) {
            if (sg_candidate_looks_like_exec_path(dyldConfig[idx], true)) {
                mainExecutablePathPtr = dyldConfig + idx;
                break;
            }
        }
    }

    /* Secondary fallback: known indices 2 or 4 pointing to any absolute path. */
    if (!mainExecutablePathPtr) {
        for (size_t i = 0; i < sizeof(preferredIndices) / sizeof(*preferredIndices); i++) {
            size_t idx = preferredIndices[i];
            if (sg_candidate_looks_like_exec_path(dyldConfig[idx], false)) {
                mainExecutablePathPtr = dyldConfig + idx;
                break;
            }
        }
    }

    if (!mainExecutablePathPtr) {
        SGLog("overwriteExecPath: unable to locate mainExecutablePathPtr in dyldConfig[1..12]");
        return -1;
    }

    char *duplicatedPath = strdup(newPath);
    if (!duplicatedPath) {
        SGLog("overwriteExecPath: strdup failed");
        return -1;
    }

    bool usedTPRO = false;
    bool needsTPRORevert = false;
    kern_return_t kr = builtin_vm_protect(
        mach_task_self(),
        (mach_vm_address_t)mainExecutablePathPtr,
        sizeof(*mainExecutablePathPtr),
        false,
        PROT_READ | PROT_WRITE);

    if (kr != KERN_SUCCESS) {
        if (!os_tpro_is_supported()) {
            SGLog("overwriteExecPath: vm_protect failed (%d) and TPRO unsupported", kr);
            free(duplicatedPath);
            return -1;
        }
        usedTPRO = true;
        if (!os_thread_self_tpro_is_writeable()) {
            os_thread_self_restrict_tpro_to_rw();
            needsTPRORevert = true;
        }
    }

    *mainExecutablePathPtr = duplicatedPath;

    if (usedTPRO && needsTPRORevert) {
        os_thread_self_restrict_tpro_to_ro();
    }

    gExecPathOverwriteSucceeded = YES;
    return 0;
}

BOOL SGOverwriteMainBundleAndExecutablePath(NSString *bundlePath, NSString *executablePath)
{
    if (executablePath.length == 0) {
        SGLog("SGOverwriteMainBundleAndExecutablePath: executablePath is empty");
        return NO;
    }

    NSString *resolvedBundlePath = bundlePath.length > 0
        ? bundlePath
        : [executablePath stringByDeletingLastPathComponent];

    /* 1. Swap main CFBundle so CFBundleGetMainBundle() / NSBundle.mainBundle point at the Guest .app */
    CFBundleRef currentMainCFBundle = CFBundleGetMainBundle();
    if (!currentMainCFBundle) {
        SGLog("SGOverwriteMainBundleAndExecutablePath: CFBundleGetMainBundle() returned NULL");
        return NO;
    }

    CFAllocatorRef allocator = CFGetAllocator(currentMainCFBundle);
    CFURLRef guestURL = CFURLCreateWithFileSystemPath(
        allocator,
        (__bridge CFStringRef)resolvedBundlePath,
        kCFURLPOSIXPathStyle,
        true);
    if (!guestURL) {
        SGLog("SGOverwriteMainBundleAndExecutablePath: failed to create CFURL for %s",
              resolvedBundlePath.fileSystemRepresentation);
        return NO;
    }

    CFBundleRef guestMainCFBundle = CFBundleCreate(allocator, guestURL);
    CFRelease(guestURL);
    if (!guestMainCFBundle) {
        SGLog("SGOverwriteMainBundleAndExecutablePath: CFBundleCreate failed for %s",
              resolvedBundlePath.fileSystemRepresentation);
        return NO;
    }

    if (!CFSwap(currentMainCFBundle, guestMainCFBundle)) {
        SGLog("SGOverwriteMainBundleAndExecutablePath: CFSwap(mainBundle, guestBundle) failed");
        CFRelease(guestMainCFBundle);
        return NO;
    }
    CFRelease(guestMainCFBundle);

    /* Touch NSBundle.mainBundle to keep Objective-C wrapper synced with swapped CFBundle. */
    (void)NSBundle.mainBundle.bundleIdentifier;

    /* 2. Overwrite dyld4's internal mainExecutablePath pointer via _NSGetExecutablePath vtable hook */
    void *origNSGetExecutablePath = NULL;
    if (performHookDyldApi("_NSGetExecutablePath",
                           2,
                           &origNSGetExecutablePath,
                           (void *)hook__NSGetExecutablePath_overwriteExecPath)) {
        _NSGetExecutablePath((char *)executablePath.fileSystemRepresentation, NULL);
        if (origNSGetExecutablePath) {
            performHookDyldApi("_NSGetExecutablePath", 2, NULL, origNSGetExecutablePath);
        }
        if (!gExecPathOverwriteSucceeded) {
            SGLog("SGOverwriteMainBundleAndExecutablePath: warning: dyld4 executable path slot not updated");
        }
    } else {
        SGLog("SGOverwriteMainBundleAndExecutablePath: warning: failed to hook _NSGetExecutablePath");
    }

    /* 3. Update Foundation / CoreFoundation / Swift process metadata */
    NSString *procName = [executablePath lastPathComponent];
    if (procName.length > 0) {
        NSProcessInfo.processInfo.processName = procName;
        const char **prognameSlot = _CFGetProgname();
        if (prognameSlot) {
            *prognameSlot = strdup(procName.UTF8String);
        }
    }

    const char **procPathSlot = _CFGetProcessPath();
    if (procPathSlot) {
        *procPathSlot = strdup(executablePath.fileSystemRepresentation);
    }

    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if (swiftNSProcessInfo) {
        SEL selector = @selector(arguments);
        Method swiftMethod = class_getInstanceMethod(swiftNSProcessInfo, selector);
        IMP objcImp = class_getMethodImplementation([NSProcessInfo class], selector);
        if (swiftMethod && objcImp) {
            method_setImplementation(swiftMethod, objcImp);
        }
    }

    return YES;
}

__attribute__((visibility("default")))
int SGBootstrapGuestExecutable(NSString *executablePath, int argc, char *argv[])
{
    if (executablePath.length == 0) {
        SGLog("SGBootstrapGuestExecutable: executablePath is empty");
        return 1;
    }

    const char *execFSPath = executablePath.fileSystemRepresentation;
    const char *extContainer = getenv("LP_HOME_PATH");
    bool guestOutsideExtensionContainer = YES;
    if (extContainer && extContainer[0]) {
        NSString *containerPrefix = [NSString stringWithUTF8String:extContainer];
        if (!containerPrefix.length) {
            containerPrefix = @"/";
        }
        NSString *stdExec = executablePath.stringByStandardizingPath;
        NSString *stdContainer = containerPrefix.stringByStandardizingPath;
        if ([stdExec isEqualToString:stdContainer] ||
            [stdExec hasPrefix:[stdContainer stringByAppendingString:@"/"]]) {
            guestOutsideExtensionContainer = NO;
        }
    }

    /* 1. Library-validation bypass for JIT hosts (self-skips on iOS 26+). */
    init_bypassDyldLibValidation();

    /* 2. Install dyld image/SDK hooks before the Guest image enters dyld's table.
     *    The jitless mmap workaround is required whenever the Guest executable
     *    lives outside the extension's own container (private container path);
     *    it temporarily renames the executable into the extension container
     *    (rename -> __mmap -> rename back) using the host-issued read-write
     *    sandbox token, with no anonymous executable fallback. */
    DyldHooksInit(guestOutsideExtensionContainer, 0);
    sgAppMainImageIndex = _dyld_image_count();
    SGLog("SGBootstrapGuestExecutable: jitless_dlopen=%d guest=%s",
          guestOutsideExtensionContainer ? 1 : 0, execFSPath);

    /* 3. Load the Guest MH_DYLIB through the jitless rename/mmap workaround. */
    void *guestHandle = SGDlopenGuestExecutable(
        execFSPath, RTLD_LAZY | RTLD_GLOBAL | RTLD_FIRST | RTLD_NODELETE);
    sgAppExecutableHandle = guestHandle;

    if (!guestHandle || (uintptr_t)guestHandle > 0x0000f00000000000ULL) {
        const char *err = dlerror();
        SGLog("dlopen(%s) failed: %s", execFSPath, err ? err : "unknown dlerror");
        return 1;
    }

    /* 4. Guest LC_BUILD_VERSION is now readable; install SDK reporting hooks. */
    DyldGuestLoadedInit();

    SGGuestMainFn entry = SGGetMachOEntryPointOfHeader(guestHandle);
    if (!entry) {
        SGLog("SGBootstrapGuestExecutable: failed to locate LC_MAIN or main() in %s", execFSPath);
        return 1;
    }

    CFBundleRef mainBundle = CFBundleGetMainBundle();
    if (mainBundle && CFBundleLoadExecutable(mainBundle)) {
        CFBundleSetBinaryType(mainBundle, __CFBundleDYLDExecutableBinary);
    }

    /* Install Guest runtime isolation hooks prior to entering Guest main(). */
    NSUserDefaultsGuestHooksInit();
    NSFileManagerGuestHooksInit();
    UIKitGuestHooksInit();

    return entry(argc, argv);
}
