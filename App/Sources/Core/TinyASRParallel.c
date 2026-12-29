#include "TinyASRParallel.h"
#include <dispatch/dispatch.h>
#include <sys/sysctl.h>

uint32_t td_performance_core_count(void) {
    int32_t perfCores = 0;
    size_t size = sizeof(perfCores);
    if (sysctlbyname("hw.perflevel0.physicalcpu", &perfCores, &size, NULL, 0) == 0 && perfCores > 0) {
        return (uint32_t)perfCores;
    }
    int32_t totalCores = 0;
    size = sizeof(totalCores);
    if (sysctlbyname("hw.physicalcpu", &totalCores, &size, NULL, 0) == 0 && totalCores > 0) {
        return (uint32_t)totalCores;
    }
    return 2;
}

static void td_gcd_asr_parallel_for(void *user, size_t n, tinyasr_task task, void *ctx) {
    (void)user;
    dispatch_apply_f(n, DISPATCH_APPLY_AUTO, ctx, task);
}

static void td_gcd_lid_parallel_for(void *user, size_t n, tinylid_task task, void *ctx) {
    (void)user;
    dispatch_apply_f(n, DISPATCH_APPLY_AUTO, ctx, task);
}

void td_tinyasr_configure_gcd(tinyasr_models *m) {
    if (m == NULL) return;
    uint32_t cores = td_performance_core_count();
    tinyasr_set_parallel_for(m, td_gcd_asr_parallel_for, NULL, cores);
}

void td_tinylid_configure_gcd(TinylidModel *m) {
    if (m == NULL) return;
    uint32_t cores = td_performance_core_count();
    tinylid_set_parallel_for(m, td_gcd_lid_parallel_for, NULL, cores);
}
