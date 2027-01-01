#if defined(SAUGER_ARM64)
#include "SaugerLinux.h"
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>
#include <string.h>
#include <stdio.h>

// Called only after digest verification on a fresh, private staging directory.
// The stream contains ordinary files/directories only. Guest symlinks and
// device metadata never become host symlinks or device nodes.
int sg_debian_install(const char *seed, const char *empty_directory) {
    size_t budget = 128 << 20;
    int dir = open(empty_directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (dir < 0) return -1;
    gzFile stream = gzopen(seed, "rb");
    int result = -2;
    uint32_t header[2];
    char path[1024], chunk[16384];
    while (stream && gzread(stream, header, 8) == 8) {
        uint32_t size = header[1], len = header[0];
        if (!len) {
            if (!size && gzgetc(stream) == -1 && gzeof(stream)) result = 0;
            break;
        }
        if (len >= sizeof(path) || gzread(stream, path, len) != len) break;
        path[len] = 0;
        if (strlen(path) != len || strstr(path, "..") ||
            (strcmp(path, "meta.db") && strcmp(path, "data") && strncmp(path, "data/", 5))) break;
        if (size == UINT32_MAX) {
            if (mkdirat(dir, path, 0700)) break;
            continue;
        }
        if (size > budget) break;
        budget -= size;
        int fd = openat(dir, path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
        if (fd < 0) break;
        while (size) {
            unsigned n = size > sizeof(chunk) ? sizeof(chunk) : size;
            if (gzread(stream, chunk, n) != n || write(fd, chunk, n) != n) break;
            size -= n;
        }
        if (close(fd) || size) break;
    }
    if (stream && gzclose(stream) != Z_OK) result = -3;
    close(dir);
    return result;
}
#endif
