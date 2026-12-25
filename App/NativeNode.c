#include <stdlib.h>
#include <string.h>
#include <NodeMobile/NodeMobile.h>

// node_start requires contiguous, mutable argv storage and may be entered
// only once. All subsequent runs use worker threads in that same runtime.
int sg_node_host(const char *script, const char *directory) {
    const char *options[] = {"node", "--jitless", "--no-addons", "-e", script, directory};
    char *args[7] = {0};
    size_t n = 0;
    for (int i=0; i<6; i++) n += strlen(options[i])+1;
    char *memory = malloc(n);
    if (!memory) return -1;
    char *next = memory;
    for (int i=0; i<6; i++) {
        args[i] = next;
        size_t count = strlen(options[i])+1;
        memcpy(next, options[i], count);
        next += count;
    }
    int code = node_start(6, args);
    free(memory);
    return code;
}
