/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Host-side runtime-loaded compiler bridge for Sauger Stage 4 (native_dylib).
 * Uses strictly public system headers; never links compiler frameworks at build
 * time and resolves all C symbols and Objective-C classes/selectors dynamically
 * via dlopen, dlsym, NSClassFromString, respondsToSelector:, and typed
 * objc_msgSend function pointers.
 */

#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>

#if __has_include("LiveContainerBridge.h")
#import "LiveContainerBridge.h"
#else
#import "include/LiveContainerBridge.h"
#endif

typedef uint8_t SGCompilerJobType;
enum {
    kSGCompilerJobTypeCompiler = 0,
    kSGCompilerJobTypeDriver = 1,
    kSGCompilerJobTypeSwiftCompiler = 2,
    kSGCompilerJobTypeSwiftDriver = 3,
    kSGCompilerJobTypeLinker = 4,
    kSGCompilerJobTypeUnknown = 5,
};

typedef struct {
    Boolean isValid;
    CFIndex line;
    CFIndex column;
} SGCompilerSourceLocation;

typedef CFTypeID (*SGCCJobGetTypeIDFn)(void);
typedef Boolean (*SGCCJobExecuteJobFn)(const void *jobRef, CFArrayRef *outDiagnostics, CFStringRef *outMainSource);

typedef id (*SGEngineSwiftFn)(id, SEL, NSArray *, NSArray *, NSArray *);
typedef id (*SGEngineClangFn)(id, SEL, NSArray *, NSArray *);
typedef id (*SGJobCreateFn)(id, SEL, SGCompilerJobType, NSArray *);
typedef id (*SGPhaseCreateFn)(id, SEL, NSArray *, SGCompilerJobType, BOOL);
typedef id (*SGObjGetterFn)(id, SEL);
typedef uint8_t (*SGUInt8GetterFn)(id, SEL);

static pthread_mutex_t gDynamicCompilerLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL gDynamicCompilerLoaded = NO;
static SGCCJobGetTypeIDFn gCCJobGetTypeIDFn = NULL;
static SGCCJobExecuteJobFn gCCJobExecuteJobFn = NULL;
static Class gMDKPhaseEngineClass = Nil;
static Class gMDKPhaseClass = Nil;
static Class gMDKJobClass = Nil;

static void sg_set_error_out(char **errorOut, NSString *message) {
    if (!errorOut) {
        return;
    }
    const char *utf8 = message.UTF8String;
    *errorOut = strdup(utf8 ? utf8 : "未知动态编译器错误");
}

static NSDictionary *sg_compiler_failure(NSString *stage, NSString *reason) {
    return @{
        @"stage": stage ?: @"DynamicCompilerBridge",
        @"ok": @NO,
        @"diagnostics": reason ?: @"未知错误",
    };
}

static char *sg_compiler_json_strdup(NSDictionary *payload) {
    @try {
        NSError *error = nil;
        NSData *encoded = [NSJSONSerialization dataWithJSONObject:payload ?: @{} options:0 error:&error];
        if (encoded && !error) {
            return strndup((const char *)encoded.bytes, encoded.length);
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    return strdup("{\"ok\":false,\"stage\":\"DynamicCompilerBridge\",\"diagnostics\":\"JSON 编码失败\"}");
}

static BOOL sg_verify_compiler_abi_locked(NSString **errorMessageOut) {
    SGCCJobGetTypeIDFn getTypeID = (SGCCJobGetTypeIDFn)dlsym(RTLD_DEFAULT, "CCJobGetTypeID");
    if (!getTypeID) {
        if (errorMessageOut) *errorMessageOut = @"已加载动态库但未找到符号 CCJobGetTypeID。";
        return NO;
    }
    SGCCJobExecuteJobFn executeJob = (SGCCJobExecuteJobFn)dlsym(RTLD_DEFAULT, "CCJobExecuteJob");
    if (!executeJob) {
        if (errorMessageOut) *errorMessageOut = @"已加载动态库但未找到符号 CCJobExecuteJob。";
        return NO;
    }

    Class engineClass = NSClassFromString(@"MDKPhaseEngine");
    Class phaseClass = NSClassFromString(@"MDKPhase");
    Class jobClass = NSClassFromString(@"MDKJob");
    if (!engineClass || !phaseClass || !jobClass) {
        if (errorMessageOut) {
            *errorMessageOut = [NSString stringWithFormat:
                @"动态库缺少必需 Objective-C 类（MDKPhaseEngine=%@ MDKPhase=%@ MDKJob=%@）。",
                engineClass ? @"OK" : @"缺失",
                phaseClass ? @"OK" : @"缺失",
                jobClass ? @"OK" : @"缺失"];
        }
        return NO;
    }

    SEL swiftEngineSel = NSSelectorFromString(@"engineWithSwiftFlags:withOtherClangFlags:withOtherLinkerFlags:");
    SEL clangEngineSel = NSSelectorFromString(@"engineWithClangFlags:withOtherLinkerFlags:");
    SEL genPhasesSel = NSSelectorFromString(@"generatePhases");
    SEL phaseWithJobsSel = NSSelectorFromString(@"phaseWithJobs:withJobType:withMultithreadingSupport:");
    SEL phaseTypeSel = NSSelectorFromString(@"type");
    SEL phaseJobsSel = NSSelectorFromString(@"jobs");
    SEL jobWithTypeSel = NSSelectorFromString(@"jobWithType:withArguments:");
    SEL jobArgsSel = NSSelectorFromString(@"arguments");

    BOOL selectorsOK =
        [engineClass respondsToSelector:swiftEngineSel] &&
        [engineClass respondsToSelector:clangEngineSel] &&
        [engineClass instancesRespondToSelector:genPhasesSel] &&
        [phaseClass respondsToSelector:phaseWithJobsSel] &&
        [phaseClass instancesRespondToSelector:phaseTypeSel] &&
        [phaseClass instancesRespondToSelector:phaseJobsSel] &&
        [jobClass respondsToSelector:jobWithTypeSel] &&
        [jobClass instancesRespondToSelector:phaseTypeSel] &&
        [jobClass instancesRespondToSelector:jobArgsSel];

    if (!selectorsOK) {
        if (errorMessageOut) *errorMessageOut = @"动态加载的 MDK 类缺少必需 selector，ABI 版本不匹配。";
        return NO;
    }

    if (getTypeID() == 0) {
        if (errorMessageOut) *errorMessageOut = @"CCJobGetTypeID() 返回 0，CoreCompiler 运行时初始化异常。";
        return NO;
    }

    gCCJobGetTypeIDFn = getTypeID;
    gCCJobExecuteJobFn = executeJob;
    gMDKPhaseEngineClass = engineClass;
    gMDKPhaseClass = phaseClass;
    gMDKJobClass = jobClass;
    gDynamicCompilerLoaded = YES;
    return YES;
}

int sg_dynamic_compiler_is_loaded(void) {
    pthread_mutex_lock(&gDynamicCompilerLock);
    int loaded = gDynamicCompilerLoaded ? 1 : 0;
    pthread_mutex_unlock(&gDynamicCompilerLock);
    return loaded;
}

int sg_dynamic_compiler_load_json(const char *dylib_paths_json, char **error_out) {
    @autoreleasepool {
        if (error_out) {
            *error_out = NULL;
        }
        if (!dylib_paths_json || !dylib_paths_json[0]) {
            sg_set_error_out(error_out, @"动态库路径列表 JSON 为空。");
            return 0;
        }

        NSError *parseError = nil;
        NSData *jsonData = [NSData dataWithBytes:dylib_paths_json length:strlen(dylib_paths_json)];
        id parsed = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&parseError];
        if (![parsed isKindOfClass:[NSArray class]] || [(NSArray *)parsed count] == 0) {
            sg_set_error_out(error_out, parseError
                ? [NSString stringWithFormat:@"无法解析动态库路径 JSON：%@", parseError.localizedDescription]
                : @"动态库路径列表必须为非空 JSON 字符串数组。");
            return 0;
        }

        NSArray *rawPaths = (NSArray *)parsed;
        NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:rawPaths.count];
        for (id item in rawPaths) {
            if (![item isKindOfClass:[NSString class]]) {
                sg_set_error_out(error_out, @"动态库路径数组包含非字符串项。");
                return 0;
            }
            NSString *path = (NSString *)item;
            if (path.length == 0 || ![path hasPrefix:@"/"] || [path.pathComponents containsObject:@".."]) {
                sg_set_error_out(error_out, [NSString stringWithFormat:@"非法的动态库绝对路径：%@", path]);
                return 0;
            }
            [paths addObject:path];
        }

        pthread_mutex_lock(&gDynamicCompilerLock);
        if (gDynamicCompilerLoaded) {
            NSString *verifyErr = nil;
            BOOL ok = sg_verify_compiler_abi_locked(&verifyErr);
            pthread_mutex_unlock(&gDynamicCompilerLock);
            if (!ok) {
                sg_set_error_out(error_out, verifyErr ?: @"动态编译器已加载状态校验失败。");
                return 0;
            }
            return 1;
        }

        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSString *path in paths) {
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:path isDirectory:&isDir] || isDir) {
                pthread_mutex_unlock(&gDynamicCompilerLock);
                sg_set_error_out(error_out, [NSString stringWithFormat:@"重签后的动态库文件不存在：%@", path.lastPathComponent]);
                return 0;
            }
        }

        for (NSString *path in paths) {
            (void)dlerror();
            void *handle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
            if (!handle) {
                const char *err = dlerror();
                NSString *detail = err ? [NSString stringWithUTF8String:err] : @"dlopen 返回空句柄";
                pthread_mutex_unlock(&gDynamicCompilerLock);
                sg_set_error_out(error_out, [NSString stringWithFormat:@"dlopen 加载动态库失败（%@）：%@",
                    path.lastPathComponent, detail ?: @"未知错误"]);
                return 0;
            }
        }

        NSString *abiErr = nil;
        BOOL abiOK = sg_verify_compiler_abi_locked(&abiErr);
        pthread_mutex_unlock(&gDynamicCompilerLock);
        if (!abiOK) {
            sg_set_error_out(error_out, abiErr ?: @"动态编译器 ABI 校验失败。");
            return 0;
        }
        return 1;
    }
}

static NSDictionary *sg_dynamic_compiler_invoke(NSDictionary *request,
                                                SGCCJobGetTypeIDFn getTypeID,
                                                SGCCJobExecuteJobFn executeJob,
                                                Class engineClass,
                                                Class phaseClass,
                                                Class jobClass) {
    if (![request isKindOfClass:[NSDictionary class]]) {
        return sg_compiler_failure(@"DynamicCompilerBridge", @"编译请求 JSON 必须为对象");
    }

    SEL swiftEngineSel = NSSelectorFromString(@"engineWithSwiftFlags:withOtherClangFlags:withOtherLinkerFlags:");
    SEL clangEngineSel = NSSelectorFromString(@"engineWithClangFlags:withOtherLinkerFlags:");
    SEL genPhasesSel = NSSelectorFromString(@"generatePhases");
    SEL phaseWithJobsSel = NSSelectorFromString(@"phaseWithJobs:withJobType:withMultithreadingSupport:");
    SEL typeSel = NSSelectorFromString(@"type");
    SEL jobsSel = NSSelectorFromString(@"jobs");
    SEL jobWithTypeSel = NSSelectorFromString(@"jobWithType:withArguments:");
    SEL argumentsSel = NSSelectorFromString(@"arguments");

    NSString *route = [request[@"route"] isKindOfClass:[NSString class]] ? request[@"route"] : @"";
    if ([route isEqualToString:@"probe"]) {
        BOOL ready =
            [engineClass respondsToSelector:swiftEngineSel] &&
            [engineClass respondsToSelector:clangEngineSel] &&
            [engineClass instancesRespondToSelector:genPhasesSel] &&
            [jobClass respondsToSelector:jobWithTypeSel] &&
            getTypeID() != 0;
        return @{
            @"ok": @(ready),
            @"stage": @"MDKPhaseEngine / CCJobGetTypeID (native_dylib)",
            @"diagnostics": ready ? @"Clang / Swift frontend / LLD · 动态编译器组件已加载" : @"MDK 或 CCJob ABI 不匹配",
        };
    }

    NSArray *flags = [request[@"flags"] isKindOfClass:[NSArray class]] ? request[@"flags"] : nil;
    NSArray *inputs = [request[@"inputs"] isKindOfClass:[NSArray class]] ? request[@"inputs"] : nil;
    NSString *output = [request[@"output"] isKindOfClass:[NSString class]] ? request[@"output"] : nil;
    if (!flags || !inputs || !output) {
        return sg_compiler_failure(@"NativePlan", @"编译请求缺少 flags、inputs 或 output 参数");
    }

    BOOL swift = [route isEqualToString:@"swift"];
    BOOL link = [route isEqualToString:@"lld"];
    SGCompilerJobType type = link
        ? kSGCompilerJobTypeLinker
        : (swift ? kSGCompilerJobTypeSwiftCompiler : kSGCompilerJobTypeCompiler);

    id phase = nil;
    if (link) {
        id ld = ((SGJobCreateFn)objc_msgSend)(jobClass, jobWithTypeSel, type, flags);
        if (!ld) {
            return sg_compiler_failure(@"MDKJob", @"创建 LLD 任务失败");
        }
        phase = ((SGPhaseCreateFn)objc_msgSend)(phaseClass, phaseWithJobsSel, @[ld], type, NO);
    } else {
        if (!(swift || [route isEqualToString:@"clang"]) || inputs.count == 0 || (!swift && inputs.count != 1)) {
            return sg_compiler_failure(@"NativePlan", @"编译步骤或输入数量无效");
        }
        NSString *sourceRoot = [request[@"sourceRoot"] isKindOfClass:[NSString class]] ? request[@"sourceRoot"] : nil;
        if (sourceRoot.length == 0) {
            return sg_compiler_failure(@"NativePlan", @"缺少源码快照根目录 sourceRoot");
        }
        NSString *prefix = [sourceRoot stringByAppendingString:@"/"];
        for (id rawInput in inputs) {
            if (![rawInput isKindOfClass:[NSString class]]) {
                return sg_compiler_failure(@"NativePlan", @"输入路径类型无效");
            }
            NSString *input = (NSString *)rawInput;
            if (![input hasPrefix:prefix] || [input.pathComponents containsObject:@".."]) {
                return sg_compiler_failure(@"NativePlan", @"输入不在源码快照内");
            }
        }
        id engine = swift
            ? ((SGEngineSwiftFn)objc_msgSend)(engineClass, swiftEngineSel, flags, @[], @[])
            : ((SGEngineClangFn)objc_msgSend)(engineClass, clangEngineSel, flags, @[]);
        NSArray *phases = engine ? ((SGObjGetterFn)objc_msgSend)(engine, genPhasesSel) : nil;
        if (![phases isKindOfClass:[NSArray class]] || phases.count != 1 || ![phases.firstObject isKindOfClass:phaseClass]) {
            return sg_compiler_failure(@"MDKPhaseEngine", @"预期一个编译阶段，请检查目标、SDK 与驱动参数");
        }
        phase = phases.firstObject;
    }

    NSArray *phaseJobs = phase ? ((SGObjGetterFn)objc_msgSend)(phase, jobsSel) : nil;
    id job = [phaseJobs isKindOfClass:[NSArray class]] ? phaseJobs.firstObject : nil;
    SGCompilerJobType phaseType = phase ? ((SGUInt8GetterFn)objc_msgSend)(phase, typeSel) : kSGCompilerJobTypeUnknown;
    SGCompilerJobType jobType = job ? ((SGUInt8GetterFn)objc_msgSend)(job, typeSel) : kSGCompilerJobTypeUnknown;
    if (!phase || !job || phaseType != type || phaseJobs.count != 1 || jobType != type) {
        return sg_compiler_failure(@"MDKPhase", @"任务类型或数量与计划不匹配");
    }

    NSArray *jobArgs = ((SGObjGetterFn)objc_msgSend)(job, argumentsSel);
    NSMutableArray *args = [jobArgs isKindOfClass:[NSArray class]] ? [jobArgs mutableCopy] : nil;
    NSUInteger index = args ? [args indexOfObject:@"-o"] : NSNotFound;
    if (!args || index == NSNotFound || index + 1 >= args.count || ![args[index + 1] isEqual:output] ||
        ![[NSSet setWithArray:inputs] isSubsetOfSet:[NSSet setWithArray:args]]) {
        return sg_compiler_failure(@"MDKJob", @"驱动改变了输入或输出路径，已拒绝调用");
    }

    if (!link) {
        NSString *overlay = [request[@"overlay"] isKindOfClass:[NSString class]] ? request[@"overlay"] : nil;
        if (!overlay ||
            ![args containsObject:(swift ? @"-vfsoverlay" : @"-ivfsoverlay")] ||
            ![args containsObject:overlay]) {
            return sg_compiler_failure(@"MDKJob", @"驱动未保留文件隔离参数");
        }
        BOOL checkOnly = [request[@"check"] isKindOfClass:[NSNumber class]] && [(NSNumber *)request[@"check"] boolValue];
        if (swift && checkOnly) {
            [args removeObjectsInRange:NSMakeRange(index, 2)];
            [args removeObject:@"-c"];
            [args removeObject:@"-emit-object"];
            [args addObject:@"-typecheck"];
            job = ((SGJobCreateFn)objc_msgSend)(jobClass, jobWithTypeSel, type, args);
            if (!job) {
                return sg_compiler_failure(@"MDKJob", @"创建 Swift 类型检查任务失败");
            }
        }
    }

    if (NSThread.currentThread.isCancelled) {
        return sg_compiler_failure(@"MDKJob", @"已取消");
    }

    CFArrayRef diagnostics = NULL;
    CFStringRef source = NULL;
    Boolean ok = executeJob((__bridge const void *)job, &diagnostics, &source);
    if (source) {
        CFRelease(source);
    }
    NSArray *records = CFBridgingRelease(diagnostics);
    NSMutableArray<NSString *> *messages = [NSMutableArray array];
    NSArray<NSString *> *levels = @[@"note", @"remark", @"warning", @"error", @"fatal"];

    SEL fileLocSel = NSSelectorFromString(@"fileSourceLocation");
    SEL fileURLSel = NSSelectorFromString(@"fileURL");
    SEL locationSel = NSSelectorFromString(@"location");
    SEL levelSel = NSSelectorFromString(@"level");
    SEL messageSel = NSSelectorFromString(@"message");

    for (id record in records) {
        if (messages.count >= 12) {
            [messages addObject:@"[诊断已截断]"];
            break;
        }
        id locObj = [record respondsToSelector:fileLocSel]
            ? ((SGObjGetterFn)objc_msgSend)(record, fileLocSel)
            : nil;
        SGCompilerSourceLocation pos = { false, 0, 0 };
        if (locObj && [locObj respondsToSelector:locationSel]) {
#if defined(__x86_64__)
            typedef void (*SGGetLocationStretFn)(SGCompilerSourceLocation *, id, SEL);
            ((SGGetLocationStretFn)objc_msgSend_stret)(&pos, locObj, locationSel);
#else
            typedef SGCompilerSourceLocation (*SGGetLocationFn)(id, SEL);
            pos = ((SGGetLocationFn)objc_msgSend)(locObj, locationSel);
#endif
        }
        NSURL *fileURL = (locObj && [locObj respondsToSelector:fileURLSel])
            ? ((SGObjGetterFn)objc_msgSend)(locObj, fileURLSel)
            : nil;
        NSString *file = [fileURL isKindOfClass:[NSURL class]] ? (fileURL.lastPathComponent ?: @"") : @"";
        uint8_t levelIdx = [record respondsToSelector:levelSel]
            ? ((SGUInt8GetterFn)objc_msgSend)(record, levelSel)
            : 255;
        NSString *level = levelIdx < levels.count ? levels[levelIdx] : @"unknown";
        id rawMsg = [record respondsToSelector:messageSel]
            ? ((SGObjGetterFn)objc_msgSend)(record, messageSel)
            : nil;
        NSString *message = [rawMsg isKindOfClass:[NSString class]] ? (NSString *)rawMsg : @"";
        NSRange range = [message rangeOfComposedCharacterSequencesForRange:
            NSMakeRange(0, MIN(message.length, (NSUInteger)1024))];
        [messages addObject:[NSString stringWithFormat:@"%@:%ld:%ld %@ %@",
            file, (long)pos.line, (long)pos.column, level,
            [message substringWithRange:range]]];
    }

    if (!ok && messages.count == 0) {
        [messages addObject:@"CCJobExecuteJob 返回 false，未提供诊断"];
    }

    NSString *stageName = link
        ? @"MDKPhase → CCJobExecuteJob → CCLinkerJobExecute (native_dylib)"
        : (swift
            ? @"MDKPhaseEngine → CCJobExecuteJob → CCSwiftCompilerJobExecute (native_dylib)"
            : @"MDKPhaseEngine → CCJobExecuteJob → CCCompilerJobExecute (native_dylib)");

    return @{
        @"ok": @(ok ? YES : NO),
        @"stage": stageName,
        @"argv": args,
        @"diagnostics": [messages componentsJoinedByString:@"\n"],
    };
}

char *sg_dynamic_compiler_step(const char *request_json) {
    @autoreleasepool {
        NSDictionary *result = nil;
        @try {
            if (!request_json || !request_json[0]) {
                result = sg_compiler_failure(@"DynamicCompilerBridge", @"编译请求 JSON 为空");
            } else {
                pthread_mutex_lock(&gDynamicCompilerLock);
                BOOL loaded = gDynamicCompilerLoaded;
                SGCCJobGetTypeIDFn getTypeID = gCCJobGetTypeIDFn;
                SGCCJobExecuteJobFn executeJob = gCCJobExecuteJobFn;
                Class engineClass = gMDKPhaseEngineClass;
                Class phaseClass = gMDKPhaseClass;
                Class jobClass = gMDKJobClass;
                pthread_mutex_unlock(&gDynamicCompilerLock);

                if (!loaded || !getTypeID || !executeJob || !engineClass || !phaseClass || !jobClass) {
                    result = sg_compiler_failure(@"DynamicCompilerBridge", @"原生编译器动态库尚未加载");
                } else {
                    NSData *data = [NSData dataWithBytes:request_json length:strlen(request_json)];
                    NSError *jsonError = nil;
                    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
                    if (![parsed isKindOfClass:[NSDictionary class]]) {
                        result = sg_compiler_failure(@"DynamicCompilerBridge",
                            jsonError ? jsonError.localizedDescription : @"编译请求 JSON 解析失败");
                    } else {
                        result = sg_dynamic_compiler_invoke((NSDictionary *)parsed,
                                                            getTypeID,
                                                            executeJob,
                                                            engineClass,
                                                            phaseClass,
                                                            jobClass);
                    }
                }
            }
        } @catch (NSException *exception) {
            result = sg_compiler_failure(@"DynamicCompilerBridge", exception.reason ?: exception.name);
        }
        return sg_compiler_json_strdup(result);
    }
}
