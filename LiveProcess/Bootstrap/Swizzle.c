/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Objective-C method swizzling helper for Sauger LiveProcess.
 * Streamlined from Nyxian 0.11.4 / LiveContainer (AGPL-3.0-or-later).
 */

#include "Swizzle.h"

typedef struct {
    Method method;
    SwizzleMethodType type;
} SwizzleMethod;

static SwizzleMethod SwizzleGetMethod(Class cls,
                                      SEL selector,
                                      SwizzleMethodType swizzleMethodType)
{
    SwizzleMethod swizzleMethod = { .method = NULL, .type = swizzleMethodType };
    if (cls == Nil || selector == NULL) {
        swizzleMethod.type = kSwizzleMethodTypeUnknown;
        return swizzleMethod;
    }

    switch (swizzleMethodType) {
        case kSwizzleMethodTypeClass:
            swizzleMethod.method = class_getClassMethod(cls, selector);
            break;
        case kSwizzleMethodTypeInstance:
            swizzleMethod.method = class_getInstanceMethod(cls, selector);
            break;
        default:
            swizzleMethod.type = kSwizzleMethodTypeUnknown;
            break;
    }

    if (swizzleMethod.method == NULL) {
        swizzleMethod.type = kSwizzleMethodTypeUnknown;
    }

    return swizzleMethod;
}

SwizzleReturn SwizzleObjCMethod(SEL originalAction,
                                Class originalClass,
                                SEL replacementAction,
                                Class replacementClass,
                                SwizzleMethodType swizzleMethodType)
{
    if (originalAction == NULL || originalClass == Nil || replacementAction == NULL) {
        return kSwizzleReturnArguments;
    }

    SwizzleMethod originalMethod = SwizzleGetMethod(originalClass, originalAction, swizzleMethodType);
    SwizzleMethod replacementMethod = SwizzleGetMethod(
        replacementClass ? replacementClass : originalClass,
        replacementAction,
        swizzleMethodType);
    if (originalMethod.method == NULL || replacementMethod.method == NULL) {
        return kSwizzleReturnArguments;
    }

    Class targetClass = (swizzleMethodType == kSwizzleMethodTypeClass)
        ? object_getClass((id)originalClass)
        : originalClass;

    if (replacementClass != Nil) {
        class_addMethod(targetClass,
                        replacementAction,
                        method_getImplementation(replacementMethod.method),
                        method_getTypeEncoding(replacementMethod.method));
        replacementMethod = SwizzleGetMethod(originalClass, replacementAction, swizzleMethodType);
        if (replacementMethod.method == NULL) {
            return kSwizzleReturnArguments;
        }
    }

    method_exchangeImplementations(originalMethod.method, replacementMethod.method);
    return kSwizzleReturnSuccess;
}
