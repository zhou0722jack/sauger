#pragma once
#include "Frontend.h"
#include "SaugerLinux.h"
#if defined(__APPLE__) && !defined(SAUGER_LITE)
int sg_node_host(const char *script, const char *directory);
#endif
#include <stdint.h>
#include <stddef.h>
unsigned long long sg_runtime_begin(void);
int sg_toolchain_root(const char *path);
int sg_toolchain_manage(const char *language, const char *operation, const char *archive);
int sg_component_runtimes_sync(const char *manifest_json);
void sg_runtime_cancel(unsigned long long id);
char *sg_runtime_execute(unsigned long long id, const char *request, int seconds);
char *sg_mcp_wasi_call(const char *request_json);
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
#if defined(SAUGER_LIVE_PROCESS) && SAUGER_LIVE_PROCESS
#ifndef SG_LIVEPROCESS_BRIDGE_DECLS
#define SG_LIVEPROCESS_BRIDGE_DECLS
typedef void (*sg_guest_exit_callback_t)(const char *session_id,
                                         int exit_code,
                                         const char *reason,
                                         void *context);
char *sg_liveprocess_probe_json(void);
char *sg_liveprocess_ping_json(void);
char *sg_guest_launch_json(const char *request_json,
                           sg_guest_exit_callback_t exit_cb,
                           void *exit_ctx);
void *sg_guest_copy_scene_view_controller(const char *session_id);
int sg_guest_set_foreground(const char *session_id, int foreground);
void sg_guest_terminate(const char *session_id);
int sg_guest_is_running(const char *session_id);
int sg_dynamic_compiler_load_json(const char *dylib_paths_json, char **error_out);
int sg_dynamic_compiler_is_loaded(void);
char *sg_dynamic_compiler_step(const char *request_json);
#endif
#endif
