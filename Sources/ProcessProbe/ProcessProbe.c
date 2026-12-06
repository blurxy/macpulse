#include "ProcessProbe.h"
#include <libproc.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc_info.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <unistd.h>

pid_t *mp_pids(bool own_only, size_t *count) {
    uint32_t type = own_only ? PROC_UID_ONLY : PROC_ALL_PIDS;
    uint32_t uid = own_only ? getuid() : 0;
    int bytes = proc_listpids(type, uid, NULL, 0);
    *count = 0;
    while (bytes > 0) {
        int capacity = bytes + 64 * sizeof(pid_t);
        pid_t *pids = malloc(capacity);
        if (!pids) return NULL;
        bytes = proc_listpids(type, uid, pids, capacity);
        if (bytes > 0 && bytes < capacity) {
            *count = bytes / sizeof(pid_t);
            return pids;
        }
        free(pids);
    }
    return NULL;
}

bool mp_process(pid_t pid, MPProcess *result) {
    struct proc_taskallinfo info = {0};
    if (proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, sizeof(info)) != sizeof(info)) {
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info.pbsd, sizeof(info.pbsd)) != sizeof(info.pbsd)) {
            return false;
        }
    }
    result->start_sec = info.pbsd.pbi_start_tvsec;
    result->start_usec = info.pbsd.pbi_start_tvusec;
    result->resident = info.ptinfo.pti_resident_size;
    result->uid = info.pbsd.pbi_uid;
    const char *name = info.pbsd.pbi_name[0] ? info.pbsd.pbi_name : info.pbsd.pbi_comm;
    strlcpy(result->name, name, sizeof(result->name));
    return true;
}

bool mp_usage(pid_t pid, bool own, MPUsage *result) {
    struct rusage_info_v6 usage = {0};
    bool latest = proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)&usage) == 0;
    if (!latest && proc_pid_rusage(pid, RUSAGE_INFO_V2, (rusage_info_t *)&usage) != 0) {
        return false;
    }
    result->cpu_ticks = usage.ri_user_time + usage.ri_system_time;
    result->start_abstime = usage.ri_proc_start_abstime;
    result->has_energy = own && latest;
    result->energy_nj = usage.ri_energy_nj;
    return true;
}

void mp_arguments(pid_t pid, MPStringVisitor visit, void *context) {
    int mib[] = { CTL_KERN, KERN_PROCARGS2, pid };
    size_t length = 0;
    if (sysctl(mib, 3, NULL, &length, NULL, 0) != 0 || length <= sizeof(int)) return;
    char *buffer = malloc(length);
    if (!buffer) return;
    if (sysctl(mib, 3, buffer, &length, NULL, 0) != 0 || length <= sizeof(int)) {
        free(buffer);
        return;
    }

    int argc;
    memcpy(&argc, buffer, sizeof(argc));
    char *cursor = buffer + sizeof(argc);
    const char *end = buffer + length;
    // Skip the exec path and its padding. Read only argc entries, never the environment.
    while (cursor < end && *cursor) cursor++;
    while (cursor < end && !*cursor) cursor++;
    for (int i = 0; i < argc && cursor < end; i++) {
        char *terminator = memchr(cursor, 0, end - cursor);
        if (!terminator) break;
        visit(cursor, context);
        cursor = terminator + 1;
    }
    free(buffer);
}

void mp_file_paths(pid_t pid, MPStringVisitor visit, void *context) {
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (bytes > 0) {
        int capacity = bytes + 32 * sizeof(struct proc_fdinfo);
        struct proc_fdinfo *fds = malloc(capacity);
        if (fds) {
            bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, capacity);
            int count = bytes / sizeof(struct proc_fdinfo);
            for (int index = 0; index < count; index++) {
                if (fds[index].proc_fdtype != PROX_FDTYPE_VNODE) continue;
                struct vnode_fdinfowithpath file = {0};
                int result = proc_pidfdinfo(pid, fds[index].proc_fd, PROC_PIDFDVNODEPATHINFO,
                                            &file, sizeof(file));
                if (result == sizeof(file) && file.pvip.vip_path[0]) visit(file.pvip.vip_path, context);
            }
            free(fds);
        }
    }

    uint64_t address = 0;
    struct proc_regionwithpathinfo region = {0};
    while (proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, sizeof(region)) == sizeof(region)) {
        if (region.prp_vip.vip_path[0]) visit(region.prp_vip.vip_path, context);
        uint64_t next = region.prp_prinfo.pri_address + region.prp_prinfo.pri_size;
        if (next <= address) break;
        address = next;
    }
}
