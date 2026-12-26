#pragma once
#include "Frontend.h"
#if defined(__APPLE__)
int sg_node_host(const char *script, const char *directory);
#endif
#include <stdint.h>
#include <stddef.h>
unsigned long long sg_runtime_begin(void);
int sg_toolchain_root(const char *path);
int sg_toolchain_manage(const char *language, const char *operation, const char *archive);
void sg_runtime_cancel(unsigned long long id);
char *sg_runtime_execute(unsigned long long id, const char *request, int seconds);
void sg_runtime_free(char *result);
int sg_git_action(const char *path, const char *op, const char *arg,
                  const char *name, const char *email, char *text, size_t capacity);
int sg_remote(const char *path, const char *op, const char *url, const char *branch,
              const char *token, char *out, size_t cap);
int sg_worktree(const char *repo_path, const char *op, const char *name,
                const char *target_path, const char *branch, const char *base_branch,
                char *out, size_t cap);
int sg_runtime_input(unsigned long long id, const char *text);
char *sg_runtime_poll(unsigned long long id);
char *sg_package_unpack(const char *kind, const char *digest, const void *data, int length);
