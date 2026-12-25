#pragma once
#include <stdint.h>
int sg_spawn(const char *bash, const char *path, const char *runtime, const char *cwd, const char *command,
             int tty, int *input, int *output, int *pid);
int sg_wait(int pid);
void sg_stop(int pid);
