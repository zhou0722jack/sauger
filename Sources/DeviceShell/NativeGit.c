#include "DeviceShell.h"

#ifdef SAUGER_NATIVE_GIT
#include <git2.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>

// Native reads never call a shell, use remotes, or write an index.
typedef struct {
    char *text;
    size_t used;
    size_t limit;
    int truncated;
} Report;

static void append(Report *r, const char *data, size_t length) {
    size_t available = r->limit - r->used;
    if (length > available) {
        r->truncated = 1;
        length = available;
    }
    if (length) memcpy(r->text + r->used, data, length);
    r->used += length;
    r->text[r->used] = 0;
}

static void put(Report *r, const char *text) { append(r, text, strlen(text)); }

static int diff_line(const git_diff_delta *delta, const git_diff_hunk *hunk,
                     const git_diff_line *line, void *payload) {
    Report *r = payload;
    if (line->origin == ' ' || line->origin == '+' || line->origin == '-')
        append(r, &line->origin, 1);
    append(r, line->content, line->content_len);
    return r->truncated ? GIT_EUSER : 0;
}

static int status(git_repository *repo, Report *r) {
    git_status_options opts = GIT_STATUS_OPTIONS_INIT;
    opts.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED | GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS |
                 GIT_STATUS_OPT_EXCLUDE_SUBMODULES;
    git_status_list *list = NULL;
    int result = git_status_list_new(&list, repo, &opts);
    if (result < 0) return result;
    size_t count = git_status_list_entrycount(list);
    if (!count) put(r, "工作区干净\n");
    for (size_t i = 0; i < count && !r->truncated; ++i) {
        const git_status_entry *entry = git_status_byindex(list, i);
        const git_diff_delta *d = entry->index_to_workdir ?: entry->head_to_index;
        if (!d) continue;
        char xy[] = "   ";
        if (entry->head_to_index) xy[0] = git_diff_status_char(entry->head_to_index->status);
        if (entry->index_to_workdir) xy[1] = git_diff_status_char(entry->index_to_workdir->status);
        if (entry->status & GIT_STATUS_WT_NEW) xy[0] = xy[1] = '?';
        if (entry->status & GIT_STATUS_CONFLICTED) xy[0] = xy[1] = 'U';
        put(r, xy);
        put(r, d->new_file.path ?: d->old_file.path ?: "?");
        put(r, "\n");
    }
    git_status_list_free(list);
    return 0;
}

int sg_git_report(const char *path, int include_diff, char *text, size_t capacity) {
    if (capacity < 128) return -1;
    Report r = {text, 0, capacity - 64, 0};
    text[0] = 0;
    if (git_libgit2_init() < 0) { put(&r, "无法初始化 libgit2"); return -1; }
    git_repository *repo = NULL;
    git_reference *head = NULL;
    git_object *tree = NULL;
    git_diff *diff = NULL;
    git_diff_options opts = GIT_DIFF_OPTIONS_INIT;
    opts.flags |= GIT_DIFF_IGNORE_SUBMODULES;
    opts.max_size = 1024 * 1024;
    int rc = git_repository_open_ext(&repo, path, GIT_REPOSITORY_OPEN_NO_SEARCH, NULL);
    if (rc < 0) goto failed;
    struct stat chosen, actual;
    const char *work = git_repository_workdir(repo);
    if (!work || stat(path,&chosen) || stat(work,&actual) ||
        chosen.st_dev != actual.st_dev || chosen.st_ino != actual.st_ino) {
        put(&r, "仓库工作区与所选项目不一致");
        rc = -1;
        goto done;
    }
    rc = git_repository_head(&head, repo);
    if (rc == GIT_EUNBORNBRANCH) {
        rc = git_reference_lookup(&head,repo,"HEAD");
        if (rc < 0) goto failed;
        const char *ref = git_reference_symbolic_target(head);
        put(&r, "## ");
        put(&r, ref && !strncmp(ref, "refs/heads/", 11) ? ref + 11 : "HEAD");
        put(&r, " · 尚无提交\n");
    } else {
        if (rc < 0) goto failed;
        put(&r, "## ");
        put(&r, git_reference_shorthand(head) ?: "HEAD");
        put(&r, "\n");
        if (include_diff) {
            rc = git_reference_peel(&tree,head,GIT_OBJECT_TREE);
            if (rc < 0) goto failed;
        }
    }
    rc = status(repo, &r);
    if (rc < 0) goto failed;
    if (include_diff && !r.truncated) {
        for (int staged = 0; staged <= 1 && !r.truncated; staged++) {
            rc = staged ? git_diff_tree_to_index(&diff,repo,(git_tree *)tree,NULL,&opts)
                        : git_diff_index_to_workdir(&diff,repo,NULL,&opts);
            if (rc < 0) goto failed;
            if (git_diff_num_deltas(diff)) {
                put(&r, staged ? "\n已暂存\n" : "\n未暂存\n");
                rc = git_diff_print(diff,GIT_DIFF_FORMAT_PATCH,diff_line,&r);
                if (rc < 0 && !r.truncated) goto failed;
            }
            git_diff_free(diff);
            diff = NULL;
        }
    }
    if (r.truncated) {
        r.limit = capacity - 1;
        put(&r, "\n[输出已截断]\n");
    }
    rc = 0;
    goto done;
failed: {
    const git_error *err = git_error_last();
    r.used = 0;
    put(&r, err && err->message ? err->message : "读取 Git 仓库失败");
}
done:
    git_diff_free(diff);
    git_object_free(tree);
    git_reference_free(head);
    git_repository_free(repo);
    git_libgit2_shutdown();
    return rc;
}
#endif
