#include <errno.h>
#include <libproc.h>
#include <stdbool.h>
#include <string.h>
#include <unistd.h>

// Darwin permits unlinking a running executable. Ask the kernel for the image
// paths of this user's processes before touching any file in the generation.
// Nothing is retained or logged. An incomplete enumeration defers collection.
bool metawork_office_generation_idle(const char *directory) {
    pid_t pids[4096];
    int bytes = proc_listpids(PROC_UID_ONLY, geteuid(), pids, sizeof(pids));
    if (bytes <= 0 || bytes >= (int)sizeof(pids)) return false;
    size_t length = strlen(directory);
    for (size_t i = 0; i < (size_t)bytes / sizeof(pid_t); ++i) {
        char image[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath(pids[i], image, sizeof(image)) <= 0) {
            if (errno == ESRCH) continue;
            return false;
        }
        if (strncmp(image, directory, length) == 0 && image[length] == '/') return false;
    }
    return true;
}
