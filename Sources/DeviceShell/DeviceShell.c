#include "DeviceShell.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>
#include <util.h>

// Use the host's normal process permissions. No credentials or relay settings
// are inherited. A denied spawn is returned to the caller as an error.
int sg_spawn(const char *bash, const char *path, const char *runtime, const char *cwd, const char *command,
             int tty, int *input, int *output, int *pid, const char **stage) {
    int fd[4] = {-1, -1, -1, -1}; // child stdin, parent stdin, parent stdout, child stdout
    posix_spawn_file_actions_t actions = NULL;
    posix_spawnattr_t attrs = NULL;
    char *envPath = NULL, *home = NULL, *temp = NULL;
    char *helpers = NULL, *templates = NULL, *term = NULL, *cert = NULL, *shell = NULL;
    int error = 0;
    *stage = tty ? "openpty" : "pipe";
    if (tty) {
        struct winsize size = {.ws_row=32, .ws_col=100};
        if (openpty(&fd[2], &fd[0], NULL, NULL, &size) < 0) { error=errno; goto done; }
        *stage = "dup";
        if ((fd[1]=dup(fd[2])) < 0 || (fd[3]=dup(fd[0])) < 0) { error=errno; goto done; }
    } else if (pipe(fd) || pipe(fd+2)) { error=errno; goto done; }
    // A command may exit before the user approves a pending stdin write.
#ifdef F_SETNOSIGPIPE
    *stage = "fcntl(F_SETNOSIGPIPE)";
    if (!tty && fcntl(fd[1], F_SETNOSIGPIPE, 1) == -1) { error=errno; goto done; }
#endif
    *stage = "environment";
    if (asprintf(&envPath, "PATH=%s", path) < 0 ||
        asprintf(&home, "HOME=%s", getenv("HOME") ?: cwd) < 0 ||
        asprintf(&temp, "TMPDIR=%s", getenv("TMPDIR") ?: "/tmp") < 0) { error=ENOMEM; goto done; }
    if (*runtime && (asprintf(&helpers, "GIT_EXEC_PATH=%s/bin", runtime) < 0 ||
                     asprintf(&templates, "GIT_TEMPLATE_DIR=%s/templates", runtime) < 0 ||
                     asprintf(&term, "TERMINFO=%s/terminfo", runtime) < 0 ||
                     asprintf(&cert, "GIT_SSL_CAINFO=%s/cacert.pem", runtime) < 0 ||
                     asprintf(&shell, "SHELL=%s", bash) < 0)) { error=ENOMEM; goto done; }
    char *env[] = {envPath, home, temp, "LANG=en_US.UTF-8", "GIT_PAGER=cat",
                   "GIT_TERMINAL_PROMPT=0", "TERM=xterm-256color",
                   helpers, templates, term, cert, shell, NULL};
    char *argv[] = {(char *)bash,"--noprofile","--norc","-c",
        "cd -- \"$1\" || exit 125\nexec \"$0\" --noprofile --norc -c \"$2\"",
        (char *)bash, (char *)cwd, (char *)command, NULL};
#define CHECK(fn, ...) do { *stage = #fn; if ((error=fn(__VA_ARGS__)) != 0) goto done; } while (0)
    CHECK(posix_spawnattr_init, &attrs);
    CHECK(posix_spawnattr_setflags, &attrs, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT);
    CHECK(posix_spawnattr_setpgroup, &attrs, 0);
    CHECK(posix_spawn_file_actions_init, &actions);
    CHECK(posix_spawn_file_actions_adddup2, &actions, fd[0], STDIN_FILENO);
    CHECK(posix_spawn_file_actions_adddup2, &actions, fd[3], STDOUT_FILENO);
    CHECK(posix_spawn_file_actions_adddup2, &actions, fd[3], STDERR_FILENO);
    CHECK(posix_spawn, pid, bash, &actions, &attrs, argv, env);
    *input=fd[1]; *output=fd[2];
    fd[1]=fd[2]=-1;
done:
    for (int i=0; i<4; i++) if (fd[i]>=0) close(fd[i]);
    if (actions) posix_spawn_file_actions_destroy(&actions);
    if (attrs) posix_spawnattr_destroy(&attrs);
    free(envPath); free(home); free(temp);
    free(helpers); free(templates); free(term); free(cert); free(shell);
    return error;
}

int sg_wait(int pid) {
    int status;
    while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) return -1;
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

void sg_stop(int pid) {
    if (pid > 0) kill(-pid, SIGKILL);
}
