// SPDX-License-Identifier: AGPL-3.0-only
// LinuxRunner CLI bridge. PID 1 reaps exited tasks and never runs a shell.
#include "SaugerLinux.h"
#include <arpa/inet.h>
#include <unistd.h>
#include <string.h>
#include <netdb.h>
#include <resolv.h>
#include <sys/stat.h>
#include "kernel/calls.h"
#include "kernel/init.h"
#include "fs/devices.h"
#include "fs/poll.h"
#include "fs/real.h"
#include "fs/dev.h"
#include "fs/path.h"
static void create_some_device_nodes(void) {
    static const struct { const char *path; int major, minor; } nodes[] = {
        {"/dev/null", MEM_MAJOR, DEV_NULL_MINOR}, {"/dev/zero", MEM_MAJOR, DEV_ZERO_MINOR},
        {"/dev/full", MEM_MAJOR, DEV_FULL_MINOR}, {"/dev/random", MEM_MAJOR, DEV_RANDOM_MINOR},
        {"/dev/urandom", MEM_MAJOR, DEV_URANDOM_MINOR}, {"/dev/tty", TTY_ALTERNATE_MAJOR, DEV_TTY_MINOR},
        {"/dev/ptmx", TTY_ALTERNATE_MAJOR, DEV_PTMX_MINOR},
    };
    for (size_t i = 0; i < sizeof(nodes) / sizeof(*nodes); i++)
        generic_mknodat(AT_PWD, nodes[i].path, S_IFCHR | 0666, dev_make(nodes[i].major, nodes[i].minor));
}

extern const struct fs_ops sg_workspace_fs;
extern int do_wait(int type, pid_t_ pid, struct siginfo_ *info, struct rusage_ *usage, int flags);

struct sg_linux {
    uint64_t token;
    int leader, status;
    struct tty *tty;
    size_t used;
    bool truncated;
    char output[262144];
    struct sg_linux *next;
};

// Sessions retain an extra tty reference. Serialize public methods on the
// Swift side. Guest threads only touch the output buffer and the exit hook.
static sg_linux *jobs; // protected by pids_lock
static uint64_t next_job;
static struct task *init_task;
static pthread_mutex_t output_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t listeners_lock = PTHREAD_MUTEX_INITIALIZER;
static struct {
    uint64_t token;
    int fd;
    uint16_t port;
    const struct mount *root;
} listeners[128];

bool sg_can_listen(int fd) {
    struct sockaddr_storage addr;
    socklen_t length = sizeof(addr);
    if (getsockname(fd, (void *)&addr, &length)) return false;
    if (addr.ss_family == AF_INET)
        return ((struct sockaddr_in *)&addr)->sin_addr.s_addr == htonl(INADDR_LOOPBACK);
    if (addr.ss_family == AF_INET6)
        return IN6_IS_ADDR_LOOPBACK(&((struct sockaddr_in6 *)&addr)->sin6_addr);
    return addr.ss_family == AF_LOCAL;
}

bool sg_can_connect(const struct sockaddr *addr) {
    // Same-device destinations are restricted to the project's own servers.
    if (addr->sa_family == AF_INET6) {
        const struct in6_addr *a = &((const struct sockaddr_in6 *)addr)->sin6_addr;
        return !IN6_IS_ADDR_LOOPBACK(a) && !IN6_IS_ADDR_UNSPECIFIED(a) && !IN6_IS_ADDR_V4MAPPED(a);
    }
    if (addr->sa_family != AF_INET) return true;
    const struct sockaddr_in *v4 = (const void *)addr;
    uint32_t ip = ntohl(v4->sin_addr.s_addr);
    if (ip && (ip >> 24) != 127) return true;
    bool allowed = false;
    pthread_mutex_lock(&listeners_lock);
    for (int i = 0; i < 128; i++) {
        if (listeners[i].token && listeners[i].root == current->sg_root &&
            listeners[i].port == ntohs(v4->sin_port)) allowed = true;
    }
    pthread_mutex_unlock(&listeners_lock);
    return allowed;
}

// Observe actual listeners, never treat URLs printed to stdout as authority.
void sg_listener_changed(int fd, uint64_t token) {
    struct sockaddr_in address = {};
    socklen_t length = sizeof(address);
    pthread_mutex_lock(&listeners_lock);
    for (int i = 0; i < 128; i++)
        if (listeners[i].fd == fd) listeners[i].token = 0;
    if (token && !getsockname(fd, (struct sockaddr *)&address, &length) &&
        address.sin_family == AF_INET && address.sin_addr.s_addr == htonl(INADDR_LOOPBACK)) {
        for (int i = 0; i < 128; i++) {
            if (!listeners[i].token) {
                listeners[i].fd = fd;
                listeners[i].port = ntohs(address.sin_port);
                listeners[i].token = token;
                listeners[i].root = current->sg_root;
                break;
            }
        }
    }
    pthread_mutex_unlock(&listeners_lock);
}

int sg_linux_ports(sg_linux *s, uint16_t *ports, size_t capacity) {
    int count = 0;
    pthread_mutex_lock(&listeners_lock);
    for (int i = 0; i < 128 && count < capacity; i++)
        if (listeners[i].token == s->token) ports[count++] = listeners[i].port;
    pthread_mutex_unlock(&listeners_lock);
    return count;
}

static int output(struct tty *tty, const void *data, size_t len, bool blocking) {
    pthread_mutex_lock(&output_lock);
    sg_linux *s = tty->data;
    if (!s) { pthread_mutex_unlock(&output_lock); return len; }
    size_t n = sizeof(s->output) - s->used;
    if (len <= n) n = len;
    else s->truncated = true;
    memcpy(s->output + s->used, data, n);
    s->used += n;
    pthread_mutex_unlock(&output_lock);
    return len;
}

static const struct tty_driver_ops terminal_ops = {.write = output};
static struct tty_driver terminal = {.ops = &terminal_ops};

static void exited(struct task *task, int code) {
    for (sg_linux *s = jobs; s; s = s->next) {
        if (task->sg_job == s->token && task->tgid == s->leader) {
            s->status = (code & 127) ? 128 + (code & 127) : (code >> 8) & 255;
            break;
        }
    }
}

static void reap(void) {
    current = init_task;
    struct siginfo_ info = {};
    // P_ALL, WNOHANG | WEXITED
    while (do_wait(0, 0, &info, NULL, 5) == 0 && info.child.pid) {}
    current = NULL;
}

static int boot(const char *prefix) {
    if (init_task) return 0;
    // PID 1 must outlive even the first short-lived restricted root.
    if (mkdir(prefix, 0700) && errno != EEXIST) return errno_map();
    int err = mount_root(&realfs, prefix);
    if (err < 0 || (err = become_first_process()) < 0) return err;
    if ((err = do_mount(&procfs, "proc", "/proc", "", 0)) < 0 ||
        (err = do_mount(&devptsfs, "devpts", "/dev/pts", "", 0)) < 0) return err;
    sock_tmp_prefix = strdup(prefix);
    extern const char *uname_hostname_override;
    uname_hostname_override = "sauger";
    exit_hook = exited;
    init_task = current;
    current = NULL;
    return 0;
}

struct scope {
    struct mount root, workspace;
    struct scope *next;
};
static struct scope *scopes;

static void release_unused_scopes(void) {
    struct scope **link = &scopes;
    while (*link) {
        struct scope *s = *link;
        lock(&mounts_lock);
        bool busy = s->root.refcount || s->workspace.refcount;
        unlock(&mounts_lock);
        if (busy) {
            link = &s->next;
            continue;
        }
        *link = s->next;
        fakefs.umount(&s->root);
        sqlite3_mutex_free(s->root.fakefs.lock);
        close(s->root.root_fd);
        close(s->workspace.root_fd);
        free((void *)s->root.source);
        free((void *)s->workspace.source);
        free(s);
    }
}

static int scope_for(const char *data, const char *path, struct scope **result) {
    struct stat live, mounted;
    if (lstat(path, &live) || !S_ISDIR(live.st_mode)) return _EACCES;
    for (struct scope *s = scopes; s; s = s->next) {
        if (!strcmp(data, s->root.source)) {
            if (fstat(s->workspace.root_fd, &mounted) || mounted.st_dev != live.st_dev ||
                mounted.st_ino != live.st_ino || strcmp(path, s->workspace.source)) return _ESTALE;
            *result = s;
            return 0;
        }
    }
    struct scope *s = calloc(1, sizeof(*s));
    if (!s) return _ENOMEM;
    s->root = (struct mount){.point="", .source=strdup(data), .fs=&fakefs, .root_fd=-1};
    s->workspace = (struct mount){.point="/workspace", .source=strdup(path), .fs=&sg_workspace_fs,
                                  .flags=MS_NODEV_|MS_NOSUID_, .root_fd=-1};
    int err = s->workspace.fs->mount(&s->workspace);
    if (!err) err = fakefs.mount(&s->root);
    if (err) {
        if (s->root.root_fd >= 0) close(s->root.root_fd);
        if (s->workspace.root_fd >= 0) close(s->workspace.root_fd);
        free((void *)s->workspace.source);
        free((void *)s->root.source);
        free(s);
        return err;
    }
    s->next = scopes;
    scopes = *result = s;
    return 0;
}

static void refresh_dns(void) {
    char config[1024] = {0};
#ifdef __APPLE__
    struct __res_state resolver = {};
    if (res_ninit(&resolver)) return;
    union res_sockaddr_union servers[8];
    int n = res_getservers(&resolver, servers, 8);
    for (int i = 0; i < n && i < 8; i++) {
        char host[NI_MAXHOST];
        struct sockaddr *address = (void *)&servers[i];
        if (!getnameinfo(address, address->sa_len, host, sizeof(host), NULL, 0, NI_NUMERICHOST)) {
            size_t offset = strlen(config);
            snprintf(config + offset, sizeof(config) - offset, "nameserver %s\n", host);
        }
    }
    res_ndestroy(&resolver);
#else
    FILE *dns = fopen("/etc/resolv.conf", "r");
    if (!dns) return;
    char line[128];
    while (fgets(line, sizeof(line), dns))
        if (!strncmp(line, "nameserver ", 11) && strlen(line) + strlen(config) < sizeof(config))
            strcat(config, line);
    fclose(dns);
#endif
    if (!*config) return;
    struct fd *fd = generic_open("/etc/resolv.conf", O_WRONLY_|O_CREAT_|O_TRUNC_, 0644);
    if (!IS_ERR(fd)) {
        fd->ops->write(fd, config, strlen(config));
        fd_close(fd);
    }
}

int sg_linux_open(const char *root, const char *workspace, const char *cwd,
                  const char *command, const char *socket_prefix, int mode, sg_linux **result) {
    bool restricted = mode == SG_LINUX_RESTRICTED;
    *result = NULL;
    char data[1024];
    if (snprintf(data, sizeof(data), "%s/data", root) >= sizeof(data) - 8 ||
        strlen(workspace) >= 1024 || strlen(cwd) >= 1024 || strlen(command) > 32768) return _E2BIG;
    int err = boot(socket_prefix);
    if (err) return err;
    reap();
    struct scope *scope;
    if ((err = scope_for(data, workspace, &scope)) < 0) return err;
    sg_linux *s = calloc(1, sizeof(*s));
    if (!s) return _ENOMEM;
    s->status = -1;
    s->token = ++next_job;
    err = become_new_init_child();
    if (err < 0) goto fail;
    current->sg_job = s->token;
    current->sg_restricted = restricted;
    current->sg_workspace = &scope->workspace;
    current->sg_root = &scope->root;
    s->leader = current->pid;
    struct fd *slash = generic_open("/", O_RDONLY_, 0);
    if (IS_ERR(slash)) { err = PTR_ERR(slash); goto fail; }
    fd_close(current->fs->root);
    current->fs->root = slash;
    fs_chdir(current->fs, fd_retain(slash));
    create_some_device_nodes();
    if (!restricted) refresh_dns();

    struct tty *tty = pty_open_fake(&terminal);
    if (IS_ERR(tty)) { err = PTR_ERR(tty); goto fail; }
    s->tty = tty;
    tty->data = s;
    tty->winsize = (struct winsize_){.col=80, .row=24};
    if (mode != SG_LINUX_USER) tty->termios.lflags &= ~ECHO_;
    char device[64];
    snprintf(device, sizeof(device), "/dev/pts/%d", tty->num);
    err = create_stdio(device, TTY_PSEUDO_SLAVE_MAJOR, tty->num);
    if (err < 0) goto fail;
    struct fd *dir = generic_open(cwd, O_RDONLY_|O_DIRECTORY_, 0);
    if (IS_ERR(dir)) { err = PTR_ERR(dir); goto fail; }
    fs_chdir(current->fs, dir);
    static const char common[] = "HOME=/root\0USER=root\0LANG=C.UTF-8\0"
        "SHELL=/bin/bash\0"
        "NODE_OPTIONS=--jitless\0"
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\0";
    char env[sizeof(common) + 32] = {};
    strcpy(env, mode == SG_LINUX_USER ? "TERM=xterm-256color" : "TERM=dumb");
    memcpy(env + strlen(env) + 1, common, sizeof(common));
    char args[32800] = "/bin/sh\0-c\0";
    if (*command) strcpy(args + 11, command);
    // Keep readline, history and completion in the user-facing PTY. Model
    // commands retain the /bin/sh -c ABI (Debian dash) and original quoting.
    if (!*command)
        err = do_execve("/bin/bash", 2, "/bin/bash\0-i\0", env);
    else
        err = do_execve("/bin/sh", 3, args, env);
    if (err < 0) goto fail;
    lock(&pids_lock);
    s->next = jobs;
    jobs = s;
    unlock(&pids_lock);
    if ((err = task_start(current)) < 0) goto fail;
    *result = s;
    current = NULL;
    return 0;

fail:
    if (current && current != init_task) {
        task_discard_unstarted(current);
    }
    current = NULL;
    sg_linux_close(s);
    return err;
}

int sg_linux_write(sg_linux *s, const void *data, size_t length) {
    if (!length) return 0;
    return (int)tty_input(s->tty, data, length, false);
}

void sg_linux_resize(sg_linux *s, uint16_t columns, uint16_t rows) {
    lock(&s->tty->lock);
    bool changed = s->tty->winsize.col != columns || s->tty->winsize.row != rows;
    s->tty->winsize = (struct winsize_){.col=columns, .row=rows};
    pid_t_ group = s->tty->fg_group;
    unlock(&s->tty->lock);
    if (changed && group) send_group_signal(group, SIGWINCH_, SIGINFO_NIL);
}

int sg_linux_read(sg_linux *s, void *data, size_t capacity,
                  int *status, int *waiting, int *truncated) {
    lock(&pids_lock);
    *status = s->status;
    unlock(&pids_lock);
    lock(&s->tty->lock);
    *waiting = s->tty->sg_readers > 0 && !s->tty->bufsize;
    unlock(&s->tty->lock);
    // Bash uses poll(2) before reading its controlling terminal.
    if (!*waiting) {
        lock(&s->tty->fds_lock);
        struct fd *fd;
        list_for_each_entry(&s->tty->fds, fd, tty_other_fds) {
            lock(&fd->poll_lock);
            struct poll_fd *p;
            list_for_each_entry(&fd->poll_fds, p, polls) {
                if (p->types & POLL_READ) *waiting = 1;
            }
            unlock(&fd->poll_lock);
        }
        unlock(&s->tty->fds_lock);
    }
    pthread_mutex_lock(&output_lock);
    size_t n = capacity < s->used ? capacity : s->used;
    memcpy(data, s->output, n);
    s->used -= n;
    if (s->used) {
        memmove(s->output, s->output + n, s->used);
        *status = -1;
    }
    *truncated = s->truncated;
    s->truncated = false;
    pthread_mutex_unlock(&output_lock);
    return (int)n;
}

void sg_linux_close(sg_linux *s) {
    if (!s) return;
    lock(&pids_lock);
    sg_linux **link = &jobs;
    while (*link && *link != s) link = &(*link)->next;
    if (*link) *link = s->next;
    // A process can change its process group or daemonize. All descendants
    // inherit the immutable job token, including orphans reparented to init.
    unlock(&pids_lock);
    for (int attempt = 0; attempt < 50; attempt++) {
        bool pending = false;
        lock(&pids_lock);
        for (int pid = 2; pid <= MAX_PID; pid++) {
            struct task *task = pid_get_task(pid);
            if (!task || task->sg_job != s->token || task->exiting) continue;
            pending = true;
            if (task->sg_started) send_signal(task, SIGKILL_, SIGINFO_NIL);
        }
        unlock(&pids_lock);
        if (!pending) break;
        usleep(4000);
    }
    if (s->tty) {
        lock(&ttys_lock);
        pthread_mutex_lock(&output_lock);
        s->tty->data = NULL;
        pthread_mutex_unlock(&output_lock);
        tty_release(s->tty);
        unlock(&ttys_lock);
    }
    free(s);
    reap();
    release_unused_scopes();
}
