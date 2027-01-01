/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Host-side dynamic bridge for Sauger LiveProcess (Phase 0-3).
 * Uses only public system headers; private classes, selectors, SecTask,
 * sandbox_extension_issue_file, RunningBoardServices, and FrontBoard symbols
 * are resolved strictly at runtime via dlopen, dlsym, NSClassFromString,
 * respondsToSelector:, and objc_msgSend, failing safely with clear diagnostics.
 */

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <dlfcn.h>
#import <mach/message.h>
#import <math.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <signal.h>
#import <stdlib.h>
#import <string.h>

#if defined(__APPLE__)
#import <TargetConditionals.h>
#endif

#if __has_include("LiveContainerBridge.h")
#import "LiveContainerBridge.h"
#else
#import "include/LiveContainerBridge.h"
#endif

#if TARGET_OS_IOS
#import "GuestSceneHostViewController.h"
#endif

typedef void *(*SGSecTaskCreateFromSelfFn)(CFAllocatorRef allocator);
typedef CFTypeRef (*SGSecTaskCopyValueForEntitlementFn)(void *task, CFStringRef entitlement, CFErrorRef *error);
typedef CFStringRef (*SGSecTaskCopyTeamIdentifierFn)(void *task, CFErrorRef *error);
typedef char *(*SGSandboxExtensionIssueFileFn)(const char *extension_class, const char *path, uint32_t flags);

static void *sg_resolve_security_symbol(const char *symbolName) {
    if (!symbolName || !symbolName[0]) {
        return NULL;
    }
    void *sym = dlsym(RTLD_DEFAULT, symbolName);
    if (sym) {
        return sym;
    }
    static void *securityHandle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        securityHandle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
    });
    return securityHandle ? dlsym(securityHandle, symbolName) : NULL;
}

static SGSandboxExtensionIssueFileFn sg_resolve_sandbox_issue_file(void) {
    static SGSandboxExtensionIssueFileFn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fn = (SGSandboxExtensionIssueFileFn)dlsym(RTLD_DEFAULT, "sandbox_extension_issue_file");
        if (!fn) {
            void *h = dlopen("/usr/lib/system/libsystem_sandbox.dylib", RTLD_LAZY);
            if (h) {
                fn = (SGSandboxExtensionIssueFileFn)dlsym(h, "sandbox_extension_issue_file");
            }
        }
    });
    return fn;
}

static void sg_load_host_private_frameworks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *paths[] = {
            "/System/Library/PrivateFrameworks/BaseBoard.framework/BaseBoard",
            "/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices",
            "/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices",
            "/System/Library/PrivateFrameworks/FrontBoard.framework/FrontBoard",
        };
        for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
            (void)dlopen(paths[i], RTLD_LAZY);
        }
    });
}

static char *sg_json_strdup(NSDictionary *payload) {
    @try {
        NSError *error = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:payload ?: @{} options:0 error:&error];
        if (data && !error) {
            return strndup((const char *)data.bytes, data.length);
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    const char *fallback = "{\"ok\":false,\"stage\":\"bridge\",\"launched_native_binary\":false,\"error\":\"json_encode_failed\"}";
    return strdup(fallback);
}

static id sg_json_safe_value(id value, NSUInteger depth) {
    if (!value || value == [NSNull null] || depth > 6) {
        return [NSNull null];
    }
    if ([value isKindOfClass:[NSString class]]) {
        return value;
    }
    if ([value isKindOfClass:[NSNumber class]]) {
        double d = [value doubleValue];
        if (isnan(d) || isinf(d)) {
            return [NSNull null];
        }
        return value;
    }
    if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id item in (NSArray *)value) {
            [out addObject:sg_json_safe_value(item, depth + 1)];
        }
        return out;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        [(NSDictionary *)value enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
            (void)stop;
            if ([key isKindOfClass:[NSString class]]) {
                out[key] = sg_json_safe_value(obj, depth + 1);
            }
        }];
        return out;
    }
    return [value description] ?: @"";
}

static NSURL *sg_liveprocess_appex_url(void) {
    NSBundle *mainBundle = NSBundle.mainBundle;
    NSURL *plugInsURL = mainBundle.builtInPlugInsURL;
    if (!plugInsURL && mainBundle.bundleURL) {
        plugInsURL = [mainBundle.bundleURL URLByAppendingPathComponent:@"PlugIns" isDirectory:YES];
    }
    return plugInsURL ? [plugInsURL URLByAppendingPathComponent:@"LiveProcess.appex" isDirectory:YES] : nil;
}

static NSDictionary *sg_read_liveprocess_info(BOOL *bundleExistsOut, BOOL *execExistsOut) {
    if (bundleExistsOut) *bundleExistsOut = NO;
    if (execExistsOut) *execExistsOut = NO;
    NSURL *appexURL = sg_liveprocess_appex_url();
    if (!appexURL) {
        return nil;
    }
    BOOL isDir = NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:appexURL.path isDirectory:&isDir] || !isDir) {
        return nil;
    }
    if (bundleExistsOut) *bundleExistsOut = YES;
    NSURL *plistURL = [appexURL URLByAppendingPathComponent:@"Info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:plistURL];
    NSString *execName = [info[@"CFBundleExecutable"] isKindOfClass:[NSString class]]
        ? info[@"CFBundleExecutable"]
        : @"LiveProcess";
    NSURL *execURL = [appexURL URLByAppendingPathComponent:execName];
    BOOL execIsDir = NO;
    if ([fm fileExistsAtPath:execURL.path isDirectory:&execIsDir] && !execIsDir) {
        if (execExistsOut) *execExistsOut = YES;
    }
    return info;
}

static void sg_read_host_entitlements(NSNumber **getTaskAllowOut,
                                      NSString **teamIDOut,
                                      NSString **appIDOut) {
    if (getTaskAllowOut) *getTaskAllowOut = nil;
    if (teamIDOut) *teamIDOut = nil;
    if (appIDOut) *appIDOut = nil;

    SGSecTaskCreateFromSelfFn createSelf =
        (SGSecTaskCreateFromSelfFn)sg_resolve_security_symbol("SecTaskCreateFromSelf");
    SGSecTaskCopyValueForEntitlementFn copyEntitlement =
        (SGSecTaskCopyValueForEntitlementFn)sg_resolve_security_symbol("SecTaskCopyValueForEntitlement");
    SGSecTaskCopyTeamIdentifierFn copyTeamID =
        (SGSecTaskCopyTeamIdentifierFn)sg_resolve_security_symbol("SecTaskCopyTeamIdentifier");

    if (!createSelf) {
        return;
    }

    void *task = createSelf(kCFAllocatorDefault);
    if (!task) {
        return;
    }

    if (copyEntitlement) {
        CFErrorRef err = NULL;
        CFTypeRef gta = copyEntitlement(task, CFSTR("get-task-allow"), &err);
        if (err) {
            CFRelease(err);
            err = NULL;
        }
        if (gta) {
            if (CFGetTypeID(gta) == CFBooleanGetTypeID()) {
                if (getTaskAllowOut) {
                    *getTaskAllowOut = @(CFBooleanGetValue((CFBooleanRef)gta) ? YES : NO);
                }
            } else if (CFGetTypeID(gta) == CFNumberGetTypeID()) {
                int v = 0;
                if (CFNumberGetValue((CFNumberRef)gta, kCFNumberIntType, &v) && getTaskAllowOut) {
                    *getTaskAllowOut = @(v != 0);
                }
            }
            CFRelease(gta);
        }

        CFTypeRef appIDRef = copyEntitlement(task, CFSTR("application-identifier"), &err);
        if (err) {
            CFRelease(err);
            err = NULL;
        }
        if (appIDRef) {
            if (CFGetTypeID(appIDRef) == CFStringGetTypeID()) {
                NSString *appID = [(__bridge NSString *)appIDRef copy];
                if (appIDOut) *appIDOut = appID;
            }
            CFRelease(appIDRef);
        }
    }

    NSString *resolvedTeam = nil;
    if (copyTeamID) {
        CFErrorRef err = NULL;
        CFStringRef teamRef = copyTeamID(task, &err);
        if (err) {
            CFRelease(err);
            err = NULL;
        }
        if (teamRef) {
            NSString *candidate = [(__bridge NSString *)teamRef copy];
            CFRelease(teamRef);
            if (candidate.length > 0) {
                resolvedTeam = candidate;
            }
        }
    }

    if (!resolvedTeam && copyEntitlement) {
        CFErrorRef err = NULL;
        CFTypeRef teamEnt = copyEntitlement(task, CFSTR("com.apple.developer.team-identifier"), &err);
        if (err) {
            CFRelease(err);
            err = NULL;
        }
        if (teamEnt) {
            if (CFGetTypeID(teamEnt) == CFStringGetTypeID()) {
                NSString *candidate = [(__bridge NSString *)teamEnt copy];
                if (candidate.length > 0) {
                    resolvedTeam = candidate;
                }
            }
            CFRelease(teamEnt);
        }
    }

    if (!resolvedTeam && appIDOut && (*appIDOut).length > 0) {
        NSRange dot = [*appIDOut rangeOfString:@"."];
        if (dot.location != NSNotFound && dot.location > 0) {
            resolvedTeam = [*appIDOut substringToIndex:dot.location];
        }
    }

    if (teamIDOut) {
        *teamIDOut = resolvedTeam;
    }

    CFRelease((CFTypeRef)task);
}

static id sg_resolve_ns_extension(NSString *bundleID, NSError **errorOut) {
    if (errorOut) *errorOut = nil;
    if (bundleID.length == 0) {
        return nil;
    }
    Class extClass = NSClassFromString(@"NSExtension");
    SEL sel = NSSelectorFromString(@"extensionWithIdentifier:error:");
    if (!extClass || ![extClass respondsToSelector:sel]) {
        return nil;
    }
    @try {
        typedef id (*ExtWithIdFn)(id, SEL, NSString *, NSError **);
        ExtWithIdFn fn = (ExtWithIdFn)objc_msgSend;
        return fn(extClass, sel, bundleID, errorOut);
    } @catch (NSException *exception) {
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"SaugerLiveProcess"
                                            code:1001
                                        userInfo:@{NSLocalizedDescriptionKey: exception.reason ?: exception.name}];
        }
        return nil;
    }
}

static void sg_prepare_extension_languages(id extensionObj) {
    if (!extensionObj) {
        return;
    }
    SEL setPreferredLangsSel = NSSelectorFromString(@"setPreferredLanguages:");
    if ([extensionObj respondsToSelector:setPreferredLangsSel]) {
        @try {
            typedef void (*SetObjFn)(id, SEL, id);
            ((SetObjFn)objc_msgSend)(extensionObj, setPreferredLangsSel, @[]);
        } @catch (NSException *exception) {
            (void)exception;
        }
    }
}

static NSNumber *sg_read_extension_get_task_allow(id extensionObj) {
    if (!extensionObj) {
        return nil;
    }
    @try {
        SEL plugInSel = NSSelectorFromString(@"_plugIn");
        if (![extensionObj respondsToSelector:plugInSel]) {
            return nil;
        }
        typedef id (*ObjGetterFn)(id, SEL);
        id plugIn = ((ObjGetterFn)objc_msgSend)(extensionObj, plugInSel);
        if (!plugIn) {
            return nil;
        }
        SEL entitlementsSel = NSSelectorFromString(@"entitlements");
        if (![plugIn respondsToSelector:entitlementsSel]) {
            return nil;
        }
        id entitlements = ((ObjGetterFn)objc_msgSend)(plugIn, entitlementsSel);
        if (![entitlements isKindOfClass:[NSDictionary class]]) {
            return nil;
        }
        id raw = ((NSDictionary *)entitlements)[@"get-task-allow"];
        if ([raw isKindOfClass:[NSNumber class]]) {
            return @([(NSNumber *)raw boolValue]);
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    return nil;
}

// MARK: - Phase 0 Probe & Ping

char *sg_liveprocess_probe_json(void) {
    @autoreleasepool {
#if defined(SAUGER_LIVE_PROCESS) && SAUGER_LIVE_PROCESS
        BOOL compiled = YES;
#else
        BOOL compiled = NO;
#endif
        NSString *hostBundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
        NSString *expectedExtID = hostBundleID.length > 0
            ? [hostBundleID stringByAppendingString:@".LiveProcess"]
            : @"";

        BOOL bundleExists = NO;
        BOOL execExists = NO;
        NSDictionary *extInfo = sg_read_liveprocess_info(&bundleExists, &execExists);
        NSString *extBundleID = [extInfo[@"CFBundleIdentifier"] isKindOfClass:[NSString class]]
            ? extInfo[@"CFBundleIdentifier"]
            : @"";
        NSDictionary *nsExtDict = [extInfo[@"NSExtension"] isKindOfClass:[NSDictionary class]]
            ? extInfo[@"NSExtension"]
            : nil;
        NSString *extPointID = [nsExtDict[@"NSExtensionPointIdentifier"] isKindOfClass:[NSString class]]
            ? nsExtDict[@"NSExtensionPointIdentifier"]
            : @"";

        Class extClass = NSClassFromString(@"NSExtension");
        SEL extWithIdSel = NSSelectorFromString(@"extensionWithIdentifier:error:");
        BOOL nsExtensionAvailable = (extClass != Nil) && [extClass respondsToSelector:extWithIdSel];

        NSNumber *hostGetTaskAllow = nil;
        NSString *hostTeamID = nil;
        NSString *hostAppID = nil;
        sg_read_host_entitlements(&hostGetTaskAllow, &hostTeamID, &hostAppID);

        BOOL extensionResolved = NO;
        NSString *resolveError = nil;
        NSNumber *extGetTaskAllow = nil;

        NSString *lookupID = extBundleID.length > 0 ? extBundleID : expectedExtID;
        if (nsExtensionAvailable && lookupID.length > 0) {
            NSError *err = nil;
            id extObj = sg_resolve_ns_extension(lookupID, &err);
            if (extObj) {
                extensionResolved = YES;
                extGetTaskAllow = sg_read_extension_get_task_allow(extObj);
            } else if (err) {
                resolveError = err.localizedDescription;
            }
        }

        NSMutableArray<NSString *> *diagnostics = [NSMutableArray array];
        if (!compiled) {
            [diagnostics addObject:@"当前二进制未启用 SAUGER_LIVE_PROCESS 编译开关。"];
        }
        if (!bundleExists) {
            [diagnostics addObject:@"应用包内未找到 PlugIns/LiveProcess.appex。"];
        } else if (!execExists) {
            [diagnostics addObject:@"PlugIns/LiveProcess.appex 存在，但缺少 LiveProcess 可执行文件。"];
        } else {
            [diagnostics addObject:[NSString stringWithFormat:@"已检测到 PlugIns/LiveProcess.appex（%@）。",
                                    extBundleID.length > 0 ? extBundleID : @"未读取到 Bundle ID"]];
        }
        if (expectedExtID.length > 0 && extBundleID.length > 0 && ![extBundleID isEqualToString:expectedExtID]) {
            [diagnostics addObject:[NSString stringWithFormat:@"扩展 Bundle ID（%@）与宿主预期（%@）不一致。",
                                    extBundleID, expectedExtID]];
        }
        if (!nsExtensionAvailable) {
            [diagnostics addObject:@"当前运行环境不可用 +[NSExtension extensionWithIdentifier:error:]。"];
        } else if (!extensionResolved) {
            [diagnostics addObject:[NSString stringWithFormat:@"NSExtension 尚未解析到扩展（%@）。",
                                    resolveError.length > 0 ? resolveError : @"可能尚未随宿主一起正确签名注册"]];
        }
        if (hostGetTaskAllow != nil) {
            [diagnostics addObject:hostGetTaskAllow.boolValue
                ? @"宿主权限 get-task-allow = true。"
                : @"宿主权限 get-task-allow = false（侧载开发签名需要启用 get-task-allow）。"];
        } else {
            [diagnostics addObject:@"未能读取宿主 get-task-allow 权限（SecTask 符号或当前环境受限）。"];
        }
        if (extGetTaskAllow != nil) {
            [diagnostics addObject:extGetTaskAllow.boolValue
                ? @"扩展 _plugIn.entitlements[\"get-task-allow\"] = true。"
                : @"扩展 _plugIn.entitlements[\"get-task-allow\"] = false。"];
        }
        if (hostTeamID.length > 0) {
            [diagnostics addObject:[NSString stringWithFormat:@"已读取宿主 Team ID：%@。", hostTeamID]];
        } else {
            [diagnostics addObject:@"未能读取宿主 Team ID。"];
        }
        if (compiled && bundleExists && execExists && extensionResolved) {
            [diagnostics addObject:@"LiveProcess 宿主托管与 FBScene 分屏嵌入桥接已就绪。"];
        }

        BOOL canAttemptPing = compiled && bundleExists && execExists && nsExtensionAvailable && lookupID.length > 0;

        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        result[@"compiled_with_live_process"] = @(compiled);
        result[@"stage"] = compiled ? @"phase3_ready" : @"disabled";
        result[@"launched_native_binary"] = @NO;
        result[@"host_bundle_id"] = hostBundleID;
        result[@"expected_extension_bundle_id"] = expectedExtID;
        result[@"extension_bundle_exists"] = @(bundleExists);
        result[@"extension_executable_exists"] = @(execExists);
        result[@"extension_bundle_id"] = extBundleID;
        result[@"extension_point_id"] = extPointID;
        result[@"ns_extension_class_available"] = @(nsExtensionAvailable);
        result[@"extension_resolved"] = @(extensionResolved);
        result[@"extension_resolve_error"] = resolveError ?: [NSNull null];
        result[@"host_get_task_allow"] = hostGetTaskAllow ?: [NSNull null];
        result[@"host_team_id"] = hostTeamID ?: [NSNull null];
        result[@"host_application_identifier"] = hostAppID ?: [NSNull null];
        result[@"extension_get_task_allow"] = extGetTaskAllow ?: [NSNull null];
        result[@"can_attempt_ping"] = @(canAttemptPing);
        result[@"diagnostics"] = diagnostics;

        return sg_json_strdup(result);
    }
}

@interface SGLiveProcessPingState : NSObject
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) BOOL ok;
@property (nonatomic, assign) int pid;
@property (nonatomic, strong) id<NSCopying> requestIdentifier;
@property (nonatomic, strong) NSDictionary *response;
@property (nonatomic, copy) NSString *errorMessage;
@end

@implementation SGLiveProcessPingState
@end

char *sg_liveprocess_ping_json(void) {
    @autoreleasepool {
        CFAbsoluteTime startTime = CFAbsoluteTimeGetCurrent();
        BOOL bundleExists = NO;
        BOOL execExists = NO;
        NSDictionary *extInfo = sg_read_liveprocess_info(&bundleExists, &execExists);
        NSString *hostBundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
        NSString *extBundleID = [extInfo[@"CFBundleIdentifier"] isKindOfClass:[NSString class]]
            ? extInfo[@"CFBundleIdentifier"]
            : (hostBundleID.length > 0 ? [hostBundleID stringByAppendingString:@".LiveProcess"] : @"");

        NSDictionary *(^makeResult)(BOOL, int, NSDictionary *, NSString *) =
            ^NSDictionary *(BOOL ok, int pid, NSDictionary *response, NSString *errMsg) {
                long long elapsedMs = (long long)llround((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0);
                if (elapsedMs < 0) elapsedMs = 0;
                return @{
                    @"ok": @(ok),
                    @"pid": @(pid),
                    @"extension_bundle_id": extBundleID ?: @"",
                    @"response": response ? sg_json_safe_value(response, 0) : [NSNull null],
                    @"elapsed_ms": @(elapsedMs),
                    @"error": errMsg ?: [NSNull null],
                    @"launched_native_binary": @NO,
                    @"stage": @"phase3_ready"
                };
            };

#if !defined(SAUGER_LIVE_PROCESS) || !SAUGER_LIVE_PROCESS
        return sg_json_strdup(makeResult(NO, 0, nil, @"当前构建未启用 SAUGER_LIVE_PROCESS。"));
#else
        if (!bundleExists || !execExists) {
            return sg_json_strdup(makeResult(NO, 0, nil, @"应用包内缺少完整的 PlugIns/LiveProcess.appex。"));
        }
        if (extBundleID.length == 0) {
            return sg_json_strdup(makeResult(NO, 0, nil, @"无法确定 LiveProcess.appex 的 Bundle Identifier。"));
        }

        NSError *resolveError = nil;
        id ext = sg_resolve_ns_extension(extBundleID, &resolveError);
        if (!ext) {
            NSString *msg = resolveError.localizedDescription
                ?: @"未能通过 NSExtension 解析到 LiveProcess.appex（请检查宿主与扩展签名及描述文件）。";
            return sg_json_strdup(makeResult(NO, 0, nil, msg));
        }

        sg_prepare_extension_languages(ext);

        SEL beginSel = NSSelectorFromString(@"beginExtensionRequestWithInputItems:completion:");
        if (![ext respondsToSelector:beginSel]) {
            return sg_json_strdup(makeResult(NO, 0, nil, @"当前系统 NSExtension 不支持 beginExtensionRequestWithInputItems:completion:。"));
        }

        SEL setCompletionSel = NSSelectorFromString(@"setRequestCompletionBlock:");
        SEL setCancelSel = NSSelectorFromString(@"setRequestCancellationBlock:");
        SEL setInterruptSel = NSSelectorFromString(@"setRequestInterruptionBlock:");
        SEL pidSel = NSSelectorFromString(@"pidForRequestIdentifier:");
        SEL cancelReqSel = NSSelectorFromString(@"cancelExtensionRequestWithIdentifier:");

        SGLiveProcessPingState *state = [[SGLiveProcessPingState alloc] init];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);

        typedef int (*PidForReqFn)(id, SEL, id);
        typedef void (*CancelReqFn)(id, SEL, id);

        void (^capturePid)(id<NSCopying>) = ^(id<NSCopying> reqID) {
            if (!reqID || ![ext respondsToSelector:pidSel]) {
                return;
            }
            @try {
                int fetchedPid = ((PidForReqFn)objc_msgSend)(ext, pidSel, reqID);
                if (fetchedPid > 0) {
                    @synchronized(state) {
                        if (state.pid <= 0) {
                            state.pid = fetchedPid;
                        }
                    }
                }
            } @catch (NSException *exception) {
                (void)exception;
            }
        };

        void (^finishOnce)(BOOL, NSDictionary *, NSString *) =
            ^(BOOL ok, NSDictionary *response, NSString *errMsg) {
                BOOL shouldSignal = NO;
                @synchronized(state) {
                    if (!state.finished) {
                        state.finished = YES;
                        state.ok = ok;
                        state.response = response;
                        state.errorMessage = errMsg;
                        shouldSignal = YES;
                    }
                }
                if (shouldSignal) {
                    dispatch_semaphore_signal(sem);
                }
            };

        @try {
            if ([ext respondsToSelector:setCompletionSel]) {
                typedef void (*SetCompletionFn)(id, SEL, void (^)(id<NSCopying>, NSArray *));
                ((SetCompletionFn)objc_msgSend)(ext, setCompletionSel, ^(id<NSCopying> reqID, NSArray *items) {
                    if (reqID) {
                        @synchronized(state) {
                            if (!state.requestIdentifier) {
                                state.requestIdentifier = reqID;
                            }
                        }
                    }
                    capturePid(reqID);
                    NSDictionary *replyInfo = nil;
                    for (id item in items) {
                        if ([item isKindOfClass:[NSExtensionItem class]]) {
                            NSDictionary *info = ((NSExtensionItem *)item).userInfo;
                            if ([info isKindOfClass:[NSDictionary class]]) {
                                replyInfo = info;
                                break;
                            }
                        }
                    }
                    if (!replyInfo) {
                        finishOnce(NO, nil, @"LiveProcess 扩展已返回，但未携带 userInfo 响应。");
                        return;
                    }
                    id pidObj = replyInfo[@"pid"];
                    if ([pidObj isKindOfClass:[NSNumber class]]) {
                        int replyPid = [pidObj intValue];
                        @synchronized(state) {
                            if (state.pid <= 0 && replyPid > 0) {
                                state.pid = replyPid;
                            }
                        }
                    }
                    BOOL replyOK = [replyInfo[@"ok"] isKindOfClass:[NSNumber class]] && [replyInfo[@"ok"] boolValue];
                    NSString *stage = [replyInfo[@"stage"] isKindOfClass:[NSString class]] ? replyInfo[@"stage"] : @"";
                    if (replyOK && ([stage isEqualToString:@"phase0_probe"] || [stage isEqualToString:@"phase2_ready"] || [stage isEqualToString:@"phase3_ready"])) {
                        finishOnce(YES, replyInfo, nil);
                    } else {
                        NSString *err = [replyInfo[@"error"] isKindOfClass:[NSString class]]
                            ? replyInfo[@"error"]
                            : @"LiveProcess 扩展返回了非预期的探针结果。";
                        finishOnce(NO, replyInfo, err);
                    }
                });
            }

            if ([ext respondsToSelector:setCancelSel]) {
                typedef void (*SetCancelFn)(id, SEL, void (^)(id<NSCopying>, NSError *));
                ((SetCancelFn)objc_msgSend)(ext, setCancelSel, ^(id<NSCopying> reqID, NSError *err) {
                    capturePid(reqID);
                    finishOnce(NO, nil, err.localizedDescription ?: @"LiveProcess 扩展请求被取消。");
                });
            }

            if ([ext respondsToSelector:setInterruptSel]) {
                typedef void (*SetInterruptFn)(id, SEL, void (^)(id<NSCopying>));
                ((SetInterruptFn)objc_msgSend)(ext, setInterruptSel, ^(id<NSCopying> reqID) {
                    capturePid(reqID);
                    finishOnce(NO, nil, @"LiveProcess 扩展进程中断（可能是权限、签名或内存限制）。");
                });
            }

            NSExtensionItem *inputItem = [[NSExtensionItem alloc] init];
            inputItem.userInfo = @{@"SaugerLiveProcessAction": @"ping"};

            typedef void (*BeginReqFn)(id, SEL, NSArray *, void (^)(id<NSCopying>, NSError *));
            ((BeginReqFn)objc_msgSend)(ext, beginSel, @[inputItem], ^(id<NSCopying> reqID, NSError *err) {
                if (err || !reqID) {
                    finishOnce(NO, nil, err.localizedDescription ?: @"拉起 LiveProcess 扩展失败。");
                    return;
                }
                @synchronized(state) {
                    state.requestIdentifier = reqID;
                }
                capturePid(reqID);
            });
        } @catch (NSException *exception) {
            finishOnce(NO, nil, exception.reason ?: exception.name);
        }

        long timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)));
        if (timedOut != 0) {
            finishOnce(NO, nil, @"等待 LiveProcess 扩展响应超时（8 秒）。");
        }

        id<NSCopying> reqIDToCancel = nil;
        int finalPid = 0;
        BOOL finalOK = NO;
        NSDictionary *finalResponse = nil;
        NSString *finalError = nil;
        @synchronized(state) {
            reqIDToCancel = state.requestIdentifier;
            finalPid = state.pid;
            finalOK = state.ok;
            finalResponse = state.response;
            finalError = state.errorMessage;
        }

        if (reqIDToCancel && [ext respondsToSelector:cancelReqSel]) {
            @try {
                ((CancelReqFn)objc_msgSend)(ext, cancelReqSel, reqIDToCancel);
            } @catch (NSException *exception) {
                (void)exception;
            }
        }
        @try {
            typedef void (*SetNilBlockFn)(id, SEL, id);
            if ([ext respondsToSelector:setCompletionSel]) {
                ((SetNilBlockFn)objc_msgSend)(ext, setCompletionSel, nil);
            }
            if ([ext respondsToSelector:setCancelSel]) {
                ((SetNilBlockFn)objc_msgSend)(ext, setCancelSel, nil);
            }
            if ([ext respondsToSelector:setInterruptSel]) {
                ((SetNilBlockFn)objc_msgSend)(ext, setInterruptSel, nil);
            }
        } @catch (NSException *exception) {
            (void)exception;
        }

        return sg_json_strdup(makeResult(finalOK, finalPid, finalResponse, finalError));
#endif
    }
}

// MARK: - Phase 3 Guest Process Session Host (Single-App MVP)

#if defined(SAUGER_LIVE_PROCESS) && SAUGER_LIVE_PROCESS && TARGET_OS_IOS

static BOOL sg_extract_audit_token(id handle, audit_token_t *tokenOut) {
    if (!handle || !tokenOut) return NO;
    memset(tokenOut, 0, sizeof(audit_token_t));

    SEL auditSel = NSSelectorFromString(@"auditToken");
    if (![handle respondsToSelector:auditSel]) {
        return NO;
    }

    @try {
        NSMethodSignature *sig = [handle methodSignatureForSelector:auditSel];
        if (!sig) return NO;
        const char *retType = sig.methodReturnType;
        if (retType && retType[0] == '@') {
            typedef id (*ObjFn)(id, SEL);
            id wrapper = ((ObjFn)objc_msgSend)(handle, auditSel);
            if (!wrapper) return NO;
            SEL realSel = NSSelectorFromString(@"realToken");
            if ([wrapper respondsToSelector:realSel]) {
                NSMethodSignature *realSig = [wrapper methodSignatureForSelector:realSel];
                if (realSig && realSig.methodReturnLength == sizeof(audit_token_t)) {
                    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:realSig];
                    [inv setTarget:wrapper];
                    [inv setSelector:realSel];
                    [inv invoke];
                    [inv getReturnValue:tokenOut];
                    return YES;
                }
            }
            return NO;
        }
        if (sig.methodReturnLength == sizeof(audit_token_t)) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:handle];
            [inv setSelector:auditSel];
            [inv invoke];
            [inv getReturnValue:tokenOut];
            return YES;
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    return NO;
}

static id sg_register_fb_process(audit_token_t auditToken, NSError **errorOut) {
    if (errorOut) *errorOut = nil;
    Class fbPMClass = NSClassFromString(@"FBProcessManager");
    if (!fbPMClass) {
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"SaugerGuestHost"
                                            code:3001
                                        userInfo:@{NSLocalizedDescriptionKey: @"无法加载 FrontBoard.framework 中的 FBProcessManager。"}];
        }
        return nil;
    }

    SEL sharedSel = NSSelectorFromString(@"sharedInstance");
    if (![fbPMClass respondsToSelector:sharedSel]) {
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"SaugerGuestHost"
                                            code:3002
                                        userInfo:@{NSLocalizedDescriptionKey: @"FBProcessManager 缺少 sharedInstance 接口。"}];
        }
        return nil;
    }

    typedef id (*SharedFn)(id, SEL);
    id pm = ((SharedFn)objc_msgSend)(fbPMClass, sharedSel);
    if (!pm) {
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"SaugerGuestHost"
                                            code:3003
                                        userInfo:@{NSLocalizedDescriptionKey: @"FBProcessManager.sharedInstance 返回空对象。"}];
        }
        return nil;
    }

    SEL regSel = NSSelectorFromString(@"registerProcessForAuditToken:");
    if (![pm respondsToSelector:regSel]) {
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"SaugerGuestHost"
                                            code:3004
                                        userInfo:@{NSLocalizedDescriptionKey: @"当前系统 FBProcessManager 缺少 registerProcessForAuditToken: 接口。"}];
        }
        return nil;
    }

    @try {
        typedef id (*RegFn)(id, SEL, audit_token_t);
        id proc = ((RegFn)objc_msgSend)(pm, regSel, auditToken);
        if (!proc && errorOut) {
            *errorOut = [NSError errorWithDomain:@"SaugerGuestHost"
                                            code:3005
                                        userInfo:@{NSLocalizedDescriptionKey: @"FBProcessManager 注册 Guest 进程返回空对象。"}];
        }
        return proc;
    } @catch (NSException *exception) {
        if (errorOut) {
            *errorOut = [NSError errorWithDomain:@"SaugerGuestHost"
                                            code:3006
                                        userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"注册 FBProcess 时出现异常：%@",
                                                                               exception.reason ?: exception.name]}];
        }
        return nil;
    }
}

static int sg_extract_fb_exit_code(id fbProcess) {
    if (!fbProcess) return 0;
    @try {
        SEL exitCtxSel = NSSelectorFromString(@"exitContext");
        if (![fbProcess respondsToSelector:exitCtxSel]) return 0;
        typedef id (*ObjFn)(id, SEL);
        id exitCtx = ((ObjFn)objc_msgSend)(fbProcess, exitCtxSel);
        if (!exitCtx) return 0;
        SEL statusSel = NSSelectorFromString(@"exitStatus");
        if ([exitCtx respondsToSelector:statusSel]) {
            typedef int (*IntFn)(id, SEL);
            return ((IntFn)objc_msgSend)(exitCtx, statusSel);
        }
        SEL underlyingSel = NSSelectorFromString(@"underlyingContext");
        if ([exitCtx respondsToSelector:underlyingSel]) {
            id underlying = ((ObjFn)objc_msgSend)(exitCtx, underlyingSel);
            SEL codeSel = NSSelectorFromString(@"status");
            if (underlying && [underlying respondsToSelector:codeSel]) {
                id st = ((ObjFn)objc_msgSend)(underlying, codeSel);
                SEL codeValSel = NSSelectorFromString(@"code");
                if (st && [st respondsToSelector:codeValSel]) {
                    typedef long long (*LLFn)(id, SEL);
                    return (int)((LLFn)objc_msgSend)(st, codeValSel);
                }
            }
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    return 0;
}

@class SGGuestProcessSession;

@interface SGFBProcessObserver : NSObject
@property (nonatomic, weak) SGGuestProcessSession *session;
@end

@interface SGGuestProcessSession : NSObject
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, assign) pid_t pid;
@property (nonatomic, strong) id extensionObj;
@property (nonatomic, strong) id<NSCopying> requestIdentifier;
@property (nonatomic, strong) id rbsProcessHandle;
@property (nonatomic, strong) id fbProcess;
@property (nonatomic, strong) id processIdentity;
@property (nonatomic, strong) SGFBProcessObserver *fbObserver;
@property (nonatomic, strong) SGGuestSceneHostViewController *sceneHostVC;
@property (nonatomic, copy) NSString *bundlePath;
@property (nonatomic, copy) NSString *executablePath;
@property (nonatomic, copy) NSString *dataContainerPath;
@property (nonatomic, copy) NSString *logFilePath;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL exitNotified;
@property (nonatomic, assign) BOOL terminating;
@property (nonatomic, assign) sg_guest_exit_callback_t exitCallback;
@property (nonatomic, assign) void *exitContext;

- (void)notifyExitWithCode:(int)code reason:(NSString *)reason;
- (void)terminate;
- (void)suspend;
- (void)resume;
@end

@implementation SGFBProcessObserver
- (void)processDidExit:(id)process {
    int code = sg_extract_fb_exit_code(process);
    [self.session notifyExitWithCode:code reason:@"Guest 进程已退出（FBProcessObserver）"];
}
@end

static NSObject *sg_active_session_lock(void) {
    static NSObject *lockObj = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lockObj = [[NSObject alloc] init];
    });
    return lockObj;
}

static SGGuestProcessSession *gActiveGuestSession = nil;

@implementation SGGuestProcessSession

- (void)notifyExitWithCode:(int)code reason:(NSString *)reason {
    sg_guest_exit_callback_t cb = NULL;
    void *ctx = NULL;
    NSString *sid = nil;
    SGGuestSceneHostViewController *vc = nil;

    @synchronized(self) {
        if (self.exitNotified) {
            return;
        }
        self.exitNotified = YES;
        self.running = NO;
        cb = self.exitCallback;
        ctx = self.exitContext;
        sid = self.sessionID;
        vc = self.sceneHostVC;
    }

    if (vc) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [vc invalidate];
        });
    }

    @synchronized(sg_active_session_lock()) {
        if (gActiveGuestSession == self) {
            gActiveGuestSession = nil;
        }
    }

    if (cb) {
        const char *sidC = sid.UTF8String ?: "";
        const char *reasonC = reason.UTF8String ?: "";
        cb(sidC, code, reasonC, ctx);
    }
}

- (void)detachObserversAndExtensionBlocks {
    id proc = self.fbProcess;
    SGFBProcessObserver *obs = self.fbObserver;
    if (proc && obs) {
        SEL removeSel = NSSelectorFromString(@"removeObserver:");
        if ([proc respondsToSelector:removeSel]) {
            @try {
                typedef void (*RemoveObsFn)(id, SEL, id);
                ((RemoveObsFn)objc_msgSend)(proc, removeSel, obs);
            } @catch (NSException *exception) {
                (void)exception;
            }
        }
    }
    self.fbObserver = nil;

    id ext = self.extensionObj;
    if (ext) {
        SEL setComp = NSSelectorFromString(@"setRequestCompletionBlock:");
        SEL setCanc = NSSelectorFromString(@"setRequestCancellationBlock:");
        SEL setIntr = NSSelectorFromString(@"setRequestInterruptionBlock:");
        typedef void (*SetNilFn)(id, SEL, id);
        @try {
            if ([ext respondsToSelector:setComp]) ((SetNilFn)objc_msgSend)(ext, setComp, nil);
            if ([ext respondsToSelector:setCanc]) ((SetNilFn)objc_msgSend)(ext, setCanc, nil);
            if ([ext respondsToSelector:setIntr]) ((SetNilFn)objc_msgSend)(ext, setIntr, nil);
        } @catch (NSException *exception) {
            (void)exception;
        }
    }
}

- (void)terminate {
    id ext = nil;
    id<NSCopying> reqID = nil;
    SGGuestSceneHostViewController *vc = nil;

    @synchronized(self) {
        if (self.terminating) {
            return;
        }
        self.terminating = YES;
        self.running = NO;
        ext = self.extensionObj;
        reqID = self.requestIdentifier;
        vc = self.sceneHostVC;
        self.sceneHostVC = nil;
    }

    @synchronized(sg_active_session_lock()) {
        if (gActiveGuestSession == self) {
            gActiveGuestSession = nil;
        }
    }

    if (vc) {
        if ([NSThread isMainThread]) {
            [vc invalidate];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                [vc invalidate];
            });
        }
    }

    [self detachObserversAndExtensionBlocks];

    SEL killSel = NSSelectorFromString(@"_kill:");
    SEL cancelSel = NSSelectorFromString(@"cancelExtensionRequestWithIdentifier:");

    if (ext && [ext respondsToSelector:killSel]) {
        @try {
            typedef void (*KillFn)(id, SEL, int);
            ((KillFn)objc_msgSend)(ext, killSel, SIGTERM);
        } @catch (NSException *exception) {
            (void)exception;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @try {
                if ([ext respondsToSelector:killSel]) {
                    typedef void (*KillFn)(id, SEL, int);
                    ((KillFn)objc_msgSend)(ext, killSel, SIGKILL);
                }
                if (reqID && [ext respondsToSelector:cancelSel]) {
                    typedef void (*CancelFn)(id, SEL, id);
                    ((CancelFn)objc_msgSend)(ext, cancelSel, reqID);
                }
            } @catch (NSException *exception) {
                (void)exception;
            }
        });
    } else if (ext && reqID && [ext respondsToSelector:cancelSel]) {
        @try {
            typedef void (*CancelFn)(id, SEL, id);
            ((CancelFn)objc_msgSend)(ext, cancelSel, reqID);
        } @catch (NSException *exception) {
            (void)exception;
        }
    }

    [self notifyExitWithCode:0 reason:@"已按用户请求停止 Guest 进程"];
}

- (void)suspend {
    SGGuestSceneHostViewController *vc = nil;
    @synchronized(self) { vc = self.sceneHostVC; }
    if (!vc) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [vc setSceneForeground:NO];
    });
}

- (void)resume {
    SGGuestSceneHostViewController *vc = nil;
    @synchronized(self) { vc = self.sceneHostVC; }
    if (!vc) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [vc setSceneForeground:YES];
    });
}

@end

static BOOL sg_issue_guest_sandbox_token(SGSandboxExtensionIssueFileFn issueFn,
                                         NSString *extensionClass,
                                         NSString *path,
                                         NSString *failureMessage,
                                         NSMutableSet<NSString *> *issuedPaths,
                                         NSMutableArray<NSString *> *tokens,
                                         NSString **errorOut) {
    if (!issueFn || extensionClass.length == 0 || path.length == 0) {
        if (errorOut) *errorOut = failureMessage;
        return NO;
    }
    NSString *standardizedPath = path.stringByStandardizingPath;
    if (standardizedPath.length == 0) {
        if (errorOut) *errorOut = failureMessage;
        return NO;
    }
    if ([issuedPaths containsObject:standardizedPath]) {
        return YES;
    }

    char *rawToken = issueFn(extensionClass.UTF8String, path.fileSystemRepresentation, 0);
    if (!rawToken) {
        if (errorOut) *errorOut = failureMessage;
        return NO;
    }
    NSString *tokenString = [NSString stringWithUTF8String:rawToken];
    free(rawToken);
    if (tokenString.length == 0) {
        if (errorOut) *errorOut = failureMessage;
        return NO;
    }
    [issuedPaths addObject:standardizedPath];
    [tokens addObject:tokenString];
    return YES;
}

static NSArray<NSString *> *sg_issue_guest_sandbox_tokens(NSString *bundlePath,
                                                          NSString *dataContainerPath,
                                                          NSString *logFilePath,
                                                          NSString **errorOut) {
    if (errorOut) *errorOut = nil;
    SGSandboxExtensionIssueFileFn issueFn = sg_resolve_sandbox_issue_file();
    if (!issueFn) {
        if (errorOut) *errorOut = @"无法在当前系统解析 sandbox_extension_issue_file 符号。";
        return nil;
    }
    if (bundlePath.length == 0 || dataContainerPath.length == 0) {
        if (errorOut) *errorOut = @"Guest 运行目录或数据目录为空，无法签发沙盒令牌。";
        return nil;
    }

    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    NSMutableSet<NSString *> *issuedPaths = [NSMutableSet set];
    NSString *readWriteClass = @"com.apple.app-sandbox.read-write";

    /* The jitless dyld mmap path temporarily renames the Guest executable into
     * the extension's permitted container (rename -> __mmap -> rename back),
     * so the Guest Bundle must be read-write rather than read-only. */
    if (!sg_issue_guest_sandbox_token(issueFn, readWriteClass, bundlePath,
                                      @"签发 Guest Bundle 读写沙盒令牌失败。",
                                      issuedPaths, tokens, errorOut)) {
        return nil;
    }

    /* The bundle parent (Runtime/Bundle) is issued read-write when needed so
     * directory-level operations remain permitted; exact duplicate paths are
     * skipped by issuedPaths. */
    NSString *bundleParent = bundlePath.stringByDeletingLastPathComponent;
    if (bundleParent.length > 0 && ![bundleParent isEqualToString:@"/"]) {
        if (!sg_issue_guest_sandbox_token(issueFn, readWriteClass, bundleParent,
                                          @"签发 Guest Bundle 父目录读写沙盒令牌失败。",
                                          issuedPaths, tokens, errorOut)) {
            return nil;
        }
    }

    if (!sg_issue_guest_sandbox_token(issueFn, readWriteClass, dataContainerPath,
                                      @"签发 Guest Data 读写沙盒令牌失败。",
                                      issuedPaths, tokens, errorOut)) {
        return nil;
    }

    if (logFilePath.length > 0) {
        NSString *logDir = [logFilePath stringByDeletingLastPathComponent];
        NSString *stdData = [dataContainerPath stringByStandardizingPath];
        NSString *stdLogDir = [logDir stringByStandardizingPath];
        if (stdLogDir.length > 0 && ![stdLogDir hasPrefix:stdData]) {
            if (!sg_issue_guest_sandbox_token(issueFn, readWriteClass, stdLogDir,
                                              @"签发 Guest 日志目录读写沙盒令牌失败。",
                                              issuedPaths, tokens, errorOut)) {
                return nil;
            }
        }
    }

    return [tokens copy];
}

#endif

char *sg_guest_launch_json(const char *request_json,
                           sg_guest_exit_callback_t exit_cb,
                           void *exit_ctx) {
    @autoreleasepool {
#if !defined(SAUGER_LIVE_PROCESS) || !SAUGER_LIVE_PROCESS || !TARGET_OS_IOS
        (void)request_json;
        (void)exit_cb;
        (void)exit_ctx;
        return sg_json_strdup(@{
            @"ok": @NO,
            @"stage": @"disabled",
            @"scene_activated": @NO,
            @"launched_native_binary": @NO,
            @"error": @"当前构建未启用 SAUGER_LIVE_PROCESS 或不处于 iOS 环境。"
        });
#else
        if (!request_json || !request_json[0]) {
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"invalid_request",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": @"启动请求 JSON 为空。"
            });
        }

        NSError *jsonErr = nil;
        NSData *reqData = [NSData dataWithBytes:request_json length:strlen(request_json)];
        id rawObj = [NSJSONSerialization JSONObjectWithData:reqData options:0 error:&jsonErr];
        if (![rawObj isKindOfClass:[NSDictionary class]] || jsonErr) {
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"invalid_request",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": @"无法解析 Guest 启动请求 JSON。"
            });
        }
        NSDictionary *req = (NSDictionary *)rawObj;
        NSString *executablePath = [req[@"executablePath"] isKindOfClass:[NSString class]] ? req[@"executablePath"] : @"";
        NSString *bundlePath = [req[@"bundlePath"] isKindOfClass:[NSString class]] ? req[@"bundlePath"] : @"";
        NSString *dataContainerPath = [req[@"dataContainerPath"] isKindOfClass:[NSString class]] ? req[@"dataContainerPath"] : @"";
        NSString *logFilePath = [req[@"logFilePath"] isKindOfClass:[NSString class]] ? req[@"logFilePath"] : @"";
        NSDictionary *environment = [req[@"environment"] isKindOfClass:[NSDictionary class]] ? req[@"environment"] : nil;
        NSArray *arguments = [req[@"arguments"] isKindOfClass:[NSArray class]] ? req[@"arguments"] : nil;

        if (executablePath.length == 0 || bundlePath.length == 0 || dataContainerPath.length == 0) {
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"invalid_request",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": @"启动参数不完整（缺少 executablePath、bundlePath 或 dataContainerPath）。"
            });
        }

        // Single-app MVP: cleanly terminate any existing active session first.
        SGGuestProcessSession *previous = nil;
        @synchronized(sg_active_session_lock()) {
            previous = gActiveGuestSession;
        }
        if (previous) {
            [previous terminate];
        }

        // 1. Verify LiveProcess.appex exists and resolve NSExtension.
        BOOL bundleExists = NO;
        BOOL execExists = NO;
        NSDictionary *extInfo = sg_read_liveprocess_info(&bundleExists, &execExists);
        if (!bundleExists || !execExists) {
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": @"应用包内缺少完整的 PlugIns/LiveProcess.appex。"
            });
        }

        NSString *hostBundleID = NSBundle.mainBundle.bundleIdentifier ?: @"";
        NSString *extBundleID = [extInfo[@"CFBundleIdentifier"] isKindOfClass:[NSString class]]
            ? extInfo[@"CFBundleIdentifier"]
            : (hostBundleID.length > 0 ? [hostBundleID stringByAppendingString:@".LiveProcess"] : @"");

        NSError *resolveError = nil;
        id ext = sg_resolve_ns_extension(extBundleID, &resolveError);
        if (!ext) {
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": resolveError.localizedDescription ?: @"无法通过 NSExtension 解析 LiveProcess.appex。"
            });
        }

        sg_prepare_extension_languages(ext);

        // 2. Issue read-write sandbox extension tokens for Guest Bundle, its parent, Data and logs.
        NSString *tokenError = nil;
        NSArray<NSString *> *sandboxTokens = sg_issue_guest_sandbox_tokens(bundlePath, dataContainerPath, logFilePath, &tokenError);
        if (!sandboxTokens) {
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": tokenError ?: @"签发沙盒扩展令牌失败。"
            });
        }

        // 3. Construct NSExtensionItem userInfo matching LiveProcess/main.m contract.
        NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
        userInfo[@"SaugerLiveProcessAction"] = @"launch";
        userInfo[@"executablePath"] = executablePath;
        userInfo[@"bundlePath"] = bundlePath;
        userInfo[@"dataContainerPath"] = dataContainerPath;
        userInfo[@"sandboxTokens"] = sandboxTokens;
        if (logFilePath.length > 0) {
            userInfo[@"logFilePath"] = logFilePath;
        }
        if (environment) {
            userInfo[@"environment"] = environment;
        }
        if (arguments) {
            userInfo[@"arguments"] = arguments;
        }

        SEL beginSel = NSSelectorFromString(@"beginExtensionRequestWithInputItems:completion:");
        SEL pidSel = NSSelectorFromString(@"pidForRequestIdentifier:");
        SEL setCancelSel = NSSelectorFromString(@"setRequestCancellationBlock:");
        SEL setInterruptSel = NSSelectorFromString(@"setRequestInterruptionBlock:");

        if (![ext respondsToSelector:beginSel] || ![ext respondsToSelector:pidSel]) {
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": @"当前 iOS 系统 NSExtension 缺少扩展拉起或 PID 查询接口。"
            });
        }

        NSString *sessionID = [[NSUUID UUID].UUIDString lowercaseString];
        SGGuestProcessSession *session = [[SGGuestProcessSession alloc] init];
        session.sessionID = sessionID;
        session.extensionObj = ext;
        session.bundlePath = bundlePath;
        session.executablePath = executablePath;
        session.dataContainerPath = dataContainerPath;
        session.logFilePath = logFilePath;
        session.exitCallback = exit_cb;
        session.exitContext = exit_ctx;

        __weak SGGuestProcessSession *weakSession = session;
        @try {
            if ([ext respondsToSelector:setCancelSel]) {
                typedef void (*SetCancelFn)(id, SEL, void (^)(id<NSCopying>, NSError *));
                ((SetCancelFn)objc_msgSend)(ext, setCancelSel, ^(id<NSCopying> reqID, NSError *err) {
                    (void)reqID;
                    [weakSession notifyExitWithCode:-1 reason:err.localizedDescription ?: @"LiveProcess 扩展请求被系统取消"];
                });
            }
            if ([ext respondsToSelector:setInterruptSel]) {
                typedef void (*SetInterruptFn)(id, SEL, void (^)(id<NSCopying>));
                ((SetInterruptFn)objc_msgSend)(ext, setInterruptSel, ^(id<NSCopying> reqID) {
                    (void)reqID;
                    [weakSession notifyExitWithCode:-2 reason:@"LiveProcess 扩展进程异常中断（可能是签名、权限或崩溃）"];
                });
            }
        } @catch (NSException *exception) {
            (void)exception;
        }

        // 4. Spawn LiveProcess.appex.
        dispatch_semaphore_t spawnSem = dispatch_semaphore_create(0);
        __block id<NSCopying> spawnedReqID = nil;
        __block NSError *spawnErr = nil;

        NSExtensionItem *item = [[NSExtensionItem alloc] init];
        item.userInfo = userInfo;

        @try {
            typedef void (*BeginReqFn)(id, SEL, NSArray *, void (^)(id<NSCopying>, NSError *));
            ((BeginReqFn)objc_msgSend)(ext, beginSel, @[item], ^(id<NSCopying> reqID, NSError *err) {
                spawnedReqID = reqID;
                spawnErr = err;
                dispatch_semaphore_signal(spawnSem);
            });
        } @catch (NSException *exception) {
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": [NSString stringWithFormat:@"拉起 LiveProcess 扩展时抛出异常：%@",
                           exception.reason ?: exception.name]
            });
        }

        long timedOut = dispatch_semaphore_wait(spawnSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)));
        if (timedOut != 0 || spawnErr || !spawnedReqID) {
            NSString *msg = timedOut != 0
                ? @"拉起 LiveProcess 扩展超时（10 秒）。"
                : (spawnErr.localizedDescription ?: @"拉起 LiveProcess 扩展失败，未返回请求标识。");
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": msg
            });
        }

        session.requestIdentifier = spawnedReqID;

        typedef int (*PidForReqFn)(id, SEL, id);
        pid_t guestPID = 0;
        @try {
            guestPID = (pid_t)((PidForReqFn)objc_msgSend)(ext, pidSel, spawnedReqID);
        } @catch (NSException *exception) {
            (void)exception;
        }
        if (guestPID <= 0) {
            [session terminate];
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": @"LiveProcess 扩展已启动，但未能获取有效的子进程 PID。"
            });
        }
        session.pid = guestPID;

        // 5. Resolve RBSProcessHandle -> auditToken (verify at.val[5] == pid) -> FBProcess.
        sg_load_host_private_frameworks();

        Class rbsPredicateClass = NSClassFromString(@"RBSProcessPredicate");
        Class rbsHandleClass = NSClassFromString(@"RBSProcessHandle");
        if (!rbsPredicateClass || !rbsHandleClass) {
            [session terminate];
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": @"无法加载 RunningBoardServices（缺少 RBSProcessPredicate 或 RBSProcessHandle）。"
            });
        }

        id predicate = nil;
        SEL predByIdSel = NSSelectorFromString(@"predicateMatchingIdentifier:");
        if ([rbsPredicateClass respondsToSelector:predByIdSel]) {
            typedef id (*PredFn)(id, SEL, id);
            @try {
                predicate = ((PredFn)objc_msgSend)(rbsPredicateClass, predByIdSel, @(guestPID));
            } @catch (NSException *exception) {
                (void)exception;
            }
        }
        if (!predicate) {
            Class rbsIdentClass = NSClassFromString(@"RBSProcessIdentifier");
            SEL idWithPidSel = NSSelectorFromString(@"identifierWithPid:");
            if (rbsIdentClass && [rbsIdentClass respondsToSelector:idWithPidSel] && [rbsPredicateClass respondsToSelector:predByIdSel]) {
                typedef id (*IdPidFn)(id, SEL, pid_t);
                typedef id (*PredFn)(id, SEL, id);
                id ident = ((IdPidFn)objc_msgSend)(rbsIdentClass, idWithPidSel, guestPID);
                if (ident) {
                    predicate = ((PredFn)objc_msgSend)(rbsPredicateClass, predByIdSel, ident);
                }
            }
        }

        NSError *rbsErr = nil;
        id rbsHandle = nil;
        SEL handleForPredSel = NSSelectorFromString(@"handleForPredicate:error:");
        if (predicate && [rbsHandleClass respondsToSelector:handleForPredSel]) {
            typedef id (*HandleFn)(id, SEL, id, NSError **);
            @try {
                rbsHandle = ((HandleFn)objc_msgSend)(rbsHandleClass, handleForPredSel, predicate, &rbsErr);
            } @catch (NSException *exception) {
                rbsErr = [NSError errorWithDomain:@"SaugerGuestHost"
                                             code:3010
                                         userInfo:@{NSLocalizedDescriptionKey: exception.reason ?: exception.name}];
            }
        }

        if (!rbsHandle) {
            [session terminate];
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": [NSString stringWithFormat:@"未能通过 RBSProcessHandle 定位 Guest 进程 PID %d（%@）。",
                           (int)guestPID, rbsErr.localizedDescription ?: @"进程句柄不可用"]
            });
        }
        session.rbsProcessHandle = rbsHandle;

        audit_token_t auditToken;
        if (!sg_extract_audit_token(rbsHandle, &auditToken)) {
            [session terminate];
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": @"无法从 RBSProcessHandle 读取 Guest 进程 auditToken。"
            });
        }

        if ((pid_t)auditToken.val[5] != guestPID) {
            [session terminate];
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": [NSString stringWithFormat:@"Guest auditToken 校验失败（val[5]=%u ≠ pid=%d）。",
                           auditToken.val[5], (int)guestPID]
            });
        }

        NSError *fbErr = nil;
        id fbProcess = sg_register_fb_process(auditToken, &fbErr);
        if (!fbProcess) {
            [session terminate];
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"spawning_extension",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": fbErr.localizedDescription ?: @"FBProcessManager 注册 Guest 进程失败。"
            });
        }
        session.fbProcess = fbProcess;

        id procIdentity = nil;
        SEL identitySel = NSSelectorFromString(@"identity");
        typedef id (*ObjFn)(id, SEL);
        if ([fbProcess respondsToSelector:identitySel]) {
            procIdentity = ((ObjFn)objc_msgSend)(fbProcess, identitySel);
        }
        if (!procIdentity && [rbsHandle respondsToSelector:identitySel]) {
            procIdentity = ((ObjFn)objc_msgSend)(rbsHandle, identitySel);
        }
        if (!procIdentity) {
            [session terminate];
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"activating_scene",
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"error": @"无法获取 Guest 进程的 RBSProcessIdentity，不能创建场景宿主。"
            });
        }
        session.processIdentity = procIdentity;

        // Register FBProcess exit observer.
        SGFBProcessObserver *observer = [[SGFBProcessObserver alloc] init];
        observer.session = session;
        session.fbObserver = observer;
        SEL addObsSel = NSSelectorFromString(@"addObserver:");
        if ([fbProcess respondsToSelector:addObsSel]) {
            @try {
                typedef void (*AddObsFn)(id, SEL, id);
                ((AddObsFn)objc_msgSend)(fbProcess, addObsSel, observer);
            } @catch (NSException *exception) {
                (void)exception;
            }
        }

        // 6. Create and activate SGGuestSceneHostViewController on the main thread.
        __block SGGuestSceneHostViewController *sceneVC = nil;
        __block BOOL sceneActivated = NO;
        __block NSError *sceneErr = nil;
        __block NSString *iosBranch = @"unknown";

        void (^activateSceneBlock)(void) = ^{
            SGGuestSceneHostViewController *vc =
                [[SGGuestSceneHostViewController alloc] initWithSessionID:sessionID
                                                                 guestPID:guestPID
                                                          processIdentity:procIdentity
                                                                fbProcess:fbProcess];
            NSError *err = nil;
            BOOL ok = [vc activateSceneWithError:&err];
            sceneVC = vc;
            sceneActivated = ok;
            sceneErr = err;
            iosBranch = vc.iosHostingBranch ?: @"unknown";
        };

        if ([NSThread isMainThread]) {
            activateSceneBlock();
        } else {
            dispatch_sync(dispatch_get_main_queue(), activateSceneBlock);
        }

        if (!sceneActivated || !sceneVC) {
            [session terminate];
            return sg_json_strdup(@{
                @"ok": @NO,
                @"stage": @"activating_scene",
                @"pid": @((int)guestPID),
                @"scene_activated": @NO,
                @"launched_native_binary": @NO,
                @"ios_branch": iosBranch,
                @"error": sceneErr.localizedDescription ?: @"激活 Guest 原生 FBScene 失败。"
            });
        }

        session.sceneHostVC = sceneVC;
        session.running = YES;

        @synchronized(sg_active_session_lock()) {
            gActiveGuestSession = session;
        }

        return sg_json_strdup(@{
            @"ok": @YES,
            @"stage": @"running",
            @"session_id": sessionID,
            @"pid": @((int)guestPID),
            @"scene_activated": @YES,
            @"launched_native_binary": @YES,
            @"ios_branch": iosBranch
        });
#endif
    }
}

void *sg_guest_copy_scene_view_controller(const char *session_id) {
#if defined(SAUGER_LIVE_PROCESS) && SAUGER_LIVE_PROCESS && TARGET_OS_IOS
    @autoreleasepool {
        NSString *targetID = (session_id && session_id[0]) ? [NSString stringWithUTF8String:session_id] : nil;
        SGGuestSceneHostViewController *vc = nil;
        @synchronized(sg_active_session_lock()) {
            if (gActiveGuestSession &&
                (!targetID || [gActiveGuestSession.sessionID isEqualToString:targetID])) {
                vc = gActiveGuestSession.sceneHostVC;
            }
        }
        return vc ? (void *)CFBridgingRetain(vc) : NULL;
    }
#else
    (void)session_id;
    return NULL;
#endif
}

int sg_guest_set_foreground(const char *session_id, int foreground) {
#if defined(SAUGER_LIVE_PROCESS) && SAUGER_LIVE_PROCESS && TARGET_OS_IOS
    @autoreleasepool {
        NSString *targetID = (session_id && session_id[0]) ? [NSString stringWithUTF8String:session_id] : nil;
        SGGuestProcessSession *session = nil;
        @synchronized(sg_active_session_lock()) {
            if (gActiveGuestSession &&
                (!targetID || [gActiveGuestSession.sessionID isEqualToString:targetID])) {
                session = gActiveGuestSession;
            }
        }
        if (!session) return 0;
        if (foreground) {
            [session resume];
        } else {
            [session suspend];
        }
        return 1;
    }
#else
    (void)session_id;
    (void)foreground;
    return 0;
#endif
}

void sg_guest_terminate(const char *session_id) {
#if defined(SAUGER_LIVE_PROCESS) && SAUGER_LIVE_PROCESS && TARGET_OS_IOS
    @autoreleasepool {
        NSString *targetID = (session_id && session_id[0]) ? [NSString stringWithUTF8String:session_id] : nil;
        SGGuestProcessSession *session = nil;
        @synchronized(sg_active_session_lock()) {
            if (gActiveGuestSession &&
                (!targetID || [gActiveGuestSession.sessionID isEqualToString:targetID])) {
                session = gActiveGuestSession;
            }
        }
        if (session) {
            [session terminate];
        }
    }
#else
    (void)session_id;
#endif
}

int sg_guest_is_running(const char *session_id) {
#if defined(SAUGER_LIVE_PROCESS) && SAUGER_LIVE_PROCESS && TARGET_OS_IOS
    @autoreleasepool {
        NSString *targetID = (session_id && session_id[0]) ? [NSString stringWithUTF8String:session_id] : nil;
        @synchronized(sg_active_session_lock()) {
            if (gActiveGuestSession && gActiveGuestSession.running &&
                (!targetID || [gActiveGuestSession.sessionID isEqualToString:targetID])) {
                return 1;
            }
        }
        return 0;
    }
#else
    (void)session_id;
    return 0;
#endif
}
