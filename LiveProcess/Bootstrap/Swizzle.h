/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Objective-C method swizzling helper for Sauger LiveProcess.
 * Streamlined from Nyxian 0.11.4 / LiveContainer (AGPL-3.0-or-later).
 */

#ifndef SAUGER_SWIZZLE_H
#define SAUGER_SWIZZLE_H

#include <stdint.h>
#include <objc/runtime.h>

typedef enum : uint8_t {
    kSwizzleReturnSuccess = 0,
    kSwizzleReturnArguments = 1,
    kSwizzleReturnMethodType = 2,
} SwizzleReturn;

typedef enum : uint8_t {
    kSwizzleMethodTypeClass = 0,
    kSwizzleMethodTypeInstance = 1,
    kSwizzleMethodTypeUnknown = 2,
} SwizzleMethodType;

SwizzleReturn SwizzleObjCMethod(SEL originalAction,
                                Class originalClass,
                                SEL replacementAction,
                                Class replacementClass,
                                SwizzleMethodType swizzleMethodType);

#endif /* SAUGER_SWIZZLE_H */
