# U42: process waits never need the shared thread pool

## Problem (observed 2026-12-01)

CI on GitHub has hung in the parallel test pass on every run since 2026-11-03. The runner has 3 cores, so the Swift
cooperative pool has about 3 threads. The watchdog's stacks (run 46706332742) showed all three held by synchronous
waits with no deadline:

- `U39HardeningAcceptanceTests.securityReadPastDeadlineDiscardsItemAndReturnsPromptly` in production
  `ClaudeLogin.read`: `DispatchSemaphore.wait()` for a `Task.detached` running `ProcessRunner.run`, whose poll loop
  (`Task.sleep` every 5 ms) needs a pool thread at every step. With the pool held it never progresses, and its own
  10 s timeout, which runs inside that loop, never fires.
- Two tests in the test fixture `U6cHTTP.stop()` (fixed separately, `cdaa0f4`).

The same semaphore-on-a-task wait is in `BrokerPreflight.runProcess`, `DiscoveryCache` refresh and
`Triggers.pullRequests`. On this Mac it shows as slow, flaky parallel runs: 12 suites fail in every parallel pass and
pass in the serial rerun, which costs about 155 s of a 461 s test step.

## Changes

- `ProcessRunner` has one implementation of the wait (spawn, poll, deadline, TERM then KILL, reap), which sleeps
  the thread it runs on between polls instead of `Task.sleep`.
  - `runBlocking(...)` runs it on the calling thread. It needs no pool thread, and the child is reaped before it
    returns.
  - `run(...) async` runs it on a thread of its own and resumes the caller when it is done; task cancellation sets a
    flag the wait checks where it used to call `Task.checkCancellation()`. Its results, failures and cancellation
    behavior are unchanged.
- `ClaudeLogin.read`, `BrokerPreflight.runProcess` and `Triggers.pullRequests` call `runBlocking` directly. Their
  timeouts, failure values and everything after them are unchanged. The preflight's opencode gate and capacity are
  released only after the probe process is reaped.
- `DiscoveryCache` refresh runs `HarnessDiscovery.discover` (async, several probes at once) through
  `Blocking.run(limit: 60 s, environment:)`: past the limit it keeps the previous probes and their time, and the next
  call tries again. Work that had not started by then never runs; work still running finishes on its own (its
  processes end at their own timeouts) and its result is dropped. Nothing it owns needs cleanup.
- Test seam: with `AGENCIL_TEST_SEAMS=1` and `AGENCIL_TEST_STARVE_POOL=1` in the environment passed to
  `Blocking.run`, the work is not started, exactly as a saturated pool would. macOS adds pool threads when its
  threads block unless the process starts with `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`, so a test cannot saturate the
  pool in-process. Without the test seams the variable is ignored.

## Threat model

- **Who calls:** only the broker's own code; no socket op, ask or repo text reaches `runBlocking`, `Blocking.run`
  or their limits.
- **Fail closed:** every timeout yields the site's existing failure value: no login (the seat runs logged out, never
  with a partial token), a timed-out probe, unchanged discovery state, no pull requests this poll.
- **Processes:** every process is reaped by the code that started it before that code returns, except a discovery
  probe whose refresh was abandoned, which still ends at its own timeout and kills its group.

## Acceptance

- `ProcessAcceptanceTests` pass unchanged (the async `run`).
- `runBlocking` returns the same output as `run` for a command that exits 0, reports `timedOut` and leaves no
  process of the group for a command that sleeps past its timeout, and reports `outputLimit` the same way.
- Called from a plain thread while the calling test holds no pool thread, `ClaudeLogin.secretEnvironment` with a
  security stub returns the token; with a stub that sleeps past the timeout it returns `[:]` within 14 s, and the U39
  test `securityReadPastDeadlineDiscardsItemAndReturnsPromptly` passes unchanged.
- `Blocking.run` returns the value of work that finishes within the limit; returns nil within limit + 1 s for work
  still running at the limit; with the starve seam returns nil within limit + 1 s and the work never runs, even
  after the call returned; `AGENCIL_TEST_STARVE_POOL=1` without `AGENCIL_TEST_SEAMS=1` changes nothing.
- With the starve seam, a forced discovery refresh returns the previous probes unchanged within 62 s.
- Measured, not an automated test: the full gate's parallel pass needs no serial rerun for the suites that hit these
  waits (BrokerAcceptance, U25R2Preflight, U39*, U6*), and `check.sh` reports the new test time.
