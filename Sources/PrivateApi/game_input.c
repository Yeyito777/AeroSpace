#include <libproc.h>
#include <mach/mach.h>
#include <mach/task_policy.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

// A menu-bar app can get the throttled role even with user-interactive QoS.
// Use the ordinary background UI role. Never request foreground or real time.
bool restoreWindowManagerRole(void) {
    task_category_policy_data_t policy = {0};
    mach_msg_type_number_t count = TASK_CATEGORY_POLICY_COUNT;
    boolean_t getDefault = FALSE;
    if (task_policy_get(mach_task_self(), TASK_CATEGORY_POLICY, (task_policy_t)&policy,
                        &count, &getDefault) != KERN_SUCCESS ||
        getDefault || policy.role != TASK_DARWINBG_APPLICATION) return false;
    policy.role = TASK_BACKGROUND_APPLICATION;
    return task_policy_set(mach_task_self(), TASK_CATEGORY_POLICY,
                           (task_policy_t)&policy, count) == KERN_SUCCESS;
}

// Karabiner's user services are launched as daemons. Game Mode applies an
// external Darwin background flag instead of changing their UI role.
void restoreKarabinerInput(void) {
    static const char core[] = "/Library/Application Support/org.pqrs/Karabiner-Elements/"
                               "Karabiner-Core-Service.app/Contents/MacOS/Karabiner-Core-Service";
    static const char console[] = "/Library/Application Support/org.pqrs/Karabiner-Elements/"
                                  "bin/karabiner_console_user_server";
    uid_t uid = getuid();
    if (uid == 0) return;
    const int darwinBackgroundPriority = 4;
    int bytes = proc_listpids(PROC_UID_ONLY, uid, NULL, 0);
    if (bytes <= 0) return;
    pid_t *pids = malloc(bytes);
    if (!pids) return;
    int used = proc_listpids(PROC_UID_ONLY, uid, pids, bytes);
    for (int i = 0; i < used / (int)sizeof(pid_t); ++i) {
        pid_t pid = pids[i];
        struct proc_taskinfo info;
        char path[PROC_PIDPATHINFO_MAXSIZE];
        if (pid <= 0 || proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, sizeof info) != sizeof info ||
            info.pti_priority != darwinBackgroundPriority || proc_pidpath(pid, path, sizeof path) <= 0) continue;
        if (!strcmp(path, core) || !strcmp(path, console))
            setpriority(PRIO_DARWIN_PROCESS, pid, 0);
    }
    free(pids);
}
