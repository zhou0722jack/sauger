#include "DeviceShell.h"

#ifdef SAUGER_NATIVE_GIT
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <git2.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

#define SG_WT_MARKER_FILE "sauger-worktree"
#define SG_WT_MARKER_MAGIC "sauger-worktree-v1"
#define SG_WT_MAX_DEPTH 64
#define SG_WT_LIST_ENTRY_LIMIT 10000
#define SG_WT_REMOVE_ENTRY_LIMIT 50000
#define SG_WT_MARKER_LIMIT 4096

typedef struct {
    char *out;
    size_t cap;
    size_t used;
    int overflow;
} JsonBuf;

typedef struct {
    char name[160];
    char folder[256];
    char branch[256];
    int64_t main_dev;
    uint64_t main_ino;
    int64_t target_dev;
    uint64_t target_ino;
} Marker;

typedef struct {
    char **items;
    size_t count;
    size_t cap;
} NameList;

static int fail_msg(char *out, size_t cap, const char *msg) {
    if (out && cap) snprintf(out, cap, "%s", msg);
    return -1;
}

static int fail_git_code(char *out, size_t cap, int rc, const char *fallback) {
    switch (rc) {
    case GIT_EEXISTS: return fail_msg(out, cap, "目标分支或工作树已存在");
    case GIT_ENOTFOUND: return fail_msg(out, cap, "找不到指定的分支或工作树");
    case GIT_EINVALIDSPEC: return fail_msg(out, cap, "分支名或工作树名称无效");
    case GIT_EUNBORNBRANCH: return fail_msg(out, cap, "请先完成首次提交，再创建工作树");
    case GIT_ECONFLICT: return fail_msg(out, cap, "检出或操作发生冲突");
    case GIT_ELOCKED: return fail_msg(out, cap, "工作树或仓库已锁定");
    case GIT_EBAREREPO: return fail_msg(out, cap, "不支持裸仓库");
    default:
        if (out && cap) snprintf(out, cap, "%s（%d）", fallback, rc);
        return -1;
    }
}

static int j_append(JsonBuf *b, const char *data, size_t len) {
    if (b->overflow || len >= b->cap - b->used) {
        b->overflow = 1;
        return -1;
    }
    if (len) memcpy(b->out + b->used, data, len);
    b->used += len;
    b->out[b->used] = 0;
    return 0;
}

static int j_raw(JsonBuf *b, const char *s) {
    return j_append(b, s, strlen(s));
}

static int j_str(JsonBuf *b, const char *s) {
    if (!s) return j_raw(b, "null");
    if (j_append(b, "\"", 1) < 0) return -1;
    for (const unsigned char *p = (const unsigned char *)s; *p; ++p) {
        unsigned char c = *p;
        if (c == '"' || c == '\\') {
            char esc[2] = {'\\', (char)c};
            if (j_append(b, esc, 2) < 0) return -1;
        } else if (c == '\b') {
            if (j_append(b, "\\b", 2) < 0) return -1;
        } else if (c == '\f') {
            if (j_append(b, "\\f", 2) < 0) return -1;
        } else if (c == '\n') {
            if (j_append(b, "\\n", 2) < 0) return -1;
        } else if (c == '\r') {
            if (j_append(b, "\\r", 2) < 0) return -1;
        } else if (c == '\t') {
            if (j_append(b, "\\t", 2) < 0) return -1;
        } else if (c < 0x20 || c == 0x7f) {
            char esc[7];
            snprintf(esc, sizeof(esc), "\\u%04x", (unsigned)c);
            if (j_append(b, esc, 6) < 0) return -1;
        } else {
            if (j_append(b, (const char *)p, 1) < 0) return -1;
        }
    }
    return j_append(b, "\"", 1);
}

static int j_bool(JsonBuf *b, int value) {
    return j_raw(b, value ? "true" : "false");
}

static int j_tribool(JsonBuf *b, int value) {
    if (value < 0) return j_raw(b, "null");
    return j_bool(b, value);
}

static void name_list_free(NameList *list) {
    for (size_t i = 0; i < list->count; ++i) free(list->items[i]);
    free(list->items);
    list->items = NULL;
    list->count = 0;
    list->cap = 0;
}

static int name_list_push(NameList *list, const char *name) {
    if (list->count == list->cap) {
        size_t next = list->cap ? list->cap * 2 : 32;
        if (next < list->cap || next > SIZE_MAX / sizeof(char *)) return -1;
        char **grown = realloc(list->items, next * sizeof(char *));
        if (!grown) return -1;
        list->items = grown;
        list->cap = next;
    }
    char *copy = strdup(name);
    if (!copy) return -1;
    list->items[list->count++] = copy;
    return 0;
}

static int same_inode(const struct stat *a, const struct stat *b) {
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino;
}

static int has_control_chars(const char *s) {
    for (const unsigned char *p = (const unsigned char *)s; *p; ++p) {
        if (*p < 0x20 || *p == 0x7f) return 1;
    }
    return 0;
}

static int copy_no_trailing_slash(const char *path, char *buf, size_t cap) {
    if (!path || !*path || !cap) return -1;
    size_t len = strlen(path);
    while (len > 1 && path[len - 1] == '/') --len;
    if (len >= cap) return -1;
    memcpy(buf, path, len);
    buf[len] = 0;
    return 0;
}

// libgit2 returns directory paths with a trailing slash. Calling lstat() with
// a trailing slash follows symlinks on POSIX, so always strip it first.
static int lstat_no_slash(const char *path, struct stat *st) {
    char clean[PATH_MAX];
    if (copy_no_trailing_slash(path, clean, sizeof(clean)) < 0) {
        errno = ENAMETOOLONG;
        return -1;
    }
    return lstat(clean, st);
}

static int open_dir_nofollow(const char *path) {
    char clean[PATH_MAX];
    if (copy_no_trailing_slash(path, clean, sizeof(clean)) < 0) {
        errno = ENAMETOOLONG;
        return -1;
    }
    return open(clean, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
}

static int is_valid_admin_name(const char *name) {
    if (!name || !*name) return 0;
    size_t len = strlen(name);
    if (len > 128) return 0;
    unsigned char first = (unsigned char)name[0];
    if (!((first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z') ||
          (first >= '0' && first <= '9')))
        return 0;
    for (size_t i = 0; i < len; ++i) {
        unsigned char c = (unsigned char)name[i];
        int ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                 (c >= '0' && c <= '9') || c == '-' || c == '_';
        if (!ok) return 0;
    }
    return 1;
}

static int is_valid_project_leaf(const char *leaf) {
    if (!leaf || !*leaf) return 0;
    size_t len = strlen(leaf);
    if (len > 160) return 0;
    if (leaf[0] == '.' || leaf[len - 1] == '.') return 0;
    if (leaf[0] == ' ' || leaf[0] == '\t' || leaf[len - 1] == ' ' || leaf[len - 1] == '\t')
        return 0;
    if (has_control_chars(leaf) || strpbrk(leaf, "/\\:")) return 0;
    return 1;
}

static int is_valid_local_branch(const char *branch) {
    if (!branch || !*branch || !strcmp(branch, "HEAD")) return 0;
    size_t len = strlen(branch);
    if (len > 240 || branch[0] == '-' || !strncmp(branch, "refs/", 5)) return 0;
    for (const unsigned char *p = (const unsigned char *)branch; *p; ++p) {
        if (*p <= 0x20 || *p == 0x7f || *p == '\\' || *p == ':') return 0;
    }
    int valid = 0;
    if (git_branch_name_is_valid(&valid, branch) < 0 || !valid) return 0;
    return 1;
}

// Validates an absolute path with no trailing slash, empty segments, "." or "..".
static int split_abs_path(const char *path, char *parent, size_t pcap,
                          char *leaf, size_t lcap) {
    if (!path || path[0] != '/' || !path[1]) return -1;
    if (has_control_chars(path) || strchr(path, '\\')) return -1;
    size_t len = strlen(path);
    if (len >= PATH_MAX || path[len - 1] == '/') return -1;

    const char *p = path + 1;
    while (*p) {
        const char *slash = strchr(p, '/');
        size_t seglen = slash ? (size_t)(slash - p) : strlen(p);
        if (seglen == 0) return -1;
        if ((seglen == 1 && p[0] == '.') || (seglen == 2 && p[0] == '.' && p[1] == '.'))
            return -1;
        if (!slash) {
            size_t plen = (size_t)(p - path) - 1;
            if (plen == 0) {
                if (pcap < 2) return -1;
                parent[0] = '/';
                parent[1] = 0;
            } else {
                if (plen >= pcap) return -1;
                memcpy(parent, path, plen);
                parent[plen] = 0;
            }
            if (seglen >= lcap) return -1;
            memcpy(leaf, p, seglen);
            leaf[seglen] = 0;
            return 0;
        }
        p = slash + 1;
    }
    return -1;
}

static int parse_i64(const char *s, int64_t *out) {
    if (!s || !*s) return -1;
    int neg = 0;
    if (*s == '-') { neg = 1; ++s; }
    if (!*s) return -1;
    uint64_t acc = 0;
    uint64_t limit = neg ? ((uint64_t)INT64_MAX + 1ULL) : (uint64_t)INT64_MAX;
    for (; *s; ++s) {
        if (*s < '0' || *s > '9') return -1;
        uint64_t d = (uint64_t)(*s - '0');
        if (acc > (limit - d) / 10ULL) return -1;
        acc = acc * 10ULL + d;
    }
    if (neg) *out = acc == (uint64_t)INT64_MAX + 1ULL ? INT64_MIN : -(int64_t)acc;
    else *out = (int64_t)acc;
    return 0;
}

static int parse_u64(const char *s, uint64_t *out) {
    if (!s || !*s) return -1;
    uint64_t acc = 0;
    for (; *s; ++s) {
        if (*s < '0' || *s > '9') return -1;
        uint64_t d = (uint64_t)(*s - '0');
        if (acc > (UINT64_MAX - d) / 10ULL) return -1;
        acc = acc * 10ULL + d;
    }
    *out = acc;
    return 0;
}

static int open_wt_admin_dir(git_repository *repo, const char *admin_name) {
    if (!is_valid_admin_name(admin_name)) return -1;
    int common_fd = open_dir_nofollow(git_repository_commondir(repo));
    if (common_fd < 0) return -1;
    int wts_fd = openat(common_fd, "worktrees", O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    close(common_fd);
    if (wts_fd < 0) return -1;
    int admin_fd = openat(wts_fd, admin_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    close(wts_fd);
    return admin_fd;
}

static int write_all(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

static int is_commit_sha(const char *s) {
    if (!s) return 0;
    size_t len = strlen(s);
    if (len != 40) return 0;
    for (size_t i = 0; i < 40; ++i) {
        unsigned char c = (unsigned char)s[i];
        int hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
        if (!hex) return 0;
    }
    return 1;
}

// Returns: 1 = oid is reachable from at least one local branch, 0 = not reachable, -1 = error.
static int is_oid_on_any_local_branch(git_repository *repo, const git_oid *oid) {
    git_branch_iterator *it = NULL;
    git_reference *ref = NULL;
    git_branch_t kind;
    int rc = git_branch_iterator_new(&it, repo, GIT_BRANCH_LOCAL);
    if (rc < 0) return -1;
    int reachable = 0;
    while ((rc = git_branch_next(&ref, &kind, it)) == 0) {
        const git_oid *tip = git_reference_target(ref);
        if (tip) {
            if (git_oid_equal(tip, oid)) {
                reachable = 1;
            } else {
                int desc = git_graph_descendant_of(repo, tip, oid);
                if (desc == 1) reachable = 1;
                else if (desc < 0) {
                    git_reference_free(ref);
                    git_branch_iterator_free(it);
                    return -1;
                }
            }
        }
        git_reference_free(ref);
        ref = NULL;
        if (reachable) break;
    }
    git_reference_free(ref);
    git_branch_iterator_free(it);
    if (rc != 0 && rc != GIT_ITEROVER) return -1;
    return reachable;
}

static int write_new_file_nofollow(int dir_fd, const char *filename, const char *content, size_t len) {
    int fd = openat(dir_fd, filename, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) return -1;
    struct stat opened, current;
    int identified = fstat(fd, &opened) == 0 && S_ISREG(opened.st_mode) && opened.st_nlink == 1;
    int rc = identified ? write_all(fd, content, len) : -1;
    if (!rc) rc = fsync(fd);
    if (close(fd) != 0) rc = -1;
    if (!identified || fstatat(dir_fd, filename, &current, AT_SYMLINK_NOFOLLOW) != 0 ||
        !same_inode(&opened, &current) || current.st_nlink != 1) return -1;
    if (rc < 0) unlinkat(dir_fd, filename, 0);
    return rc;
}

static int write_marker(git_repository *repo, const char *admin_name, const char *folder,
                        const char *branch, const struct stat *main_st,
                        const struct stat *target_st) {
    const char *recorded_branch = (branch && *branch) ? branch : "HEAD";
    char content[2048];
    int n = snprintf(content, sizeof(content),
                     "%s\nname=%s\nfolder=%s\nbranch=%s\nmain_dev=%lld\nmain_ino=%llu\n"
                     "target_dev=%lld\ntarget_ino=%llu\n",
                     SG_WT_MARKER_MAGIC, admin_name, folder, recorded_branch,
                     (long long)main_st->st_dev, (unsigned long long)main_st->st_ino,
                     (long long)target_st->st_dev, (unsigned long long)target_st->st_ino);
    if (n <= 0 || (size_t)n >= sizeof(content)) return -1;

    int admin_fd = open_wt_admin_dir(repo, admin_name);
    if (admin_fd < 0) return -1;
    int rc = write_new_file_nofollow(admin_fd, SG_WT_MARKER_FILE, content, (size_t)n);
    close(admin_fd);
    return rc;
}

static int read_marker(git_repository *repo, const char *admin_name, Marker *m) {
    memset(m, 0, sizeof(*m));
    int admin_fd = open_wt_admin_dir(repo, admin_name);
    if (admin_fd < 0) return -1;
    int fd = openat(admin_fd, SG_WT_MARKER_FILE, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    close(admin_fd);
    if (fd < 0) return -1;

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_nlink != 1 ||
        st.st_size <= 0 || st.st_size >= SG_WT_MARKER_LIMIT) {
        close(fd);
        return -1;
    }
    size_t len = (size_t)st.st_size;
    char buf[SG_WT_MARKER_LIMIT];
    size_t got = 0;
    while (got < len) {
        ssize_t n = read(fd, buf + got, len - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (n == 0) {
            close(fd);
            return -1;
        }
        got += (size_t)n;
    }
    char extra;
    if (read(fd, &extra, 1) != 0) {
        close(fd);
        return -1;
    }
    close(fd);
    buf[len] = 0;
    if (memchr(buf, 0, len)) return -1;

    unsigned seen = 0;
    char *cursor = buf;
    char *line = strsep(&cursor, "\n");
    if (!line || strcmp(line, SG_WT_MARKER_MAGIC)) return -1;
    while ((line = strsep(&cursor, "\n")) != NULL) {
        if (!*line) {
            if (!cursor || !*cursor) break;
            return -1;
        }
        char *eq = strchr(line, '=');
        if (!eq) return -1;
        *eq = 0;
        const char *k = line, *v = eq + 1;
        if (!strcmp(k, "name") && !(seen & 1u)) {
            if (!is_valid_admin_name(v) || strlen(v) >= sizeof(m->name)) return -1;
            snprintf(m->name, sizeof(m->name), "%s", v);
            seen |= 1u;
        } else if (!strcmp(k, "folder") && !(seen & 2u)) {
            if (!is_valid_project_leaf(v) || strlen(v) >= sizeof(m->folder)) return -1;
            snprintf(m->folder, sizeof(m->folder), "%s", v);
            seen |= 2u;
        } else if (!strcmp(k, "branch") && !(seen & 4u)) {
            if (!*v || has_control_chars(v) || strlen(v) >= sizeof(m->branch)) return -1;
            snprintf(m->branch, sizeof(m->branch), "%s", v);
            seen |= 4u;
        } else if (!strcmp(k, "main_dev") && !(seen & 8u)) {
            if (parse_i64(v, &m->main_dev) < 0) return -1;
            seen |= 8u;
        } else if (!strcmp(k, "main_ino") && !(seen & 16u)) {
            if (parse_u64(v, &m->main_ino) < 0) return -1;
            seen |= 16u;
        } else if (!strcmp(k, "target_dev") && !(seen & 32u)) {
            if (parse_i64(v, &m->target_dev) < 0) return -1;
            seen |= 32u;
        } else if (!strcmp(k, "target_ino") && !(seen & 64u)) {
            if (parse_u64(v, &m->target_ino) < 0) return -1;
            seen |= 64u;
        } else {
            return -1;
        }
    }
    return seen == 127u && !strcmp(m->name, admin_name) ? 0 : -1;
}

static int collect_dir_entries(int dir_fd, NameList *list, size_t *total, size_t limit) {
    int dup_fd = dup(dir_fd);
    if (dup_fd < 0) return -1;
    DIR *dir = fdopendir(dup_fd);
    if (!dir) {
        close(dup_fd);
        return -1;
    }
    int rc = 0;
    errno = 0;
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        const char *name = ent->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
        if (++(*total) > limit) { rc = -2; break; }
        if (name_list_push(list, name) < 0) { rc = -1; break; }
        errno = 0;
    }
    if (!rc && errno != 0) rc = -1;
    closedir(dir);
    return rc;
}

// Returns: 0 = safe, 1 = unsafe/disallowed content, -1 = error/limit exceeded.
static int inspect_tree_dir(int dir_fd, int depth, size_t *total, size_t limit,
                            char *reason, size_t rcap) {
    if (depth > SG_WT_MAX_DEPTH) {
        if (reason && rcap) snprintf(reason, rcap, "工作树目录层级过深，已拒绝自动清理");
        return -1;
    }
    if (depth == 0) {
        struct stat git_st;
        if (fstatat(dir_fd, ".git", &git_st, AT_SYMLINK_NOFOLLOW) != 0 ||
            !S_ISREG(git_st.st_mode) || git_st.st_nlink != 1) {
            if (reason && rcap) snprintf(reason, rcap, "工作树 .git 文件无效或被链接，已拒绝自动清理");
            return 1;
        }
    }
    NameList entries = {0};
    int crc = collect_dir_entries(dir_fd, &entries, total, limit);
    if (crc < 0) {
        name_list_free(&entries);
        if (reason && rcap)
            snprintf(reason, rcap, "%s", crc == -2 ? "工作树文件数量过多，已拒绝自动清理"
                                                   : "无法读取工作树目录内容");
        return -1;
    }
    int result = 0;
    for (size_t i = 0; i < entries.count && result == 0; ++i) {
        const char *name = entries.items[i];
        if (depth == 0 && !strcmp(name, ".git")) continue;
        if (depth > 0 && !strcasecmp(name, ".git")) {
            if (reason && rcap) snprintf(reason, rcap, "工作树包含嵌套仓库，已拒绝自动清理");
            result = 1;
            break;
        }
        struct stat st;
        if (fstatat(dir_fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
            if (reason && rcap) snprintf(reason, rcap, "无法检查工作树文件状态");
            result = -1;
            break;
        }
        if (S_ISLNK(st.st_mode)) {
            if (reason && rcap) snprintf(reason, rcap, "工作树包含符号链接，已拒绝自动清理");
            result = 1;
            break;
        }
        if (S_ISDIR(st.st_mode)) {
            int sub_fd = openat(dir_fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
            if (sub_fd < 0) {
                if (reason && rcap) snprintf(reason, rcap, "无法安全进入工作树子目录");
                result = -1;
                break;
            }
            struct stat sub_st;
            if (fstat(sub_fd, &sub_st) != 0 || !same_inode(&st, &sub_st)) {
                close(sub_fd);
                if (reason && rcap) snprintf(reason, rcap, "工作树子目录在检查期间发生变化");
                result = 1;
                break;
            }
            result = inspect_tree_dir(sub_fd, depth + 1, total, limit, reason, rcap);
            close(sub_fd);
        } else if (S_ISREG(st.st_mode)) {
            if (st.st_nlink != 1) {
                if (reason && rcap) snprintf(reason, rcap, "工作树包含硬链接文件，已拒绝自动清理");
                result = 1;
                break;
            }
        } else {
            if (reason && rcap) snprintf(reason, rcap, "工作树包含特殊文件，已拒绝自动清理");
            result = 1;
            break;
        }
    }
    name_list_free(&entries);
    return result;
}

static int unlink_tree_contents(int dir_fd, int depth, size_t *total, size_t limit) {
    if (depth > SG_WT_MAX_DEPTH) return -1;
    NameList entries = {0};
    if (collect_dir_entries(dir_fd, &entries, total, limit) < 0) {
        name_list_free(&entries);
        return -1;
    }
    int rc = 0;
    for (size_t i = 0; i < entries.count && rc == 0; ++i) {
        const char *name = entries.items[i];
        if (depth == 0 && !strcmp(name, ".git")) continue;
        if (depth > 0 && !strcasecmp(name, ".git")) { rc = -1; break; }
        struct stat st;
        if (fstatat(dir_fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0) { rc = -1; break; }
        if (S_ISDIR(st.st_mode)) {
            int sub_fd = openat(dir_fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
            if (sub_fd < 0) { rc = -1; break; }
            struct stat sub_st;
            if (fstat(sub_fd, &sub_st) != 0 || !same_inode(&st, &sub_st)) {
                close(sub_fd);
                rc = -1;
                break;
            }
            rc = unlink_tree_contents(sub_fd, depth + 1, total, limit);
            close(sub_fd);
            if (!rc) rc = unlinkat(dir_fd, name, AT_REMOVEDIR);
        } else if (S_ISREG(st.st_mode) && st.st_nlink == 1) {
            rc = unlinkat(dir_fd, name, 0);
        } else {
            rc = -1;
        }
    }
    name_list_free(&entries);
    if (!rc && depth == 0) {
        struct stat git_st;
        if (fstatat(dir_fd, ".git", &git_st, AT_SYMLINK_NOFOLLOW) != 0 ||
            !S_ISREG(git_st.st_mode) || git_st.st_nlink != 1)
            return -1;
        rc = unlinkat(dir_fd, ".git", 0);
    }
    return rc;
}

// Returns: 1 = clean and safe, 0 = dirty/unsafe, -1 = error/unknown.
static int check_wt_clean(git_repository *main_repo, git_worktree *wt, const struct stat *target_st,
                          int admin_fd, const char *target_path, size_t entry_limit,
                          char *reason, size_t rcap) {
    git_repository *wt_repo = NULL;
    git_index *index = NULL;
    git_status_list *slist = NULL;
    git_reference *wt_head = NULL;
    int target_fd = -1;
    int verdict = -1;
    struct stat st, admin_st;

    if (fstat(admin_fd, &admin_st) != 0) goto done;
    target_fd = open_dir_nofollow(target_path);
    struct stat gitfile_st;
    if (target_fd < 0 || fstat(target_fd, &st) != 0 || !same_inode(&st, target_st) ||
        fstatat(target_fd, ".git", &gitfile_st, AT_SYMLINK_NOFOLLOW) != 0 ||
        !S_ISREG(gitfile_st.st_mode) || gitfile_st.st_nlink != 1) {
        if (reason && rcap) snprintf(reason, rcap, "工作树目录或 .git 文件不可安全访问，已拒绝清理");
        verdict = 0;
        goto done;
    }
    if (git_repository_open_from_worktree(&wt_repo, wt) < 0) {
        if (reason && rcap) snprintf(reason, rcap, "无法打开链接工作树");
        goto done;
    }
    if (git_repository_is_worktree(wt_repo) != 1) {
        if (reason && rcap) snprintf(reason, rcap, "目标不是链接工作树");
        verdict = 0;
        goto done;
    }
    if (lstat_no_slash(git_repository_workdir(wt_repo), &st) != 0 || !same_inode(&st, target_st) ||
        lstat_no_slash(git_repository_path(wt_repo), &st) != 0 || !same_inode(&st, &admin_st)) {
        if (reason && rcap) snprintf(reason, rcap, "工作树目录与 Git 记录不一致");
        verdict = 0;
        goto done;
    }
    if (git_repository_state(wt_repo) != GIT_REPOSITORY_STATE_NONE) {
        if (reason && rcap) snprintf(reason, rcap, "工作树有未完成的合并或变基，已拒绝清理");
        verdict = 0;
        goto done;
    }
    int unborn = git_repository_head_unborn(wt_repo);
    if (unborn != 0) {
        if (reason && rcap)
            snprintf(reason, rcap, "%s", unborn > 0 ? "工作树 HEAD 尚无提交，已拒绝清理"
                                                    : "无法检查工作树 HEAD 状态");
        verdict = unborn > 0 ? 0 : -1;
        goto done;
    }
    if (git_repository_head_detached(wt_repo) == 1) {
        if (git_repository_head(&wt_head, wt_repo) < 0 || !git_reference_target(wt_head)) {
            if (reason && rcap) snprintf(reason, rcap, "无法检查分离 HEAD 提交状态，已拒绝清理");
            verdict = -1;
            goto done;
        }
        int reachable = is_oid_on_any_local_branch(main_repo, git_reference_target(wt_head));
        if (reachable != 1) {
            if (reason && rcap)
                snprintf(reason, rcap, "%s",
                         reachable == 0
                             ? "工作树处于分离 HEAD 且包含未归属任何本地分支的提交，请先新建分支保留提交，已拒绝清理"
                             : "无法确认分离 HEAD 提交是否已被本地分支保留，已拒绝清理");
            verdict = reachable == 0 ? 0 : -1;
            goto done;
        }
    }
    if (git_repository_index(&index, wt_repo) < 0) goto done;
    if (git_index_has_conflicts(index)) {
        if (reason && rcap) snprintf(reason, rcap, "工作树存在未解决的冲突，已拒绝清理");
        verdict = 0;
        goto done;
    }
    git_status_options sopts = GIT_STATUS_OPTIONS_INIT;
    sopts.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR;
    sopts.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED |
                  GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS |
                  GIT_STATUS_OPT_INCLUDE_IGNORED |
                  GIT_STATUS_OPT_RECURSE_IGNORED_DIRS |
                  GIT_STATUS_OPT_INCLUDE_UNREADABLE;
    if (git_status_list_new(&slist, wt_repo, &sopts) < 0) {
        if (reason && rcap) snprintf(reason, rcap, "无法检查工作树变更状态");
        goto done;
    }
    size_t scount = git_status_list_entrycount(slist);
    if (scount > 0) {
        const char *msg = "工作树存在未提交或已暂存的修改，已拒绝清理";
        int priority = 0;
        for (size_t i = 0; i < scount; ++i) {
            unsigned flags = git_status_byindex(slist, i)->status;
            if (flags & GIT_STATUS_CONFLICTED) {
                msg = "工作树存在未解决的冲突，已拒绝清理";
                break;
            }
            if ((flags & GIT_STATUS_WT_UNREADABLE) && priority < 4) {
                msg = "工作树包含不可读取的文件，已拒绝清理";
                priority = 4;
            } else if ((flags & ~(GIT_STATUS_WT_NEW | GIT_STATUS_IGNORED)) && priority < 3) {
                msg = "工作树存在未提交或已暂存的修改，已拒绝清理";
                priority = 3;
            } else if ((flags & GIT_STATUS_WT_NEW) && priority < 2) {
                msg = "工作树包含未跟踪的文件，已拒绝清理";
                priority = 2;
            } else if ((flags & GIT_STATUS_IGNORED) && priority < 1) {
                msg = "工作树包含被忽略的文件，已拒绝清理";
                priority = 1;
            }
        }
        if (reason && rcap) snprintf(reason, rcap, "%s", msg);
        verdict = 0;
        goto done;
    }

    size_t total = 0;
    int trc = inspect_tree_dir(target_fd, 0, &total, entry_limit, reason, rcap);
    verdict = trc == 0 ? 1 : (trc == 1 ? 0 : -1);

done:
    if (target_fd >= 0) close(target_fd);
    git_reference_free(wt_head);
    git_status_list_free(slist);
    git_index_free(index);
    git_repository_free(wt_repo);
    return verdict;
}

typedef struct {
    struct stat main_st;
    struct stat container_st;
    struct stat projects_root_st;
    char main_leaf[256];
    int is_container;
} MainRepoInfo;

static int read_small_regular_nofollow(int dir_fd, const char *filename, char *buf, size_t cap) {
    int fd = openat(dir_fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_nlink != 1 ||
        st.st_size <= 0 || (size_t)st.st_size >= cap) {
        close(fd);
        return -1;
    }
    size_t len = (size_t)st.st_size;
    size_t got = 0;
    while (got < len) {
        ssize_t n = read(fd, buf + got, len - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (n == 0) {
            close(fd);
            return -1;
        }
        got += (size_t)n;
    }
    char extra;
    if (read(fd, &extra, 1) != 0) {
        close(fd);
        return -1;
    }
    close(fd);
    buf[len] = 0;
    if (memchr(buf, 0, len)) return -1;
    return 0;
}

static int replace_regular_file_nofollow(int dir_fd, const char *filename, const char *content, size_t len) {
    // Git has already created valid absolute pointers. Never truncate one
    // before its relative replacement has been fully written and synced.
    struct stat st, current, staged;
    if (fstatat(dir_fd, filename, &st, AT_SYMLINK_NOFOLLOW) != 0 ||
        !S_ISREG(st.st_mode) || st.st_nlink != 1)
        return -1;
    char temporary[64];
    snprintf(temporary, sizeof(temporary), ".sauger-pointer-%08x%08x", arc4random(), arc4random());
    if (write_new_file_nofollow(dir_fd, temporary, content, len) != 0 ||
        fstatat(dir_fd, temporary, &staged, AT_SYMLINK_NOFOLLOW) != 0 ||
        !S_ISREG(staged.st_mode) || staged.st_nlink != 1 ||
        fstatat(dir_fd, filename, &current, AT_SYMLINK_NOFOLLOW) != 0 ||
        !same_inode(&st, &current) || current.st_nlink != 1) return -1;
#if defined(__APPLE__)
    // Exchange keeps both files if a concurrent replacement wins the race.
    if (renameatx_np(dir_fd, temporary, dir_fd, filename, RENAME_SWAP) != 0) return -1;
    if (fstatat(dir_fd, temporary, &current, AT_SYMLINK_NOFOLLOW) != 0 ||
        !same_inode(&st, &current) || current.st_nlink != 1) return -1;
    if (fstatat(dir_fd, filename, &current, AT_SYMLINK_NOFOLLOW) != 0 ||
        !same_inode(&staged, &current) || current.st_nlink != 1) return -1;
    return unlinkat(dir_fd, temporary, 0);
#else
    return renameat(dir_fd, temporary, dir_fd, filename);
#endif
}

static int open_main_repo(const char *repo_path, git_repository **out_repo,
                          MainRepoInfo *info, char *out, size_t cap) {
    memset(info, 0, sizeof(*info));
    char parent[PATH_MAX], leaf[256];
    if (split_abs_path(repo_path, parent, sizeof(parent), leaf, sizeof(leaf)) < 0)
        return fail_msg(out, cap, "项目路径无效");
    if (lstat_no_slash(repo_path, &info->main_st) != 0 || !S_ISDIR(info->main_st.st_mode))
        return fail_msg(out, cap, "主项目目录不可用或为符号链接");
    if (lstat_no_slash(parent, &info->container_st) != 0 || !S_ISDIR(info->container_st.st_mode))
        return fail_msg(out, cap, "项目根目录不可用或为符号链接");

    int repo_fd = open_dir_nofollow(repo_path);
    if (repo_fd < 0) return fail_msg(out, cap, "无法安全打开项目目录");
    struct stat git_st, opened_st, expected_common_st;
    int meta_ok = 0;
    if (fstat(repo_fd, &opened_st) == 0 && same_inode(&opened_st, &info->main_st) &&
        fstatat(repo_fd, ".git", &git_st, AT_SYMLINK_NOFOLLOW) == 0) {
        if (S_ISDIR(git_st.st_mode)) {
            // Legacy layout: `<projectsRoot>/<project>/.git/`
            if (!is_valid_project_leaf(leaf) || strlen(leaf) >= sizeof(info->main_leaf)) {
                close(repo_fd);
                return fail_msg(out, cap, "主项目目录名无效");
            }
            info->is_container = 0;
            info->container_st = info->main_st;
            info->projects_root_st = (struct stat){0};
            if (lstat_no_slash(parent, &info->projects_root_st) == 0 && S_ISDIR(info->projects_root_st.st_mode)) {
                snprintf(info->main_leaf, sizeof(info->main_leaf), "%s", leaf);
                expected_common_st = git_st;
                meta_ok = 1;
            }
        } else if (S_ISREG(git_st.st_mode) && git_st.st_nlink == 1 && !strcmp(leaf, "main")) {
            // Container layout: `<projectsRoot>/<project>/{git/, main/}` with `main/.git` -> `gitdir: ../git`
            char ptr_buf[4096];
            if (read_small_regular_nofollow(repo_fd, ".git", ptr_buf, sizeof(ptr_buf)) == 0) {
                size_t plen = strlen(ptr_buf);
                while (plen > 0 && (ptr_buf[plen - 1] == '\n' || ptr_buf[plen - 1] == '\r'))
                    ptr_buf[--plen] = 0;
                if (!strcmp(ptr_buf, "gitdir: ../git") || !strcmp(ptr_buf, "gitdir: ../git/")) {
                    char projects_root[PATH_MAX], container_leaf[256];
                    if (split_abs_path(parent, projects_root, sizeof(projects_root),
                                       container_leaf, sizeof(container_leaf)) == 0 &&
                        is_valid_project_leaf(container_leaf) &&
                        strlen(container_leaf) < sizeof(info->main_leaf) &&
                        lstat_no_slash(projects_root, &info->projects_root_st) == 0 &&
                        S_ISDIR(info->projects_root_st.st_mode)) {
                        int container_fd = open_dir_nofollow(parent);
                        if (container_fd >= 0) {
                            struct stat c_opened, root_dotgit, c_git, c_head, c_commondir;
                            int no_root_dotgit = (fstatat(container_fd, ".git", &root_dotgit, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT);
                            if (fstat(container_fd, &c_opened) == 0 && same_inode(&c_opened, &info->container_st) &&
                                no_root_dotgit &&
                                fstatat(container_fd, "git", &c_git, AT_SYMLINK_NOFOLLOW) == 0 && S_ISDIR(c_git.st_mode)) {
                                int git_fd = openat(container_fd, "git", O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
                                if (git_fd >= 0) {
                                    struct stat g_opened;
                                    int no_commondir = (fstatat(git_fd, "commondir", &c_commondir, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT);
                                    if (fstat(git_fd, &g_opened) == 0 && same_inode(&g_opened, &c_git) &&
                                        no_commondir &&
                                        fstatat(git_fd, "HEAD", &c_head, AT_SYMLINK_NOFOLLOW) == 0 &&
                                        S_ISREG(c_head.st_mode) && c_head.st_nlink == 1) {
                                        info->is_container = 1;
                                        snprintf(info->main_leaf, sizeof(info->main_leaf), "%s", container_leaf);
                                        expected_common_st = c_git;
                                        meta_ok = 1;
                                    }
                                    close(git_fd);
                                }
                            }
                            close(container_fd);
                        }
                    }
                }
            }
        }
    }
    close(repo_fd);
    if (!meta_ok) return fail_msg(out, cap, "工作树操作仅支持主仓库项目（需要未链接的主仓库 Git 目录）");

    git_repository *repo = NULL;
    int rc = git_repository_open_ext(&repo, repo_path, GIT_REPOSITORY_OPEN_NO_SEARCH, NULL);
    if (rc < 0) return fail_git_code(out, cap, rc, "无法打开 Git 仓库");
    if (git_repository_is_bare(repo)) {
        git_repository_free(repo);
        return fail_msg(out, cap, "不支持裸仓库");
    }
    if (git_repository_is_worktree(repo)) {
        git_repository_free(repo);
        return fail_msg(out, cap, "当前项目是链接工作树，请在主仓库项目中管理工作树");
    }
    struct stat work_st, common_st, path_st;
    if (lstat_no_slash(git_repository_workdir(repo), &work_st) != 0 || !same_inode(&work_st, &info->main_st) ||
        lstat_no_slash(git_repository_path(repo), &path_st) != 0 || !same_inode(&path_st, &expected_common_st) ||
        lstat_no_slash(git_repository_commondir(repo), &common_st) != 0 || !same_inode(&common_st, &expected_common_st)) {
        git_repository_free(repo);
        return fail_msg(out, cap, "仓库目录与当前项目不一致");
    }
    *out_repo = repo;
    return 0;
}

static int resolve_base_commit(git_repository *repo, const char *base_spec,
                               git_commit **out_commit, char sha[41],
                               char *out, size_t cap) {
    git_reference *ref = NULL;
    int rc;
    if (!base_spec || !*base_spec) {
        int unborn = git_repository_head_unborn(repo);
        if (unborn < 0) return fail_git_code(out, cap, unborn, "无法读取 HEAD 状态");
        if (unborn) return fail_msg(out, cap, "请先完成首次提交，再创建工作树");
        rc = git_repository_head(&ref, repo);
        if (rc < 0) return fail_git_code(out, cap, rc, "无法读取 HEAD");
    } else if (is_commit_sha(base_spec)) {
        // Prefer an explicit local branch only if one literally shares this 40-hex name;
        // otherwise look up the exact commit OID (supports detached HEAD & any worktree commit).
        rc = git_branch_lookup(&ref, repo, base_spec, GIT_BRANCH_LOCAL);
        if (rc == GIT_ENOTFOUND) {
            git_oid oid;
            if (git_oid_fromstr(&oid, base_spec) < 0)
                return fail_msg(out, cap, "基础提交编号无效");
            rc = git_commit_lookup(out_commit, repo, &oid);
            if (rc < 0) return fail_git_code(out, cap, rc, "找不到指定的基础提交");
            git_oid_tostr(sha, 41, &oid);
            return 0;
        }
        if (rc < 0) return fail_git_code(out, cap, rc, "无法查询基础分支或提交");
        if (git_reference_type(ref) != GIT_REFERENCE_DIRECT) {
            git_reference_free(ref);
            return fail_msg(out, cap, "不支持从符号引用创建工作树");
        }
    } else {
        if (!is_valid_local_branch(base_spec))
            return fail_msg(out, cap, "基础分支或提交无效，请提供本地分支短名称或 40 位提交编号");
        rc = git_branch_lookup(&ref, repo, base_spec, GIT_BRANCH_LOCAL);
        if (rc == GIT_ENOTFOUND) return fail_msg(out, cap, "找不到指定的本地基础分支");
        if (rc < 0) return fail_git_code(out, cap, rc, "无法查询本地基础分支");
        if (git_reference_type(ref) != GIT_REFERENCE_DIRECT) {
            git_reference_free(ref);
            return fail_msg(out, cap, "不支持从符号引用创建工作树");
        }
    }
    const git_oid *oid = git_reference_target(ref);
    if (!oid) {
        git_reference_free(ref);
        return fail_msg(out, cap, "基础引用没有有效提交");
    }
    rc = git_commit_lookup(out_commit, repo, oid);
    git_reference_free(ref);
    if (rc < 0) return fail_git_code(out, cap, rc, "找不到基础提交");
    git_oid_tostr(sha, 41, oid);
    return 0;
}

static int branch_collides_case_insensitive(git_repository *repo, const char *branch) {
    git_branch_iterator *it = NULL;
    git_reference *ref = NULL;
    git_branch_t kind;
    int rc = git_branch_iterator_new(&it, repo, GIT_BRANCH_LOCAL);
    if (rc < 0) return -1;
    int found = 0;
    while ((rc = git_branch_next(&ref, &kind, it)) == 0) {
        const char *existing = NULL;
        if (git_branch_name(&existing, ref) == 0 && existing && !strcasecmp(existing, branch))
            found = 1;
        git_reference_free(ref);
        ref = NULL;
        if (found) break;
    }
    git_reference_free(ref);
    git_branch_iterator_free(it);
    if (rc != 0 && rc != GIT_ITEROVER) return -1;
    return found;
}

static int sibling_collision_in_parent(const char *parent_path, const char *leaf) {
    int parent_fd = open_dir_nofollow(parent_path);
    if (parent_fd < 0) return -1;
    size_t total = 0;
    NameList entries = {0};
    int crc = collect_dir_entries(parent_fd, &entries, &total, SG_WT_REMOVE_ENTRY_LIMIT);
    close(parent_fd);
    if (crc < 0) {
        name_list_free(&entries);
        return -1;
    }
    int collided = 0;
    for (size_t i = 0; i < entries.count; ++i) {
        if (!strcasecmp(entries.items[i], leaf)) {
            collided = 1;
            break;
        }
    }
    name_list_free(&entries);
    return collided;
}

static int op_base_oid(git_repository *repo, const char *base_branch, char *out, size_t cap) {
    git_commit *commit = NULL;
    char sha[41];
    if (resolve_base_commit(repo, base_branch, &commit, sha, out, cap) < 0) return -1;
    git_commit_free(commit);
    snprintf(out, cap, "%s", sha);
    return 0;
}

static int op_list(git_repository *repo, const MainRepoInfo *info, char *out, size_t cap) {
    const struct stat *main_st = &info->main_st;
    const struct stat *container_st = &info->container_st;
    const struct stat *projects_root_st = &info->projects_root_st;
    git_strarray names = {0};
    int rc = git_worktree_list(&names, repo);
    if (rc < 0) return fail_git_code(out, cap, rc, "无法读取工作树列表");

    JsonBuf jb = {out, cap, 0, 0};
    j_raw(&jb, "[");
    int first = 1;
    for (size_t i = 0; i < names.count && !jb.overflow; ++i) {
        const char *wt_name = names.strings[i];
        if (!wt_name || !*wt_name) continue;
        git_worktree *wt = NULL;
        if (git_worktree_lookup(&wt, repo, wt_name) < 0) continue;

        int safe_name = is_valid_admin_name(wt_name);
        int locked_rc = git_worktree_is_locked(NULL, wt);
        int locked = locked_rc != 0; // Treat lock-check error conservatively as locked.
        int valid = git_worktree_validate(wt) == 0;
        const char *wt_path = git_worktree_path(wt);

        int is_sibling = 0;
        int app_created = 0;
        int clean = -1;
        int detached = 0;
        char folder[256] = {0};
        char branch_buf[512] = {0};
        char head_sha[41] = {0};
        const char *branch_ptr = NULL;
        const char *head_ptr = NULL;
        struct stat wt_st, wt_parent_st;
        char wt_parent[PATH_MAX], wt_leaf[256], wt_clean_path[PATH_MAX];

        if (safe_name && wt_path &&
            copy_no_trailing_slash(wt_path, wt_clean_path, sizeof(wt_clean_path)) == 0 &&
            split_abs_path(wt_clean_path, wt_parent, sizeof(wt_parent), wt_leaf, sizeof(wt_leaf)) == 0 &&
            is_valid_project_leaf(wt_leaf) &&
            lstat_no_slash(wt_parent, &wt_parent_st) == 0 && S_ISDIR(wt_parent_st.st_mode) &&
            same_inode(&wt_parent_st, projects_root_st) &&
            lstat_no_slash(wt_clean_path, &wt_st) == 0 && S_ISDIR(wt_st.st_mode) &&
            !same_inode(&wt_st, main_st) && !same_inode(&wt_st, container_st)) {
            is_sibling = 1;
            snprintf(folder, sizeof(folder), "%s", wt_leaf);

            int admin_fd = open_wt_admin_dir(repo, wt_name);
            if (admin_fd >= 0) {
                Marker m;
                if (valid && read_marker(repo, wt_name, &m) == 0 &&
                    !strcmp(m.folder, wt_leaf) &&
                    m.main_dev == (int64_t)main_st->st_dev &&
                    m.main_ino == (uint64_t)main_st->st_ino &&
                    m.target_dev == (int64_t)wt_st.st_dev &&
                    m.target_ino == (uint64_t)wt_st.st_ino) {
                    app_created = 1;
                }
                if (valid) {
                    struct stat opened_wt_st, gitfile_st;
                    int wt_fd = open_dir_nofollow(wt_clean_path);
                    int gitfile_ok = wt_fd >= 0 &&
                                     fstat(wt_fd, &opened_wt_st) == 0 &&
                                     same_inode(&opened_wt_st, &wt_st) &&
                                     fstatat(wt_fd, ".git", &gitfile_st, AT_SYMLINK_NOFOLLOW) == 0 &&
                                     S_ISREG(gitfile_st.st_mode) && gitfile_st.st_nlink == 1;
                    if (wt_fd >= 0) close(wt_fd);
                    if (gitfile_ok) {
                        git_repository *wt_repo = NULL;
                        if (git_repository_open_from_worktree(&wt_repo, wt) == 0) {
                            int unborn = git_repository_head_unborn(wt_repo);
                            int det = git_repository_head_detached(wt_repo);
                            if (det == 1) detached = 1;
                            git_reference *head = NULL;
                            if (unborn == 0 && git_repository_head(&head, wt_repo) == 0) {
                                const git_oid *oid = git_reference_target(head);
                                if (oid) {
                                    git_oid_tostr(head_sha, sizeof(head_sha), oid);
                                    head_ptr = head_sha;
                                }
                                if (!detached) {
                                    const char *refname = git_reference_name(head);
                                    if (refname && !strncmp(refname, "refs/heads/", 11) &&
                                        strlen(refname + 11) < sizeof(branch_buf)) {
                                        snprintf(branch_buf, sizeof(branch_buf), "%s", refname + 11);
                                        branch_ptr = branch_buf;
                                    }
                                }
                                git_reference_free(head);
                            } else if (unborn == 1 && git_reference_lookup(&head, wt_repo, "HEAD") == 0) {
                                const char *sym = git_reference_symbolic_target(head);
                                if (sym && !strncmp(sym, "refs/heads/", 11) &&
                                    strlen(sym + 11) < sizeof(branch_buf)) {
                                    snprintf(branch_buf, sizeof(branch_buf), "%s", sym + 11);
                                    branch_ptr = branch_buf;
                                }
                                git_reference_free(head);
                            }
                            git_repository_free(wt_repo);
                        }
                        clean = check_wt_clean(repo, wt, &wt_st, admin_fd, wt_clean_path,
                                               SG_WT_LIST_ENTRY_LIMIT, NULL, 0);
                    } else {
                        clean = 0;
                    }
                }
                close(admin_fd);
            }
        }

        if (!first) j_raw(&jb, ",");
        first = 0;
        j_raw(&jb, "{\"name\":"); j_str(&jb, wt_name);
        j_raw(&jb, ",\"folder_name\":"); j_str(&jb, is_sibling ? folder : NULL);
        j_raw(&jb, ",\"branch\":"); j_str(&jb, branch_ptr);
        j_raw(&jb, ",\"detached\":"); j_bool(&jb, detached);
        j_raw(&jb, ",\"head_sha\":"); j_str(&jb, head_ptr);
        j_raw(&jb, ",\"locked\":"); j_bool(&jb, locked);
        j_raw(&jb, ",\"valid\":"); j_bool(&jb, valid);
        j_raw(&jb, ",\"app_created\":"); j_bool(&jb, app_created);
        j_raw(&jb, ",\"is_sibling\":"); j_bool(&jb, is_sibling);
        j_raw(&jb, ",\"clean\":"); j_tribool(&jb, clean);
        j_raw(&jb, "}");
        git_worktree_free(wt);
    }
    git_strarray_dispose(&names);
    j_raw(&jb, "]");
    if (jb.overflow) return fail_msg(out, cap, "工作树列表过长，无法完整读取");
    return 0;
}

static void rollback_created_detached(const char *target_parent, const char *target_leaf,
                                      int created_target, git_repository *repo,
                                      const char *admin_name, int created_admin) {
    if (created_target) {
        int parent_fd = open_dir_nofollow(target_parent);
        if (parent_fd >= 0) {
            int target_fd = openat(parent_fd, target_leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
            if (target_fd >= 0) {
                size_t total = 0;
                (void)unlink_tree_contents(target_fd, 0, &total, SG_WT_REMOVE_ENTRY_LIMIT);
                close(target_fd);
            }
            unlinkat(parent_fd, target_leaf, AT_REMOVEDIR);
            close(parent_fd);
        }
    }
    if (created_admin) {
        int common_fd = open_dir_nofollow(git_repository_commondir(repo));
        if (common_fd >= 0) {
            int wts_fd = openat(common_fd, "worktrees", O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
            if (wts_fd >= 0) {
                int admin_fd = openat(wts_fd, admin_name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
                if (admin_fd >= 0) {
                    static const char *const files[] = {
                        "HEAD", "gitdir", "commondir", "index", SG_WT_MARKER_FILE, NULL
                    };
                    for (int i = 0; files[i]; ++i) unlinkat(admin_fd, files[i], 0);
                    close(admin_fd);
                }
                unlinkat(wts_fd, admin_name, AT_REMOVEDIR);
                close(wts_fd);
            }
            close(common_fd);
        }
    }
}

static int op_create_detached(git_repository *repo, const MainRepoInfo *info,
                              const char *name, const char *target_parent,
                              const char *target_leaf, const char *target_path,
                              const char *base_sha, char *out, size_t cap) {
    const struct stat *main_st = &info->main_st;
    const struct stat *projects_root_st = &info->projects_root_st;
    char common_clean[PATH_MAX], target_clean[PATH_MAX];
    char gitfile_body[PATH_MAX + 32], gitdir_body[PATH_MAX + 16], head_body[48];
    if (copy_no_trailing_slash(git_repository_commondir(repo), common_clean, sizeof(common_clean)) < 0 ||
        copy_no_trailing_slash(target_path, target_clean, sizeof(target_clean)) < 0)
        return fail_msg(out, cap, "工作树路径过长");

    // Relative links keep linked worktrees valid across iOS sandbox container UUID changes.
    const char *common_sub = info->is_container ? "git" : ".git";
    int gn = snprintf(gitfile_body, sizeof(gitfile_body), "gitdir: ../%s/%s/worktrees/%s\n",
                      info->main_leaf, common_sub, name);
    int dn = snprintf(gitdir_body, sizeof(gitdir_body), "../../../../%s/.git\n", target_leaf);
    int hn = snprintf(head_body, sizeof(head_body), "%s\n", base_sha);
    if (gn <= 0 || (size_t)gn >= sizeof(gitfile_body) ||
        dn <= 0 || (size_t)dn >= sizeof(gitdir_body) ||
        hn <= 0 || (size_t)hn >= sizeof(head_body))
        return fail_msg(out, cap, "工作树元数据路径过长");

    int common_fd = -1, wts_fd = -1, admin_fd = -1, parent_fd = -1, target_fd = -1;
    int created_admin = 0, created_target = 0;
    git_worktree *wt = NULL;
    git_repository *wt_repo = NULL;
    int rc = -1;
    struct stat opened_parent_st, target_st, opened_target_st, gitfile_st;

    common_fd = open_dir_nofollow(common_clean);
    if (common_fd < 0) {
        fail_msg(out, cap, "无法安全打开主仓库 Git 元数据目录");
        goto rollback;
    }
    if (mkdirat(common_fd, "worktrees", 0755) != 0 && errno != EEXIST) {
        fail_msg(out, cap, "无法创建 worktrees 元数据目录");
        goto rollback;
    }
    wts_fd = openat(common_fd, "worktrees", O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    close(common_fd);
    common_fd = -1;
    if (wts_fd < 0) {
        fail_msg(out, cap, "无法安全打开 worktrees 目录");
        goto rollback;
    }
    if (mkdirat(wts_fd, name, 0755) != 0) {
        fail_msg(out, cap, errno == EEXIST ? "工作树记录名称已存在" : "无法创建工作树元数据目录");
        goto rollback;
    }
    created_admin = 1;
    admin_fd = openat(wts_fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    close(wts_fd);
    wts_fd = -1;
    if (admin_fd < 0) {
        fail_msg(out, cap, "无法安全打开新建的工作树元数据目录");
        goto rollback;
    }

    parent_fd = open_dir_nofollow(target_parent);
    if (parent_fd < 0 || fstat(parent_fd, &opened_parent_st) != 0 ||
        !same_inode(&opened_parent_st, projects_root_st)) {
        fail_msg(out, cap, "项目根目录不可用或已发生变化");
        goto rollback;
    }
    if (mkdirat(parent_fd, target_leaf, 0755) != 0) {
        fail_msg(out, cap, errno == EEXIST ? "目标工作树目录已存在" : "无法创建目标工作树目录");
        goto rollback;
    }
    created_target = 1;
    target_fd = openat(parent_fd, target_leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    close(parent_fd);
    parent_fd = -1;
    if (target_fd < 0) {
        fail_msg(out, cap, "无法安全打开新建的工作树目录");
        goto rollback;
    }

    if (write_new_file_nofollow(admin_fd, "commondir", "../..\n", 6) < 0 ||
        write_new_file_nofollow(admin_fd, "gitdir", gitdir_body, (size_t)dn) < 0 ||
        write_new_file_nofollow(admin_fd, "HEAD", head_body, (size_t)hn) < 0 ||
        write_new_file_nofollow(target_fd, ".git", gitfile_body, (size_t)gn) < 0) {
        fail_msg(out, cap, "写入工作树元数据失败，已回滚");
        goto rollback;
    }

    close(admin_fd); admin_fd = -1;
    close(target_fd); target_fd = -1;

    rc = git_worktree_lookup(&wt, repo, name);
    if (rc < 0) {
        fail_git_code(out, cap, rc, "校验新建工作树失败，已回滚");
        goto rollback;
    }
    rc = git_worktree_validate(wt);
    if (rc < 0) {
        fail_git_code(out, cap, rc, "工作树元数据校验失败，已回滚");
        goto rollback;
    }
    rc = git_repository_open_from_worktree(&wt_repo, wt);
    if (rc < 0) {
        fail_git_code(out, cap, rc, "无法打开新建的分离 HEAD 工作树，已回滚");
        goto rollback;
    }
    if (git_repository_is_worktree(wt_repo) != 1 || git_repository_head_detached(wt_repo) != 1) {
        fail_msg(out, cap, "新建工作树未进入预期的分离 HEAD 状态，已回滚");
        goto rollback;
    }

    git_checkout_options copts = GIT_CHECKOUT_OPTIONS_INIT;
    copts.checkout_strategy = GIT_CHECKOUT_SAFE | GIT_CHECKOUT_DONT_OVERWRITE_IGNORED;
    rc = git_checkout_head(wt_repo, &copts);
    if (rc < 0) {
        fail_git_code(out, cap, rc, "检出工作树文件失败，已回滚");
        goto rollback;
    }
    git_repository_free(wt_repo); wt_repo = NULL;
    git_worktree_free(wt); wt = NULL;

    target_fd = open_dir_nofollow(target_clean);
    int valid_target = target_fd >= 0 &&
                       lstat_no_slash(target_clean, &target_st) == 0 && S_ISDIR(target_st.st_mode) &&
                       fstat(target_fd, &opened_target_st) == 0 && same_inode(&opened_target_st, &target_st) &&
                       fstatat(target_fd, ".git", &gitfile_st, AT_SYMLINK_NOFOLLOW) == 0 &&
                       S_ISREG(gitfile_st.st_mode) && gitfile_st.st_nlink == 1;
    if (target_fd >= 0) { close(target_fd); target_fd = -1; }
    if (!valid_target) {
        fail_msg(out, cap, "校验工作树目录或 .git 文件失败，已回滚");
        goto rollback;
    }

    if (write_marker(repo, name, target_leaf, NULL, main_st, &target_st) < 0) {
        fail_msg(out, cap, "写入应用归属标记失败，已回滚");
        goto rollback;
    }

    JsonBuf jb = {out, cap, 0, 0};
    j_raw(&jb, "{\"name\":"); j_str(&jb, name);
    j_raw(&jb, ",\"folder_name\":"); j_str(&jb, target_leaf);
    j_raw(&jb, ",\"branch\":null,\"detached\":true,\"base_sha\":"); j_str(&jb, base_sha);
    j_raw(&jb, "}");
    if (jb.overflow) {
        fail_msg(out, cap, "工作树已创建，但返回结果过长");
        return -1;
    }
    return 0;

rollback:
    git_repository_free(wt_repo);
    git_worktree_free(wt);
    if (target_fd >= 0) close(target_fd);
    if (parent_fd >= 0) close(parent_fd);
    if (admin_fd >= 0) close(admin_fd);
    if (wts_fd >= 0) close(wts_fd);
    if (common_fd >= 0) close(common_fd);
    rollback_created_detached(target_parent, target_leaf, created_target, repo, name, created_admin);
    return -1;
}

static int op_create(git_repository *repo, const MainRepoInfo *info,
                     const char *name, const char *target_path,
                     const char *branch, const char *base_branch,
                     char *out, size_t cap) {
    const struct stat *main_st = &info->main_st;
    const struct stat *projects_root_st = &info->projects_root_st;
    if (!is_valid_admin_name(name)) return fail_msg(out, cap, "工作树记录名称无效");
    int detached_mode = (!branch || !*branch);
    if (!detached_mode && !is_valid_local_branch(branch))
        return fail_msg(out, cap, "新分支名无效");

    char target_parent[PATH_MAX], target_leaf[256];
    if (split_abs_path(target_path, target_parent, sizeof(target_parent),
                       target_leaf, sizeof(target_leaf)) < 0 ||
        !is_valid_project_leaf(target_leaf))
        return fail_msg(out, cap, "目标目录名无效，必须是可见的单级目录名");

    if (!strcasecmp(target_leaf, info->main_leaf))
        return fail_msg(out, cap, "工作树目录名不能与主项目重名");

    struct stat tp_st;
    if (lstat_no_slash(target_parent, &tp_st) != 0 || !S_ISDIR(tp_st.st_mode) ||
        !same_inode(&tp_st, projects_root_st))
        return fail_msg(out, cap, "目标目录必须位于主项目的同级项目目录下，且不能是符号链接");

    if (git_repository_state(repo) != GIT_REPOSITORY_STATE_NONE)
        return fail_msg(out, cap, "请先完成或中止当前 Git 操作");

    struct stat existing_st;
    if (lstat_no_slash(target_path, &existing_st) == 0 || errno != ENOENT)
        return fail_msg(out, cap, "目标目录已存在或不可用");

    int collide = sibling_collision_in_parent(target_parent, target_leaf);
    if (collide < 0) return fail_msg(out, cap, "无法检查项目目录冲突");
    if (collide > 0) return fail_msg(out, cap, "目标项目名称已存在（不区分大小写）");

    git_worktree *existing_wt = NULL;
    int rc = git_worktree_lookup(&existing_wt, repo, name);
    if (rc == 0) {
        git_worktree_free(existing_wt);
        return fail_msg(out, cap, "工作树记录名称已存在");
    }
    if (rc != GIT_ENOTFOUND) return fail_git_code(out, cap, rc, "无法检查现有工作树");

    // Reject if any existing worktree already claims this sibling folder name or path.
    git_strarray wts = {0};
    rc = git_worktree_list(&wts, repo);
    if (rc < 0) return fail_git_code(out, cap, rc, "无法读取现有工作树列表");
    int wt_collided = 0;
    for (size_t i = 0; i < wts.count; ++i) {
        git_worktree *w = NULL;
        if (git_worktree_lookup(&w, repo, wts.strings[i]) != 0) continue;
        const char *wp = git_worktree_path(w);
        char wp_clean[PATH_MAX], wp_parent[PATH_MAX], wp_leaf[256];
        struct stat wp_parent_st;
        if (wp && copy_no_trailing_slash(wp, wp_clean, sizeof(wp_clean)) == 0 &&
            split_abs_path(wp_clean, wp_parent, sizeof(wp_parent), wp_leaf, sizeof(wp_leaf)) == 0 &&
            lstat_no_slash(wp_parent, &wp_parent_st) == 0 &&
            same_inode(&wp_parent_st, projects_root_st) &&
            !strcasecmp(wp_leaf, target_leaf)) {
            wt_collided = 1;
        }
        git_worktree_free(w);
        if (wt_collided) break;
    }
    git_strarray_dispose(&wts);
    if (wt_collided) return fail_msg(out, cap, "已有工作树记录指向同名目录");

    git_commit *base_commit = NULL;
    char base_sha[41];
    if (resolve_base_commit(repo, base_branch, &base_commit, base_sha, out, cap) < 0)
        return -1;

    if (detached_mode) {
        git_commit_free(base_commit);
        return op_create_detached(repo, info, name,
                                  target_parent, target_leaf, target_path,
                                  base_sha, out, cap);
    }

    git_reference *existing_branch = NULL;
    rc = git_branch_lookup(&existing_branch, repo, branch, GIT_BRANCH_LOCAL);
    if (rc == 0) {
        git_reference_free(existing_branch);
        git_commit_free(base_commit);
        return fail_msg(out, cap, "分支已存在，请使用新的分支名");
    }
    if (rc != GIT_ENOTFOUND) {
        git_commit_free(base_commit);
        return fail_git_code(out, cap, rc, "无法检查目标分支");
    }

    int branch_ci = branch_collides_case_insensitive(repo, branch);
    if (branch_ci < 0) {
        git_commit_free(base_commit);
        return fail_msg(out, cap, "无法检查本地分支冲突");
    }
    if (branch_ci > 0) {
        git_commit_free(base_commit);
        return fail_msg(out, cap, "已存在仅大小写不同的本地分支");
    }

    git_reference *new_branch = NULL;
    rc = git_branch_create(&new_branch, repo, branch, base_commit, 0);
    git_commit_free(base_commit);
    if (rc < 0) return fail_git_code(out, cap, rc, "创建新分支失败");

    git_worktree *wt = NULL;
    git_worktree_add_options opts = GIT_WORKTREE_ADD_OPTIONS_INIT;
    opts.lock = 0;
    opts.ref = new_branch;
    opts.checkout_options.checkout_strategy = GIT_CHECKOUT_SAFE | GIT_CHECKOUT_DONT_OVERWRITE_IGNORED;
    rc = git_worktree_add(&wt, repo, name, target_path, &opts);
    if (rc < 0) {
        int checked_out = git_branch_is_checked_out(new_branch);
        int deleted = 0;
        if (checked_out == 0) deleted = (git_branch_delete(new_branch) == 0);
        git_reference_free(new_branch);
        if (deleted) return fail_git_code(out, cap, rc, "创建工作树失败，已回滚新建分支");
        if (out && cap) snprintf(out, cap, "创建工作树失败（%d），新建分支仍保留", rc);
        return -1;
    }
    git_worktree_free(wt);
    git_reference_free(new_branch);

    struct stat target_st, gitfile_st, opened_st;
    int target_fd = open_dir_nofollow(target_path);
    int valid_target = target_fd >= 0 &&
                       lstat_no_slash(target_path, &target_st) == 0 && S_ISDIR(target_st.st_mode) &&
                       fstat(target_fd, &opened_st) == 0 && same_inode(&opened_st, &target_st) &&
                       fstatat(target_fd, ".git", &gitfile_st, AT_SYMLINK_NOFOLLOW) == 0 &&
                       S_ISREG(gitfile_st.st_mode) && gitfile_st.st_nlink == 1;
    if (!valid_target) {
        if (target_fd >= 0) close(target_fd);
        return fail_msg(out, cap, "工作树已创建，但校验目标目录或 .git 文件失败，未写入应用归属标记");
    }

    // Rewrite pointers to relative paths so the linked worktree survives sandbox UUID relocation.
    const char *common_sub = info->is_container ? "git" : ".git";
    char rel_gitfile[PATH_MAX + 32], rel_gitdir[PATH_MAX + 16];
    int gn = snprintf(rel_gitfile, sizeof(rel_gitfile), "gitdir: ../%s/%s/worktrees/%s\n",
                      info->main_leaf, common_sub, name);
    int dn = snprintf(rel_gitdir, sizeof(rel_gitdir), "../../../../%s/.git\n", target_leaf);
    int admin_fd = open_wt_admin_dir(repo, name);
    int rel_ok = admin_fd >= 0 &&
                 gn > 0 && (size_t)gn < sizeof(rel_gitfile) &&
                 dn > 0 && (size_t)dn < sizeof(rel_gitdir) &&
                 replace_regular_file_nofollow(admin_fd, "commondir", "../..\n", 6) == 0 &&
                 replace_regular_file_nofollow(admin_fd, "gitdir", rel_gitdir, (size_t)dn) == 0 &&
                 replace_regular_file_nofollow(target_fd, ".git", rel_gitfile, (size_t)gn) == 0;
    if (admin_fd >= 0) close(admin_fd);
    close(target_fd);
    if (!rel_ok) {
        return fail_msg(out, cap, "工作树已创建，但写入相对路径指针失败，未写入应用归属标记");
    }

    git_worktree *verified_wt = NULL;
    git_repository *verified_wt_repo = NULL;
    int verify_rc = git_worktree_lookup(&verified_wt, repo, name);
    if (verify_rc == 0) verify_rc = git_worktree_validate(verified_wt);
    if (verify_rc == 0) verify_rc = git_repository_open_from_worktree(&verified_wt_repo, verified_wt);
    git_repository_free(verified_wt_repo);
    git_worktree_free(verified_wt);
    if (verify_rc < 0) {
        return fail_msg(out, cap, "工作树已创建，但相对路径指针校验失败，未写入应用归属标记");
    }

    if (write_marker(repo, name, target_leaf, branch, main_st, &target_st) < 0)
        return fail_msg(out, cap, "工作树已创建，但写入应用归属标记失败，自动清理将不会移除此工作树");

    JsonBuf jb = {out, cap, 0, 0};
    j_raw(&jb, "{\"name\":"); j_str(&jb, name);
    j_raw(&jb, ",\"folder_name\":"); j_str(&jb, target_leaf);
    j_raw(&jb, ",\"branch\":"); j_str(&jb, branch);
    j_raw(&jb, ",\"detached\":false,\"base_sha\":"); j_str(&jb, base_sha);
    j_raw(&jb, "}");
    if (jb.overflow) return fail_msg(out, cap, "工作树已创建，但返回结果过长");
    return 0;
}

static int op_remove(git_repository *repo, const MainRepoInfo *info,
                     const char *name, const char *target_path,
                     char *out, size_t cap) {
    const struct stat *main_st = &info->main_st;
    const struct stat *container_st = &info->container_st;
    const struct stat *projects_root_st = &info->projects_root_st;
    if (!is_valid_admin_name(name)) return fail_msg(out, cap, "工作树记录名称无效");
    char target_parent[PATH_MAX], target_leaf[256];
    if (split_abs_path(target_path, target_parent, sizeof(target_parent),
                       target_leaf, sizeof(target_leaf)) < 0 ||
        !is_valid_project_leaf(target_leaf))
        return fail_msg(out, cap, "目标目录名无效");

    struct stat tp_st, target_st;
    if (lstat_no_slash(target_parent, &tp_st) != 0 || !S_ISDIR(tp_st.st_mode) ||
        !same_inode(&tp_st, projects_root_st))
        return fail_msg(out, cap, "目标目录不在主项目的同级项目目录下，已拒绝清理");
    if (lstat_no_slash(target_path, &target_st) != 0 || !S_ISDIR(target_st.st_mode))
        return fail_msg(out, cap, "目标目录不存在或为符号链接，已拒绝清理");
    if (same_inode(&target_st, main_st) || same_inode(&target_st, container_st))
        return fail_msg(out, cap, "不能清理主仓库本身");

    git_worktree *wt = NULL;
    int rc = git_worktree_lookup(&wt, repo, name);
    if (rc == GIT_ENOTFOUND) return fail_msg(out, cap, "找不到指定的工作树");
    if (rc < 0) return fail_git_code(out, cap, rc, "无法读取工作树");

    int admin_fd = -1, parent_fd = -1, target_fd = -1;
    int ret = -1;

    int locked_rc = git_worktree_is_locked(NULL, wt);
    if (locked_rc != 0) {
        ret = fail_msg(out, cap, locked_rc > 0 ? "工作树已锁定，已拒绝自动清理"
                                               : "无法检查工作树锁定状态，已拒绝清理");
        goto done;
    }
    if (git_worktree_validate(wt) != 0) {
        ret = fail_msg(out, cap, "工作树状态无效，已拒绝自动清理");
        goto done;
    }

    const char *wt_path = git_worktree_path(wt);
    struct stat wt_st;
    if (!wt_path || lstat_no_slash(wt_path, &wt_st) != 0 || !S_ISDIR(wt_st.st_mode) ||
        !same_inode(&wt_st, &target_st)) {
        ret = fail_msg(out, cap, "工作树记录与目标目录不一致，已拒绝清理");
        goto done;
    }

    admin_fd = open_wt_admin_dir(repo, name);
    if (admin_fd < 0) {
        ret = fail_msg(out, cap, "无法安全打开工作树元数据目录");
        goto done;
    }
    Marker m;
    if (read_marker(repo, name, &m) < 0 ||
        strcmp(m.folder, target_leaf) != 0 ||
        m.main_dev != (int64_t)main_st->st_dev ||
        m.main_ino != (uint64_t)main_st->st_ino ||
        m.target_dev != (int64_t)target_st.st_dev ||
        m.target_ino != (uint64_t)target_st.st_ino) {
        ret = fail_msg(out, cap, "只能安全清理本应用创建且未被替换的链接工作树");
        goto done;
    }

    char reason[256] = {0};
    int clean = check_wt_clean(repo, wt, &target_st, admin_fd, target_path,
                               SG_WT_REMOVE_ENTRY_LIMIT, reason, sizeof(reason));
    if (clean != 1) {
        ret = fail_msg(out, cap, reason[0] ? reason : "工作树不干净或无法校验，已拒绝清理");
        goto done;
    }

    parent_fd = open_dir_nofollow(target_parent);
    if (parent_fd < 0) {
        ret = fail_msg(out, cap, "无法安全打开项目根目录");
        goto done;
    }
    struct stat opened_parent_st, opened_target_st;
    if (fstat(parent_fd, &opened_parent_st) != 0 || !same_inode(&opened_parent_st, projects_root_st)) {
        ret = fail_msg(out, cap, "项目根目录已发生变化，已拒绝清理");
        goto done;
    }
    target_fd = openat(parent_fd, target_leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (target_fd < 0 || fstat(target_fd, &opened_target_st) != 0 ||
        !same_inode(&opened_target_st, &target_st)) {
        ret = fail_msg(out, cap, "目标工作树目录已发生变化，已拒绝清理");
        goto done;
    }

    size_t total = 0;
    if (unlink_tree_contents(target_fd, 0, &total, SG_WT_REMOVE_ENTRY_LIMIT) < 0) {
        ret = fail_msg(out, cap, "清理工作树文件失败，工作树记录仍保留");
        goto done;
    }
    close(target_fd);
    target_fd = -1;

    if (unlinkat(parent_fd, target_leaf, AT_REMOVEDIR) != 0) {
        ret = fail_msg(out, cap, "无法移除空的工作树目录，工作树记录仍保留");
        goto done;
    }
    close(parent_fd);
    parent_fd = -1;

    // Never pass GIT_WORKTREE_PRUNE_LOCKED or delete any branch.
    git_worktree_prune_options popts = GIT_WORKTREE_PRUNE_OPTIONS_INIT;
    popts.flags = GIT_WORKTREE_PRUNE_VALID;
    rc = git_worktree_prune(wt, &popts);
    if (rc < 0) {
        ret = fail_msg(out, cap, "工作树目录已移除，但清理 Git 工作树记录失败，请检查仓库状态");
        goto done;
    }

    JsonBuf jb = {out, cap, 0, 0};
    j_raw(&jb, "{\"name\":"); j_str(&jb, name);
    j_raw(&jb, ",\"folder_name\":"); j_str(&jb, target_leaf);
    j_raw(&jb, ",\"branch_retained\":true}");
    if (jb.overflow) {
        ret = fail_msg(out, cap, "工作树已清理，但返回结果过长");
        goto done;
    }
    ret = 0;

done:
    if (target_fd >= 0) close(target_fd);
    if (parent_fd >= 0) close(parent_fd);
    if (admin_fd >= 0) close(admin_fd);
    git_worktree_free(wt);
    return ret;
}

int sg_worktree(const char *repo_path, const char *op, const char *name,
                const char *target_path, const char *branch, const char *base_branch,
                char *out, size_t cap) {
    if (!out || cap < 128) return -1;
    out[0] = 0;
    if (!repo_path || !op) return fail_msg(out, cap, "工作树参数无效");
    if (git_libgit2_init() < 0) return fail_msg(out, cap, "无法初始化 libgit2");

    git_repository *repo = NULL;
    MainRepoInfo info;
    int rc = open_main_repo(repo_path, &repo, &info, out, cap);
    if (!rc) {
        if (!strcmp(op, "list")) {
            rc = op_list(repo, &info, out, cap);
        } else if (!strcmp(op, "base-oid")) {
            rc = op_base_oid(repo, base_branch, out, cap);
        } else if (!strcmp(op, "create")) {
            rc = op_create(repo, &info, name, target_path,
                           branch, base_branch, out, cap);
        } else if (!strcmp(op, "remove")) {
            rc = op_remove(repo, &info, name, target_path, out, cap);
        } else {
            rc = fail_msg(out, cap, "不支持的工作树操作");
        }
    }
    git_repository_free(repo);
    git_libgit2_shutdown();
    return rc;
}
#endif
