#pragma once
#include <stdint.h>
#include <stddef.h>

// External calls are serialized. A handle owns its PTY until sg_linux_close.
// Negative return values are errors. Status -1 means the guest is still running.
typedef struct sg_linux sg_linux;
int sg_debian_install(const char *seed, const char *empty_directory);
int sg_linux_open(const char *root, const char *workspace, const char *cwd,
                  const char *command, const char *socket_prefix, int mode, sg_linux **result);
enum { SG_LINUX_MODEL = 0, SG_LINUX_RESTRICTED = 1, SG_LINUX_USER = 2 };
void sg_linux_resize(sg_linux *session, uint16_t columns, uint16_t rows);
int sg_linux_write(sg_linux *session, const void *data, size_t length);
int sg_linux_read(sg_linux *session, void *data, size_t capacity,
                  int *status, int *waiting, int *truncated);
void sg_linux_close(sg_linux *session);
int sg_linux_ports(sg_linux *session, uint16_t *ports, size_t capacity);
