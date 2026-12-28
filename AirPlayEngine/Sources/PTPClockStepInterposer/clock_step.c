// SPDX-License-Identifier: MIT

#include <time.h>
#include <unistd.h>
#include <stdatomic.h>

#include "ptp_clock_step_interposer.h"

static _Atomic long ptp_clock_step_calls;

// dyld does not apply an interpose record to the image that declares it, so
// the time() call in here reaches the real one.
static time_t
ptp_clock_step_time(time_t *out)
{
  long n = atomic_fetch_add(&ptp_clock_step_calls, 1);
  time_t now = time(NULL) + (time_t)(n + 1) * PTP_CLOCK_STEP_SECS;

  if (n == 0)
    write(STDERR_FILENO, PTP_CLOCK_STEP_MARKER, sizeof(PTP_CLOCK_STEP_MARKER) - 1);

  if (out)
    *out = now;

  return now;
}

__attribute__((used)) __attribute__((section("__DATA,__interpose")))
static const struct
{
  const void *replacement;
  const void *replacee;
} ptp_clock_step_interpose = { (const void *)&ptp_clock_step_time, (const void *)&time };
