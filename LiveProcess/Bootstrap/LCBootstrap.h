/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Guest bundle, executable path, and Mach-O dylib bootstrap for Sauger LiveProcess.
 * Streamlined from LiveContainer / Nyxian 0.11.4 (AGPL-3.0-or-later).
 */

#ifndef SAUGER_LCBOOTSTRAP_H
#define SAUGER_LCBOOTSTRAP_H

#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

extern uint32_t sgAppMainImageIndex;
extern void *sgAppExecutableHandle;

void *SGGetGuestAppHeader(void);
void *SGDlopenGuestExecutable(const char *path, int mode);

void SGSetGuestDataContainerPath(NSString *dataContainerPath);
NSString *SGGetGuestDataContainerPath(void);

BOOL SGOverwriteMainBundleAndExecutablePath(NSString *bundlePath, NSString *executablePath);

__attribute__((visibility("default")))
int SGBootstrapGuestExecutable(NSString *executablePath, int argc, char *argv[]);

void DyldHooksInit(bool hookDlopen, uint32_t spoofSDKVersion);
void DyldGuestLoadedInit(void);
void NSUserDefaultsGuestHooksInit(void);
void NSFileManagerGuestHooksInit(void);
void UIKitGuestHooksInit(void);

#ifdef __cplusplus
}
#endif

#endif /* SAUGER_LCBOOTSTRAP_H */
