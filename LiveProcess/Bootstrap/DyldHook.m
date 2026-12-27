/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Pure dyld4 API vtable hook without external patchcache dependencies.
 * Streamlined from LiveContainer / Nyxian 0.11.4 (AGPL-3.0-or-later) with
 * defensive bounds, null-pointer, and TPRO checks.
 */

#import "DyldHook.h"
#import "SGUtils.h"
#include "litehook.h"

#include <dlfcn.h>
#include <mach/mach.h>
#include <ptrauth.h>
#include <sys/mman.h>

bool performHookDyldApi(const char *functionName,
                        uint32_t adrpOffset,
                        void **origFunction,
                        void *hookFunction)
{
    if (!functionName || !functionName[0] || !hookFunction) {
        SGLog("performHookDyldApi: invalid arguments");
        return false;
    }

    void *rawBase = dlsym(RTLD_DEFAULT, functionName);
    if (!rawBase) {
        SGLog("performHookDyldApi: dlsym(%s) returned NULL", functionName);
        return false;
    }

    uint32_t *baseAddr = (uint32_t *)ptrauth_strip(rawBase, ptrauth_key_function_pointer);
    if (!SGIsReadableAddress(baseAddr, sizeof(uint32_t) * 16)) {
        SGLog("performHookDyldApi: unreadable base address for %s", functionName);
        return false;
    }

    uint32_t *scanStart = baseAddr + adrpOffset;
    uint32_t *scanEnd = baseAddr + 200;
    uint32_t *adrpInstPtr = NULL;

    /* Locate dyld4 thunk sequence: ADRP xN, page; LDR x0, [xN, #off]; LDR x16, [x0] */
    for (uint32_t *cur = scanStart; cur + 3 < scanEnd; ++cur) {
        if (!SGIsReadableAddress(cur, sizeof(uint32_t) * 7)) {
            break;
        }
        if ((*cur & 0x9F000000u) != 0x90000000u) {
            continue;
        }
        if ((*(cur + 1) & 0xFFC00000u) != 0xF9400000u) {
            continue;
        }
        if ((*(cur + 2) & 0xFFC00000u) != 0xF9400000u) {
            continue;
        }
        adrpInstPtr = cur;
        break;
    }

    if (!adrpInstPtr) {
        SGLog("performHookDyldApi: failed to locate ADRP+LDR pattern for %s", functionName);
        return false;
    }

    uint64_t gdyldAddr = aarch64_emulate_adrp_ldr(*adrpInstPtr, *(adrpInstPtr + 1), (uint64_t)adrpInstPtr);
    if (!gdyldAddr || !SGIsReadableAddress((const void *)gdyldAddr, sizeof(void *))) {
        SGLog("performHookDyldApi: invalid gAPIs address for %s", functionName);
        return false;
    }

    void *dyldInstance = *(void **)gdyldAddr;
    if (!dyldInstance || !SGIsReadableAddress(dyldInstance, sizeof(void *))) {
        SGLog("performHookDyldApi: invalid dyld4 instance pointer for %s", functionName);
        return false;
    }

    void *rawVtablePtr = *(void **)dyldInstance;
    void *vtablePtr = ptrauth_strip(rawVtablePtr, ptrauth_key_process_independent_data);
    if (!vtablePtr || !SGIsReadableAddress(vtablePtr, sizeof(void *))) {
        SGLog("performHookDyldApi: invalid dyld4 vtable pointer for %s", functionName);
        return false;
    }

    void *vtableFunctionPtr = NULL;
    uint32_t *movInstPtr = adrpInstPtr + 6;

    if (SGIsReadableAddress(movInstPtr, sizeof(uint32_t)) &&
        ((*movInstPtr & 0x7F800000u) == 0x52800000u)) {
        /* arm64e: MOVZ wN, #imm16 + ADD + LDR */
        uint32_t imm16 = (*movInstPtr & 0x1FFFE0u) >> 5;
        vtableFunctionPtr = (uint8_t *)vtablePtr + imm16;
    } else if (SGIsReadableAddress(movInstPtr, sizeof(uint32_t)) &&
               ((*movInstPtr & 0xFFE00C00u) == 0xF8400C00u)) {
        /* arm64e: LDR xN, [xM, #imm9]! */
        uint32_t imm9 = (*movInstPtr & 0x1FF000u) >> 12;
        vtableFunctionPtr = (uint8_t *)vtablePtr + imm9;
    } else {
        /* arm64: LDR xN, [xM, #imm12 << size] */
        for (uint32_t delta = 3; delta <= 5; delta++) {
            uint32_t *ldrInstPtr = adrpInstPtr + delta;
            if (!SGIsReadableAddress(ldrInstPtr, sizeof(uint32_t))) {
                break;
            }
            if ((*ldrInstPtr & 0xBFC00000u) == 0xB9400000u) {
                uint32_t sizeShift = (*ldrInstPtr & 0xC0000000u) >> 30;
                uint32_t imm12 = (*ldrInstPtr & 0x3FFC00u) >> 10;
                vtableFunctionPtr = (uint8_t *)vtablePtr + ((uintptr_t)imm12 << sizeShift);
                break;
            }
        }
    }

    if (!vtableFunctionPtr || !SGIsReadableAddress(vtableFunctionPtr, sizeof(void *))) {
        SGLog("performHookDyldApi: unable to resolve vtable slot for %s", functionName);
        return false;
    }

    bool usedTPRO = false;
    bool needsTPRORevert = false;
    kern_return_t kr = builtin_vm_protect(
        mach_task_self(),
        (mach_vm_address_t)vtableFunctionPtr,
        sizeof(uintptr_t),
        false,
        PROT_READ | PROT_WRITE | VM_PROT_COPY);

    if (kr != KERN_SUCCESS) {
        if (!os_tpro_is_supported()) {
            SGLog("performHookDyldApi: vm_protect failed (%d) and TPRO unsupported for %s", kr, functionName);
            return false;
        }
        usedTPRO = true;
        if (!os_thread_self_tpro_is_writeable()) {
            os_thread_self_restrict_tpro_to_rw();
            needsTPRORevert = true;
        }
    }

    if (origFunction != NULL) {
        *origFunction = *(void **)vtableFunctionPtr;
    }

    *(uint64_t *)vtableFunctionPtr = (uint64_t)hookFunction;

    if (!usedTPRO) {
        builtin_vm_protect(
            mach_task_self(),
            (mach_vm_address_t)vtableFunctionPtr,
            sizeof(uintptr_t),
            false,
            PROT_READ);
    } else if (needsTPRORevert) {
        os_thread_self_restrict_tpro_to_ro();
    }

    return true;
}
