#include "CLocalWeb.h"
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <signal.h>
#include <string.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <unistd.h>

static uint64_t process_start(const struct proc_bsdinfo *info) {
    return info->pbi_start_tvsec * 1000000ULL + info->pbi_start_tvusec;
}

int lw_identity(pid_t pid, uint64_t *start, char *path, uint32_t size) {
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) ||
        info.pbi_status == SZOMB || info.pbi_uid != geteuid()) return 0;
    *start = process_start(&info);
    return proc_pidpath(pid, path, size) > 0;
}

static lw_process_state check_missing_process(pid_t pid) {
    return kill(pid, 0) == -1 && errno == ESRCH ? LW_PROCESS_STOPPED : LW_PROCESS_UNKNOWN;
}

lw_process_state lw_check_recorded_process(pid_t pid, uint64_t start, const char *executable) {
    if (pid <= 1) return LW_PROCESS_UNKNOWN;
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info))
        return check_missing_process(pid);
    if (info.pbi_status == SZOMB || process_start(&info) != start) return LW_PROCESS_STOPPED;
    char path[LW_MAX_PROCESS_PATH] = {0};
    if (proc_pidpath(pid, path, sizeof(path)) <= 0 || memchr(path, '\0', sizeof(path)) == NULL)
        return check_missing_process(pid);
    if (strcmp(path, executable) != 0) return LW_PROCESS_STOPPED;
    return info.pbi_uid == geteuid() ? LW_PROCESS_RUNNING : LW_PROCESS_UNKNOWN;
}

// EOF means the caller died before it could publish the identity.
pid_t lw_spawn(const char *path, char *const argv[], char *const envp[],
               const char *directory, int output, int *gate) {
    int fds[2];
    if (pipe(fds) < 0) return -1;
    if (fcntl(fds[1], F_SETFD, FD_CLOEXEC) < 0) {
        close(fds[0]);
        close(fds[1]);
        return -1;
    }
    pid_t pid = fork();
    if (pid == 0) {
        close(fds[1]);
        char token;
        ssize_t n;
        do { n = read(fds[0], &token, 1); } while (n < 0 && errno == EINTR);
        if (n != 1) _exit(125);
        close(fds[0]);
        // A Swift executor thread can have signals masked. The service must
        // receive its own lifecycle signals after exec.
        sigset_t unblocked;
        if (sigemptyset(&unblocked) < 0 || sigprocmask(SIG_SETMASK, &unblocked, NULL) < 0)
            _exit(126);
        int input = open("/dev/null", O_RDONLY);
        if (input < 0 || dup2(input, STDIN_FILENO) < 0 ||
            dup2(output, STDOUT_FILENO) < 0 || dup2(output, STDERR_FILENO) < 0 ||
            setsid() < 0 || chdir(directory) < 0) _exit(126);
        close(input);
        if (output > STDERR_FILENO) close(output);
        execve(path, argv, envp);
        _exit(127);
    }
    close(fds[0]);
    if (pid < 0) close(fds[1]);
    else *gate = fds[1];
    return pid;
}
