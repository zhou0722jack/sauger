"""Strip debug symbols from the pinned NodeMobile v18.20.4 iOS device slice."""
import hashlib
import struct

from verify import commands, NODE_SHA256

ORIGINAL = "ce90de875343c8e956e7927cfb40fd51acc63a43e434e4d996ea421718c3d870"


def strip_debug(data):
    # This layout is specific to the verified, unsigned arm64 slice. Never
    # apply it to an unknown binary, even one with the same framework name.
    if hashlib.sha256(data).hexdigest() != ORIGINAL:
        raise ValueError("Unexpected NodeMobile input; check the pinned release")

    pos = 32
    for kind, raw in commands(data):
        if kind == 0x19 and raw[8:24].rstrip(b"\0") == b"__LINKEDIT":
            linkedit = pos
        elif kind == 0x2:  # LC_SYMTAB
            symtab = pos
            offset, count, strings, _ = struct.unpack_from("<4I", raw, 8)
        elif kind == 0xb:  # LC_DYSYMTAB
            dysymtab = pos
            local_count, first_export, _, first_import = struct.unpack_from("<4I", raw, 12)
            indirect, indirect_count = struct.unpack_from("<2I", raw, 56)
        pos += len(raw)

    # In this slice the STABS records form a single run at the end of the
    # local symbols. All indirect symbols refer to exports or imports.
    locals_kept = next(i for i in range(local_count) if data[offset + i * 16 + 4] & 0xe0)
    removed = local_count - locals_kept
    out = bytearray(data[:offset + locals_kept * 16])
    out.extend(data[offset + first_export * 16:indirect])
    new_indirect = len(out)
    for index, in struct.iter_unpack("<I", data[indirect:indirect + indirect_count * 4]):
        out.extend(struct.pack("<I", index - removed))
    out.extend(bytes(-len(out) % 8))
    new_strings = len(out)

    # Xcode reserves four bytes instead of two at the start of the string
    # table. Keep the existing external-then-local names, dropping debug paths.
    end = 0
    for entry in range(offset, new_indirect, 16):
        name, = struct.unpack_from("<I", out, entry)
        struct.pack_into("<I", out, entry, name + 2)
        end = max(end, name)
    out.extend(bytes(4))
    out.extend(data[strings + 2:data.index(0, strings + end) + 1])
    out.extend(bytes(-len(out) % 8))

    struct.pack_into("<3I", out, symtab + 12, count - removed, new_strings, len(out) - new_strings)
    struct.pack_into("<2I", out, dysymtab + 12, locals_kept, first_export - removed)
    struct.pack_into("<I", out, dysymtab + 24, first_import - removed)
    struct.pack_into("<I", out, dysymtab + 56, new_indirect)
    file_offset, = struct.unpack_from("<Q", out, linkedit + 40)
    size = len(out) - file_offset
    struct.pack_into("<Q", out, linkedit + 48, size)
    struct.pack_into("<Q", out, linkedit + 32, (size + 16383) & ~16383)

    if hashlib.sha256(out).hexdigest() != NODE_SHA256:
        raise ValueError("NodeMobile differs from the verified Xcode Release binary")
    return out
