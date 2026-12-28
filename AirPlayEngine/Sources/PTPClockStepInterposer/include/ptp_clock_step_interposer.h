// SPDX-License-Identifier: MIT
//
// Test-only. Loaded into a ptp-helper subprocess through
// DYLD_INSERT_LIBRARIES; makes every time() reading one step later than the
// last.

#ifndef __PTP_CLOCK_STEP_INTERPOSER_H__
#define __PTP_CLOCK_STEP_INTERPOSER_H__

#define PTP_CLOCK_STEP_SECS 3600
#define PTP_CLOCK_STEP_MARKER "ptp-clock-step-interposer: time() is stepping\n"

#endif /* !__PTP_CLOCK_STEP_INTERPOSER_H__ */
