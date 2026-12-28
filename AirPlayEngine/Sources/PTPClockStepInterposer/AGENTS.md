# PTPClockStepInterposer

## Purpose

A test-only dylib that steps the wall clock inside a `ptp-helper` subprocess.

## Rules

- Never a dependency of any target: linked in, it would interpose its host.
- Never shipped; it exists as a product only so SwiftPM emits a dylib.
- The marker line on stderr is how a test proves the dylib took effect; without it a pass means nothing.

## Map

- `clock_step.c` → the `time()` replacement and its interpose record.
