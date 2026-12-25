#pragma once
#include <stdint.h>
#include <stddef.h>
int sg_git_action(const char *path, const char *op, const char *arg,
                  const char *name, const char *email, char *text, size_t capacity);
