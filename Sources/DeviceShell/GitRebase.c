#ifdef SAUGER_NATIVE_GIT
#include <git2.h>
#include <stdio.h>
#include <string.h>

static int rebase_error(char *out, size_t cap, const char *message)
{
    snprintf(out, cap, "%s", message);
    return -1;
}

static int rebase_start(git_rebase **result, git_repository *repo, const char *arg,
                        const git_rebase_options *opts, char *out, size_t cap)
{
    git_reference *head = NULL, *target = NULL;
    git_annotated_commit *upstream = NULL;
    git_oid base;
    int rc, valid = 0;

    if (git_repository_state(repo) != GIT_REPOSITORY_STATE_NONE)
        return rebase_error(out, cap, "请先完成或中止当前仓库操作");
    if (!arg || !*arg || git_branch_name_is_valid(&valid, arg) < 0 || !valid)
        return rebase_error(out, cap, "请指定有效的本地或远程分支");

    rc = git_repository_head(&head, repo);
    if (rc < 0 || !git_reference_is_branch(head)) {
        rc = rebase_error(out, cap, "请先切换到已有提交的本地分支");
        goto done;
    }
    if (!strncmp(arg, "refs/heads/", 11) || !strncmp(arg, "refs/remotes/", 13)) {
        rc = git_reference_lookup(&target, repo, arg);
    } else {
        rc = git_branch_lookup(&target, repo, arg, GIT_BRANCH_LOCAL);
        if (rc == GIT_ENOTFOUND)
            rc = git_branch_lookup(&target, repo, arg, GIT_BRANCH_REMOTE);
    }
    if (rc < 0 || (rc = git_annotated_commit_from_ref(&upstream, repo, target)) < 0)
        goto done;

    const git_oid *onto = git_annotated_commit_id(upstream);
    rc = git_merge_base(&base, repo, git_reference_target(head), onto);
    if (rc == GIT_ENOTFOUND)
        rc = rebase_error(out, cap, "分支没有共同祖先，已取消变基");
    if (rc < 0) goto done;
    if (git_oid_equal(&base, onto)) {
        snprintf(out, cap, "当前分支已包含目标分支，无需变基");
        goto done;
    }

    // libgit2 checks the index and tracked files before touching HEAD.
    rc = git_rebase_init(result, repo, NULL, upstream, NULL, opts);
done:
    git_annotated_commit_free(upstream);
    git_reference_free(target);
    git_reference_free(head);
    return rc;
}

static int replay(git_repository *repo, git_rebase *rb, git_signature *committer,
                  char *out, size_t cap)
{
    git_rebase_operation *operation;
    git_oid id;
    const size_t count = git_rebase_operation_entrycount(rb);
    size_t current = git_rebase_operation_current(rb);
    int rc;

    // Reopening a paused rebase puts us on the conflicted commit. Commit
    // its staged resolution before advancing, even after restarting the app.
    int resume = current != GIT_REBASE_NO_OPERATION;
    if (resume && current >= count)
        return rebase_error(out, cap, "变基进度异常，请检查仓库后中止变基");
    for (;;) {
        if (!resume) {
            rc = git_rebase_next(&operation, rb);
            if (rc == GIT_ITEROVER) break;
            if (rc < 0) return rc;
        }
        resume = 0;
        git_index *index = NULL;
        if ((rc = git_repository_index(&index, repo)) < 0) return rc;
        int conflicted = git_index_has_conflicts(index);
        git_index_free(index);
        if (conflicted)
            return rebase_error(out, cap, "变基暂停，请解决全部冲突后继续变基，或中止变基");

        rc = git_rebase_commit(&id, rb, NULL, committer, NULL, NULL);
        // A change already present upstream has no new tree to commit.
        if (rc < 0 && rc != GIT_EAPPLIED) return rc;
    }
    rc = git_rebase_finish(rb, committer);
    if (!rc) snprintf(out, cap, "变基完成");
    return rc;
}

int sg_rebase(git_repository *repo, const char *op, const char *arg,
              const char *name, const char *email, char *out, size_t cap)
{
    git_rebase *rb = NULL;
    git_signature *committer = NULL;
    git_rebase_options opts = GIT_REBASE_OPTIONS_INIT;
    opts.checkout_options.checkout_strategy = GIT_CHECKOUT_SAFE | GIT_CHECKOUT_DONT_OVERWRITE_IGNORED;
    int start = !strcmp(op, "rebase");
    int aborting = !strcmp(op, "rebase-abort");
    int rc;

    if (!start && !aborting && strcmp(op, "rebase-continue"))
        return rebase_error(out, cap, "未知变基操作");
    if (!start && git_repository_state(repo) != GIT_REPOSITORY_STATE_REBASE_MERGE)
        return rebase_error(out, cap, "没有可恢复的变基");
    if (!aborting && (!name || !*name || !email || !strchr(email, '@') ||
                      git_signature_now(&committer, name, email) < 0))
        return rebase_error(out, cap, "请在设置中填写有效的 Git 作者姓名和邮箱");

    if (start) {
        rc = rebase_start(&rb, repo, arg, &opts, out, cap);
    } else {
        rc = git_rebase_open(&rb, repo, &opts);
        if (!rc) {
            // Abort performs a hard reset. Never reset a branch that has
            // moved independently while the worktree was detached.
            git_oid tip;
            const char *ref = git_rebase_orig_head_name(rb);
            if (git_repository_head_detached(repo) != 1 || !ref ||
                strncmp(ref, "refs/heads/", 11) || git_reference_name_to_id(&tip, repo, ref) < 0 ||
                !git_oid_equal(&tip, git_rebase_orig_head_id(rb)))
                rc = rebase_error(out, cap, "原分支或 HEAD 已发生变化，请先检查仓库");
        }
    }
    if (!rc && rb) {
        if (aborting) {
            rc = git_rebase_abort(rb);
            if (!rc) snprintf(out, cap, "已中止变基，恢复原分支");
        } else {
            rc = replay(repo, rb, committer, out, cap);
        }
    }
    git_rebase_free(rb);
    git_signature_free(committer);
    return rc;
}
#endif
