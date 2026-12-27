/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Low-level arm64, Mach-O, and CoreFoundation utilities for Sauger LiveProcess.
 * Streamlined from LiveContainer / Nyxian 0.11.4 (AGPL-3.0-or-later) with zero
 * APSL headers (uses fixed arm64 16-byte CF runtime base size).
 */

#ifndef SAUGER_SGUTILS_H
#define SAUGER_SGUTILS_H

#import <Foundation/Foundation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdbool.h>
#include <stdint.h>
#include <mach/mach.h>
#include <mach-o/loader.h>

/* Fixed size of the CoreFoundation runtime base header on 64-bit arm64 (isa + cfinfo/rc). */
#define SG_CF_RUNTIME_BASE_SIZE ((size_t)16)

typedef enum {
    __CFBundleUnknownBinary = 0,
    __CFBundleCFMBinary = 1,
    __CFBundleDYLDExecutableBinary = 2,
    __CFBundleDYLDBundleBinary = 3,
    __CFBundleDYLDFrameworkBinary = 4,
    __CFBundleDLLBinary = 5,
    __CFBundleUnreadableBinary = 6,
    __CFBundleNoBinary = 7,
    __CFBundleELFBinary = 8
} __CFPBinaryType;

#ifdef __cplusplus
extern "C" {
#endif

extern const char **_CFGetProgname(void);
extern const char **_CFGetProcessPath(void);
extern int _NSGetExecutablePath(char *buf, uint32_t *bufsize);

void SGLog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

kern_return_t builtin_vm_protect(mach_port_name_t task,
                                 mach_vm_address_t address,
                                 mach_vm_size_t size,
                                 boolean_t set_max,
                                 vm_prot_t new_prot);

uint64_t aarch64_emulate_adrp_ldr(uint32_t instruction,
                                  uint32_t ldrInstruction,
                                  uint64_t pc);

bool SGIsReadableAddress(const void *ptr, size_t len);
void *SGGetDyldBase(void);
uintptr_t SGFindSymbolOffsetInFile(const char *path, const char *symbol);

typedef int (*SGGuestMainFn)(int argc, char *argv[]);
SGGuestMainFn SGGetMachOEntryPointOfHeader(void *handle);

Boolean CFSwap(CFTypeRef ref1, CFTypeRef ref2);
void CFBundleSetBinaryType(CFBundleRef bundle, __CFPBinaryType type);
__CFPBinaryType CFBundleGetBinaryType(CFBundleRef bundle);

#ifdef __cplusplus
}
#endif

#endif /* SAUGER_SGUTILS_H */
