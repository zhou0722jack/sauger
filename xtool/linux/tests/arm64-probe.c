// A separate statically linked guest ELF. Exercise the real AArch64 Linux ABI.
#include <arpa/inet.h>
#include <errno.h>
#include <linux/netlink.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc == 1) {
        if (socket(AF_NETLINK, SOCK_DGRAM, NETLINK_KOBJECT_UEVENT) != -1 || errno != EAFNOSUPPORT)
            return 7;
        puts("AArch64 ELF executed");
        return 37;
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (!strcmp(argv[1], "offline")) return fd < 0 && errno == EACCES ? 0 : 1;
    if (fd < 0) return 2;
    struct sockaddr_in addr = {.sin_family = AF_INET};
    if (!strcmp(argv[1], "server") || !strcmp(argv[1], "http")) {
        if (bind(fd, (void *)&addr, sizeof(addr)) || listen(fd, 1)) return 3;
        int client = accept(fd, NULL, NULL);
        if (!strcmp(argv[1], "http")) {
            char request[2048], body[10];
            FILE *file = fopen("index.html", "r");
            if (!file || fread(body, 1, sizeof(body), file) != sizeof(body) ||
                read(client, request, sizeof(request)) <= 0) return 8;
            dprintf(client, "HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n");
            if (write(client, body, sizeof(body)) != sizeof(body)) return 9;
            sleep(20);
            return 0;
        }
        return client >= 0 && write(client, "mine", 4) == 4 ? 0 : 4;
    }
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(atoi(argv[1]));
    int rc = connect(fd, (void *)&addr, sizeof(addr));
    if (argc == 3) return rc < 0 && errno == EACCES ? 0 : 5;
    char bytes[4];
    return !rc && read(fd, bytes, 4) == 4 && !memcmp(bytes, "mine", 4) ? 0 : 6;
}
