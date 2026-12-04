#include <errno.h>
#include <libproc.h>
#include <stdbool.h>
#include <sys/proc.h>
#include <unistd.h>

// Closing the child's last pipe wakes the reader before wait() can collect
// the status. Darwin accepts kill() during this interval, even for zombies.
bool metawork_execution_child_exiting(pid_t pid) {
    struct proc_bsdshortinfo info;
    int bytes = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof(info));
    if (bytes != sizeof(info)) return bytes <= 0 && errno == ESRCH;
    return info.pbsi_ppid != (uint32_t)getpid() || info.pbsi_status == SZOMB ||
           (info.pbsi_flags & PROC_FLAG_INEXIT) != 0;
}
