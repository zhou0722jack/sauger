// One kernel, two simultaneously active projects. Run only in a new test directory.
#include "SaugerLinux.h"
#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static char base[512], sockets[600];

static sg_linux *start(int project, const char *cmd, int mode) {
    char root[600], work[600];
    snprintf(root, sizeof(root), "%s/root%d", base, project);
    snprintf(work, sizeof(work), "%s/work%d", base, project);
    sg_linux *s = NULL;
    int rc = sg_linux_open(root, work, "/workspace", cmd, sockets, mode, &s);
    if (rc) fprintf(stderr, "open: %d\n", rc);
    assert(rc == 0 && s);
    return s;
}

static void send_input(sg_linux *s, const char *text) {
    assert(sg_linux_write(s, text, strlen(text)) == (int)strlen(text));
}

// Match complete output lines so input echo cannot satisfy a check.
static void expect(sg_linux *s, const char *marker, int expected) {
    char output[65536] = {};
    int used = 0;
    for (int i = 0; i < 3000; i++) {
        int status, waiting, truncated;
        int n = sg_linux_read(s, output + used, sizeof(output) - used - 1,
                                      &status, &waiting, &truncated);
        assert(n >= 0 && !truncated);
        fwrite(output + used, 1, n, stdout);
        fflush(stdout);
        used += n;
        if ((!marker || strstr(output, marker)) && status == expected) return;
        if (status >= 0) {
            fprintf(stderr, "unexpected exit=%d expected=%d\n", status, expected);
            break;
        }
        usleep(10000);
    }
    fprintf(stderr, "missing output or wrong status: %s\n", marker ? marker : "(exit)");
    abort();
}

static void command(int project, const char *cmd, int mode, int status) {
    sg_linux *s = start(project, cmd, mode);
    expect(s, NULL, status);
    sg_linux_close(s);
}

static int open_count(void) {
    DIR *fds = opendir("/proc/self/fd");
    assert(fds);
    int count = 0;
    while (readdir(fds)) count++;
    closedir(fds);
    return count;
}

static void reject_bad_roots(void) {
    char root[600], work[600];
    snprintf(work, sizeof(work), "%s/work2", base);
    const char *cases[] = {"garbage", "empty", "truncated", "schema", "migration", "blob", "future"};
    int before = open_count();
    for (unsigned i = 0; i < sizeof(cases) / sizeof(*cases); i++) {
        snprintf(root, sizeof(root), "%s/%s", base, cases[i]);
        for (int n = 0; n < 4; n++) {
            sg_linux *bad = (void *)1;
            int rc = sg_linux_open(root, work, "/workspace", "echo bad > replayed",
                                   sockets, SG_LINUX_MODEL, &bad);
            assert(rc == -EIO && !bad);
        }
    }
    assert(open_count() == before);
    puts("Rejected 7 damaged roots repeatedly, no descriptor growth");
}

int main(int argc, char **argv) {
    assert(argc == 2 && getcwd(base, sizeof(base)));
    snprintf(sockets, sizeof(sockets), "%s/sockets", base);
    assert(!mkdir("root1", 0700) && !sg_debian_install(argv[1], "root1"));
    assert(!mkdir("root2", 0700) && !sg_debian_install(argv[1], "root2"));
    sg_linux *a = start(1, "", SG_LINUX_USER);
    expect(a, "/workspace# ", -1);
    sg_linux_resize(a, 103, 31);
    send_input(a, "uname -m; tty; stty size; kept=value; cd /tmp; echo private > /root/state\r");
    expect(a, "aarch64\r\n/dev/pts/0\r\n31 103\r\n", -1);
    send_input(a, "echo before-$kept\r");
    expect(a, "before-value\r\n", -1);
    reject_bad_roots();
    command(2, "test ! -e /root/state && test ! -e /dev/pts/0 && test ! -e /proc/2 && "
               "test ! -e /workspace/owned && test ! -e /proc/ish && test ! -e /dev/dri", 0, 0);
    send_input(a, "echo $kept:$PWD; sleep 45\r");
    expect(a, "value:/tmp\r\n", -1);
    usleep(300000);
    send_input(a, "\003");
    expect(a, "/tmp# ", -1);
    send_input(a, "echo ready; read v; echo received-$v\r");
    expect(a, "ready\r\n", -1);
    send_input(a, "hello\r");
    expect(a, "received-hello\r\n", -1);
    usleep(200000);
    send_input(a, "\004");
    expect(a, NULL, 0);
    sg_linux_close(a);
    sg_linux *model = start(1, "echo ready; read answer; echo err-$answer >&2; exit 23", SG_LINUX_MODEL);
    expect(model, "ready\r\n", -1);
    send_input(model, "model\n");
    expect(model, "err-model\r\n", 23);
    sg_linux_close(model);
    command(1, "test $(cat /root/state) = private && test $(cat owned) = host && "
               "test ! -e .env && test ! -e .git && test ! -e link && test ! -e hard && "
               "echo guest > written && ./probe", 0, 37);
    command(2, "./probe offline && ! (echo bad > denied) && ! mkdir blocked", SG_LINUX_RESTRICTED, 0);
    sg_linux *server = start(1, "exec ./probe server", 0);
    uint16_t port = 0;
    for (int i = 0; i < 1000 && !port; i++) {
        sg_linux_ports(server, &port, 1);
        usleep(10000);
    }
    assert(port);
    char client[64];
    snprintf(client, sizeof(client), "./probe %d denied", port);
    command(2, client, 0, 0);
    snprintf(client, sizeof(client), "./probe %d", port);
    command(1, client, 0, 0);
    expect(server, NULL, 0);
    sg_linux_close(server);
    puts("PTY, Ctrl-C/D, persistence, ELF exit 37, project isolation, restricted I/O and loopback passed");
}
