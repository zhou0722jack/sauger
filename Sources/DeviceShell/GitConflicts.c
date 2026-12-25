#ifdef SAUGER_NATIVE_GIT
#include <git2.h>
#include <git2/sys/errors.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

static int conflict_error(const char *message) {
    git_error_set_str(GIT_ERROR_INDEX, message);
    return -1;
}

static int conflict_list(git_index *index, char *out, size_t cap) {
    git_index_conflict_iterator *it = NULL;
    const git_index_entry *base, *ours, *theirs;
    size_t used = 0;
    int rc = git_index_conflict_iterator_new(&it, index);
    if (rc < 0) return rc;
    while (!(rc = git_index_conflict_next(&base, &ours, &theirs, it))) {
        const char *path = (ours ? ours : (theirs ? theirs : base))->path;
        size_t len = strlen(path);
        if (strpbrk(path, "\r\n") || len + 2 > cap - used) {
            rc = conflict_error("冲突列表过长或路径含换行符，无法完整显示");
            break;
        }
        memcpy(out + used, path, len);
        used += len;
        out[used++] = '\n';
        out[used] = 0;
    }
    git_index_conflict_iterator_free(it);
    if (rc != GIT_ITEROVER) out[0] = 0;
    return rc == GIT_ITEROVER ? 0 : rc;
}

// Keep a directory handle throughout resolution. Never interpret a filename as a
// Git pathspec, and never follow symlinks when looking up the worktree file.
static int conflict_parent(const char *root, char *path, const char **leaf) {
    if (!root || strpbrk(path, "\\:\r\n")) return -1;
    int dir = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    while (dir >= 0) {
        char *part = strsep(&path, "/");
        if (!*part || !strcmp(part, ".") || !strcmp(part, "..") || !strcasecmp(part, ".git")) {
            close(dir);
            return -1;
        }
        if (!path) { *leaf = part; return dir; }
        int next = openat(dir, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        close(dir);
        dir = next;
    }
    return -1;
}

static int stage_working(git_index *index, git_index_entry *entry, int dir, const char *leaf) {
    int fd = openat(dir, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return conflict_error("无法读取工作区文件，若要删除请明确选择删除");
    struct stat st;
    char *bytes = NULL;
    if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_nlink != 1 ||
        st.st_size < 0 || st.st_size > 16 * 1024 * 1024) goto done;
    size_t len = (size_t)st.st_size;
    if (!(bytes = malloc(len + 1))) goto done;
    for (size_t i = 0; i < len;) {
        ssize_t n = read(fd, bytes + i, len - i);
        if (n <= 0) goto done;
        i += (size_t)n;
    }
    if (read(fd, bytes + len, 1) != 0) goto done;
    entry->mode = st.st_mode & S_IXUSR ? GIT_FILEMODE_BLOB_EXECUTABLE : GIT_FILEMODE_BLOB;
    int rc = git_index_add_from_buffer(index, entry, bytes, len);
    free(bytes);
    close(fd);
    return rc < 0 ? rc : git_index_write(index);
done:
    free(bytes);
    close(fd);
    return conflict_error("工作区文件读取失败，仅支持 16 MiB 以内的普通文件");
}

// Prepare a replacement next to the target. Keep the original linked until
// Git has actually persisted the index (including when index.lock is busy).
static int replace_conflict(git_index *index, int dir, const char *leaf, int exists,
                            git_blob *blob, unsigned mode) {
    char backup[64], temp[64];
    snprintf(backup, sizeof(backup), ".sauger-backup-%08x%08x", arc4random(), arc4random());
    snprintf(temp, sizeof(temp), ".sauger-new-%08x%08x", arc4random(), arc4random());
    if (blob) {
        int fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
                        mode == GIT_FILEMODE_BLOB_EXECUTABLE ? 0755 : 0644);
        if (fd < 0) return conflict_error("无法创建冲突解决临时文件");
        const char *bytes = git_blob_rawcontent(blob);
        size_t remain = (size_t)git_blob_rawsize(blob);
        while (remain) {
            ssize_t n = write(fd, bytes, remain);
            if (n <= 0) break;
            bytes += n;
            remain -= (size_t)n;
        }
        if (close(fd) || remain) {
            unlinkat(dir, temp, 0);
            return conflict_error("无法写入冲突解决临时文件");
        }
    }
    if (exists && linkat(dir, leaf, dir, backup, 0)) {
        if (blob) unlinkat(dir, temp, 0);
        return conflict_error("无法保留冲突文件的原始内容");
    }
    int rc = blob ? renameat(dir, temp, dir, leaf) : (exists ? unlinkat(dir, leaf, 0) : 0);
    if (rc) {
        if (blob) unlinkat(dir, temp, 0);
        if (exists) unlinkat(dir, backup, 0);
        return conflict_error("无法更新工作区冲突文件");
    }
    rc = git_index_write(index);
    if (rc < 0) {
        if (exists && renameat(dir, backup, dir, leaf))
            git_error_set(GIT_ERROR_INDEX, "写入索引失败，原文件保存在同目录的 %s", backup);
        if (!exists && blob) unlinkat(dir, leaf, 0);
    } else if (exists) {
        unlinkat(dir, backup, 0);
    }
    return rc;
}

static int resolve_conflict(git_repository *repo, git_index *index, const char *op,
                            const char *path, int dir, const char *leaf) {
    const git_index_entry *base, *ours, *theirs;
    int rc = git_index_conflict_get(&base, &ours, &theirs, index, path);
    if (rc < 0) return rc;
    const git_index_entry *sides[] = {base, ours, theirs};
    for (int i = 0; i < 3; ++i) {
        const git_index_entry *side = sides[i];
        if (side && (strcmp(side->path, path) ||
                     (side->mode != GIT_FILEMODE_BLOB && side->mode != GIT_FILEMODE_BLOB_EXECUTABLE)))
            return conflict_error("请使用完全匹配的普通文件冲突路径");
    }
    struct stat st;
    int exists = !fstatat(dir, leaf, &st, AT_SYMLINK_NOFOLLOW);
    if ((!exists && errno != ENOENT) || (exists && (!S_ISREG(st.st_mode) || st.st_nlink != 1)))
        return conflict_error("冲突文件不是安全的普通文件");

    git_index_entry entry = {0};
    entry.path = path;
    if (!strcmp(op, "resolve-working")) return stage_working(index, &entry, dir, leaf);
    if (!strcmp(op, "resolve-delete")) {
        rc = git_index_remove_bypath(index, path);
        return rc < 0 ? rc : replace_conflict(index, dir, leaf, exists, NULL, 0);
    }
    const git_index_entry *side;
    if (!strcmp(op, "resolve-ours")) side = ours;
    else if (!strcmp(op, "resolve-theirs")) side = theirs;
    else return conflict_error("未知的冲突操作");
    if (!side) return conflict_error("该侧已删除文件，请明确选择删除");
    entry.mode = side->mode;
    git_blob *blob = NULL;
    rc = git_blob_lookup(&blob, repo, &side->id);
    if (rc < 0) return rc;
    rc = git_index_add_from_buffer(index, &entry, git_blob_rawcontent(blob),
                                   (size_t)git_blob_rawsize(blob));
    if (!rc) rc = replace_conflict(index, dir, leaf, exists, blob, entry.mode);
    git_blob_free(blob);
    return rc;
}

int sg_conflicts(git_repository *repo, const char *op, const char *arg,
                 const char *name, const char *email, char *out, size_t cap) {
    (void)name;
    (void)email;
    if (!cap) return -1;
    out[0] = 0;
    git_index *index = NULL;
    int rc = git_repository_index(&index, repo);
    if (rc < 0) return rc;
    if (!strcmp(op, "conflicts")) {
        rc = conflict_list(index, out, cap);
    } else {
        const char *leaf = NULL;
        char *path = arg ? strdup(arg) : NULL;
        int dir = path ? conflict_parent(git_repository_workdir(repo), path, &leaf) : -1;
        if (dir < 0) rc = conflict_error("冲突文件路径无效或目录不可访问");
        else {
            rc = resolve_conflict(repo, index, op, arg, dir, leaf);
            close(dir);
            if (!rc) snprintf(out, cap, "已解决并暂存");
        }
        free(path);
    }
    git_index_free(index);
    return rc;
}
#endif
