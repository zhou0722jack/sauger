#ifdef SAUGER_NATIVE_GIT
#include <git2.h>
#include <stdio.h>
#include <string.h>

static int list_branches(git_repository *repo, char *out, size_t cap) {
    git_branch_iterator *iter = NULL;
    git_reference *ref = NULL;
    git_branch_t kind;
    size_t used = 0;
    int rc = git_repository_head_unborn(repo);
    if (rc < 0) return rc;
    if (rc) {
        if ((rc = git_reference_lookup(&ref, repo, "HEAD")) < 0) return rc;
        const char *target = git_reference_symbolic_target(ref);
        used = snprintf(out, cap, "* %s · 尚无提交\n",
                        target && !strncmp(target, "refs/heads/", 11) ? target + 11 : "HEAD");
        git_reference_free(ref);
        ref = NULL;
        if (used >= cap) return -1;
    }
    if ((rc = git_branch_iterator_new(&iter, repo, GIT_BRANCH_ALL)) < 0) return rc;
    while ((rc = git_branch_next(&ref, &kind, iter)) == 0) {
        const char *branch = NULL;
        if ((rc = git_branch_name(&branch, ref)) < 0) break;
        int active = kind == GIT_BRANCH_LOCAL ? git_branch_is_head(ref) : 0;
        if (active < 0) { rc = active; break; }
        // origin/HEAD is a symbolic alias, not a branch to track.
        if (git_reference_type(ref) == GIT_REFERENCE_DIRECT) {
            int n = snprintf(out + used, cap - used, "%s%s%s\n", active ? "* " : "  ",
                             kind == GIT_BRANCH_REMOTE ? "remotes/" : "", branch);
            if (n < 0 || (size_t)n >= cap - used) {
                snprintf(out, cap, "分支过多，无法完整列出");
                rc = -1;
                break;
            }
            used += (size_t)n;
        }
        git_reference_free(ref);
        ref = NULL;
    }
    git_reference_free(ref);
    git_branch_iterator_free(iter);
    return rc == GIT_ITEROVER ? 0 : rc;
}

// Reserve HEAD before touching the index. A stale HEAD.lock must not leave
// the user on the old branch with the new branch's files.
static int switch_to(git_repository *repo, git_reference *branch, char *out, size_t cap) {
    git_checkout_options opts = GIT_CHECKOUT_OPTIONS_INIT;
    opts.checkout_strategy = GIT_CHECKOUT_SAFE | GIT_CHECKOUT_DONT_OVERWRITE_IGNORED;
    git_commit *commit = NULL;
    git_transaction *txn = NULL;
    int rc = git_branch_is_head(branch);
    if (rc) return rc > 0 ? 0 : rc;
    rc = git_branch_is_checked_out(branch);
    if (rc < 0) return rc;
    if (rc) {
        snprintf(out, cap, "该分支已在其他工作区检出");
        return -1;
    }
    if ((rc = git_commit_lookup(&commit, repo, git_reference_target(branch))) < 0) goto done;
    if ((rc = git_transaction_new(&txn, repo)) < 0) goto done;
    if ((rc = git_transaction_lock_ref(txn, "HEAD")) < 0) goto done;
    if ((rc = git_transaction_set_symbolic_target(txn, "HEAD", git_reference_name(branch),
                                                   NULL, "checkout: switch branch")) < 0) goto done;
    rc = git_checkout_tree(repo, (git_object *)commit, &opts);
    if (rc == GIT_ECONFLICT)
        snprintf(out, cap, "本地修改会被覆盖，请先提交或储藏更改");
    if (rc < 0) goto done;
    rc = git_transaction_commit(txn);
    if (rc < 0) snprintf(out, cap, "已检出文件，但更新 HEAD 失败，请检查仓库状态");
done:
    git_transaction_free(txn);
    git_commit_free(commit);
    return rc;
}

int sg_branches(git_repository *repo, const char *op, const char *arg,
                const char *name, const char *email, char *out, size_t cap) {
    (void)name; (void)email;
    if (!out || !cap) return -1;
    out[0] = 0;
    if (!strcmp(op, "branches")) return list_branches(repo, out, cap);
    if (git_repository_state(repo) != GIT_REPOSITORY_STATE_NONE) {
        snprintf(out, cap, "请先完成或中止当前 Git 操作");
        return -1;
    }
    int tracking = !strcmp(op, "track");
    const char *local = tracking ? strchr(arg, '/') : arg;
    if (tracking && local) ++local;
    int valid = 0;
    if (!local || !*local || git_branch_name_is_valid(&valid, local) < 0 || !valid) {
        snprintf(out, cap, "分支名无效");
        return -1;
    }
    git_reference *source = NULL, *branch = NULL, *upstream = NULL;
    git_commit *commit = NULL;
    int rc;
    if (tracking || !strcmp(op, "create")) {
        // Creating the unborn HEAD ref directly would make it appear checked
        // out before we have examined any existing, untracked files.
        if (tracking) {
            rc = git_repository_head_unborn(repo);
            if (rc < 0) return rc;
            if (rc) {
                snprintf(out, cap, "请先完成首次提交，或直接克隆远端仓库");
                return -1;
            }
        }
        rc = tracking ? git_branch_lookup(&source, repo, arg, GIT_BRANCH_REMOTE)
                      : git_repository_head(&source, repo);
        if (rc == GIT_EUNBORNBRANCH) snprintf(out, cap, "请先完成首次提交");
        if (rc < 0) goto done;
        if (!git_reference_target(source)) { rc = -1; goto done; }
        if ((rc = git_commit_lookup(&commit, repo, git_reference_target(source))) < 0) goto done;
        if ((rc = git_branch_create(&branch, repo, local, commit, 0)) < 0) goto done;
        if (tracking) {
            rc = git_branch_set_upstream(branch, arg);
            if (!rc) rc = git_branch_upstream(&upstream, branch);
            if (!rc && strcmp(git_reference_name(source), git_reference_name(upstream))) rc = -1;
            if (!rc) rc = switch_to(repo, branch, out, cap);
            if (rc < 0) {
                if (git_branch_delete(branch) < 0)
                    snprintf(out, cap, "切换失败，新建分支 %s 仍保留", local);
                else if (!*out)
                    snprintf(out, cap, "跟踪失败，请检查远端配置和本地修改");
                goto done;
            }
            snprintf(out, cap, "已切换到 %s，跟踪 %s\n", local, arg);
        } else snprintf(out, cap, "已创建分支 %s\n", local);
    } else {
        if ((rc = git_branch_lookup(&branch, repo, local, GIT_BRANCH_LOCAL)) < 0) goto done;
        if (!git_reference_target(branch)) {
            snprintf(out, cap, "不支持操作符号引用");
            rc = -1;
            goto done;
        }
        if (!strcmp(op, "switch")) {
            rc = switch_to(repo, branch, out, cap);
            if (!rc) snprintf(out, cap, "已切换到 %s\n", local);
        } else if (!strcmp(op, "delete")) {
            rc = git_branch_is_checked_out(branch);
            if (rc < 0) goto done;
            if (rc) {
                snprintf(out, cap, "不能删除正在使用的分支");
                rc = -1;
                goto done;
            }
            if ((rc = git_repository_head(&source, repo)) < 0) goto done;
            const git_oid *head = git_reference_target(source), *tip = git_reference_target(branch);
            if (!git_oid_equal(head, tip)) {
                rc = git_graph_descendant_of(repo, head, tip);
                if (rc < 0) goto done;
                if (!rc) {
                    snprintf(out, cap, "分支含有尚未合入当前分支的提交，已保留");
                    rc = -1;
                    goto done;
                }
            }
            rc = git_branch_delete(branch);
            if (!rc) snprintf(out, cap, "已删除本地分支 %s\n", local);
        } else rc = -1;
    }
done:
    git_commit_free(commit);
    git_reference_free(upstream);
    git_reference_free(branch);
    git_reference_free(source);
    return rc;
}
#endif
