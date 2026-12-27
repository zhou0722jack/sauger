/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Host-side native FBScene / _UISceneHostingController container view controller.
 * Streamlined single-app embedded scene host adapted for Sauger's Split Simulator
 * pane with dual-branch support for iOS 17-26 and iOS 27+.
 *
 * Hard constraints:
 * - Zero private headers or private stub libraries.
 * - All FrontBoard / UIKit private classes and selectors resolved dynamically
 *   at runtime with respondsToSelector: / NSClassFromString guards.
 * - Fails with clear Chinese error diagnostics without crashing if any class or
 *   selector changes on a future iOS release.
 */

#import "GuestSceneHostViewController.h"

#if TARGET_OS_IOS

#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSError *sg_scene_error(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"SaugerGuestSceneHost"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"场景托管初始化失败。"}];
}

static void sg_ensure_scene_frameworks_loaded(void) {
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

static id sg_main_display_configuration(void) {
    Class fbDisplayManagerClass = NSClassFromString(@"FBDisplayManager");
    SEL mainConfigSel = NSSelectorFromString(@"mainConfiguration");
    if (fbDisplayManagerClass && [fbDisplayManagerClass respondsToSelector:mainConfigSel]) {
        @try {
            typedef id (*MainConfigFn)(id, SEL);
            id cfg = ((MainConfigFn)objc_msgSend)(fbDisplayManagerClass, mainConfigSel);
            if (cfg) return cfg;
        } @catch (NSException *exception) {
            (void)exception;
        }
    }
    SEL sharedSel = NSSelectorFromString(@"sharedInstance");
    if (fbDisplayManagerClass && [fbDisplayManagerClass respondsToSelector:sharedSel]) {
        @try {
            typedef id (*ObjFn)(id, SEL);
            id mgr = ((ObjFn)objc_msgSend)(fbDisplayManagerClass, sharedSel);
            if (mgr && [mgr respondsToSelector:mainConfigSel]) {
                id cfg = ((ObjFn)objc_msgSend)(mgr, mainConfigSel);
                if (cfg) return cfg;
            }
        } @catch (NSException *exception) {
            (void)exception;
        }
    }
    Class fbsDisplayMonitorClass = NSClassFromString(@"FBSDisplayMonitor");
    if (fbsDisplayMonitorClass) {
        @try {
            id monitor = [[fbsDisplayMonitorClass alloc] init];
            if (monitor && [monitor respondsToSelector:mainConfigSel]) {
                typedef id (*ObjFn)(id, SEL);
                return ((ObjFn)objc_msgSend)(monitor, mainConfigSel);
            }
        } @catch (NSException *exception) {
            (void)exception;
        }
    }
    return nil;
}

static id sg_safe_ivar_or_selector(id obj, NSString *selectorName, NSString *kvcKey) {
    if (!obj) return nil;
    if (selectorName.length > 0) {
        SEL sel = NSSelectorFromString(selectorName);
        if ([obj respondsToSelector:sel]) {
            @try {
                typedef id (*GetterFn)(id, SEL);
                return ((GetterFn)objc_msgSend)(obj, sel);
            } @catch (NSException *exception) {
                (void)exception;
            }
        }
    }
    if (kvcKey.length > 0) {
        @try {
            return [obj valueForKey:kvcKey];
        } @catch (NSException *exception) {
            (void)exception;
        }
    }
    return nil;
}

@interface SGGuestSceneHostViewController ()
@property (nonatomic, copy, readwrite) NSString *sessionID;
@property (nonatomic, assign, readwrite) pid_t guestPID;
@property (nonatomic, strong) id processIdentity;
@property (nonatomic, strong, nullable) id fbProcess;
@property (nonatomic, strong, nullable) id hostingController;
@property (nonatomic, strong, nullable) UIViewController *embeddedSceneVC;
@property (nonatomic, strong, nullable) id scenePresenter;
@property (nonatomic, strong, nullable) id fbScene;
@property (nonatomic, assign, readwrite) BOOL sceneActivated;
@property (nonatomic, copy, readwrite) NSString *iosHostingBranch;
@property (nonatomic, copy, readwrite, nullable) NSString *lastErrorMessage;
@property (nonatomic, assign) BOOL desiredForeground;
@property (nonatomic, assign) BOOL invalidated;
@property (nonatomic, assign) CGRect lastAppliedBounds;
@property (nonatomic, assign) UIEdgeInsets lastAppliedSafeArea;
@property (nonatomic, assign) NSInteger lastAppliedOrientation;
@property (nonatomic, assign) BOOL observersRegistered;
@end

@implementation SGGuestSceneHostViewController

- (instancetype)initWithSessionID:(NSString *)sessionID
                         guestPID:(pid_t)guestPID
                  processIdentity:(id)processIdentity
                        fbProcess:(nullable id)fbProcess {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _sessionID = [sessionID copy];
        _guestPID = guestPID;
        _processIdentity = processIdentity;
        _fbProcess = fbProcess;
        _desiredForeground = YES;
        _iosHostingBranch = @"uninitialized";
        _lastAppliedBounds = CGRectZero;
        _lastAppliedSafeArea = UIEdgeInsetsZero;
        _lastAppliedOrientation = UIInterfaceOrientationPortrait;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.view.clipsToBounds = YES;
    [self attachEmbeddedSceneViewIfNeeded];
    [self registerLifecycleObserversIfNeeded];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.sceneActivated && !self.invalidated) {
        [self syncSceneGeometry];
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.sceneActivated && !self.invalidated) {
        [self syncSceneGeometry];
        [self setSceneForeground:YES];
    }
}

- (void)registerLifecycleObserversIfNeeded {
    if (self.observersRegistered || self.invalidated) {
        return;
    }
    self.observersRegistered = YES;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self
           selector:@selector(handleHostWillResignActive:)
               name:UIApplicationWillResignActiveNotification
             object:nil];
    [nc addObserver:self
           selector:@selector(handleHostDidBecomeActive:)
               name:UIApplicationDidBecomeActiveNotification
             object:nil];
}

- (void)handleHostWillResignActive:(NSNotification *)note {
    (void)note;
    [self setSceneForeground:NO];
}

- (void)handleHostDidBecomeActive:(NSNotification *)note {
    (void)note;
    [self setSceneForeground:YES];
}

- (CGRect)resolvedSceneFrame {
    CGRect bounds = self.isViewLoaded ? self.view.bounds : CGRectZero;
    if (bounds.size.width < 10.0 || bounds.size.height < 10.0) {
        bounds = CGRectMake(0.0, 0.0, 390.0, 760.0);
    }
    return CGRectMake(0.0, 0.0, floor(bounds.size.width), floor(bounds.size.height));
}

- (UIEdgeInsets)resolvedSafeAreaInsets {
    if (!self.isViewLoaded) {
        return UIEdgeInsetsZero;
    }
    return self.view.safeAreaInsets;
}

- (NSInteger)resolvedInterfaceOrientationForFrame:(CGRect)frame {
    if (frame.size.width > frame.size.height) {
        return UIInterfaceOrientationLandscapeRight;
    }
    return UIInterfaceOrientationPortrait;
}

- (NSInteger)resolvedUserInterfaceStyle {
    if (self.isViewLoaded) {
        UIUserInterfaceStyle style = self.traitCollection.userInterfaceStyle;
        if (style != UIUserInterfaceStyleUnspecified) {
            return (NSInteger)style;
        }
    }
    return (NSInteger)UIUserInterfaceStyleLight;
}

- (void)applyMutableSceneSettings:(id)settings
                            frame:(CGRect)frame
                       safeInsets:(UIEdgeInsets)safeInsets
                       foreground:(BOOL)foreground
                      orientation:(NSInteger)orientation {
    if (!settings) return;

    @try {
        id displayConfig = sg_main_display_configuration();
        SEL setDisplaySel = NSSelectorFromString(@"setDisplayConfiguration:");
        if (displayConfig && [settings respondsToSelector:setDisplaySel]) {
            typedef void (*SetObjFn)(id, SEL, id);
            ((SetObjFn)objc_msgSend)(settings, setDisplaySel, displayConfig);
        }

        SEL setFrameSel = NSSelectorFromString(@"setFrame:");
        if ([settings respondsToSelector:setFrameSel]) {
            typedef void (*SetRectFn)(id, SEL, CGRect);
            ((SetRectFn)objc_msgSend)(settings, setFrameSel, frame);
        }

        SEL setForegroundSel = NSSelectorFromString(@"setForeground:");
        if ([settings respondsToSelector:setForegroundSel]) {
            typedef void (*SetBoolFn)(id, SEL, BOOL);
            ((SetBoolFn)objc_msgSend)(settings, setForegroundSel, foreground);
        }

        SEL setOrientationSel = NSSelectorFromString(@"setInterfaceOrientation:");
        if ([settings respondsToSelector:setOrientationSel]) {
            typedef void (*SetIntFn)(id, SEL, NSInteger);
            ((SetIntFn)objc_msgSend)(settings, setOrientationSel, orientation);
        }

        SEL setSafeAreaSel = NSSelectorFromString(@"setSafeAreaInsetsPortrait:");
        if ([settings respondsToSelector:setSafeAreaSel]) {
            typedef void (*SetInsetsFn)(id, SEL, UIEdgeInsets);
            ((SetInsetsFn)objc_msgSend)(settings, setSafeAreaSel, safeInsets);
        }

        SEL setSafeAreaLandSel = NSSelectorFromString(@"setSafeAreaInsetsLandscapeRight:");
        if ([settings respondsToSelector:setSafeAreaLandSel]) {
            typedef void (*SetInsetsFn)(id, SEL, UIEdgeInsets);
            ((SetInsetsFn)objc_msgSend)(settings, setSafeAreaLandSel, safeInsets);
        }

        SEL setSafeAreaLandLeftSel = NSSelectorFromString(@"setSafeAreaInsetsLandscapeLeft:");
        if ([settings respondsToSelector:setSafeAreaLandLeftSel]) {
            typedef void (*SetInsetsFn)(id, SEL, UIEdgeInsets);
            ((SetInsetsFn)objc_msgSend)(settings, setSafeAreaLandLeftSel, safeInsets);
        }

        SEL setLevelSel = NSSelectorFromString(@"setLevel:");
        if ([settings respondsToSelector:setLevelSel]) {
            typedef void (*SetDoubleFn)(id, SEL, double);
            ((SetDoubleFn)objc_msgSend)(settings, setLevelSel, 1.0);
        }

        SEL setStyleSel = NSSelectorFromString(@"setUserInterfaceStyle:");
        if ([settings respondsToSelector:setStyleSel]) {
            typedef void (*SetIntFn)(id, SEL, NSInteger);
            ((SetIntFn)objc_msgSend)(settings, setStyleSel, [self resolvedUserInterfaceStyle]);
        }

        SEL setDeviceModeSel = NSSelectorFromString(@"setDeviceOrientationEventsEnabled:");
        if ([settings respondsToSelector:setDeviceModeSel]) {
            typedef void (*SetBoolFn)(id, SEL, BOOL);
            ((SetBoolFn)objc_msgSend)(settings, setDeviceModeSel, YES);
        }

        SEL setStatusBarStyleSel = NSSelectorFromString(@"setStatusBarStyleOverridesToSuppress:");
        if ([settings respondsToSelector:setStatusBarStyleSel]) {
            typedef void (*SetIntFn)(id, SEL, NSInteger);
            ((SetIntFn)objc_msgSend)(settings, setStatusBarStyleSel, 0);
        }

        SEL setCanShowAlertsSel = NSSelectorFromString(@"setCanShowAlerts:");
        if ([settings respondsToSelector:setCanShowAlertsSel]) {
            typedef void (*SetBoolFn)(id, SEL, BOOL);
            ((SetBoolFn)objc_msgSend)(settings, setCanShowAlertsSel, YES);
        }

        SEL setStatusBarDisabledSel = NSSelectorFromString(@"setStatusBarDisabled:");
        if ([settings respondsToSelector:setStatusBarDisabledSel]) {
            typedef void (*SetBoolFn)(id, SEL, BOOL);
            ((SetBoolFn)objc_msgSend)(settings, setStatusBarDisabledSel, YES);
        }

        SEL setPersistenceIDSel = NSSelectorFromString(@"setPersistenceIdentifier:");
        if ([settings respondsToSelector:setPersistenceIDSel]) {
            NSString *persistenceID = [NSString stringWithFormat:@"sceneID:LiveProcess-%@",
                                       self.sessionID ?: @"default"];
            typedef void (*SetObjFn)(id, SEL, id);
            ((SetObjFn)objc_msgSend)(settings, setPersistenceIDSel, persistenceID);
        }
    } @catch (NSException *exception) {
        self.lastErrorMessage = [NSString stringWithFormat:@"更新场景配置时发生异常：%@", exception.reason ?: exception.name];
    }
}

- (void)attachEmbeddedSceneViewIfNeeded {
    if (!self.isViewLoaded || !self.embeddedSceneVC) {
        return;
    }
    UIViewController *child = self.embeddedSceneVC;
    if (child.parentViewController == self && child.view.superview == self.view) {
        return;
    }
    [self addChildViewController:child];
    UIView *sceneView = child.view;
    sceneView.translatesAutoresizingMaskIntoConstraints = NO;
    sceneView.clipsToBounds = YES;
    [self.view addSubview:sceneView];
    [NSLayoutConstraint activateConstraints:@[
        [sceneView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [sceneView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [sceneView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [sceneView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    ]];
    [child didMoveToParentViewController:self];
}

- (BOOL)activateSceneWithError:(NSError * _Nullable * _Nullable)errorOut {
    if (errorOut) *errorOut = nil;
    if (self.invalidated) {
        NSError *err = sg_scene_error(2001, @"场景宿主视图控制器已销毁，无法激活。");
        self.lastErrorMessage = err.localizedDescription;
        if (errorOut) *errorOut = err;
        return NO;
    }
    if (self.sceneActivated) {
        return YES;
    }
    if (!self.processIdentity) {
        NSError *err = sg_scene_error(2002, @"缺少 Guest 进程的 RBSProcessIdentity，无法创建原生场景。");
        self.lastErrorMessage = err.localizedDescription;
        if (errorOut) *errorOut = err;
        return NO;
    }

    sg_ensure_scene_frameworks_loaded();

    Class hostingClass = NSClassFromString(@"_UISceneHostingController");
    Class advConfigClass = NSClassFromString(@"_UISceneHostingControllerAdvancedConfiguration");
    Class specClass = NSClassFromString(@"UIApplicationSceneSpecification");

    if (!hostingClass) {
        NSError *err = sg_scene_error(2003, @"当前 iOS 系统不可用 _UISceneHostingController，无法嵌入原生 Guest 界面。");
        self.lastErrorMessage = err.localizedDescription;
        if (errorOut) *errorOut = err;
        return NO;
    }
    if (!advConfigClass) {
        NSError *err = sg_scene_error(2004, @"当前 iOS 系统不可用 _UISceneHostingControllerAdvancedConfiguration，无法配置原生场景。");
        self.lastErrorMessage = err.localizedDescription;
        if (errorOut) *errorOut = err;
        return NO;
    }

    @try {
        // 1. Construct _UISceneHostingControllerAdvancedConfiguration with processIdentity.
        id config = nil;
        SEL initWithIdentitySel = NSSelectorFromString(@"initWithProcessIdentity:");
        if ([advConfigClass instancesRespondToSelector:initWithIdentitySel]) {
            typedef id (*InitIdentityFn)(id, SEL, id);
            config = ((InitIdentityFn)objc_msgSend)([advConfigClass alloc], initWithIdentitySel, self.processIdentity);
        } else {
            config = [[advConfigClass alloc] init];
            SEL setIdentitySel = NSSelectorFromString(@"setProcessIdentity:");
            if (config && [config respondsToSelector:setIdentitySel]) {
                typedef void (*SetObjFn)(id, SEL, id);
                ((SetObjFn)objc_msgSend)(config, setIdentitySel, self.processIdentity);
            }
        }
        if (!config) {
            NSError *err = sg_scene_error(2005, @"初始化 _UISceneHostingControllerAdvancedConfiguration 失败。");
            self.lastErrorMessage = err.localizedDescription;
            if (errorOut) *errorOut = err;
            return NO;
        }

        // 2. Attach UIApplicationSceneSpecification.specification.
        id spec = nil;
        if (specClass) {
            SEL specSel = NSSelectorFromString(@"specification");
            if ([specClass respondsToSelector:specSel]) {
                typedef id (*SpecFn)(id, SEL);
                spec = ((SpecFn)objc_msgSend)(specClass, specSel);
            } else {
                spec = [[specClass alloc] init];
            }
        }
        SEL setSpecSel = NSSelectorFromString(@"setSceneSpecification:");
        if (spec && [config respondsToSelector:setSpecSel]) {
            typedef void (*SetObjFn)(id, SEL, id);
            ((SetObjFn)objc_msgSend)(config, setSpecSel, spec);
        }

        // 3. Detect iOS 27+ vs iOS 17-26 scene hosting APIs dynamically.
        NSOperatingSystemVersion osVer = NSProcessInfo.processInfo.operatingSystemVersion;
        SEL setInitSettingsSel = NSSelectorFromString(@"setInitialSettingsUpdater:");
        SEL setInitClientSettingsSel = NSSelectorFromString(@"setInitialClientSettingsUpdater:");
        SEL addExtensionSel = NSSelectorFromString(@"addExtension:");
        SEL setAdditionalExtsSel = NSSelectorFromString(@"setAdditionalExtensions:");

        BOOL useIOS27Branch = (osVer.majorVersion >= 27) ||
                              ([config respondsToSelector:setInitSettingsSel] &&
                               ([config respondsToSelector:addExtensionSel] ||
                                [hostingClass instancesRespondToSelector:addExtensionSel]));

        CGRect initialFrame = [self resolvedSceneFrame];
        UIEdgeInsets initialInsets = [self resolvedSafeAreaInsets];
        NSInteger initialOrientation = [self resolvedInterfaceOrientationForFrame:initialFrame];

        Class ext27Class = NSClassFromString(@"_UISceneEventDeferringExtension")
            ?: NSClassFromString(@"_UISceneHostingEventDeferringExtension");

        __weak typeof(self) weakSelf = self;

        if (useIOS27Branch) {
            self.iosHostingBranch = @"ios27_plus";
            if ([config respondsToSelector:setInitSettingsSel]) {
                typedef void (*SetUpdaterFn)(id, SEL, void (^)(id));
                ((SetUpdaterFn)objc_msgSend)(config, setInitSettingsSel, ^(id mutableSettings) {
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf) return;
                    [strongSelf applyMutableSceneSettings:mutableSettings
                                                    frame:initialFrame
                                               safeInsets:initialInsets
                                               foreground:YES
                                              orientation:initialOrientation];
                });
            }
            if ([config respondsToSelector:setInitClientSettingsSel]) {
                typedef void (*SetUpdaterFn)(id, SEL, void (^)(id));
                ((SetUpdaterFn)objc_msgSend)(config, setInitClientSettingsSel, ^(id mutableClientSettings) {
                    (void)mutableClientSettings;
                });
            }
            if (ext27Class && [config respondsToSelector:addExtensionSel]) {
                typedef void (*AddExtFn)(id, SEL, Class);
                ((AddExtFn)objc_msgSend)(config, addExtensionSel, ext27Class);
            } else if (ext27Class && ![hostingClass instancesRespondToSelector:addExtensionSel] &&
                       [config respondsToSelector:setAdditionalExtsSel]) {
                typedef void (*SetObjFn)(id, SEL, id);
                ((SetObjFn)objc_msgSend)(config, setAdditionalExtsSel, [NSOrderedSet orderedSetWithObject:ext27Class]);
            }
        } else {
            self.iosHostingBranch = @"ios17_26";
            Class deferExtClass = NSClassFromString(@"_UISceneHostingEventDeferringExtension");
            if (deferExtClass && [config respondsToSelector:setAdditionalExtsSel]) {
                typedef void (*SetObjFn)(id, SEL, id);
                ((SetObjFn)objc_msgSend)(config, setAdditionalExtsSel, [NSOrderedSet orderedSetWithObject:deferExtClass]);
            }
        }

        // 4. Instantiate _UISceneHostingController.
        SEL initAdvSel = NSSelectorFromString(@"initWithAdvancedConfiguration:");
        if (![hostingClass instancesRespondToSelector:initAdvSel]) {
            NSError *err = sg_scene_error(2006, @"_UISceneHostingController 缺少 initWithAdvancedConfiguration: 接口，无法挂载场景。");
            self.lastErrorMessage = err.localizedDescription;
            if (errorOut) *errorOut = err;
            return NO;
        }
        typedef id (*InitAdvFn)(id, SEL, id);
        id hosting = ((InitAdvFn)objc_msgSend)([hostingClass alloc], initAdvSel, config);
        if (!hosting) {
            NSError *err = sg_scene_error(2007, @"创建 _UISceneHostingController 实例失败。");
            self.lastErrorMessage = err.localizedDescription;
            if (errorOut) *errorOut = err;
            return NO;
        }
        self.hostingController = hosting;

        // 5. iOS 27+ explicit addExtension: on hosting, configureScene, and event deferring component tuning.
        if (useIOS27Branch) {
            if (ext27Class && [hosting respondsToSelector:addExtensionSel]) {
                typedef void (*AddExtFn)(id, SEL, Class);
                ((AddExtFn)objc_msgSend)(hosting, addExtensionSel, ext27Class);
            }
            SEL configureSceneSel = NSSelectorFromString(@"configureScene");
            if ([hosting respondsToSelector:configureSceneSel]) {
                typedef void (*VoidFn)(id, SEL);
                ((VoidFn)objc_msgSend)(hosting, configureSceneSel);
            }
            id deferComponent = sg_safe_ivar_or_selector(hosting, @"_eventDeferringComponent", @"_eventDeferringComponent");
            if (deferComponent) {
                @try {
                    [deferComponent setValue:self forKey:@"_firstResponderTrackingSelectionPath"];
                } @catch (NSException *exception) {
                    (void)exception;
                }
                SEL setGrantSel = NSSelectorFromString(@"setGrantBehavior:");
                if ([deferComponent respondsToSelector:setGrantSel]) {
                    typedef void (*SetIntFn)(id, SEL, NSInteger);
                    ((SetIntFn)objc_msgSend)(deferComponent, setGrantSel, 2);
                }
                SEL setSelectSel = NSSelectorFromString(@"setSelectionRequestBehavior:");
                if ([deferComponent respondsToSelector:setSelectSel]) {
                    typedef void (*SetIntFn)(id, SEL, NSInteger);
                    ((SetIntFn)objc_msgSend)(deferComponent, setSelectSel, 2);
                }
            }
        }

        // 6. Retrieve sceneViewController and embed it into self.view.
        id rawSceneVC = sg_safe_ivar_or_selector(hosting, @"sceneViewController", @"sceneViewController");
        if ([rawSceneVC isKindOfClass:[UIViewController class]]) {
            self.embeddedSceneVC = (UIViewController *)rawSceneVC;
        } else if ([hosting isKindOfClass:[UIViewController class]]) {
            self.embeddedSceneVC = (UIViewController *)hosting;
        } else {
            NSError *err = sg_scene_error(2008, @"未能从 _UISceneHostingController 获取 sceneViewController。");
            self.lastErrorMessage = err.localizedDescription;
            if (errorOut) *errorOut = err;
            [self invalidate];
            return NO;
        }

        [self loadViewIfNeeded];
        [self attachEmbeddedSceneViewIfNeeded];
        [self registerLifecycleObserversIfNeeded];

        // 7. Retrieve _scenePresenter and FBScene (iOS 17-26 mounts _scenePresenter on sceneViewController.view),
        //    then activate and foreground.
        UIView *sceneContentView = self.embeddedSceneVC.view;
        id presenter = sg_safe_ivar_or_selector(sceneContentView, @"_scenePresenter", @"_scenePresenter");
        if (!presenter) {
            presenter = sg_safe_ivar_or_selector(sceneContentView, @"scenePresenter", @"scenePresenter");
        }
        if (!presenter) {
            presenter = sg_safe_ivar_or_selector(hosting, @"_scenePresenter", @"_scenePresenter");
        }
        if (!presenter) {
            presenter = sg_safe_ivar_or_selector(hosting, @"scenePresenter", @"scenePresenter");
        }
        self.scenePresenter = presenter;

        id scene = nil;
        if (presenter) {
            scene = sg_safe_ivar_or_selector(presenter, @"scene", @"scene");
            if (!scene) {
                scene = sg_safe_ivar_or_selector(presenter, @"_scene", @"_scene");
            }
        }
        if (!scene) {
            scene = sg_safe_ivar_or_selector(hosting, @"scene", @"scene");
        }
        if (!scene) {
            scene = sg_safe_ivar_or_selector(hosting, @"_scene", @"_scene");
        }
        self.fbScene = scene;

        if (!scene && !presenter) {
            NSError *err = sg_scene_error(2009, @"未能获取底层 FBScene 或 _scenePresenter，无法激活原生界面。");
            self.lastErrorMessage = err.localizedDescription;
            if (errorOut) *errorOut = err;
            [self invalidate];
            return NO;
        }

        if (presenter) {
            SEL activateSel = NSSelectorFromString(@"activate");
            if ([presenter respondsToSelector:activateSel]) {
                typedef void (*VoidFn)(id, SEL);
                ((VoidFn)objc_msgSend)(presenter, activateSel);
            }
        }

        self.sceneActivated = YES;
        self.desiredForeground = YES;
        [self updateSceneSettingsWithFrame:initialFrame
                                safeInsets:initialInsets
                                foreground:YES
                               orientation:initialOrientation];
        return YES;
    } @catch (NSException *exception) {
        NSError *err = sg_scene_error(2010, [NSString stringWithFormat:@"激活原生场景时出现异常：%@",
                                             exception.reason ?: exception.name]);
        self.lastErrorMessage = err.localizedDescription;
        if (errorOut) *errorOut = err;
        [self invalidate];
        return NO;
    }
}

- (void)updateSceneSettingsWithFrame:(CGRect)frame
                          safeInsets:(UIEdgeInsets)safeInsets
                          foreground:(BOOL)foreground
                         orientation:(NSInteger)orientation {
    if (!self.fbScene || self.invalidated) {
        return;
    }
    self.lastAppliedBounds = frame;
    self.lastAppliedSafeArea = safeInsets;
    self.lastAppliedOrientation = orientation;

    id scene = self.fbScene;
    SEL updateWithBlockSel = NSSelectorFromString(@"updateSettingsWithBlock:");
    SEL performUpdateSel = NSSelectorFromString(@"performUpdate:");

    __weak typeof(self) weakSelf = self;
    @try {
        if ([scene respondsToSelector:updateWithBlockSel]) {
            typedef void (*UpdateBlockFn)(id, SEL, void (^)(id));
            ((UpdateBlockFn)objc_msgSend)(scene, updateWithBlockSel, ^(id mutableSettings) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf applyMutableSceneSettings:mutableSettings
                                                frame:frame
                                           safeInsets:safeInsets
                                           foreground:foreground
                                          orientation:orientation];
            });
        } else if ([scene respondsToSelector:performUpdateSel]) {
            typedef void (*PerformUpdateFn)(id, SEL, void (^)(id, id));
            ((PerformUpdateFn)objc_msgSend)(scene, performUpdateSel, ^(id mutableSettings, id transitionContext) {
                (void)transitionContext;
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                [strongSelf applyMutableSceneSettings:mutableSettings
                                                frame:frame
                                           safeInsets:safeInsets
                                           foreground:foreground
                                          orientation:orientation];
            });
        }
    } @catch (NSException *exception) {
        self.lastErrorMessage = [NSString stringWithFormat:@"同步场景尺寸/前后台状态失败：%@",
                                 exception.reason ?: exception.name];
    }
}

- (void)setSceneForeground:(BOOL)foreground {
    if (self.invalidated || !self.sceneActivated) {
        return;
    }
    self.desiredForeground = foreground;
    CGRect frame = [self resolvedSceneFrame];
    UIEdgeInsets insets = [self resolvedSafeAreaInsets];
    NSInteger orientation = [self resolvedInterfaceOrientationForFrame:frame];
    [self updateSceneSettingsWithFrame:frame
                            safeInsets:insets
                            foreground:foreground
                           orientation:orientation];
}

- (void)syncSceneGeometry {
    if (self.invalidated || !self.sceneActivated) {
        return;
    }
    CGRect frame = [self resolvedSceneFrame];
    UIEdgeInsets insets = [self resolvedSafeAreaInsets];
    NSInteger orientation = [self resolvedInterfaceOrientationForFrame:frame];
    if (CGRectEqualToRect(frame, self.lastAppliedBounds) &&
        UIEdgeInsetsEqualToEdgeInsets(insets, self.lastAppliedSafeArea) &&
        orientation == self.lastAppliedOrientation) {
        return;
    }
    [self updateSceneSettingsWithFrame:frame
                            safeInsets:insets
                            foreground:self.desiredForeground
                           orientation:orientation];
}

- (void)invalidate {
    if (self.invalidated) {
        return;
    }
    self.invalidated = YES;
    self.sceneActivated = NO;

    if (self.observersRegistered) {
        self.observersRegistered = NO;
        [NSNotificationCenter.defaultCenter removeObserver:self];
    }

    id presenter = self.scenePresenter;
    self.scenePresenter = nil;
    if (presenter) {
        @try {
            SEL deactivateSel = NSSelectorFromString(@"deactivate");
            if ([presenter respondsToSelector:deactivateSel]) {
                typedef void (*VoidFn)(id, SEL);
                ((VoidFn)objc_msgSend)(presenter, deactivateSel);
            }
            SEL invalidateSel = NSSelectorFromString(@"invalidate");
            if ([presenter respondsToSelector:invalidateSel]) {
                typedef void (*VoidFn)(id, SEL);
                ((VoidFn)objc_msgSend)(presenter, invalidateSel);
            }
        } @catch (NSException *exception) {
            (void)exception;
        }
    }

    id hosting = self.hostingController;
    self.hostingController = nil;
    if (hosting) {
        @try {
            SEL invalidateSel = NSSelectorFromString(@"invalidate");
            if ([hosting respondsToSelector:invalidateSel]) {
                typedef void (*VoidFn)(id, SEL);
                ((VoidFn)objc_msgSend)(hosting, invalidateSel);
            }
        } @catch (NSException *exception) {
            (void)exception;
        }
    }

    self.fbScene = nil;

    UIViewController *child = self.embeddedSceneVC;
    self.embeddedSceneVC = nil;
    if (child) {
        void (^detach)(void) = ^{
            [child willMoveToParentViewController:nil];
            [child.view removeFromSuperview];
            [child removeFromParentViewController];
        };
        if ([NSThread isMainThread]) {
            detach();
        } else {
            dispatch_async(dispatch_get_main_queue(), detach);
        }
    }
}

- (void)dealloc {
    if (self.observersRegistered) {
        [NSNotificationCenter.defaultCenter removeObserver:self];
        self.observersRegistered = NO;
    }
    if (self.scenePresenter) {
        @try {
            SEL invalidateSel = NSSelectorFromString(@"invalidate");
            if ([self.scenePresenter respondsToSelector:invalidateSel]) {
                typedef void (*VoidFn)(id, SEL);
                ((VoidFn)objc_msgSend)(self.scenePresenter, invalidateSel);
            }
        } @catch (NSException *exception) {
            (void)exception;
        }
        self.scenePresenter = nil;
    }
}

@end

#endif
