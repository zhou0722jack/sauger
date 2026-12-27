/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Guest runtime isolation hooks (NSUserDefaults, NSFileManager, UIKit)
 * for Sauger LiveProcess.
 */

#ifndef SAUGER_GUEST_HOOKS_H
#define SAUGER_GUEST_HOOKS_H

#ifdef __cplusplus
extern "C" {
#endif

void NSUserDefaultsGuestHooksInit(void);
void NSFileManagerGuestHooksInit(void);
void UIKitGuestHooksInit(void);

#ifdef __cplusplus
}
#endif

#endif /* SAUGER_GUEST_HOOKS_H */
