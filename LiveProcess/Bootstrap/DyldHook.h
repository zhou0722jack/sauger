/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Pure dyld4 API vtable hook without external patchcache dependencies.
 * Streamlined from LiveContainer / Nyxian 0.11.4 (AGPL-3.0-or-later).
 */

#ifndef SAUGER_DYLD_HOOK_H
#define SAUGER_DYLD_HOOK_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

bool performHookDyldApi(const char *functionName,
                        uint32_t adrpOffset,
                        void **origFunction,
                        void *hookFunction);

#ifdef __cplusplus
}
#endif

#endif /* SAUGER_DYLD_HOOK_H */
