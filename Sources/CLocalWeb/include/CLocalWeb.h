#include <stdint.h>
#include <sys/types.h>
#include <sys/proc_info.h>

enum { LW_MAX_PROCESS_PATH = PROC_PIDPATHINFO_MAXSIZE };

int lw_identity(pid_t pid, uint64_t *start, char *path, uint32_t size);
typedef enum {
    LW_PROCESS_STOPPED, LW_PROCESS_RUNNING, LW_PROCESS_UNKNOWN
} lw_process_state;
lw_process_state lw_check_recorded_process(pid_t pid, uint64_t start, const char *executable);
pid_t lw_spawn(const char *path, char *const argv[], char *const envp[],
               const char *directory, int output, int *gate);
