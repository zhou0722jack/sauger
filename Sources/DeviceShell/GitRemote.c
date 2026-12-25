#include "DeviceShell.h"

#ifdef SAUGER_NATIVE_GIT
#include <git2.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>

typedef struct {
    const char *url, *token;
    int credential_sent, rejected;
} GitHubTransfer;

/* Keep the authentication boundary independent of caller-side URL parsing. */
static int github_url(const char *url) {
    static const char prefix[] = "https://github.com/";
    static const char chars[] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.";
    if (!url || strncmp(url, prefix, sizeof(prefix)-1)) return 0;
    const char *owner = url + sizeof(prefix)-1;
    size_t n = strspn(owner, chars);
    if (!n || n > 39 || owner[n] != '/' || owner[0] == '-' || owner[n-1] == '-' ||
        memchr(owner, '.', n) || memchr(owner, '_', n)) return 0;
    const char *slug = owner + n + 1;
    n = strspn(slug, chars);
    if (!n || n > 104 || slug[n]) return 0;
    if (n >= 4 && !strcmp(slug+n-4, ".git")) n -= 4;
    return n && n <= 100 && strspn(slug, ".") < n;
}

static int credentials(git_credential **out, const char *url, const char *user,
                       unsigned int allowed, void *data) {
    GitHubTransfer *tx = data;
    if (!url || strcmp(url, tx->url) || user || !tx->token[0] || tx->credential_sent ||
        !(allowed & GIT_CREDENTIAL_USERPASS_PLAINTEXT))
        return GIT_EAUTH;
    tx->credential_sent = 1;
    return git_credential_userpass_plaintext_new(out, "x-access-token", tx->token);
}

/* A push can complete at the transport level but fail for a protected ref. */
static int push_status(const char *ref, const char *status, void *data) {
    (void)ref;
    if (status) ((GitHubTransfer *)data)->rejected = 1;
    return 0;
}

/* Never consult pushurl, URL rewrites or refspecs from an imported project.
 * Only a fresh clone or set-origin may persist a new named remote. */
static int make_remote(git_remote **remote, git_repository *repo, const char *name,
                       const char *url, void *payload) {
    GitHubTransfer *tx = payload;
    if (!url || strcmp(url, tx->url)) return GIT_EINVALID;
    git_remote_create_options opts = GIT_REMOTE_CREATE_OPTIONS_INIT;
    opts.repository = repo;
    opts.name = name;
    opts.flags = GIT_REMOTE_CREATE_SKIP_INSTEADOF;
    opts.fetchspec = "+refs/heads/*:refs/remotes/origin/*";
    return git_remote_create_with_opts(remote, url, &opts);
}

static int matches_origin(const char *origin, const char *url) {
    if (!github_url(origin)) return 0;
    if (!strcmp(origin, url)) return 1;
    size_t n = strlen(origin);
    return !strncmp(origin, url, n) && !strcmp(url+n, ".git");
}

/* Checking only the local tracking ref could fast-forward to a stale tip
 * after the branch has been deleted or the origin URL has been changed. */
static int verified_tip(git_repository *repo, git_remote *remote, const char *branch) {
    char tracking[1024];
    git_oid tip;
    const git_remote_head **refs;
    size_t count;
    snprintf(tracking, sizeof(tracking), "refs/remotes/origin/%s", branch);
    if (git_reference_name_to_id(&tip, repo, tracking) ||
        git_remote_ls(&refs, &count, remote)) return 0;
    for (size_t i = 0; i < count; i++) {
        if (!strncmp(refs[i]->name, "refs/heads/", 11) &&
            !strcmp(refs[i]->name + 11, branch))
            return git_oid_equal(&refs[i]->oid, &tip);
    }
    return 0;
}

int sg_remote(const char *path, const char *op, const char *url, const char *branch,
              const char *token, char *out, size_t cap) {
    git_repository *repo = NULL;
    git_remote *remote = NULL;
    git_config *config = NULL;
    git_reference *head = NULL;
    git_buf origin = GIT_BUF_INIT;
    GitHubTransfer tx = {url, token ? token : "", 0, 0};
    git_fetch_options fetch = GIT_FETCH_OPTIONS_INIT;
    int rc = -1, valid = 0;
    if (!out || !cap || !path || !op || !branch) return -1;
    out[0] = 0;
    if (git_libgit2_init() < 0) return -1;
#define FAIL(reason) do { snprintf(out, cap, "%s", reason); rc = -1; goto done; } while (0)
    int clone = !strcmp(op, "clone"), push = !strcmp(op, "push");
    int read_url = !strcmp(op, "origin"), write_url = !strcmp(op, "set-origin");
    if (!clone && !push && !read_url && !write_url && strcmp(op, "fetch"))
        FAIL("不支持该远程操作");
    if (!read_url && !github_url(url)) FAIL("请使用 GitHub HTTPS 仓库地址");
    if (*branch && (strlen(branch) > 960 || git_branch_name_is_valid(&valid, branch) || !valid))
        FAIL("分支名无效");

    if (!clone) {
        if (git_repository_open_ext(&repo, path, GIT_REPOSITORY_OPEN_NO_SEARCH, NULL) ||
            git_repository_config_snapshot(&config, repo))
            FAIL("无法打开此 Git 项目");
        int found = git_config_get_string_buf(&origin, config, "remote.origin.url");
        if (write_url) {
            if (found == GIT_ENOTFOUND)
                rc = make_remote(&remote, repo, "origin", url, &tx);
            else if (!found)
                rc = git_remote_set_url(repo, "origin", url);
            if (rc) FAIL("写入 origin 失败，请检查项目配置");
            snprintf(out, cap, "已设置 origin · %s", url);
            goto done;
        }
        if (found) FAIL("请先设置 origin");
        if (read_url) {
            if (!github_url(origin.ptr) || origin.size >= cap)
                FAIL("当前 origin 不符合 GitHub HTTPS 地址格式，请重新设置");
            snprintf(out, cap, "%s", origin.ptr);
            rc = 0;
            goto done;
        }
        if (!matches_origin(origin.ptr, url)) FAIL("仓库地址与 origin 不一致，请重新确认");
        if (make_remote(&remote, repo, NULL, url, &tx)) FAIL("无法准备 GitHub 连接");
    }

    if (!(git_libgit2_features() & GIT_FEATURE_HTTPS)) FAIL("当前 Git 库缺少 HTTPS 支持");
    fetch.callbacks.credentials = credentials;
    fetch.callbacks.payload = &tx;
    fetch.follow_redirects = GIT_REMOTE_REDIRECT_NONE;
    fetch.proxy_opts.type = GIT_PROXY_NONE;
    fetch.prune = GIT_FETCH_NO_PRUNE;
    if (clone) {
        struct stat st;
#ifdef _WIN32
        int exists = stat(path, &st);
#else
        int exists = lstat(path, &st);
#endif
        if (!exists || errno != ENOENT) FAIL("克隆目标已存在或不可用");
        git_clone_options opts = GIT_CLONE_OPTIONS_INIT;
        opts.local = GIT_CLONE_NO_LOCAL;
        opts.remote_cb = make_remote;
        opts.remote_cb_payload = &tx;
        opts.checkout_branch = *branch ? branch : NULL;
        opts.fetch_opts = fetch;
        rc = git_clone(&repo, url, path, &opts);
        if (!rc) snprintf(out, cap, "已克隆 %s", url);
    } else if (push) {
        if (git_repository_state(repo) != GIT_REPOSITORY_STATE_NONE ||
            git_repository_head_detached(repo) || git_repository_head(&head, repo) ||
            !git_reference_is_branch(head))
            FAIL("请先完成合并或变基，并切换到有提交的本地分支");
        const char *ref = git_reference_name(head);
        if (*branch && strcmp(ref + 11, branch)) FAIL("只能推送当前分支到同名分支");
        if (strlen(ref) > 990) FAIL("分支名过长");
        if (!tx.token[0]) FAIL("推送前请先登录 GitHub");
        char spec[2048], *one = spec;
        snprintf(spec, sizeof(spec), "%s:%s", ref, ref);
        git_strarray specs = {&one, 1};
        git_push_options opts = GIT_PUSH_OPTIONS_INIT;
        opts.callbacks = fetch.callbacks;
        opts.callbacks.push_update_reference = push_status;
        opts.follow_redirects = GIT_REMOTE_REDIRECT_NONE;
        opts.proxy_opts.type = GIT_PROXY_NONE;
        opts.pb_parallelism = 1;
        rc = git_remote_push(remote, &specs, &opts);
        if (tx.rejected) FAIL("GitHub 拒绝更新分支，请检查分支保护规则和写入权限");
        if (!rc) snprintf(out, cap, "已推送至 origin/%s", ref + 11);
    } else {
        rc = git_remote_fetch(remote, NULL, &fetch, "fetch origin");
        if (!rc && *branch && !verified_tip(repo, remote, branch))
            FAIL("远端分支不存在或跟踪引用未更新，已停止拉取");
        if (!rc) snprintf(out, cap, "已获取 origin 最新分支");
    }
    /* Never return server-supplied strings, credentials or arbitrary config. */
    if (rc == GIT_ENONFASTFORWARD) FAIL("远端有不同的提交，请先获取并合并或变基");
    if (rc == GIT_EAUTH) FAIL("GitHub 验证失败，请检查仓库、令牌及授权范围");
    if (rc == GIT_ECERTIFICATE) FAIL("GitHub HTTPS 证书验证失败");
    if (rc) {
        snprintf(out, cap, "GitHub 操作失败（%d），请检查网络、仓库、分支和访问权限", rc);
        rc = -1;
    }
done:
    git_buf_dispose(&origin);
    git_reference_free(head);
    git_config_free(config);
    git_remote_free(remote);
    git_repository_free(repo);
    git_libgit2_shutdown();
    return rc;
#undef FAIL
}
#endif
