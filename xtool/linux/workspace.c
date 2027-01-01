// SPDX-License-Identifier: AGPL-3.0-only
// A capability for one directory. No host path supplied by the guest is ever
// handed to a syscall that can follow a link through another path component.
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <string.h>
#include "kernel/calls.h"
#include "fs/real.h"

static struct fd_ops workspace_fdops;

static bool visible(const char *name) {
    static const char *deny[] = {".git", ".build", ".ssh", ".aws", ".gnupg", ".netrc",
        ".npmrc", ".git-credentials", "credentials", "auth.json", "id_rsa", "id_ed25519",
        ".config", ".docker", ".kube", ".pypirc", "keychain", "secrets", "private_keys"};
    static const char *suffix[] = {".key", ".p12", ".pem", ".mobileprovision", ".pfx", ".keystore"};
    size_t n = strlen(name);
    if (!n || n > 255 || name[n-1] == ' ' || name[n-1] == '.' || strchr(name, ':') ||
        strchr(name, '\\') || !strncasecmp(name, ".env", 4) || !strncasecmp(name, ".sauger", 7))
        return false;
    for (unsigned i = 0; i < sizeof(deny)/sizeof(*deny); i++)
        if (!strcasecmp(name, deny[i])) return false;
    for (unsigned i = 0; i < sizeof(suffix)/sizeof(*suffix); i++) {
        size_t len = strlen(suffix[i]);
        if (len <= n && !strcasecmp(name + n - len, suffix[i])) return false;
    }
    return true;
}

static bool allowed(const struct stat *st) {
    return S_ISDIR(st->st_mode) || (S_ISREG(st->st_mode) && st->st_nlink == 1);
}

// The caller owns the returned parent fd. "." denotes the mount itself.
static int parent(struct mount *mount, const char *path, char *leaf) {
    struct stat live, pinned;
    if (lstat(mount->source, &live) || fstat(mount->root_fd, &pinned) ||
        !S_ISDIR(live.st_mode) || live.st_dev != pinned.st_dev || live.st_ino != pinned.st_ino)
        return _ESTALE;
    int dir = dup(mount->root_fd);
    if (dir < 0) return errno_map();
    if (!*path) {
        strcpy(leaf, ".");
        return dir;
    }
    const char *part = fix_path(path);
    for (;;) {
        size_t n = strcspn(part, "/");
        if (!n || n > 255) break;
        memcpy(leaf, part, n);
        leaf[n] = 0;
        if (!visible(leaf)) break;
        if (!part[n]) {
            struct stat st;
            if (fstatat(dir, leaf, &st, AT_SYMLINK_NOFOLLOW) == 0 ? allowed(&st) : errno == ENOENT)
                return dir;
            break;
        }
        int next = openat(dir, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        if (next < 0) {
            int err = errno_map();
            close(dir);
            return err;
        }
        close(dir);
        dir = next;
        part += n + 1;
    }
    close(dir);
    return _EACCES;
}

static int visible_entry(struct fd *fd, struct dir_entry *entry) {
    int rc;
    while ((rc = realfs_readdir(fd, entry)) > 0) {
        if (!strcmp(entry->name, ".") || !strcmp(entry->name, "..")) return 1;
        struct stat st;
        if (visible(entry->name) && !fstatat(fd->real_fd, entry->name, &st, AT_SYMLINK_NOFOLLOW) &&
            allowed(&st)) return 1;
    }
    return rc;
}

static struct fd *project_open(struct mount *mnt, const char *path, int flags, int mode) {
    if (current->sg_restricted && (flags & (O_WRONLY_ | O_RDWR_ | O_CREAT_ | O_TRUNC_)))
        return ERR_PTR(_EROFS);
    char leaf[256];
    int dir = parent(mnt, path, leaf);
    if (dir < 0) return ERR_PTR(dir);
    int options = O_NOFOLLOW | O_NONBLOCK;
    if (flags & O_RDWR_) options |= O_RDWR;
    if (flags & O_WRONLY_) options |= O_WRONLY;
    if (flags & O_CREAT_) options |= O_CREAT;
    if (flags & O_EXCL_) options |= O_EXCL;
    if (flags & O_APPEND_) options |= O_APPEND;
    int raw = openat(dir, leaf, options, mode & 0777);
    int err = raw < 0 ? errno_map() : 0;
    close(dir);
    if (err) return ERR_PTR(err);
    struct stat st;
    if (fstat(raw, &st) || !allowed(&st) || ((flags & O_TRUNC_) && ftruncate(raw, 0))) {
        close(raw);
        return ERR_PTR(_EACCES);
    }
    struct fd *fd = fd_create(&workspace_fdops);
    fd->real_fd = raw;
    fd->dir = NULL;
    return fd;
}

static int project_stat(struct mount *mnt, const char *path, struct statbuf *buf) {
    char leaf[256];
    int dir = parent(mnt, path, leaf);
    if (dir < 0) return dir;
    struct mount local = {.root_fd = dir};
    int err = realfs_stat(&local, leaf, buf);
    close(dir);
    if (!err && !S_ISDIR(buf->mode) && !(S_ISREG(buf->mode) && buf->nlink == 1)) return _EACCES;
    return err;
}

static int change(struct mount *mnt, const char *path, const char *new_path, int mode) {
    if (current->sg_restricted) return _EROFS;
    if (!*path || (new_path && !*new_path)) return _EBUSY;
    char from[256], to[256];
    int dir = parent(mnt, path, from);
    if (dir < 0) return dir;
    int rc;
    if (new_path) {
        int dest = parent(mnt, new_path, to);
        if (dest < 0) { close(dir); return dest; }
        rc = renameat(dir, from, dest, to) ? errno_map() : 0;
        close(dest);
    } else if (mode < 0) {
        rc = unlinkat(dir, from, mode == -1 ? 0 : AT_REMOVEDIR) ? errno_map() : 0;
    } else rc = mkdirat(dir, from, mode & 0777) ? errno_map() : 0;
    close(dir);
    return rc;
}

static int project_mkdir(struct mount *m, const char *p, mode_t_ mode) { return change(m, p, NULL, mode); }
static int project_unlink(struct mount *m, const char *p) { return change(m, p, NULL, -1); }
static int project_rmdir(struct mount *m, const char *p) { return change(m, p, NULL, -2); }
static int project_rename(struct mount *m, const char *p, const char *q) { return change(m, p, q, 0); }

static int set_fd_attr(struct fd *fd, struct attr attr) {
    if (current->sg_restricted) return _EROFS;
    struct stat st, root;
    if (!fd->mount || fstat(fd->real_fd, &st) || fstat(fd->mount->root_fd, &root) ||
        (st.st_dev == root.st_dev && st.st_ino == root.st_ino)) return _EPERM;
    if (attr.type == attr_mode) attr.mode &= 0777;
    else if (attr.type != attr_size) return _EPERM;
    return realfs_fsetattr(fd, attr);
}

static int set_attr(struct mount *m, const char *p, struct attr attr) {
    if (!*p) return _EPERM;
    struct fd *fd = project_open(m, p, attr.type == attr_size ? O_WRONLY_ : O_RDONLY_, 0);
    if (IS_ERR(fd)) return PTR_ERR(fd);
    mount_retain(m);
    fd->mount = m;
    int err = set_fd_attr(fd, attr);
    fd_close(fd);
    return err;
}

static int set_time(struct mount *m, const char *p, struct timespec atime, struct timespec mtime, bool follow) {
    if (current->sg_restricted) return _EROFS;
    if (!*p) return _EPERM;
    struct fd *fd = project_open(m, p, O_RDONLY_, 0);
    if (IS_ERR(fd)) return PTR_ERR(fd);
    struct timespec times[] = {atime, mtime};
    int err = futimens(fd->real_fd, times) ? errno_map() : 0;
    fd_close(fd);
    return err;
}

static void __attribute__((constructor)) prepare_fdops(void) {
    workspace_fdops = realfs_fdops;
    workspace_fdops.readdir = visible_entry;
}

static int project_mount(struct mount *m) {
    m->root_fd = open(m->source, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    return m->root_fd < 0 ? errno_map() : 0;
}

const struct fs_ops sg_workspace_fs = {
    .name = "workspace", .mount = project_mount, .open = project_open, .close = realfs_close,
    .stat = project_stat, .fstat = realfs_fstat, .statfs = realfs_statfs,
    .getpath = realfs_getpath, .flock = realfs_flock,
    .setattr = set_attr, .fsetattr = set_fd_attr, .utime = set_time,
    .mkdir = project_mkdir, .unlink = project_unlink, .rmdir = project_rmdir, .rename = project_rename,
};
