#ifdef SAUGER_NATIVE_GIT
#include <git2.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    char *out;
    size_t capacity;
    size_t used;
} StashList;

static int stash_line(size_t index, const char *message, const git_oid *id, void *payload) {
    StashList *list = payload;
    char hash[9];
    char *line = list->out + list->used;
    size_t space = list->capacity - list->used;
    int n = snprintf(line, space, "stash@{%zu}: %s %s", index,
                     git_oid_tostr(hash, sizeof(hash), id), message ? message : "");
    if (n < 0 || (size_t)n + 2 > space) {
        // Never expose a partial entry to the stash picker.
        line[0] = 0;
        return GIT_EBUFS;
    }
    for (int i = 0; i < n; i++) {
        if ((unsigned char)line[i] < 32 || line[i] == 127) line[i] = ' ';
    }
    line[n] = '\n';
    line[n + 1] = 0;
    list->used += (size_t)n + 1;
    return 0;
}

static int stash_index(size_t *index, const char *s) {
    *index = 0;
    if (!s || !*s) return -1;
    for (; *s; ++s) {
        if (*s < '0' || *s > '9') return -1;
        unsigned digit = (unsigned)(*s - '0');
        if (*index > (SIZE_MAX - digit) / 10) return -1;
        *index = *index * 10 + digit;
    }
    return 0;
}

static int stash_conflicts(git_repository *repo) {
    git_index *index = NULL;
    int rc = git_repository_index(&index, repo);
    if (!rc) rc = git_index_has_conflicts(index);
    git_index_free(index);
    return rc;
}

// libgit2 restores the third parent without updating the index. A formerly
// untracked file that is now tracked can conflict without leaving index stages.
static int check_untracked(const char *dir, const git_tree_entry *entry, void *payload) {
    git_index *index = payload;
    const char *base = git_tree_entry_name(entry);
    size_t len = strlen(dir) + strlen(base) + 1;
    char *path = malloc(len);
    if (!path) return -1;
    snprintf(path, len, "%s%s", dir, base);
    int collision = git_index_get_bypath(index, path, 0) != NULL;
    free(path);
    return collision ? GIT_ECONFLICT : 0;
}

static int check_stash(git_repository *repo, size_t position) {
    git_reflog *log = NULL;
    git_commit *stash = NULL, *parent = NULL;
    git_tree *tree = NULL;
    git_index *index = NULL;
    int rc = git_reflog_read(&log, repo, "refs/stash");
    if (rc < 0) return rc;
    const git_reflog_entry *entry = git_reflog_entry_byindex(log, position);
    rc = entry ? git_commit_lookup(&stash, repo, git_reflog_entry_id_new(entry)) : GIT_ENOTFOUND;
    if (!rc && git_commit_parentcount(stash) >= 3) {
        rc = git_commit_parent(&parent, stash, 2);
        if (!rc) rc = git_commit_tree(&tree, parent);
        if (!rc) rc = git_repository_index(&index, repo);
        if (!rc) rc = git_tree_walk(tree, GIT_TREEWALK_PRE, check_untracked, index);
    }
    git_index_free(index);
    git_tree_free(tree);
    git_commit_free(parent);
    git_commit_free(stash);
    git_reflog_free(log);
    return rc;
}

int sg_stash(git_repository *repo, const char *op, const char *arg, const char *name,
             const char *email, char *out, size_t cap) {
    if (!repo || !op || !out || cap < 128) return -1;
    out[0] = 0;
    if (!strcmp(op, "stash-list")) {
        StashList list = {out, cap, 0};
        int rc = git_stash_foreach(repo, stash_line, &list);
        if (rc < 0) snprintf(out, cap, "%s", rc == GIT_EBUFS ? "储藏列表过长" : "无法读取储藏列表");
        return rc;
    }

    if (git_repository_state(repo) != GIT_REPOSITORY_STATE_NONE || stash_conflicts(repo)) {
        snprintf(out, cap, "请先完成当前 Git 操作并解决冲突");
        return -1;
    }
    if (!strcmp(op, "stash-save")) {
        if (!name || !*name || !email || !strchr(email, '@')) {
            snprintf(out, cap, "请在设置中填写 Git 作者姓名和邮箱");
            return -1;
        }
        if (git_repository_head_unborn(repo) == 1) {
            snprintf(out, cap, "请先创建首次提交");
            return -1;
        }
        if (arg && strpbrk(arg, "\r\n")) {
            snprintf(out, cap, "储藏说明仅支持单行文字");
            return -1;
        }
        git_signature *sig = NULL;
        git_oid id;
        int rc = git_signature_now(&sig, name, email);
        if (!rc) rc = git_stash_save(&id, repo, sig, arg && *arg ? arg : NULL,
                                     GIT_STASH_INCLUDE_UNTRACKED);
        git_signature_free(sig);
        if (!rc) snprintf(out, cap, "已保存到 stash@{0}（含未跟踪文件）\n");
        if (rc == GIT_ENOTFOUND) snprintf(out, cap, "没有可储藏的更改");
        return rc;
    }

    size_t index;
    if (stash_index(&index, arg) < 0) {
        snprintf(out, cap, "请提供有效的储藏序号，从 0 开始");
        return -1;
    }
    int pop = !strcmp(op, "stash-pop");
    if (pop || !strcmp(op, "stash-apply")) {
        git_stash_apply_options opts = GIT_STASH_APPLY_OPTIONS_INIT;
        opts.checkout_options.checkout_strategy = GIT_CHECKOUT_SAFE | GIT_CHECKOUT_DONT_OVERWRITE_IGNORED;
        int rc = check_stash(repo, index);
        if (!rc) rc = git_stash_apply(repo, index, &opts);
        if (rc < 0) {
            if (rc == GIT_ENOTFOUND) snprintf(out, cap, "找不到 stash@{%zu}", index);
            else if (rc == GIT_EUNCOMMITTED) snprintf(out, cap, "请先提交或储藏暂存区的更改");
            else snprintf(out, cap, "恢复失败，请检查工作区和冲突。已保留 stash@{%zu}", index);
            return rc;
        }
        // libgit2 can successfully check out conflict markers. Only pop a clean apply.
        if (stash_conflicts(repo)) {
            snprintf(out, cap, "请检查并解决恢复时的冲突。已保留 stash@{%zu}", index);
            return -1;
        }
        if (!pop) {
            snprintf(out, cap, "已应用并保留 stash@{%zu}\n", index);
            return 0;
        }
    } else if (strcmp(op, "stash-drop")) {
        snprintf(out, cap, "不支持的储藏操作");
        return -1;
    }
    int rc = git_stash_drop(repo, index);
    if (!rc) snprintf(out, cap, "%s stash@{%zu}\n", pop ? "已应用并移除" : "已移除", index);
    else if (pop) snprintf(out, cap, "已恢复更改，但移除储藏失败，请刷新列表");
    else if (rc == GIT_ENOTFOUND) snprintf(out, cap, "找不到 stash@{%zu}", index);
    return rc;
}
#endif
