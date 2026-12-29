#ifndef TINYASR_PARALLEL_H
#define TINYASR_PARALLEL_H

#include <stdint.h>
#include "tinyasr.h"
#include "tinylid.h"

#ifdef __cplusplus
extern "C" {
#endif

uint32_t td_performance_core_count(void);
void td_tinyasr_configure_gcd(tinyasr_models *m);
void td_tinylid_configure_gcd(TinylidModel *m);

#ifdef __cplusplus
}
#endif

#endif
