/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Low-level arm64, Mach-O, and CoreFoundation utilities for Sauger LiveProcess.
 * Streamlined from LiveContainer / Nyxian 0.11.4 (AGPL-3.0-or-later) with zero
 * APSL headers (uses fixed arm64 16-byte CF runtime base size).
 */

#import "SGUtils.h"
#include "litehook.h"

#include <dlfcn.h>
#include <fcntl.h>
#include <malloc/malloc.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach-o/fat.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

void SGLog(const char *fmt, ...)
{
    if (!fmt) return;
    fputs("[SaugerLiveProcess] ", stderr);
    va_list args;
    va_start(args, fmt);
    vfprintf(stderr, fmt, args);
    va_end(args);
    fputc('\n', stderr);
    fflush(stderr);
}

#if defined(__arm64__)
__asm__(
    ".globl _builtin_vm_protect\n"
    "_builtin_vm_protect:\n"
    "    mov x16, #-0xe\n"
    "    svc #0x80\n"
    "    ret\n"
);
#else
kern_return_t builtin_vm_protect(mach_port_name_t task,
                                 mach_vm_address_t address,
                                 mach_vm_size_t size,
                                 boolean_t set_max,
                                 vm_prot_t new_prot)
{
    return vm_protect(task, (vm_address_t)address, (vm_size_t)size, set_max, new_prot);
}
#endif

uint64_t aarch64_emulate_adrp_ldr(uint32_t instruction,
                                  uint32_t ldrInstruction,
                                  uint64_t pc)
{
    uint32_t bad = ((instruction    & 0x9F000000u) ^ 0x90000000u)   /* ADRP */
                 | ((ldrInstruction & 0xFFC00000u) ^ 0xF9400000u)   /* LDR 64-bit unsigned imm */
                 | ((instruction ^ (ldrInstruction >> 5)) & 0x1Fu); /* Rd == Rn */
    if (bad) {
        return 0;
    }

    int64_t imm = ((int64_t)((uint64_t)instruction << 40) >> 31) & ~(int64_t)0x3FFF;
    imm |= (instruction >> 17) & 0x3000;
    uint64_t page = (pc & ~(uint64_t)0xFFF) + (uint64_t)imm;
    if (page == 0) {
        return 0;
    }

    return page + ((uint64_t)((ldrInstruction >> 10) & 0xFFFu) << 3);
}

bool SGIsReadableAddress(const void *ptr, size_t len)
{
    if (!ptr || len == 0) return false;
    uintptr_t addr = (uintptr_t)ptr;
    if (addr < 0x100000000ULL) return false;
    uint8_t probe[64];
    size_t toRead = len < sizeof(probe) ? len : sizeof(probe);
    vm_size_t outSize = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(),
                                         (vm_address_t)addr,
                                         (vm_size_t)toRead,
                                         (vm_address_t)probe,
                                         &outSize);
    return (kr == KERN_SUCCESS && outSize == toRead);
}

void *SGGetDyldBase(void)
{
    struct task_dyld_info dyldInfo;
    mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&dyldInfo, &count);
    if (kr != KERN_SUCCESS || dyldInfo.all_image_info_addr == 0) {
        return NULL;
    }
    struct dyld_all_image_infos *infos = (struct dyld_all_image_infos *)dyldInfo.all_image_info_addr;
    if (!infos) {
        return NULL;
    }
    return (void *)infos->dyldImageLoadAddress;
}

uintptr_t SGFindSymbolOffsetInFile(const char *path, const char *symbol)
{
    if (!path || !symbol) return 0;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return 0;

    uintptr_t offset = 0;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(struct mach_header_64)) {
        close(fd);
        return 0;
    }

    size_t size = (size_t)st.st_size;
    void *map = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return 0;
    }

    const struct mach_header_64 *header = NULL;
    uint32_t magic = *(const uint32_t *)map;
    if (magic == FAT_CIGAM || magic == FAT_MAGIC) {
        const struct fat_header *fh = (const struct fat_header *)map;
        uint32_t nfat = (magic == FAT_CIGAM) ? OSSwapInt32(fh->nfat_arch) : fh->nfat_arch;
        const struct fat_arch *archs = (const struct fat_arch *)((uintptr_t)map + sizeof(struct fat_header));
        for (uint32_t i = 0; i < nfat; i++) {
            if ((uintptr_t)(archs + i + 1) > (uintptr_t)map + size) break;
            cpu_type_t cputype = (magic == FAT_CIGAM) ? (cpu_type_t)OSSwapInt32(archs[i].cputype) : archs[i].cputype;
            uint32_t archOff = (magic == FAT_CIGAM) ? OSSwapInt32(archs[i].offset) : archs[i].offset;
            if (cputype == CPU_TYPE_ARM64 && archOff + sizeof(struct mach_header_64) <= size) {
                header = (const struct mach_header_64 *)((uintptr_t)map + archOff);
                break;
            }
        }
    } else if (magic == MH_MAGIC_64) {
        header = (const struct mach_header_64 *)map;
    }

    if (header && header->magic == MH_MAGIC_64 && header->cputype == CPU_TYPE_ARM64) {
        void *result = litehook_find_symbol_file(header, symbol);
        if (result && (uintptr_t)result > (uintptr_t)header) {
            offset = (uintptr_t)result - (uintptr_t)header;
        }
    }

    munmap(map, size);
    close(fd);
    return offset;
}

typedef const struct mach_header *(*SGDyldGetDlopenImageHeaderFn)(void *handle);

extern uint32_t sgAppMainImageIndex;

SGGuestMainFn SGGetMachOEntryPointOfHeader(void *handle)
{
    if (!handle) return NULL;

    const struct mach_header_64 *header = NULL;
    SGDyldGetDlopenImageHeaderFn getDlopenHeader =
        (SGDyldGetDlopenImageHeaderFn)dlsym(RTLD_DEFAULT, "_dyld_get_dlopen_image_header");
    if (getDlopenHeader) {
        header = (const struct mach_header_64 *)getDlopenHeader(handle);
    }

    if (!header && sgAppMainImageIndex > 0 && sgAppMainImageIndex < _dyld_image_count()) {
        header = (const struct mach_header_64 *)_dyld_get_image_header(sgAppMainImageIndex);
    }

    if (header && header->magic == MH_MAGIC_64) {
        uint32_t off = 0;
        for (uint32_t i = 0; i < header->ncmds && off + sizeof(struct load_command) <= header->sizeofcmds; i++) {
            const struct load_command *cmd =
                (const struct load_command *)((uintptr_t)header + sizeof(struct mach_header_64) + off);
            if (cmd->cmdsize < sizeof(struct load_command) || off + cmd->cmdsize > header->sizeofcmds) {
                break;
            }
            if (cmd->cmd == LC_MAIN && cmd->cmdsize >= sizeof(struct entry_point_command)) {
                const struct entry_point_command *ec = (const struct entry_point_command *)cmd;
                if (ec->entryoff > 0) {
                    return (SGGuestMainFn)((uintptr_t)header + (uintptr_t)ec->entryoff);
                }
            }
            off += cmd->cmdsize;
        }
    }

    void *mainSym = dlsym(handle, "main");
    if (mainSym) {
        return (SGGuestMainFn)mainSym;
    }
    return NULL;
}

Boolean CFSwap(CFTypeRef ref1, CFTypeRef ref2)
{
    if (ref1 == NULL || ref2 == NULL) {
        return false;
    }
    if (CFGetTypeID(ref1) != CFGetTypeID(ref2)) {
        return false;
    }

    size_t len = malloc_size(ref1);
    if (len <= SG_CF_RUNTIME_BASE_SIZE || len != malloc_size(ref2)) {
        return false;
    }

    size_t bodyLen = len - SG_CF_RUNTIME_BASE_SIZE;
    uint8_t *buffer = (uint8_t *)malloc(bodyLen);
    if (!buffer) {
        return false;
    }

    uint8_t *p1 = (uint8_t *)ref1 + SG_CF_RUNTIME_BASE_SIZE;
    uint8_t *p2 = (uint8_t *)ref2 + SG_CF_RUNTIME_BASE_SIZE;
    memcpy(buffer, p1, bodyLen);
    memcpy(p1, p2, bodyLen);
    memcpy(p2, buffer, bodyLen);
    free(buffer);
    return true;
}

static CFIndex SGCFBundleGetBinaryTypeOffset(CFBundleRef bundle)
{
    static CFIndex discoveredOffset = -1;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!bundle) return;
        size_t allocSize = malloc_size(bundle);
        size_t startWord = SG_CF_RUNTIME_BASE_SIZE / sizeof(uint32_t);
        size_t maxWords = allocSize / sizeof(uint32_t);
        if (maxWords > 30) maxWords = 30;
        const uint32_t *ptr = (const uint32_t *)bundle;
        for (size_t i = startWord; i < maxWords; i++) {
            if (ptr[i] == (uint32_t)__CFBundleDYLDExecutableBinary ||
                ptr[i] == (uint32_t)__CFBundleDYLDFrameworkBinary) {
                discoveredOffset = (CFIndex)(i * sizeof(uint32_t));
                return;
            }
        }
    });
    return discoveredOffset;
}

void CFBundleSetBinaryType(CFBundleRef bundle, __CFPBinaryType type)
{
    if (bundle == NULL) return;
    CFIndex offset = SGCFBundleGetBinaryTypeOffset(bundle);
    if (offset < (CFIndex)SG_CF_RUNTIME_BASE_SIZE) return;
    if ((size_t)offset >= malloc_size(bundle)) return;
    ((uint8_t *)bundle)[offset] = (uint8_t)type;
}

__CFPBinaryType CFBundleGetBinaryType(CFBundleRef bundle)
{
    if (bundle == NULL) return __CFBundleUnknownBinary;
    CFIndex offset = SGCFBundleGetBinaryTypeOffset(bundle);
    if (offset < (CFIndex)SG_CF_RUNTIME_BASE_SIZE) return __CFBundleUnknownBinary;
    if ((size_t)offset >= malloc_size(bundle)) return __CFBundleUnknownBinary;
    return (__CFPBinaryType)((uint8_t *)bundle)[offset];
}
