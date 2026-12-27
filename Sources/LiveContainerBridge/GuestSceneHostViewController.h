/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Host-side native FBScene / _UISceneHostingController container view controller
 * for embedding a running LiveProcess Guest app inside Sauger's Simulator pane.
 * Uses strictly public headers and runtime dynamic resolution (no private stubs).
 */

#import <Foundation/Foundation.h>

#if defined(__APPLE__)
#import <TargetConditionals.h>
#endif

#if TARGET_OS_IOS
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface SGGuestSceneHostViewController : UIViewController

@property (nonatomic, copy, readonly) NSString *sessionID;
@property (nonatomic, assign, readonly) pid_t guestPID;
@property (nonatomic, assign, readonly) BOOL sceneActivated;
@property (nonatomic, copy, readonly) NSString *iosHostingBranch;
@property (nonatomic, copy, readonly, nullable) NSString *lastErrorMessage;

- (instancetype)initWithSessionID:(NSString *)sessionID
                         guestPID:(pid_t)guestPID
                  processIdentity:(id)processIdentity
                        fbProcess:(nullable id)fbProcess NS_DESIGNATED_INITIALIZER;

- (instancetype)initWithNibName:(nullable NSString *)nibNameOrNil
                         bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

/// Activates the embedded _UISceneHostingController + FBScene presenter.
/// Must be called on the main thread. Returns YES only when scene presentation
/// and foreground activation both succeed.
- (BOOL)activateSceneWithError:(NSError * _Nullable * _Nullable)errorOut;

/// Updates scene foreground state (used for background/foreground synchronization).
- (void)setSceneForeground:(BOOL)foreground;

/// Synchronizes current view bounds and safeAreaInsets into FBScene settings.
- (void)syncSceneGeometry;

/// Releases the scene presenter, detaches child hosting VC, and removes observers.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
#endif
