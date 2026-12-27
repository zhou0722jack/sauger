/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Minimal, clean-room ABI layout definitions for reading Apple arm64 dyld
 * shared cache image and local symbol tables in Sauger LiveProcess.
 * Contains only fixed binary ABI field offsets; no APSL headers are used.
 */

#ifndef SAUGER_DSC_MINIMAL_H
#define SAUGER_DSC_MINIMAL_H

#include <stddef.h>
#include <stdint.h>

struct sg_dsc_header {
    char magic[16];                 /* 0x000 */
    uint32_t mappingOffset;         /* 0x010 */
    uint32_t mappingCount;          /* 0x014 */
    uint32_t imagesOffsetOld;       /* 0x018 */
    uint32_t imagesCountOld;        /* 0x01C */
    uint64_t dyldBaseAddress;       /* 0x020 */
    uint64_t codeSignatureOffset;   /* 0x028 */
    uint64_t codeSignatureSize;     /* 0x030 */
    uint64_t slideInfoOffsetUnused; /* 0x038 */
    uint64_t slideInfoSizeUnused;   /* 0x040 */
    uint64_t localSymbolsOffset;    /* 0x048 */
    uint64_t localSymbolsSize;      /* 0x050 */
    uint8_t _reserved0[0x190 - 0x058];
    uint8_t symbolFileUUID[16];     /* 0x190 */
    uint8_t _reserved1[0x1C0 - 0x1A0];
    uint32_t imagesOffset;          /* 0x1C0 */
    uint32_t imagesCount;           /* 0x1C4 */
    uint8_t _reserved2[0x200 - 0x1C8];
};

struct sg_dsc_image_info {
    uint64_t address;
    uint64_t modTime;
    uint64_t inode;
    uint32_t pathFileOffset;
    uint32_t pad;
};

struct sg_dsc_local_symbols_info {
    uint32_t nlistOffset;
    uint32_t nlistCount;
    uint32_t stringsOffset;
    uint32_t stringsSize;
    uint32_t entriesOffset;
    uint32_t entriesCount;
};

struct sg_dsc_local_symbols_entry {
    uint32_t dylibOffset;
    uint32_t nlistStartIndex;
    uint32_t nlistCount;
};

struct sg_dsc_local_symbols_entry_64 {
    uint64_t dylibOffset;
    uint32_t nlistStartIndex;
    uint32_t nlistCount;
};

_Static_assert(offsetof(struct sg_dsc_header, mappingOffset) == 0x010, "mappingOffset ABI mismatch");
_Static_assert(offsetof(struct sg_dsc_header, imagesOffsetOld) == 0x018, "imagesOffsetOld ABI mismatch");
_Static_assert(offsetof(struct sg_dsc_header, imagesCountOld) == 0x01C, "imagesCountOld ABI mismatch");
_Static_assert(offsetof(struct sg_dsc_header, localSymbolsOffset) == 0x048, "localSymbolsOffset ABI mismatch");
_Static_assert(offsetof(struct sg_dsc_header, symbolFileUUID) == 0x190, "symbolFileUUID ABI mismatch");
_Static_assert(offsetof(struct sg_dsc_header, imagesOffset) == 0x1C0, "imagesOffset ABI mismatch");
_Static_assert(offsetof(struct sg_dsc_header, imagesCount) == 0x1C4, "imagesCount ABI mismatch");
_Static_assert(sizeof(struct sg_dsc_header) == 0x200, "sg_dsc_header size mismatch");
_Static_assert(sizeof(struct sg_dsc_image_info) == 32, "sg_dsc_image_info size mismatch");
_Static_assert(sizeof(struct sg_dsc_local_symbols_info) == 24, "sg_dsc_local_symbols_info size mismatch");
_Static_assert(sizeof(struct sg_dsc_local_symbols_entry) == 12, "sg_dsc_local_symbols_entry size mismatch");
_Static_assert(sizeof(struct sg_dsc_local_symbols_entry_64) == 16, "sg_dsc_local_symbols_entry_64 size mismatch");

#endif /* SAUGER_DSC_MINIMAL_H */
