/*
 * SPDX-License-Identifier: MIT
 *
 * MIT License
 *
 * Copyright (c) 2022-2024 Lars Fröder
 * Copyright (c) 2026 emexlab
 *
 * Modified for Sauger LiveProcess (2026):
 * - Replaced external shared-cache headers with clean-room dsc_minimal.h.
 * - Fixed 64-bit slide handling and bounds/null checks in symbol lookup.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

#include "litehook.h"
#include "dsc_minimal.h"

#include <stdarg.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/types.h>
#include <sys/fcntl.h>
#include <sys/mman.h>
#include <sys/syslimits.h>
#include <mach/mach.h>
#include <mach/port.h>
#include <mach/vm_prot.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/nlist.h>
#include <mach-o/dyld_images.h>
#include <dlfcn.h>
#include <dispatch/dispatch.h>
#include <ptrauth.h>
#include <libkern/OSCacheControl.h>

#if defined(__arm64__)
#define _COMM_PAGE_START_ADDRESS (0x0000000FFFFFC000ULL)
#define _COMM_PAGE_TPRO_WRITE_ENABLE (_COMM_PAGE_START_ADDRESS + 0x0D0)
#define _COMM_PAGE_TPRO_WRITE_DISABLE (_COMM_PAGE_START_ADDRESS + 0x0D8)

bool os_tpro_is_supported(void)
{
    if (*(uint64_t *)_COMM_PAGE_TPRO_WRITE_ENABLE) {
        return true;
    }
    return false;
}

__attribute__((naked)) bool os_thread_self_tpro_is_writeable(void)
{
    __asm__ __volatile__ (
        "mrs             x0, s3_6_c15_c1_5\n"
        "ubfx            x0, x0, #0x24, #1\n"
        "ret\n"
    );
}

void os_thread_self_restrict_tpro_to_rw(void)
{
    __asm__ __volatile__ (
        "mov x0, %0\n"
        "ldr x0, [x0]\n"
        "msr s3_6_c15_c1_5, x0\n"
        "isb sy\n"
        :: "r" (_COMM_PAGE_TPRO_WRITE_ENABLE)
        : "memory", "x0"
    );
}

void os_thread_self_restrict_tpro_to_ro(void)
{
    __asm__ __volatile__ (
        "mov x0, %0\n"
        "ldr x0, [x0]\n"
        "msr s3_6_c15_c1_5, x0\n"
        "isb sy\n"
        :: "r" (_COMM_PAGE_TPRO_WRITE_DISABLE)
        : "memory", "x0"
    );
}
#else
bool os_tpro_is_supported(void) { return false; }
bool os_thread_self_tpro_is_writeable(void) { return true; }
void os_thread_self_restrict_tpro_to_rw(void) {}
void os_thread_self_restrict_tpro_to_ro(void) {}
#endif

static size_t _lth_fstrlen(FILE *f)
{
    size_t sz = 0;
    long prev = ftell(f);
    if (prev < 0) return 0;
    while (sz < 4096) {
        char c = 0;
        if (fread(&c, sizeof(c), 1, f) != 1) break;
        if (c == 0) break;
        sz++;
    }
    fseek(f, prev, SEEK_SET);
    return sz;
}

__attribute__((noinline, naked)) static volatile kern_return_t litehook_vm_protect(
    mach_port_name_t target,
    mach_vm_address_t address,
    mach_vm_size_t size,
    boolean_t set_maximum,
    vm_prot_t new_protection)
{
#ifdef __arm64__
    __asm__ __volatile__ (
        "mov x16, #-14\n"
        "svc #0x80\n"
        "ret\n"
    );
#else
    __asm__ __volatile__ (
        "mov r12, #-14\n"
        "svc #0x80\n"
        "bx lr\n"
    );
#endif
}

static inline kern_return_t litehook_unprotect(vm_address_t addr, vm_size_t size)
{
    return litehook_vm_protect(mach_task_self(), addr, size, false,
                               VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
}

static inline kern_return_t litehook_protect(vm_address_t addr, vm_size_t size)
{
    return litehook_vm_protect(mach_task_self(), addr, size, false,
                               VM_PROT_READ | VM_PROT_EXECUTE);
}

#if defined(__arm64__)
static uint32_t _lth_arm64_gen_movk(uint8_t x, uint16_t val, uint16_t lsl)
{
    uint32_t base = 0xF2800000u; /* movk xN, #imm16, LSL #shift */
    uint32_t hw = 0;
    if (lsl == 16) {
        hw = 0x1u << 21;
    } else if (lsl == 32) {
        hw = 0x2u << 21;
    } else if (lsl == 48) {
        hw = 0x3u << 21;
    }
    return base | hw | ((uint32_t)val << 5) | (x & 0x1Fu);
}

static uint32_t _lth_arm64_gen_br(uint8_t x)
{
    return 0xD61F0000u | (((uint32_t)x & 0x1Fu) << 5); /* br xN */
}
#endif

kern_return_t litehook_hook_function(void *source, void *target)
{
    if (!source || !target) {
        return KERN_INVALID_ARGUMENT;
    }
#if defined(__arm64__)
    uint32_t *toHook = (uint32_t *)ptrauth_strip(source, ptrauth_key_function_pointer);
    uint64_t targetAddr = (uint64_t)ptrauth_strip(target, ptrauth_key_function_pointer);

    kern_return_t kr = litehook_unprotect((vm_address_t)toHook, 5 * sizeof(uint32_t));
    if (kr != KERN_SUCCESS) {
        return kr;
    }

    toHook[0] = _lth_arm64_gen_movk(16, (uint16_t)(targetAddr >> 0), 0);
    toHook[1] = _lth_arm64_gen_movk(16, (uint16_t)(targetAddr >> 16), 16);
    toHook[2] = _lth_arm64_gen_movk(16, (uint16_t)(targetAddr >> 32), 32);
    toHook[3] = _lth_arm64_gen_movk(16, (uint16_t)(targetAddr >> 48), 48);
    toHook[4] = _lth_arm64_gen_br(16);
    uint32_t hookSize = 5 * sizeof(uint32_t);

    kr = litehook_protect((vm_address_t)toHook, hookSize);
    if (kr != KERN_SUCCESS) {
        return kr;
    }

    sys_icache_invalidate(toHook, hookSize);
    return KERN_SUCCESS;
#else
    return KERN_NOT_SUPPORTED;
#endif
}

const char *litehook_locate_dsc(void)
{
    static char dscPath[PATH_MAX] = {};
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        char *dyldSharedRegion   = getenv("DYLD_SHARED_REGION");
        char *dyldSharedCacheDir = getenv("DYLD_SHARED_CACHE_DIR");
        if (dyldSharedRegion && dyldSharedCacheDir && !strcmp(dyldSharedRegion, "private")) {
            strlcpy(dscPath, dyldSharedCacheDir, PATH_MAX);
            strlcat(dscPath, "/dyld_shared_cache", PATH_MAX);
        } else if (!access("/System/Library/Caches/com.apple.dyld", F_OK)) {
            strlcpy(dscPath, "/System/Library/Caches/com.apple.dyld/dyld_shared_cache", PATH_MAX);
        } else if (!access("/private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld", F_OK)) {
            strlcpy(dscPath, "/private/preboot/Cryptexes/OS/System/Library/Caches/com.apple.dyld/dyld_shared_cache", PATH_MAX);
        } else {
            dscPath[0] = '\0';
            return;
        }

        const char *suffixCandidates[] = {
            "_arm64e",
            "_arm64",
            "_armv7s",
            "_armv7",
        };
        char *rChar = &dscPath[strlen(dscPath)];
        for (size_t i = 0; i < sizeof(suffixCandidates) / sizeof(*suffixCandidates); i++) {
            *rChar = '\0';
            strlcat(dscPath, suffixCandidates[i], PATH_MAX);
            if (!access(dscPath, F_OK)) {
                return;
            }
        }
        dscPath[0] = '\0';
    });
    return (const char *)dscPath;
}

static uintptr_t litehook_get_dsc_slide(void)
{
    static uintptr_t slide = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        task_dyld_info_data_t dyldInfo;
        uint32_t count = TASK_DYLD_INFO_COUNT;
        if (task_info(mach_task_self_, TASK_DYLD_INFO, (task_info_t)&dyldInfo, &count) == KERN_SUCCESS &&
            dyldInfo.all_image_info_addr != 0) {
            struct dyld_all_image_infos *infos = (struct dyld_all_image_infos *)dyldInfo.all_image_info_addr;
            slide = infos->sharedCacheSlide;
        }
    });
    return slide;
}

static void *_litehook_sign_if_executable(void *ptr)
{
    if (!ptr) return NULL;
    vm_address_t region = (vm_address_t)ptr;
    vm_size_t region_len = 0;
    struct vm_region_submap_short_info_64 info;
    mach_msg_type_number_t info_count = VM_REGION_SUBMAP_SHORT_INFO_COUNT_64;
    natural_t max_depth = 99999;
    if (vm_region_recurse_64(mach_task_self(), &region, &region_len, &max_depth,
                             (vm_region_recurse_info_t)&info, &info_count) == KERN_SUCCESS) {
        if (info.protection & PROT_EXEC) {
            return ptrauth_sign_unauthenticated(ptr, ptrauth_key_function_pointer, 0);
        }
    }
    return ptr;
}

void *litehook_find_symbol(const mach_header_u *header, const char *symbolName)
{
    if (!header || !symbolName) return NULL;

    struct symtab_command *symtabCommand = NULL;
    segment_command_u *linkeditSegCommand = NULL;
    intptr_t slide = 0;
    bool slideFound = false;

    uint32_t off = 0;
    for (uint32_t i = 0; i < header->ncmds && off + sizeof(struct load_command) <= header->sizeofcmds; i++) {
        struct load_command *lc = (struct load_command *)((uintptr_t)header + sizeof(mach_header_u) + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > header->sizeofcmds) {
            break;
        }

        if (lc->cmd == LC_SYMTAB) {
            symtabCommand = (struct symtab_command *)lc;
        } else if (lc->cmd == LC_SEGMENT_U) {
            segment_command_u *segCmd = (segment_command_u *)lc;
            if (!slideFound && strncmp(segCmd->segname, "__TEXT", sizeof(segCmd->segname)) == 0) {
                slide = (intptr_t)((uintptr_t)header - (uintptr_t)segCmd->vmaddr);
                slideFound = true;
            }
            if (strncmp(segCmd->segname, "__LINKEDIT", sizeof(segCmd->segname)) == 0) {
                linkeditSegCommand = segCmd;
            }
        }

        if (symtabCommand && linkeditSegCommand && slideFound) break;
        off += lc->cmdsize;
    }

    if (!symtabCommand || !linkeditSegCommand || !slideFound) return NULL;
    if (symtabCommand->symoff < linkeditSegCommand->fileoff ||
        symtabCommand->stroff < linkeditSegCommand->fileoff) {
        return NULL;
    }

    uint8_t *linkedit = (uint8_t *)((intptr_t)linkeditSegCommand->vmaddr + slide);
    nlist_u *syms = (nlist_u *)(linkedit + (symtabCommand->symoff - linkeditSegCommand->fileoff));
    char *strtbl = (char *)(linkedit + (symtabCommand->stroff - linkeditSegCommand->fileoff));
    size_t strtblSize = symtabCommand->strsize;

    for (uint32_t i = 0; i < symtabCommand->nsyms; i++) {
        nlist_u *symEntry = &syms[i];
        uint32_t stroff = symEntry->n_un.n_strx;
        if (stroff >= strtblSize) {
            continue;
        }
        if ((symEntry->n_type & N_TYPE) != N_SECT) {
            continue;
        }
        const char *curSymbolName = &strtbl[stroff];
        if (curSymbolName[0] == '\0') {
            continue;
        }
        if (strcmp(curSymbolName, symbolName) == 0) {
            return _litehook_sign_if_executable((void *)((intptr_t)symEntry->n_value + slide));
        }
    }

    return NULL;
}

void *litehook_find_symbol_file(const mach_header_u *header, const char *symbolName)
{
    if (!header || !symbolName) return NULL;

    struct symtab_command *symtabCommand = NULL;
    uint64_t textVmaddr = 0;
    bool textFound = false;

    uint32_t off = 0;
    for (uint32_t i = 0; i < header->ncmds && off + sizeof(struct load_command) <= header->sizeofcmds; i++) {
        struct load_command *lc = (struct load_command *)((uintptr_t)header + sizeof(mach_header_u) + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > header->sizeofcmds) {
            break;
        }

        if (lc->cmd == LC_SYMTAB) {
            symtabCommand = (struct symtab_command *)lc;
        } else if (lc->cmd == LC_SEGMENT_U && !textFound) {
            segment_command_u *segCmd = (segment_command_u *)lc;
            if (strncmp(segCmd->segname, "__TEXT", sizeof(segCmd->segname)) == 0) {
                textVmaddr = segCmd->vmaddr;
                textFound = true;
            }
        }

        if (symtabCommand && textFound) break;
        off += lc->cmdsize;
    }

    if (!symtabCommand) return NULL;

    nlist_u *syms = (nlist_u *)((uintptr_t)header + symtabCommand->symoff);
    char *strtbl = (char *)((uintptr_t)header + symtabCommand->stroff);
    size_t strtblSize = symtabCommand->strsize;

    for (uint32_t i = 0; i < symtabCommand->nsyms; i++) {
        nlist_u *symEntry = &syms[i];
        uint32_t stroff = symEntry->n_un.n_strx;
        if (stroff >= strtblSize) {
            continue;
        }
        if ((symEntry->n_type & N_TYPE) != N_SECT) {
            continue;
        }
        const char *curSymbolName = &strtbl[stroff];
        if (curSymbolName[0] == '\0') {
            continue;
        }
        if (strcmp(curSymbolName, symbolName) == 0) {
            uintptr_t relOffset = (uintptr_t)(symEntry->n_value - textVmaddr);
            return (void *)((uintptr_t)header + relOffset);
        }
    }

    return NULL;
}

void *litehook_find_dsc_symbol(const char *imagePath, const char *symbolName)
{
    if (!imagePath || !symbolName) return NULL;

    const char *mainDSCPath = litehook_locate_dsc();
    if (!mainDSCPath || !mainDSCPath[0]) return NULL;

    char symbolDSCPath[PATH_MAX];
    strlcpy(symbolDSCPath, mainDSCPath, sizeof(symbolDSCPath));
    strlcat(symbolDSCPath, ".symbols", sizeof(symbolDSCPath));

    void *symbol = NULL;
    FILE *mainDSC = fopen(mainDSCPath, "rb");
    FILE *symbolDSC = NULL;
    if (!mainDSC) goto end;
    symbolDSC = fopen(symbolDSCPath, "rb");
    if (!symbolDSC) {
        symbolDSC = mainDSC;
    }

    struct sg_dsc_header mainHeader;
    memset(&mainHeader, 0, sizeof(mainHeader));
    if (fread(&mainHeader, sizeof(mainHeader), 1, mainDSC) != 1) goto end;

    uint32_t imagesOffset = mainHeader.imagesOffsetOld;
    uint32_t imagesCount = mainHeader.imagesCountOld;
    if (mainHeader.mappingOffset >= offsetof(struct sg_dsc_header, imagesCount) + sizeof(uint32_t) &&
        mainHeader.imagesOffset != 0 && mainHeader.imagesCount != 0) {
        imagesOffset = mainHeader.imagesOffset;
        imagesCount = mainHeader.imagesCount;
    }

    int64_t imageIndex = -1;
    for (uint32_t i = 0; i < imagesCount; i++) {
        struct sg_dsc_image_info imageInfo;
        if (fseek(mainDSC, (long)(imagesOffset + sizeof(imageInfo) * i), SEEK_SET) != 0) goto end;
        if (fread(&imageInfo, sizeof(imageInfo), 1, mainDSC) != 1) goto end;

        char path[PATH_MAX];
        memset(path, 0, sizeof(path));
        if (fseek(mainDSC, (long)imageInfo.pathFileOffset, SEEK_SET) != 0) goto end;
        if (fread(path, 1, sizeof(path) - 1, mainDSC) == 0) goto end;
        path[sizeof(path) - 1] = '\0';

        if (strcmp(path, imagePath) == 0) {
            imageIndex = (int64_t)i;
            break;
        }
    }

    if (imageIndex < 0) goto end;

    struct sg_dsc_header symbolHeader;
    memset(&symbolHeader, 0, sizeof(symbolHeader));
    if (fseek(symbolDSC, 0, SEEK_SET) != 0) goto end;
    if (fread(&symbolHeader, sizeof(symbolHeader), 1, symbolDSC) != 1) goto end;
    if (symbolHeader.localSymbolsOffset == 0) goto end;

    struct sg_dsc_local_symbols_info symbolInfo;
    if (fseek(symbolDSC, (long)symbolHeader.localSymbolsOffset, SEEK_SET) != 0) goto end;
    if (fread(&symbolInfo, sizeof(symbolInfo), 1, symbolDSC) != 1) goto end;

    if ((uint64_t)imageIndex >= symbolInfo.entriesCount) goto end;

    struct sg_dsc_local_symbols_entry_64 entry;
    if (mainHeader.mappingOffset >= offsetof(struct sg_dsc_header, symbolFileUUID)) {
        if (fseek(symbolDSC, (long)(symbolHeader.localSymbolsOffset + symbolInfo.entriesOffset +
                                    sizeof(entry) * (uint64_t)imageIndex), SEEK_SET) != 0) goto end;
        if (fread(&entry, sizeof(entry), 1, symbolDSC) != 1) goto end;
    } else {
        struct sg_dsc_local_symbols_entry entryOld;
        if (fseek(symbolDSC, (long)(symbolHeader.localSymbolsOffset + symbolInfo.entriesOffset +
                                    sizeof(entryOld) * (uint64_t)imageIndex), SEEK_SET) != 0) goto end;
        if (fread(&entryOld, sizeof(entryOld), 1, symbolDSC) != 1) goto end;
        entry.dylibOffset = entryOld.dylibOffset;
        entry.nlistStartIndex = entryOld.nlistStartIndex;
        entry.nlistCount = entryOld.nlistCount;
    }

    if (entry.nlistStartIndex > symbolInfo.nlistCount ||
        entry.nlistCount > symbolInfo.nlistCount - entry.nlistStartIndex) {
        goto end;
    }

    for (uint32_t i = entry.nlistStartIndex; i < entry.nlistStartIndex + entry.nlistCount; i++) {
        struct nlist_64 n;
        if (fseek(symbolDSC, (long)(symbolHeader.localSymbolsOffset + symbolInfo.nlistOffset +
                                    sizeof(n) * (uint64_t)i), SEEK_SET) != 0) goto end;
        if (fread(&n, sizeof(n), 1, symbolDSC) != 1) goto end;

        if (n.n_un.n_strx >= symbolInfo.stringsSize) continue;
        if (fseek(symbolDSC, (long)(symbolHeader.localSymbolsOffset + symbolInfo.stringsOffset +
                                    n.n_un.n_strx), SEEK_SET) != 0) goto end;
        size_t len = _lth_fstrlen(symbolDSC);
        if (len == 0 || len >= 4096) continue;
        char curSymbolName[4096];
        if (fread(curSymbolName, 1, len + 1, symbolDSC) != len + 1) goto end;
        curSymbolName[len] = '\0';
        if (strcmp(curSymbolName, symbolName) == 0) {
            symbol = _litehook_sign_if_executable((void *)(litehook_get_dsc_slide() + n.n_value));
            break;
        }
    }

end:
    if (mainDSC) {
        if (symbolDSC && symbolDSC != mainDSC) {
            fclose(symbolDSC);
        }
        fclose(mainDSC);
    }

    return symbol;
}

static void _litehook_rebind_symbol_in_section(
    const mach_header_u *targetHeader,
    section_u *section,
    void *replacee,
    void *replacement)
{
    char segname[sizeof(section->segname) + 1];
    strlcpy(segname, section->segname, sizeof(segname));
    char sectname[sizeof(section->sectname) + 1];
    strlcpy(sectname, section->sectname, sizeof(sectname));

    unsigned long sectionSize = 0;
    uint8_t *sectionStart = getsectiondata(targetHeader, segname, sectname, &sectionSize);
    if (!sectionStart || sectionSize < sizeof(void *)) {
        return;
    }

    bool auth = (strcmp(sectname, "__auth_got") == 0);
    void **symbolPointers = (void **)sectionStart;
    replacee = ptrauth_strip(ptrauth_auth_function(replacee, ptrauth_key_function_pointer, 0),
                             ptrauth_key_function_pointer);

    for (uint32_t i = 0; i < (uint32_t)(sectionSize / sizeof(void *)); i++) {
        void *symbolPointer = symbolPointers[i];
        if (!symbolPointer) continue;

        if (auth) {
            symbolPointer = ptrauth_strip(
                ptrauth_auth_function(symbolPointers[i], ptrauth_key_function_pointer, &symbolPointers[i]),
                ptrauth_key_function_pointer);
        }

        if (symbolPointer == replacee) {
#if defined(__arm64__)
            bool needsTPRORevert = false;
            if (os_tpro_is_supported()) {
                if (!os_thread_self_tpro_is_writeable()) {
                    os_thread_self_restrict_tpro_to_rw();
                    needsTPRORevert = true;
                }
            }
#endif
            litehook_unprotect((vm_address_t)&symbolPointers[i], sizeof(void *));
            if (auth) {
                symbolPointers[i] = ptrauth_auth_and_resign(
                    replacement,
                    ptrauth_key_function_pointer,
                    0,
                    ptrauth_key_process_independent_code,
                    &symbolPointers[i]);
            } else {
                symbolPointers[i] = ptrauth_strip(replacement, ptrauth_key_function_pointer);
            }
#if defined(__arm64__)
            if (needsTPRORevert) {
                os_thread_self_restrict_tpro_to_ro();
            }
#endif
        }
    }
}

uint32_t gRebindCount = 0;
global_rebind *gRebinds = NULL;

static void _litehook_apply_global_rebind(const mach_header_u *mh, global_rebind *rebind)
{
    if (!mh || !rebind) return;
    if (mh != rebind->sourceHeader) {
        bool filterAllowed = true;
        if (rebind->exceptionFilter) filterAllowed = rebind->exceptionFilter(mh);
        if (filterAllowed) {
            litehook_rebind_symbol(mh, rebind->replacee, rebind->replacement, NULL);
        }
    }
}

static void _litehook_apply_global_rebinds(const mach_header_u *mh, intptr_t vmaddr_slide)
{
    (void)vmaddr_slide;
    if (!gRebinds || gRebindCount == 0) return;

    for (uint32_t i = 0; i < gRebindCount; i++) {
        _litehook_apply_global_rebind(mh, &gRebinds[i]);
    }
}

void litehook_rebind_symbol(const mach_header_u *targetHeader,
                            void *replacee,
                            void *replacement,
                            bool (*exceptionFilter)(const mach_header_u *header))
{
    if (!replacee || !replacement) return;

    if (targetHeader == LITEHOOK_REBIND_GLOBAL) {
        Dl_info replacementInfo;
        memset(&replacementInfo, 0, sizeof(replacementInfo));
        if (dladdr(replacement, &replacementInfo) == 0 || replacementInfo.dli_fname == NULL) {
            return;
        }
        const mach_header_u *sourceHeader = NULL;
        uint32_t imgCount = _dyld_image_count();
        for (uint32_t i = 0; i < imgCount; i++) {
            const char *imgName = _dyld_get_image_name(i);
            if (imgName && strcmp(imgName, replacementInfo.dli_fname) == 0) {
                sourceHeader = (const mach_header_u *)_dyld_get_image_header(i);
                break;
            }
        }
        if (!sourceHeader) return;

        bool firstRegistration = (gRebinds == NULL);
        global_rebind *nextRebinds = realloc(gRebinds, sizeof(global_rebind) * (gRebindCount + 1));
        if (!nextRebinds) return;
        gRebinds = nextRebinds;
        gRebindCount++;

        global_rebind *rebind = &gRebinds[gRebindCount - 1];
        rebind->sourceHeader = sourceHeader;
        rebind->replacee = replacee;
        rebind->replacement = replacement;
        rebind->exceptionFilter = exceptionFilter;

        if (firstRegistration) {
            _dyld_register_func_for_add_image(
                (void (*)(const struct mach_header *, intptr_t))_litehook_apply_global_rebinds);
        }

        imgCount = _dyld_image_count();
        for (uint32_t i = 0; i < imgCount; i++) {
            const mach_header_u *header = (const mach_header_u *)_dyld_get_image_header(i);
            _litehook_apply_global_rebind(header, rebind);
        }
    } else {
        uint32_t off = 0;
        for (uint32_t i = 0; i < targetHeader->ncmds && off + sizeof(struct load_command) <= targetHeader->sizeofcmds; i++) {
            struct load_command *lcp = (struct load_command *)((uintptr_t)targetHeader + sizeof(mach_header_u) + off);
            if (lcp->cmdsize < sizeof(struct load_command) || off + lcp->cmdsize > targetHeader->sizeofcmds) {
                break;
            }
            if (lcp->cmd == LC_SEGMENT_U) {
                segment_command_u *segCmd = (segment_command_u *)lcp;
                if (strncmp(segCmd->segname, "__AUTH_CONST", sizeof(segCmd->segname)) == 0 ||
                    strncmp(segCmd->segname, "__DATA_CONST", sizeof(segCmd->segname)) == 0 ||
                    strncmp(segCmd->segname, "__DATA", sizeof(segCmd->segname)) == 0) {
                    section_u *sections = (section_u *)((uintptr_t)lcp + sizeof(segment_command_u));
                    for (uint32_t j = 0; j < segCmd->nsects; j++) {
                        uint32_t stype = sections[j].flags & SECTION_TYPE;
                        if (stype == S_LAZY_SYMBOL_POINTERS || stype == S_NON_LAZY_SYMBOL_POINTERS) {
                            _litehook_rebind_symbol_in_section(targetHeader, &sections[j], replacee, replacement);
                        }
                    }
                }
            }
            off += lcp->cmdsize;
        }
    }
}
