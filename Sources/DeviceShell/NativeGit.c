#include "DeviceShell.h"

#ifdef SAUGER_NATIVE_GIT
#include <git2.h>
#include <git2/sys/errors.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>

// Local operations share one repository validation and cleanup path.
typedef int local_action(git_repository *, const char *, const char *, const char *,
                         const char *, char *, size_t);
extern local_action sg_branches, sg_merge, sg_rebase, sg_conflicts, sg_stash;

static local_action *handler(const char *op) {
    if (!strncmp(op,"stash-",6)) return sg_stash;
    if (!strncmp(op,"merge",5) || !strcmp(op,"ff-only")) return sg_merge;
    if (!strncmp(op,"rebase",6)) return sg_rebase;
    if (!strncmp(op,"resolve-",8) || !strcmp(op,"conflicts")) return sg_conflicts;
    if (!strcmp(op,"branches") || !strcmp(op,"create") || !strcmp(op,"switch") ||
        !strcmp(op,"track") || !strcmp(op,"delete")) return sg_branches;
    return NULL;
}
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

static int status(git_repository *repo, Report *r, int panel) {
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
        const char *path = d->new_file.path ?: d->old_file.path;
        if (panel && (!path || strpbrk(path,"\r\n"))) {
            git_status_list_free(list);
            git_error_set_str(GIT_ERROR_INDEX,"无法在列表中显示含换行符的路径");
            return -1;
        }
        put(r, xy);
        put(r, path ?: "?");
        put(r, "\n");
    }
    git_status_list_free(list);
    return 0;
}


static int log_commits(git_repository *repo, Report *r) {
    git_revwalk *walk = NULL;
    git_oid id;
    int rc = git_revwalk_new(&walk, repo);
    if (rc < 0) return rc;
    rc = git_revwalk_push_head(walk);
    for (int i=0; rc == 0 && i<40 && !r->truncated; ++i) {
        rc = git_revwalk_next(&id,walk);
        if (rc == GIT_ITEROVER) { rc = 0; break; }
        if (rc < 0) break;
        git_commit *commit = NULL;
        rc = git_commit_lookup(&commit,repo,&id);
        if (rc < 0) break;
        char prefix[10];
        put(r,git_oid_tostr(prefix,sizeof(prefix),&id));
        put(r," ");
        put(r,git_commit_summary(commit) ?: "");
        put(r,"\n");
        git_commit_free(commit);
    }
    git_revwalk_free(walk);
    return rc;
}

static int stage_files(git_repository *repo, const char *paths, Report *r, int recursive) {
    git_index *index = NULL;
    int rc = git_repository_index(&index,repo);
    if (rc < 0) return rc;
    char *copy = strdup(paths), *cursor = copy;
    if (!copy) { git_index_free(index); return -1; }
    char *path;
    int count = 0;
    while ((path = strsep(&cursor,"\n"))) {
        int ignored = 0;
        if (!*path) { rc = -1; break; }
        if (!git_index_get_bypath(index,path,0)) {
            rc = git_ignore_path_is_ignored(&ignored,repo,path);
            if (!rc && ignored && recursive) continue;
            if (rc < 0 || ignored) {
                if (ignored) git_error_set_str(GIT_ERROR_INDEX,"此文件已被 Git 忽略");
                rc = -1;
                break;
            }
        }
        rc = git_index_add_bypath(index,path);
        if (rc == GIT_ENOTFOUND && git_index_get_bypath(index,path,0)) {
            unsigned int flags = 0;
            if (!git_status_file(&flags,repo,path) && (flags & GIT_STATUS_WT_DELETED))
                rc = git_index_remove_bypath(index,path);
        }
        if (rc < 0) break;
        if (!count++) put(r,"已暂存\n");
        put(r,path); put(r,"\n");
    }
    if (rc == 0 && count) rc = git_index_write(index);
    if (rc == 0 && !count) put(r,"无可暂存文件\n");
    free(copy);
    git_index_free(index);
    return rc;
}

static int create_commit(git_repository *repo, git_reference *head, int unborn,
                         const char *message, const char *name, const char *email, Report *r) {
    git_index *index = NULL;
    git_tree *tree = NULL;
    git_commit *parent = NULL;
    git_signature *sig = NULL;
    git_oid tree_id, id;
    int rc = git_repository_index(&index,repo);
    if (rc < 0) goto done;
    if ((rc = git_index_write_tree(&tree_id,index)) < 0) goto done;
    if ((rc = git_tree_lookup(&tree,repo,&tree_id)) < 0) goto done;
    if (!unborn && (rc = git_commit_lookup(&parent,repo,git_reference_target(head))) < 0) goto done;
    if ((!parent && !git_tree_entrycount(tree)) ||
        (parent && git_oid_equal(&tree_id,git_commit_tree_id(parent)))) {
        git_error_set_str(GIT_ERROR_INDEX,"没有已暂存的更改");
        rc = -1;
        goto done;
    }
    if ((rc = git_signature_now(&sig,name,email)) < 0) goto done;
    const git_commit *parents[] = {parent};
    rc = git_commit_create(&id,repo,"HEAD",sig,sig,NULL,message,tree,parent ? 1 : 0,parents);
    if (rc == 0) {
        char hash[65];
        put(r,"已提交 ");
        put(r,git_oid_tostr(hash,sizeof(hash),&id));
        put(r,"\n");
    }
done:
    git_index_free(index);
    git_tree_free(tree);
    git_signature_free(sig);
    git_commit_free(parent);
    return rc;
}

int sg_git_action(const char *path, const char *op, const char *arg, const char *name,
                  const char *email, char *text, size_t capacity) {
    int staging = !strcmp(op,"add") || !strcmp(op,"add-dir");
    int panel = !strcmp(op,"panel-status");
    int summary = panel || !strcmp(op,"report") || !strcmp(op,"status");
    int include_diff = !panel && strcmp(op,"status") && strcmp(op,"log") && strcmp(op,"branch") &&
                       !staging && strcmp(op,"commit");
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
    if (!strcmp(op,"state")) {
        int state = git_repository_state(repo);
        put(&r, state == GIT_REPOSITORY_STATE_NONE ? "none" :
                state == GIT_REPOSITORY_STATE_MERGE ? "merge" :
                (state == GIT_REPOSITORY_STATE_REBASE || state == GIT_REPOSITORY_STATE_REBASE_MERGE ||
                 state == GIT_REPOSITORY_STATE_REBASE_INTERACTIVE) ? "rebase" : "other");
        goto done;
    }
    if (!strcmp(op,"current")) {
        rc = git_reference_lookup(&head,repo,"HEAD");
        if (rc < 0) goto failed;
        const char *ref = git_reference_symbolic_target(head);
        if (!ref || strncmp(ref,"refs/heads/",11) || strlen(ref) >= capacity) {
            put(&r,"请先切换到本地分支");
            rc = -1;
        } else put(&r,ref + 11);
        goto done;
    }
    local_action *action = handler(op);
    if (action) {
        git_error_clear();
        rc = action(repo, op, arg, name, email, text, capacity);
        if (rc < 0 && !*text) goto failed;
        goto done;
    }
    rc = git_repository_head(&head, repo);
    int unborn = rc == GIT_EUNBORNBRANCH;
    if (unborn) {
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
    if (!strcmp(op,"head-oid")) {
        r.used = 0;
        text[0] = 0;
        if (!unborn && git_reference_target(head)) put(&r,git_oid_tostr_s(git_reference_target(head)));
        goto done;
    }
    if (!strcmp(op,"branch")) goto done;
    if (!summary) { r.used = 0; text[0] = 0; }
    if (!strcmp(op,"log")) {
        if (unborn) { put(&r,"尚无提交\n"); goto done; }
        rc = log_commits(repo,&r);
        if (rc < 0) goto failed;
        goto done;
    }
    if (staging || !strcmp(op,"commit")) {
        if (git_repository_state(repo) != GIT_REPOSITORY_STATE_NONE) {
            put(&r,"仓库正在合并或变基，未修改");
            rc = -1;
            goto done;
        }
        rc = staging ? stage_files(repo,arg,&r,!strcmp(op,"add-dir"))
                               : create_commit(repo,head,unborn,arg,name,email,&r);
        if (rc < 0) goto failed;
        goto done;
    }
    if (summary) {
        rc = status(repo,&r,panel);
        if (rc < 0) goto failed;
    }
    if (include_diff && !r.truncated) {
        for (int staged = 0; staged <= 1 && !r.truncated; staged++) {
            if (!summary && staged != (!strcmp(op,"cached") || !strcmp(op,"cached-stat"))) continue;
            rc = staged ? git_diff_tree_to_index(&diff,repo,(git_tree *)tree,NULL,&opts)
                        : git_diff_index_to_workdir(&diff,repo,NULL,&opts);
            if (rc < 0) goto failed;
            if (git_diff_num_deltas(diff)) {
                if (strstr(op,"stat")) {
                    git_diff_stats *stats = NULL;
                    git_buf buf = GIT_BUF_INIT;
                    rc = git_diff_get_stats(&stats,diff);
                    if (!rc) rc = git_diff_stats_to_buf(&buf,stats,GIT_DIFF_STATS_FULL | GIT_DIFF_STATS_SHORT,80);
                    if (!rc) append(&r,buf.ptr,buf.size);
                    git_buf_dispose(&buf);
                    git_diff_stats_free(stats);
                    if (rc < 0) goto failed;
                    git_diff_free(diff);
                    diff = NULL;
                    continue;
                }
                if (summary) put(&r, staged ? "\n已暂存\n" : "\n未暂存\n");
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
