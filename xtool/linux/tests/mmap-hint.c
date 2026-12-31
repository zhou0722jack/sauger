// Freestanding i386 guest test for non-fixed mmap2 hints. Both pages
// belong to this process. The second map must leave the first one intact.
static unsigned map_page(unsigned hint) {
    unsigned result;
    // i386 syscall 192, 4096 bytes, PROT_READ|PROT_WRITE,
    // MAP_PRIVATE|MAP_ANONYMOUS, fd -1, page offset 0.
    __asm__ volatile("pushl %%ebp\nxorl %%ebp,%%ebp\nint $0x80\npopl %%ebp"
        : "=a"(result) : "a"(192), "b"(hint), "c"(4096), "d"(3), "S"(0x22), "D"(-1)
        : "memory");
    return result;
}

static int test_mapping(void) {
    unsigned first = map_page(0);
    if (first >= 0xfffff000) return 2;
    volatile unsigned *word = (void *)first;
    *word = 0x1234;
    unsigned second = map_page(first);
    if (second == first) return 1;
    if (second >= 0xfffff000) return 2;
    return *word == 0x1234 ? 0 : 3;
}

void _start(void) {
    __asm__ volatile("int $0x80" : : "a"(1), "b"(test_mapping()));
    __builtin_unreachable();
}
