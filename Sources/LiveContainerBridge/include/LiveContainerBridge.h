/*
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Host-side dynamic bridge for Sauger LiveProcess (Phase 0–3).
 * Uses strictly pure C types so this header can be safely mirrored into
 * DeviceShell.h (which is imported by pure C sources as well as Swift).
 * Returned UTF-8 JSON strings are malloc-allocated and must be freed by caller.
 */

#pragma once

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*sg_guest_exit_callback_t)(const char *session_id,
                                         int exit_code,
                                         const char *reason,
                                         void *context);

char *sg_liveprocess_probe_json(void);
char *sg_liveprocess_ping_json(void);

char *sg_guest_launch_json(const char *request_json,
                           sg_guest_exit_callback_t exit_cb,
                           void *exit_ctx);

/* Returns a +1 retained UIViewController* as an opaque void* (or NULL).
 * Caller must release via Unmanaged<UIViewController>.fromOpaque(ptr).takeRetainedValue()
 * or CFRelease(ptr). */
void *sg_guest_copy_scene_view_controller(const char *session_id);

int sg_guest_set_foreground(const char *session_id, int foreground);
void sg_guest_terminate(const char *session_id);
int sg_guest_is_running(const char *session_id);

/* Stage 4: Dynamic native compiler dylib loader & invocation bridge.
 * Returns 1 on success, 0 on failure (writing malloc-allocated UTF-8 message to *error_out). */
int sg_dynamic_compiler_load_json(const char *dylib_paths_json, char **error_out);
int sg_dynamic_compiler_is_loaded(void);
char *sg_dynamic_compiler_step(const char *request_json);

#ifdef __cplusplus
}
#endif
