#import <Foundation/Foundation.h>
#import <MobileDevelopmentKit/MDKPhaseEngine.h>
#import <MobileDevelopmentKit/MDKDiagnostic.h>
#import <CoreCompiler/CCJob.h>

static NSDictionary *failure(NSString *stage, NSString *reason) {
    return @{@"stage":stage, @"ok":@NO, @"diagnostics":reason};
}

static NSDictionary *invoke(NSDictionary *request) {
    NSString *route = request[@"route"];
    if ([route isEqual:@"probe"]) {
        BOOL ready = [MDKPhaseEngine respondsToSelector:@selector(engineWithSwiftFlags:withOtherClangFlags:withOtherLinkerFlags:)] &&
            [MDKPhaseEngine respondsToSelector:@selector(engineWithClangFlags:withOtherLinkerFlags:)] &&
            [MDKPhaseEngine instancesRespondToSelector:@selector(generatePhases)] &&
            [MDKJob respondsToSelector:@selector(jobWithType:withArguments:)] &&
            CCJobGetTypeID() != 0;
        return @{@"ok":@(ready), @"stage":@"MDKPhaseEngine / CCJobGetTypeID",
                 @"diagnostics":ready ? @"Clang / Swift frontend / LLD · 进程内驱动已链接" : @"MDK 或 CCJob ABI 不匹配"};
    }

    NSArray *flags = request[@"flags"];
    NSArray *inputs = request[@"inputs"];
    NSString *output = request[@"output"];
    BOOL swift = [route isEqual:@"swift"];
    BOOL link = [route isEqual:@"lld"];
    CCJobType type = link ? kCCJobTypeLinker : swift ? kCCJobTypeSwiftCompiler : kCCJobTypeCompiler;
    MDKPhase *phase = nil;
    if (link) {
        // Do not feed Swift's legacy linker options back through the driver.
        // Only link objects created during this request, with a fixed LLD job.
        MDKJob *ld = [MDKJob jobWithType:type withArguments:flags];
        if (!ld) return failure(@"MDKJob", @"创建 LLD 任务失败");
        phase = [MDKPhase phaseWithJobs:@[ld] withJobType:type withMultithreadingSupport:NO];
    } else {
        // NativePlan owns the complete invocation and selects the snapshot files.
        // Submit exactly one Swift module or one Clang translation unit.
        if (!(swift || [route isEqual:@"clang"]) || !inputs.count || (!swift && inputs.count != 1))
            return failure(@"NativePlan", @"编译步骤或输入数量无效");
        NSString *prefix = [request[@"sourceRoot"] stringByAppendingString:@"/"];
        for (NSString *input in inputs) {
            if (![input hasPrefix:prefix] || [input.pathComponents containsObject:@".."])
                return failure(@"NativePlan", @"输入不在源码快照内");
        }
        MDKPhaseEngine *engine = swift
            ? [MDKPhaseEngine engineWithSwiftFlags:flags withOtherClangFlags:@[] withOtherLinkerFlags:@[]]
            : [MDKPhaseEngine engineWithClangFlags:flags withOtherLinkerFlags:@[]];
        NSArray *phases = [engine generatePhases];
        if (phases.count != 1 || ![phases.firstObject isKindOfClass:MDKPhase.class])
            return failure(@"MDKPhaseEngine", @"预期一个编译阶段，请检查目标、SDK 与驱动参数");
        phase = phases.firstObject;
    }
    MDKJob *job = phase.jobs.firstObject;
    if (phase.type != type || phase.jobs.count != 1 || job.type != type)
        return failure(@"MDKPhase", @"任务类型或数量与计划不匹配");
    NSMutableArray *args = [job.arguments mutableCopy];
    NSUInteger index = [args indexOfObject:@"-o"];
    if (!args || index == NSNotFound || index + 1 >= args.count || ![args[index + 1] isEqual:output] ||
        ![[NSSet setWithArray:inputs] isSubsetOfSet:[NSSet setWithArray:args]])
        return failure(@"MDKJob", @"驱动改变了输入或输出路径，已拒绝调用");
    if (!link) {
        if (![args containsObject:swift ? @"-vfsoverlay" : @"-ivfsoverlay"] ||
            ![args containsObject:request[@"overlay"]])
            return failure(@"MDKJob", @"驱动未保留文件隔离参数");
        if (swift && [request[@"check"] boolValue]) {
            [args removeObjectsInRange:NSMakeRange(index, 2)];
            [args removeObject:@"-c"];
            [args removeObject:@"-emit-object"];
            [args addObject:@"-typecheck"];
            job = [MDKJob jobWithType:type withArguments:args];
            if (!job) return failure(@"MDKJob", @"创建 Swift 类型检查任务失败");
        }
    }
    if (NSThread.currentThread.isCancelled) return failure(@"MDKJob", @"已取消");
    CFArrayRef diagnostics = NULL;
    CFStringRef source = NULL;
    // Use the matching 0.11.4 public C ABI. It dispatches to the compiler or
    // lld in this process and returns a Boolean, not an operating-system status.
    Boolean ok = CCJobExecuteJob((__bridge CCJobRef)job, &diagnostics, &source);
    if (source) CFRelease(source);
    NSArray *records = CFBridgingRelease(diagnostics);
    NSMutableArray *messages = [NSMutableArray array];
    NSArray *levels = @[@"note", @"remark", @"warning", @"error", @"fatal"];
    for (MDKDiagnostic *record in records) {
        if (messages.count >= 12) { [messages addObject:@"[诊断已截断]"]; break; }
        MDKFileSourceLocation *location = record.fileSourceLocation;
        CCSourceLocation pos = location.location;
        NSString *file = location.fileURL.lastPathComponent ?: @"";
        NSString *level = record.level < levels.count ? levels[record.level] : @"unknown";
        NSString *message = record.message ?: @"";
        NSRange range = [message rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, MIN(message.length, 1024))];
        [messages addObject:[NSString stringWithFormat:@"%@:%ld:%ld %@ %@",
            file, (long)pos.line, (long)pos.column, level,
            [message substringWithRange:range]]];
    }
    if (!ok && messages.count == 0) [messages addObject:@"CCJobExecuteJob 返回 false，未提供诊断"];
    return @{@"ok":@(ok), @"stage": link ? @"MDKPhase → CCJobExecuteJob → CCLinkerJobExecute" :
        swift ? @"MDKPhaseEngine → CCJobExecuteJob → CCSwiftCompilerJobExecute" :
                @"MDKPhaseEngine → CCJobExecuteJob → CCCompilerJobExecute",
        @"argv":args, @"diagnostics":[messages componentsJoinedByString:@"\n"]};
}

char *sg_nyxian_step(const char *json) {
    @autoreleasepool {
        NSDictionary *result;
        @try {
            NSData *data = [NSData dataWithBytes:json length:strlen(json)];
            result = invoke([NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]);
        } @catch (NSException *exception) {
            result = failure(@"Nyxian", exception.reason ?: exception.name);
        }
        NSData *encoded = [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL];
        return encoded ? strndup(encoded.bytes, encoded.length) : NULL;
    }
}
