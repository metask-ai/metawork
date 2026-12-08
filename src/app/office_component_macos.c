#include <errno.h>
#include <libproc.h>
#include <stdbool.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Darwin permits unlinking a running executable. Ask the kernel for the image
// paths of this user's processes before touching any file in the generation.
// Nothing is retained or logged. An incomplete enumeration defers collection.
bool metawork_office_generation_idle(const char *directory, const char *image_reference) {
    pid_t pids[4096];
    int bytes = proc_listpids(PROC_UID_ONLY, geteuid(), pids, sizeof(pids));
    if (bytes <= 0 || bytes >= (int)sizeof(pids)) return false;
    size_t length = strlen(directory);
    bool unlinked_image = false;
    for (size_t i = 0; i < (size_t)bytes / sizeof(pid_t); ++i) {
        char image[PROC_PIDPATHINFO_MAXSIZE];
        if (proc_pidpath(pids[i], image, sizeof(image)) <= 0) {
            if (errno == ESRCH) continue;
            if (errno == ENOENT) {
                unlinked_image = true;
                continue;
            }
            return false;
        }
        if (strncmp(image, directory, length) == 0 && image[length] == '/') return false;
    }
    if (!unlinked_image) return true;
    // A different process can outlive its unlinked executable. Check references
    // to this generation's verified Mach-O vnode, even after its original name
    // was removed during a repair. A failed query defers collection.
    struct stat st;
    if (lstat(image_reference, &st) || !S_ISREG(st.st_mode)) return false;
    pid_t holder;
    return proc_listpidspath(PROC_UID_ONLY, geteuid(), image_reference, 0, &holder, sizeof(holder)) == 0;
}
