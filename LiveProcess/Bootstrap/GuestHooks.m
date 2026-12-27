/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Consolidated Guest runtime isolation hooks for Sauger LiveProcess:
 * 1. NSUserDefaults / CFPrefs redirection to Guest Data/Library/Preferences
 * 2. NSFileManager App Group redirection to Guest Data/AppGroups/<groupID>
 * 3. UIKit extension-mode scene, status bar, orientation, and legacy UIWindow fixes
 *
 * Streamlined from LiveContainer / Nyxian 0.11.4 (AGPL-3.0-or-later) with
 * defensive runtime guards across iOS 17-27 and zero private headers.
 */

#import "GuestHooks.h"
#import "LCBootstrap.h"
#import "SGUtils.h"
#include "Swizzle.h"
#include "litehook.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdlib.h>

#pragma mark - 1. NSUserDefaults / CFPrefs Isolation

static NSString *gGuestPrefsContainerPath = nil;

@interface SGCFPrefsPlistSourceHook : NSObject
- (id)hook_initWithDomain:(CFStringRef)domain
                     user:(CFStringRef)user
                   byHost:(bool)host
            containerPath:(CFStringRef)containerPath
    containingPreferences:(id)containingPreferences;
@end

@implementation SGCFPrefsPlistSourceHook

- (id)hook_initWithDomain:(CFStringRef)domain
                     user:(CFStringRef)user
                   byHost:(bool)host
            containerPath:(CFStringRef)containerPath
    containingPreferences:(id)containingPreferences
{
    static NSArray<NSString *> *applePrefixes = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        applePrefixes = @[
            @"com.apple.",
            @"group.com.apple.",
            @"systemgroup.com.apple."
        ];
    });

    NSString *domainStr = (__bridge NSString *)domain;
    BOOL isAppleDomain = NO;
    if ([domainStr isKindOfClass:[NSString class]]) {
        for (NSString *prefix in applePrefixes) {
            if ([domainStr hasPrefix:prefix]) {
                isAppleDomain = YES;
                break;
            }
        }
    }

    CFStringRef effectiveContainer = (!isAppleDomain && gGuestPrefsContainerPath.length > 0)
        ? (__bridge CFStringRef)gGuestPrefsContainerPath
        : containerPath;

    return [self hook_initWithDomain:domain
                                user:user
                              byHost:host
                       containerPath:effectiveContainer
               containingPreferences:containingPreferences];
}

@end

void NSUserDefaultsGuestHooksInit(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *dataContainer = SGGetGuestDataContainerPath();
        if (dataContainer.length == 0) {
            SGLog("NSUserDefaultsGuestHooksInit: dataContainerPath unavailable; skipping redirection");
            return;
        }
        gGuestPrefsContainerPath = [dataContainer copy];

        Class plistSourceClass = NSClassFromString(@"CFPrefsPlistSource");
        SEL initSel = NSSelectorFromString(@"initWithDomain:user:byHost:containerPath:containingPreferences:");
        if (plistSourceClass && initSel) {
            SwizzleObjCMethod(
                initSel,
                plistSourceClass,
                @selector(hook_initWithDomain:user:byHost:containerPath:containingPreferences:),
                [SGCFPrefsPlistSourceHook class],
                kSwizzleMethodTypeInstance);
        } else {
            SGLog("NSUserDefaultsGuestHooksInit: CFPrefsPlistSource unavailable on this OS");
        }

        /* Clear stale default preference sources cached before Guest bundle swap. */
        Class cfxPrefsClass = NSClassFromString(@"_CFXPreferences");
        SEL copyDefaultSel = NSSelectorFromString(@"copyDefaultPreferences");
        if (cfxPrefsClass && [cfxPrefsClass respondsToSelector:copyDefaultSel]) {
            typedef id (*CopyDefaultFn)(id, SEL);
            id defaultPrefs = ((CopyDefaultFn)objc_msgSend)(cfxPrefsClass, copyDefaultSel);
            Ivar sourcesIvar = defaultPrefs ? class_getInstanceVariable(cfxPrefsClass, "_sources") : NULL;
            if (defaultPrefs && sourcesIvar) {
                id sources = object_getIvar(defaultPrefs, sourcesIvar);
                if ([sources isKindOfClass:[NSMutableDictionary class]]) {
                    NSMutableDictionary *dict = (NSMutableDictionary *)sources;
                    [dict removeObjectForKey:@"C/A//B/L"];
                    [dict removeObjectForKey:@"C/C//*/L"];
                }
            }
        }

        NSString *guestBundleID = NSBundle.mainBundle.bundleIdentifier;
        if (guestBundleID.length > 0) {
            const char *cfPath = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
            CFStringRef *appIdCache = (CFStringRef *)litehook_find_dsc_symbol(
                cfPath,
                "__CFPrefsCurrentAppIdentifierCache");
            if (appIdCache && SGIsReadableAddress(appIdCache, sizeof(CFStringRef))) {
                *appIdCache = (__bridge CFStringRef)[guestBundleID copy];
            } else {
                SGLog("NSUserDefaultsGuestHooksInit: __CFPrefsCurrentAppIdentifierCache not found; continuing");
            }

            NSUserDefaults *newStandard = [[NSUserDefaults alloc] initWithSuiteName:guestBundleID];
            if (newStandard) {
                SEL setIdSel = NSSelectorFromString(@"_setIdentifier:");
                if ([newStandard respondsToSelector:setIdSel]) {
                    typedef void (*SetIdFn)(id, SEL, NSString *);
                    ((SetIdFn)objc_msgSend)(newStandard, setIdSel, guestBundleID);
                }
                SEL setStdSel = NSSelectorFromString(@"setStandardUserDefaults:");
                if ([[NSUserDefaults class] respondsToSelector:setStdSel]) {
                    typedef void (*SetStdFn)(id, SEL, NSUserDefaults *);
                    ((SetStdFn)objc_msgSend)([NSUserDefaults class], setStdSel, newStandard);
                }
            }
        }

        NSString *prefsDir = [[dataContainer stringByAppendingPathComponent:@"Library"]
            stringByAppendingPathComponent:@"Preferences"];
        [NSFileManager.defaultManager createDirectoryAtPath:prefsDir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
    });
}

#pragma mark - 2. NSFileManager App Group Isolation

static NSString *sg_sanitize_group_component(NSString *groupIdentifier)
{
    if (groupIdentifier.length == 0) {
        return @"default";
    }
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"];
    NSMutableString *sanitized = [NSMutableString stringWithCapacity:groupIdentifier.length];
    for (NSUInteger i = 0; i < groupIdentifier.length; i++) {
        unichar ch = [groupIdentifier characterAtIndex:i];
        if ([allowed characterIsMember:ch]) {
            [sanitized appendFormat:@"%C", ch];
        } else {
            [sanitized appendString:@"_"];
        }
    }
    while ([sanitized containsString:@".."]) {
        [sanitized replaceOccurrencesOfString:@".."
                                   withString:@"_"
                                      options:0
                                        range:NSMakeRange(0, sanitized.length)];
    }
    return sanitized.length > 0 ? sanitized : @"default";
}

@implementation NSFileManager (SaugerGuestHooks)

- (NSURL *)sg_hook_containerURLForSecurityApplicationGroupIdentifier:(NSString *)groupIdentifier
{
    NSString *dataContainer = SGGetGuestDataContainerPath();
    if (dataContainer.length == 0) {
        return [self sg_hook_containerURLForSecurityApplicationGroupIdentifier:groupIdentifier];
    }

    NSString *safeGroup = sg_sanitize_group_component(groupIdentifier);
    NSString *groupPath = [[dataContainer stringByAppendingPathComponent:@"AppGroups"]
        stringByAppendingPathComponent:safeGroup];
    NSURL *result = [NSURL fileURLWithPath:groupPath isDirectory:YES];
    [self createDirectoryAtURL:result
        withIntermediateDirectories:YES
                         attributes:nil
                              error:nil];
    return result;
}

@end

void NSFileManagerGuestHooksInit(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SwizzleObjCMethod(
            @selector(containerURLForSecurityApplicationGroupIdentifier:),
            [NSFileManager class],
            @selector(sg_hook_containerURLForSecurityApplicationGroupIdentifier:),
            Nil,
            kSwizzleMethodTypeInstance);
    });
}

#pragma mark - 3. UIKit Extension-Mode Adaptation

static UIApplication *sg_shared_ui_application(void)
{
    Class appClass = NSClassFromString(@"UIApplication");
    SEL sharedSel = NSSelectorFromString(@"sharedApplication");
    if (!appClass || ![appClass respondsToSelector:sharedSel]) {
        return nil;
    }
    typedef id (*SharedAppFn)(id, SEL);
    return ((SharedAppFn)objc_msgSend)(appClass, sharedSel);
}

@interface UIWindow (SaugerGuestHooks)
- (void)sg_updateWindowScene;
@end

@implementation UIWindow (SaugerGuestHooks)

- (void)sg_hook_setAutorotates:(BOOL)autorotates forceUpdateInterfaceOrientation:(BOOL)force
{
    (void)autorotates;
    (void)force;
    [self sg_hook_setAutorotates:YES forceUpdateInterfaceOrientation:YES];
}

- (void)sg_hook_makeKeyAndVisible
{
    [self sg_updateWindowScene];
    [self sg_hook_makeKeyAndVisible];
}

- (void)sg_hook_makeKeyWindow
{
    [self sg_updateWindowScene];
    [self sg_hook_makeKeyWindow];
}

- (void)sg_hook_resignKeyWindow
{
    [self sg_updateWindowScene];
    [self sg_hook_resignKeyWindow];
}

- (void)sg_hook_setHidden:(BOOL)hidden
{
    [self sg_updateWindowScene];
    [self sg_hook_setHidden:hidden];
}

- (void)sg_updateWindowScene
{
    if (self.windowScene != nil) {
        return;
    }
    UIApplication *app = sg_shared_ui_application();
    if (!app) {
        return;
    }
    UIWindowScene *fallbackScene = nil;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (!fallbackScene) {
            fallbackScene = windowScene;
        }
        if (self.screen == windowScene.screen) {
            self.windowScene = windowScene;
            return;
        }
    }
    if (fallbackScene) {
        self.windowScene = fallbackScene;
    }
}

@end

@implementation UIApplication (SaugerGuestHooks)

+ (BOOL)_wantsApplicationBehaviorAsExtension
{
    return YES;
}

- (void)hook__connectUISceneFromFBSScene:(id)scene transitionContext:(id)context
{
    if (context) {
        SEL setPayloadSel = NSSelectorFromString(@"setPayload:");
        if ([context respondsToSelector:setPayloadSel]) {
            typedef void (*SetObjFn)(id, SEL, id);
            ((SetObjFn)objc_msgSend)(context, setPayloadSel, nil);
        }
        SEL setActionsSel = NSSelectorFromString(@"setActions:");
        if ([context respondsToSelector:setActionsSel]) {
            typedef void (*SetObjFn)(id, SEL, id);
            ((SetObjFn)objc_msgSend)(context, setActionsSel, nil);
        }
    }
    [self hook__connectUISceneFromFBSScene:scene transitionContext:context];
}

- (CGRect)sg_hook_statusBarFrame
{
    for (UIScene *scene in self.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIStatusBarManager *manager = ((UIWindowScene *)scene).statusBarManager;
            if (manager) {
                return manager.statusBarFrame;
            }
        }
    }
    return [self sg_hook_statusBarFrame];
}

- (void)sg_hook_setDelegate:(id<UIApplicationDelegate>)delegate
{
    if (delegate &&
        ![delegate respondsToSelector:@selector(application:configurationForConnectingSceneSession:options:)]) {
        static dispatch_once_t legacyWindowOnce;
        dispatch_once(&legacyWindowOnce, ^{
            SwizzleObjCMethod(@selector(makeKeyAndVisible),
                              [UIWindow class],
                              @selector(sg_hook_makeKeyAndVisible),
                              Nil,
                              kSwizzleMethodTypeInstance);
            SwizzleObjCMethod(@selector(makeKeyWindow),
                              [UIWindow class],
                              @selector(sg_hook_makeKeyWindow),
                              Nil,
                              kSwizzleMethodTypeInstance);
            SwizzleObjCMethod(@selector(resignKeyWindow),
                              [UIWindow class],
                              @selector(sg_hook_resignKeyWindow),
                              Nil,
                              kSwizzleMethodTypeInstance);
            SwizzleObjCMethod(@selector(setHidden:),
                              [UIWindow class],
                              @selector(sg_hook_setHidden:),
                              Nil,
                              kSwizzleMethodTypeInstance);
        });
    }
    [self sg_hook_setDelegate:delegate];
}

@end

@implementation UIViewController (SaugerGuestHooks)

- (UIInterfaceOrientationMask)sg_hook___supportedInterfaceOrientations
{
    return UIInterfaceOrientationMaskAll;
}

- (BOOL)sg_hook_shouldAutorotateToInterfaceOrientation:(NSInteger)orientation
{
    (void)orientation;
    return YES;
}

@end

void UIKitGuestHooksInit(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SEL connectSceneSel = NSSelectorFromString(@"_connectUISceneFromFBSScene:transitionContext:");
        if (connectSceneSel) {
            SwizzleObjCMethod(connectSceneSel,
                              [UIApplication class],
                              @selector(hook__connectUISceneFromFBSScene:transitionContext:),
                              Nil,
                              kSwizzleMethodTypeInstance);
        }

        SEL statusBarSel = NSSelectorFromString(@"statusBarFrame");
        if (statusBarSel) {
            SwizzleObjCMethod(statusBarSel,
                              [UIApplication class],
                              @selector(sg_hook_statusBarFrame),
                              Nil,
                              kSwizzleMethodTypeInstance);
        }

        SwizzleObjCMethod(@selector(setDelegate:),
                          [UIApplication class],
                          @selector(sg_hook_setDelegate:),
                          Nil,
                          kSwizzleMethodTypeInstance);

        SEL supportedOrientSel = NSSelectorFromString(@"__supportedInterfaceOrientations");
        if (supportedOrientSel) {
            SwizzleObjCMethod(supportedOrientSel,
                              [UIViewController class],
                              @selector(sg_hook___supportedInterfaceOrientations),
                              Nil,
                              kSwizzleMethodTypeInstance);
        }

        SEL legacyOrientSel = NSSelectorFromString(@"shouldAutorotateToInterfaceOrientation:");
        if (legacyOrientSel) {
            SwizzleObjCMethod(legacyOrientSel,
                              [UIViewController class],
                              @selector(sg_hook_shouldAutorotateToInterfaceOrientation:),
                              Nil,
                              kSwizzleMethodTypeInstance);
        }

        SEL windowAutorotateSel = NSSelectorFromString(@"setAutorotates:forceUpdateInterfaceOrientation:");
        if (windowAutorotateSel) {
            SwizzleObjCMethod(windowAutorotateSel,
                              [UIWindow class],
                              @selector(sg_hook_setAutorotates:forceUpdateInterfaceOrientation:),
                              Nil,
                              kSwizzleMethodTypeInstance);
        }
    });
}
