/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Sauger LiveProcess — Phase 2 Guest bootstrapper and App Extension entry point.
 * Retains the Phase 0 `ping` probe action and adds the full `launch` pipeline:
 * sandbox token consumption, log redirection, container environment setup,
 * main bundle/executable switching, and Mach-O dylib Guest execution.
 */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#import "Bootstrap/DyldHook.h"
#import "Bootstrap/LCBootstrap.h"
#import "Bootstrap/SGUtils.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <objc/message.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static NSDictionary *gPendingLaunchPayload = nil;
static NSExtensionContext *gLaunchExtensionContext = nil;

@interface SaugerLiveProcessHandler : NSObject <NSExtensionRequestHandling>
@end

@implementation SaugerLiveProcessHandler

- (void)beginRequestWithExtensionContext:(NSExtensionContext *)context
{
    NSDictionary *payload = nil;
    NSString *action = nil;

    for (id rawItem in context.inputItems) {
        if (![rawItem isKindOfClass:[NSExtensionItem class]]) {
            continue;
        }
        NSExtensionItem *item = (NSExtensionItem *)rawItem;
        if (![item.userInfo isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        id candidate = item.userInfo[@"SaugerLiveProcessAction"];
        if ([candidate isKindOfClass:[NSString class]]) {
            action = (NSString *)candidate;
            payload = item.userInfo;
            break;
        }
    }

    NSString *bundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSNumber *pidValue = @(getpid());

    if ([action isEqualToString:@"ping"]) {
        NSExtensionItem *reply = [[NSExtensionItem alloc] init];
        reply.userInfo = @{
            @"ok": @YES,
            @"action": @"ping",
            @"pid": pidValue,
            @"bundleIdentifier": bundleID,
            @"stage": @"phase2_ready",
            @"launchedNativeBinary": @NO
        };
        [context completeRequestReturningItems:@[reply] completionHandler:nil];
        return;
    }

    if ([action isEqualToString:@"launch"]) {
        gLaunchExtensionContext = context;
        gPendingLaunchPayload = [payload copy];
        CFRunLoopStop(CFRunLoopGetMain());
        return;
    }

    NSExtensionItem *reply = [[NSExtensionItem alloc] init];
    reply.userInfo = @{
        @"ok": @NO,
        @"action": action ?: @"",
        @"pid": pidValue,
        @"bundleIdentifier": bundleID,
        @"stage": @"phase2_ready",
        @"launchedNativeBinary": @NO,
        @"error": @"unsupported_action"
    };
    [context completeRequestReturningItems:@[reply] completionHandler:nil];
}

@end

typedef int64_t (*SGSandboxExtensionConsumeFn)(const char *extension_token);

static BOOL sg_consume_sandbox_tokens(id rawTokens)
{
    if (!rawTokens || rawTokens == [NSNull null]) {
        return YES;
    }
    if (![rawTokens isKindOfClass:[NSArray class]]) {
        SGLog("launch error: sandboxTokens must be an NSArray");
        return NO;
    }
    NSArray *tokens = (NSArray *)rawTokens;
    if (tokens.count == 0) {
        return YES;
    }

    SGSandboxExtensionConsumeFn consumeFn =
        (SGSandboxExtensionConsumeFn)dlsym(RTLD_DEFAULT, "sandbox_extension_consume");
    if (!consumeFn) {
        SGLog("launch error: unable to resolve sandbox_extension_consume");
        return NO;
    }

    for (NSUInteger i = 0; i < tokens.count; i++) {
        id entry = tokens[i];
        int64_t handle = -1;
        if ([entry isKindOfClass:[NSData class]]) {
            NSData *data = (NSData *)entry;
            if (data.length == 0) {
                SGLog("launch error: sandboxTokens[%lu] is empty", (unsigned long)i);
                return NO;
            }
            char *buf = (char *)malloc(data.length + 1);
            if (!buf) {
                SGLog("launch error: out of memory copying sandboxTokens[%lu]", (unsigned long)i);
                return NO;
            }
            memcpy(buf, data.bytes, data.length);
            buf[data.length] = '\0';
            handle = consumeFn(buf);
            free(buf);
        } else if ([entry isKindOfClass:[NSString class]]) {
            NSString *str = (NSString *)entry;
            if (str.length == 0) {
                SGLog("launch error: sandboxTokens[%lu] string is empty", (unsigned long)i);
                return NO;
            }
            handle = consumeFn(str.UTF8String);
        } else {
            SGLog("launch error: sandboxTokens[%lu] has unsupported type", (unsigned long)i);
            return NO;
        }

        if (handle < 0) {
            SGLog("launch error: sandbox_extension_consume failed at index %lu (errno=%d: %s)",
                  (unsigned long)i, errno, strerror(errno));
            return NO;
        }
    }

    return YES;
}

static BOOL sg_redirect_stdio_to_log(NSString *logFilePath)
{
    if (logFilePath.length == 0) {
        return YES;
    }

    NSString *parentDir = [logFilePath stringByDeletingLastPathComponent];
    if (parentDir.length > 0) {
        [NSFileManager.defaultManager createDirectoryAtPath:parentDir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
    }

    int fd = open(logFilePath.fileSystemRepresentation,
                  O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC,
                  0644);
    if (fd < 0) {
        SGLog("launch error: failed to open logFilePath %s (errno=%d: %s)",
              logFilePath.fileSystemRepresentation, errno, strerror(errno));
        return NO;
    }

    if (dup2(fd, STDOUT_FILENO) < 0 || dup2(fd, STDERR_FILENO) < 0) {
        int savedErr = errno;
        close(fd);
        SGLog("launch error: dup2 stdio redirection failed (errno=%d: %s)",
              savedErr, strerror(savedErr));
        return NO;
    }

    if (fd > STDERR_FILENO) {
        close(fd);
    }

    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    return YES;
}

static void sg_apply_environment(NSString *dataContainerPath, id rawEnvironment)
{
    NSString *tmpDir = [dataContainerPath stringByAppendingPathComponent:@"tmp"];
    NSString *docsDir = [dataContainerPath stringByAppendingPathComponent:@"Documents"];
    NSString *prefsDir = [[dataContainerPath stringByAppendingPathComponent:@"Library"]
        stringByAppendingPathComponent:@"Preferences"];

    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *dir in @[dataContainerPath, tmpDir, docsDir, prefsDir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }

    setenv("HOME", dataContainerPath.fileSystemRepresentation, 1);
    setenv("CFFIXED_USER_HOME", dataContainerPath.fileSystemRepresentation, 1);
    setenv("TMPDIR", tmpDir.fileSystemRepresentation, 1);

    if ([rawEnvironment isKindOfClass:[NSDictionary class]]) {
        NSDictionary *envDict = (NSDictionary *)rawEnvironment;
        [envDict enumerateKeysAndObjectsUsingBlock:^(id key, id val, BOOL *stop) {
            (void)stop;
            if (![key isKindOfClass:[NSString class]]) {
                return;
            }
            NSString *keyStr = (NSString *)key;
            if (keyStr.length == 0) {
                return;
            }
            NSString *valStr = [val isKindOfClass:[NSString class]]
                ? (NSString *)val
                : [val description];
            if (valStr) {
                setenv(keyStr.UTF8String, valStr.UTF8String, 1);
            }
        }];
    }
}

static void sg_apply_arguments(NSString *executablePath,
                               id rawArguments,
                               int *argcOut,
                               char ***argvOut)
{
    NSMutableArray<NSString *> *resolvedArgs = [NSMutableArray array];
    if ([rawArguments isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)rawArguments) {
            if ([item isKindOfClass:[NSString class]]) {
                [resolvedArgs addObject:(NSString *)item];
            } else if (item && item != [NSNull null]) {
                NSString *desc = [item description];
                if (desc) {
                    [resolvedArgs addObject:desc];
                }
            }
        }
    }

    if (resolvedArgs.count == 0 && executablePath.length > 0) {
        [resolvedArgs addObject:executablePath];
    }

    SEL setArgsSel = NSSelectorFromString(@"setArguments:");
    if ([NSProcessInfo.processInfo respondsToSelector:setArgsSel]) {
        typedef void (*SetArgsFn)(id, SEL, NSArray<NSString *> *);
        ((SetArgsFn)objc_msgSend)(NSProcessInfo.processInfo, setArgsSel, [resolvedArgs copy]);
    }

    NSUInteger count = resolvedArgs.count;
    char **newArgv = (char **)calloc(count + 1, sizeof(char *));
    if (!newArgv) {
        *argcOut = 0;
        *argvOut = NULL;
        return;
    }

    for (NSUInteger i = 0; i < count; i++) {
        const char *utf8 = resolvedArgs[i].UTF8String;
        newArgv[i] = strdup(utf8 ? utf8 : "");
    }
    newArgv[count] = NULL;

    *argcOut = (int)count;
    *argvOut = newArgv;
}

static int SaugerLiveProcessMain(int argc, char *argv[])
{
    /* Preserve the extension's own sandbox container path before HOME is
     * repointed at the Guest data container. The dyld mmap workaround uses
     * LP_HOME_PATH as the scratch directory dyld is allowed to map from. */
    const char *originalHome = NSHomeDirectory().fileSystemRepresentation;
    if (originalHome && originalHome[0]) {
        setenv("LP_HOME_PATH", originalHome, 1);
    }

    /* Wait on the main run loop for SaugerLiveProcessHandler to receive a `launch` payload.
     * `ping` requests are answered inline on the run loop without calling CFRunLoopStop. */
    while (gPendingLaunchPayload == nil) {
        CFRunLoopRun();
        if (gPendingLaunchPayload == nil) {
            return 0;
        }
    }

    NSDictionary *payload = gPendingLaunchPayload;
    gPendingLaunchPayload = nil;

    NSString *executablePath = [payload[@"executablePath"] isKindOfClass:[NSString class]]
        ? payload[@"executablePath"]
        : nil;
    NSString *bundlePath = [payload[@"bundlePath"] isKindOfClass:[NSString class]]
        ? payload[@"bundlePath"]
        : nil;
    NSString *dataContainerPath = [payload[@"dataContainerPath"] isKindOfClass:[NSString class]]
        ? payload[@"dataContainerPath"]
        : nil;
    NSString *logFilePath = [payload[@"logFilePath"] isKindOfClass:[NSString class]]
        ? payload[@"logFilePath"]
        : nil;
    id sandboxTokens = payload[@"sandboxTokens"];
    id environment = payload[@"environment"];
    id arguments = payload[@"arguments"];

    /* 1. Consume sandbox extension tokens before touching container paths or log files. */
    if (!sg_consume_sandbox_tokens(sandboxTokens)) {
        return 2;
    }

    /* 2. Redirect stdout/stderr to host-readable log file when provided. */
    if (!sg_redirect_stdio_to_log(logFilePath)) {
        return 3;
    }

    /* 3. Validate required launch paths. */
    if (executablePath.length == 0) {
        SGLog("launch error: missing executablePath in payload");
        return 4;
    }
    if (dataContainerPath.length == 0) {
        SGLog("launch error: missing dataContainerPath in payload");
        return 4;
    }
    if (bundlePath.length == 0) {
        bundlePath = [executablePath stringByDeletingLastPathComponent];
    }

    /* 4. Configure Guest container environment, working directory, and arguments. */
    SGSetGuestDataContainerPath(dataContainerPath);
    sg_apply_environment(dataContainerPath, environment);

    if (chdir(dataContainerPath.fileSystemRepresentation) != 0) {
        SGLog("launch error: chdir(%s) failed (errno=%d: %s)",
              dataContainerPath.fileSystemRepresentation, errno, strerror(errno));
        return 5;
    }

    int guestArgc = argc;
    char **guestArgv = argv;
    sg_apply_arguments(executablePath, arguments, &guestArgc, &guestArgv);

    /* 5. Switch main CFBundle / NSBundle and dyld4 executable path to Guest bundle. */
    if (!SGOverwriteMainBundleAndExecutablePath(bundlePath, executablePath)) {
        SGLog("launch error: SGOverwriteMainBundleAndExecutablePath failed");
        return 6;
    }

    /* 6. Load Guest MH_DYLIB, install runtime isolation hooks, and enter Guest main(). */
    return SGBootstrapGuestExecutable(executablePath, guestArgc, guestArgv);
}

static int SaugerExtensionUIApplicationMain(int argc,
                                            char *argv[],
                                            NSString *principalClassName,
                                            NSString *delegateClassName)
{
    (void)principalClassName;
    (void)delegateClassName;
    exit(SaugerLiveProcessMain(argc, argv));
}

typedef void *(*SGDyldDlsymFn)(void *dyldApiInstancePtr, void *handle, const char *symbol);
static SGDyldDlsymFn gOrigDyldDlsym = NULL;

static void *sg_hook_dyld_dlsym(void *dyldApiInstancePtr, void *handle, const char *symbol)
{
    if (symbol && strcmp(symbol, "UIApplicationMain") == 0) {
        SGDyldDlsymFn orig = gOrigDyldDlsym;
        if (orig) {
            performHookDyldApi("dlsym", 2, NULL, (void *)orig);
        }
        return (void *)&SaugerExtensionUIApplicationMain;
    }
    if (gOrigDyldDlsym) {
        return gOrigDyldDlsym(dyldApiInstancePtr, handle, symbol);
    }
    return NULL;
}

typedef int (*SaugerFoundationExtensionMainFn)(int argc, char *argv[]);

__attribute__((visibility("default")))
int NSExtensionMain(int argc, char *argv[])
{
    /* Keep UIKit linked so UIKit scene and window hooks resolve cleanly. */
    (void)[UIApplication class];

    /* Intercept one UIApplicationMain lookup so XPC enters SaugerLiveProcessMain. */
    if (!performHookDyldApi("dlsym", 2, (void **)&gOrigDyldDlsym, (void *)&sg_hook_dyld_dlsym)) {
        SGLog("NSExtensionMain: warning: failed to hook dyld dlsym for UIApplicationMain; ping-only fallback");
    }

    SaugerFoundationExtensionMainFn realMain =
        (SaugerFoundationExtensionMainFn)dlsym(RTLD_NEXT, "NSExtensionMain");
    if (!realMain) {
        void *foundation = dlopen("/System/Library/Frameworks/Foundation.framework/Foundation", RTLD_LAZY);
        if (foundation) {
            realMain = (SaugerFoundationExtensionMainFn)dlsym(foundation, "NSExtensionMain");
        }
    }
    return realMain ? realMain(argc, argv) : 1;
}
