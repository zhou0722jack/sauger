#ifdef SAUGER_NATIVE_GIT
#include <git2.h>
#include <stdio.h>
#include <string.h>

static int refuse(char *out, size_t cap, const char *reason) {
    snprintf(out, cap, "%s", reason);
    return -1;
}

// Only start a merge with a clean index and tracked files. During abort,
// preserve unrelated edits made after the conflict was reported.
static int check_worktree(git_repository *repo, int aborting, char *out, size_t cap) {
    git_status_options opts = GIT_STATUS_OPTIONS_INIT;
    opts.flags = aborting ? GIT_STATUS_OPT_INCLUDE_UNTRACKED | GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS : 0;
    git_status_list *list = NULL;
    int rc = git_status_list_new(&list, repo, &opts);
    if (rc < 0) return rc;
    for (size_t i = 0; i < git_status_list_entrycount(list); i++) {
        unsigned flags = git_status_byindex(list, i)->status;
        if (aborting && (flags & GIT_STATUS_CONFLICTED)) continue;
        // A file recreated after a staged deletion can appear as WT_NEW in
        // the same entry. A forced checkout would overwrite that new file.
        if (!aborting || ((flags & GIT_STATUS_INDEX_DELETED) && (flags & GIT_STATUS_WT_NEW)) ||
            (flags & (GIT_STATUS_WT_MODIFIED | GIT_STATUS_WT_DELETED |
            GIT_STATUS_WT_TYPECHANGE | GIT_STATUS_WT_RENAMED | GIT_STATUS_WT_UNREADABLE))) {
            rc = refuse(out, cap, aborting ? "非冲突文件还有未暂存的修改，请保存后再中止合并。"
                                            : "工作区或暂存区有修改，请先提交或储藏。");
            break;
        }
    }
    git_status_list_free(list);
    return rc;
}

static int fast_forward(git_repository *repo, const char *branch, const git_oid *target,
                        git_checkout_options *checkout, char *out, size_t cap) {
    git_commit *commit = NULL;
    git_transaction *tx = NULL;
    int rc;
    // Hold the branch lock through checkout, including the first commit of
    // an unborn branch. Never advance the ref when checkout is obstructed.
    if ((rc = git_transaction_new(&tx, repo)) < 0 ||
        (rc = git_transaction_lock_ref(tx, branch)) < 0 ||
        (rc = git_transaction_set_target(tx, branch, target, NULL, "merge: fast-forward")) < 0 ||
        (rc = git_commit_lookup(&commit, repo, target)) < 0 ||
        (rc = git_checkout_tree(repo, (git_object *)commit, checkout)) < 0)
        goto done;
    rc = git_transaction_commit(tx);
    if (!rc) snprintf(out, cap, "已快进到 %.12s", git_oid_tostr_s(target));
    else refuse(out, cap, "已检出文件，但分支更新失败。请检查 Git 状态。");
done:
    git_commit_free(commit);
    git_transaction_free(tx);
    return rc;
}

typedef struct { git_oid id; int count; } MergeHead;

static int read_merge_head(const git_oid *oid, void *payload) {
    MergeHead *other = payload;
    if (other->count++) return -1;
    return git_oid_cpy(&other->id, oid);
}

static int finish_merge(git_repository *repo, git_signature *sig, char *out, size_t cap) {
    git_index *index = NULL;
    git_tree *tree = NULL;
    git_oid tree_id, head, id;
    git_commit *ours = NULL, *theirs = NULL;
    git_buf message = GIT_BUF_INIT;
    MergeHead other = {0};
    int rc = git_repository_index(&index, repo);
    if (rc < 0) return rc;
    if (git_index_has_conflicts(index)) {
        rc = refuse(out, cap, "合并有冲突。请解决所有冲突后继续合并，或中止合并。");
        goto done;
    }
    if (git_repository_mergehead_foreach(repo, read_merge_head, &other) < 0 || other.count != 1) {
        rc = refuse(out, cap, "需要一个有效的合并目标。");
        goto done;
    }
    if ((rc = git_reference_name_to_id(&head, repo, "HEAD")) < 0 ||
        (rc = git_commit_lookup(&ours, repo, &head)) < 0 ||
        (rc = git_commit_lookup(&theirs, repo, &other.id)) < 0 ||
        (rc = git_index_write_tree(&tree_id, index)) < 0 ||
        (rc = git_tree_lookup(&tree, repo, &tree_id)) < 0 ||
        (rc = git_repository_message(&message, repo)) < 0)
        goto done;
    const git_commit *parents[] = { ours, theirs };
    char *comments = message.size ? strstr(message.ptr, "\n#") : NULL;
    if (comments) *comments = 0;
    rc = git_commit_create(&id, repo, "HEAD", sig, sig, NULL,
                           message.size ? message.ptr : "Merge branch", tree, 2, parents);
    if (rc == 0) {
        rc = git_repository_state_cleanup(repo);
        snprintf(out, cap, rc ? "已提交 %.12s，但清理合并状态失败。" : "已合并并提交 %.12s",
                 git_oid_tostr_s(&id));
    }
done:
    git_buf_dispose(&message);
    git_tree_free(tree);
    git_index_free(index);
    git_commit_free(ours);
    git_commit_free(theirs);
    return rc;
}

static int lookup_target(git_reference **target, git_repository *repo, const char *arg, int ff) {
    if (!strncmp(arg, "refs/heads/", 11) || !strncmp(arg, "refs/remotes/", 13))
        return git_reference_lookup(target, repo, arg);
    int rc = git_branch_lookup(target, repo, arg, ff ? GIT_BRANCH_REMOTE : GIT_BRANCH_LOCAL);
    if (rc == GIT_ENOTFOUND && !ff)
        rc = git_branch_lookup(target, repo, arg, GIT_BRANCH_REMOTE);
    return rc;
}

int sg_merge(git_repository *repo, const char *op, const char *arg, const char *name,
             const char *email, char *out, size_t cap) {
    int state = git_repository_state(repo);
    int resume = !strcmp(op, "merge-continue"), aborting = !strcmp(op, "merge-abort");
    int ff = !strcmp(op, "ff-only");
    if (!ff && !resume && !aborting && strcmp(op, "merge"))
        return refuse(out, cap, "未知合并操作。");
    if (resume || aborting) {
        if (state != GIT_REPOSITORY_STATE_MERGE)
            return refuse(out, cap, "没有进行中的合并。");
    } else if (state != GIT_REPOSITORY_STATE_NONE) {
        return refuse(out, cap, "请先完成正在进行的 Git 操作。");
    }
    git_reference *head = NULL, *target = NULL;
    git_annotated_commit *other = NULL;
    git_signature *sig = NULL;
    git_checkout_options checkout = GIT_CHECKOUT_OPTIONS_INIT;
    checkout.checkout_strategy = GIT_CHECKOUT_SAFE | GIT_CHECKOUT_DONT_OVERWRITE_IGNORED;
    int rc = git_reference_lookup(&head, repo, "HEAD");
    if (rc < 0) goto done;
    const char *branch = git_reference_symbolic_target(head);
    if (!branch || strncmp(branch, "refs/heads/", 11)) {
        rc = refuse(out, cap, "请切换到本地分支。");
        goto done;
    }
    if (aborting) {
        if ((rc = check_worktree(repo, 1, out, cap)) < 0) goto done;
        checkout.checkout_strategy = GIT_CHECKOUT_FORCE | GIT_CHECKOUT_DONT_OVERWRITE_IGNORED;
        if ((rc = git_checkout_head(repo, &checkout)) < 0) goto done;
        rc = git_repository_state_cleanup(repo);
        if (!rc) snprintf(out, cap, "已中止合并。");
        goto done;
    }
    const git_annotated_commit *incoming[] = { NULL };
    if (!resume) {
        git_merge_analysis_t analysis;
        git_merge_preference_t preference;
        if ((rc = lookup_target(&target, repo, arg, ff)) < 0 ||
            (rc = git_annotated_commit_from_ref(&other, repo, target)) < 0)
            goto done;
        incoming[0] = other;
        if ((rc = git_merge_analysis(&analysis, &preference, repo, incoming, 1)) < 0)
            goto done;
        if (analysis & GIT_MERGE_ANALYSIS_UP_TO_DATE) {
            snprintf(out, cap, "当前分支已包含目标提交。");
            goto done;
        }
        if ((rc = check_worktree(repo, 0, out, cap)) < 0) goto done;
        if (analysis & (GIT_MERGE_ANALYSIS_FASTFORWARD | GIT_MERGE_ANALYSIS_UNBORN)) {
            rc = fast_forward(repo, branch, git_annotated_commit_id(other), &checkout, out, cap);
            goto done;
        }
        if (ff) {
            rc = refuse(out, cap, "分支已分叉，无法快进。请手动合并或变基。");
            goto done;
        }
        git_oid base, current;
        if ((rc = git_reference_name_to_id(&current, repo, "HEAD")) < 0) goto done;
        if ((rc = git_merge_base(&base, repo, &current, git_annotated_commit_id(other))) < 0) {
            if (rc == GIT_ENOTFOUND) refuse(out, cap, "分支没有共同祖先，已取消合并。");
            goto done;
        }
    }
    if (!name || !*name || !email || !*email || (rc = git_signature_now(&sig, name, email)) < 0) {
        rc = refuse(out, cap, "请先在本地 Git 设置中填写有效的姓名和邮箱。");
        goto done;
    }
    if (!resume && (rc = git_merge(repo, incoming, 1, NULL, &checkout)) < 0)
        goto done;
    rc = finish_merge(repo, sig, out, cap);
done:
    git_signature_free(sig);
    git_reference_free(head);
    git_reference_free(target);
    git_annotated_commit_free(other);
    return rc;
}
#endif
