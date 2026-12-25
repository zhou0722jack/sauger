#pragma once
// Returned strings must be released with sg_runtime_free.
char *sg_frontend_build(const char *request);
char *sg_frontend_compiler(void);
