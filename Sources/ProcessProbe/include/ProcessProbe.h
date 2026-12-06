#ifndef MACPULSE_PROCESS_PROBE_H
#define MACPULSE_PROCESS_PROBE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

typedef struct {
    uint64_t start_sec;
    uint64_t start_usec;
    uint64_t resident;
    uint32_t uid;
    char name[32];
} MPProcess;

typedef struct {
    uint64_t cpu_ticks;
    uint64_t start_abstime;
    uint64_t energy_nj;
    bool has_energy;
} MPUsage;

typedef void (*MPStringVisitor)(const char *, void *);

pid_t *mp_pids(bool own_only, size_t *count);
bool mp_process(pid_t pid, MPProcess *result);
bool mp_usage(pid_t pid, bool own, MPUsage *result);
void mp_arguments(pid_t pid, MPStringVisitor visit, void *context);
void mp_file_paths(pid_t pid, MPStringVisitor visit, void *context);

#endif
