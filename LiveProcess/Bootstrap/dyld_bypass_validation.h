/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * dyld library-validation bypass and dyld-internal mmap/fcntl signature scanner.
 * Ported from LiveContainer commit e852c6481882be5454e22e22cb58dfbb13cfa7ef
 * (LiveContainer/dyld_bypass_validation.{h,m}, AGPL-3.0-or-later).
 * Original approach: https://blog.xpnsec.com/restoring-dyld-memory-loading
 */

#ifndef SAUGER_DYLD_BYPASS_VALIDATION_H
#define SAUGER_DYLD_BYPASS_VALIDATION_H

#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void *(*SGMMapFn)(void *addr, size_t len, int prot, int flags, int fd, off_t offset);
typedef int (*SGFcntlFn)(int fildes, int cmd, void *param);

extern SGMMapFn orig_dyld_mmap;
extern SGFcntlFn orig_dyld_fcntl;

extern void *__mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset);
extern int __fcntl(int fildes, int cmd, void *param);

void searchDyldFunctions(void);
char *searchDyldFunction(char *base, const char *signature, int length);
void init_bypassDyldLibValidation(void);

/* Anonymous-memory fallback for `mmap(PROT_EXEC)` on files the sandbox refuses
 * to map executable. Only usable when JIT / CS_DEBUGGED permits mprotect(PROT_EXEC). */
void *SGDyldBypassMmapExecFallback(void *addr, size_t len, int prot, int flags, int fd, off_t offset);

#ifdef __cplusplus
}
#endif

#endif /* SAUGER_DYLD_BYPASS_VALIDATION_H */
