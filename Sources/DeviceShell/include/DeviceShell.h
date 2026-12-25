#pragma once
#include <stdint.h>
#include <stddef.h>
int sg_git_report(const char *path, int include_diff, char *text, size_t capacity);
int sg_spawn(const char *bash, const char *path, const char *runtime, const char *cwd, const char *command,
             int tty, int *input, int *output, int *pid, const char **stage);
int sg_wait(int pid);
void sg_stop(int pid);
