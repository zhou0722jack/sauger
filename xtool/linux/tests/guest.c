// Host-side integration driver. All commands run under the embedded x86 guest.
#include "SaugerLinux.h"
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <string.h>
#include <sys/stat.h>

int main(int argc, char **argv) {
    if (argc < 5) return 125;
    if (!mkdir(argv[2], 0700) && sg_linux_install(argv[1], argv[2])) {
        fprintf(stderr, "install failed\n");
        return 125;
    }
    sg_linux *s = NULL;
    char socket[1024];
    if (snprintf(socket, sizeof(socket), "%s/socket", argv[2]) >= sizeof(socket)) return 125;
    int rc = sg_linux_open(argv[2], argv[3], "/workspace", argv[4], socket,
                           getenv("TEST_RESTRICTED") != NULL, &s);
    if (rc) {
        fprintf(stderr, "open failed %d\n", rc);
        return 125;
    }
    int status, waiting, truncated;
    int index = 5;
    do {
        char bytes[65536];
        int n = sg_linux_read(s, bytes, sizeof(bytes), &status, &waiting, &truncated);
        if (n > 0) { fwrite(bytes, 1, n, stdout); fflush(stdout); }
        if (truncated) fprintf(stderr, "truncated\n");
        if (waiting && index < argc) {
            const char *line = argv[index++];
            fprintf(stderr, "[stdin %d]\n", index - 5);
            if (sg_linux_write(s, line, strlen(line)) != strlen(line)) abort();
        }
        usleep(15000);
    } while (status < 0);
    sg_linux_close(s);
    return status;
}
