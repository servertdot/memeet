#include "memeet_bridge.h"
#include <dispatch/dispatch.h>
#include <sys/sysctl.h>

static void memeet_gcd_parallel_for(void *user, size_t n, tinyasr_task task, void *ctx) {
    (void)user;
    dispatch_apply_f(n, DISPATCH_APPLY_AUTO, ctx, task);
}

static uint32_t detect_perf_cores(void) {
    uint32_t cores = 0;
    size_t size = sizeof(cores);
    if (sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, NULL, 0) == 0 && cores > 0) {
        return cores;
    }
    if (sysctlbyname("hw.physicalcpu", &cores, &size, NULL, 0) == 0 && cores > 0) {
        return cores;
    }
    return 4;
}

uint32_t memeet_tinyasr_enable_gcd(tinyasr_models *m, uint32_t threads) {
    if (!m) {
        return 0;
    }
    uint32_t count = threads > 0 ? threads : detect_perf_cores();
    if (count > 8) {
        count = 8;
    }
    tinyasr_set_parallel_for(m, memeet_gcd_parallel_for, NULL, count);
    return count;
}
