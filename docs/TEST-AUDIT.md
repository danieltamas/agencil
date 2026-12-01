# Test suite audit (2026-12-01)

Read-only audit from the logs of today's local runs (Xcode 26.2, 10-core Mac) and the test sources. No test was run
for it. Numbers marked "parallel" come from the normal `swift test` pass; "serial" from the reruns of failed suites,
which run one test at a time.

## Size

- 999 `@Test` functions in 127 files, 19,537 lines of test code against 26,360 lines of source.
- Every unit adds an acceptance file from its spec (written by Codex), and revisions add more files: U25 has 11 test
  files, U7a 7, U6a/U6c/U39 4 each. The count only grows; nothing has ever been retired.
- The biggest files by test count are cheap logic tests: U14Leaderboard (36), U7aConfig (30), PanelText (23),
  UsageCapture (22).

## Speed: the real cost is not the tests themselves

- **Serial (true cost):** 200 of the heavier tests (broker process, sandbox, ledger) measured one at a time: 109 under
  1 s, 78 between 1 and 5 s, 12 between 5 and 15 s, 1 over 15 s. Averages per suite: 0.4 s (Broker) to 3.7 s
  (U29Synthesis, U40). The slowest single test is `detachedProcessCallsDoNotLeakDescriptors` (31 s); the security
  deadline tests take 11 s each by design (they wait out a 10 s timeout).
- **Parallel (what you see):** 925 tests reported 36 under 1 s, 351 at 1-10 s, 486 at 10-30 s and 52 over 30 s. Pure
  logic suites with no process and no I/O, such as U14Leaderboard and PanelText, report about 12 s per test.
  That time is queueing, not work.
- **Why:** many tests and four production paths block a thread of Swift's shared pool while they wait (a semaphore or
  group wait with no deadline, for work that itself needs a pool thread). With the pool held, every other test waits
  its turn. On a 10-core Mac this makes the run slow and a dozen suites flaky; on GitHub's 3-core runner it
  deadlocks, which is the CI hang (every run since 2026-11-03).

## Suites that fail in every parallel run and pass serially

Seen in 5 of 5 gate runs today: BrokerAcceptance, RunDirCleanupHardening, U25R2Preflight, U25R3Stop, U27Wake, U39Runner,
U40, U6aAdapter, U6cBudget, U6cStress, U6dAdmission; U39Hardening in 4 of 5, U7aVerdict and U7aIndependence in 3.
Each gate pays a serial rerun of them (2.5 to 5 minutes), and their parallel failures hide real failures among them.
The U6a/U6c/U6d group shares the test HTTP server whose accept loop starves (fixed on branch `ci/http-fixtures`);
U39 hits the production `ClaudeLogin.read` wait.

## What is worth keeping

- Security and sandbox tests (SandboxEscape, U34Confine, U38Proxy, U41, RunDirCleanup*, U39 credential tests): they
  run a real sandbox and caught real defects (the cleanup that followed a seat's link, 0.8.5).
- Broker contract tests (Broker*, U32Doors, U17AgentAccess): they guard who may call what.
- Cheap logic tests (leaderboard, config validation, text, usage parsing): fast once the pool is not starved; keep.

## What to change, in order of payoff

1. **Remove the blocking waits** (U42 production sites, the test HTTP fixtures, and the same pattern in other test
   helpers). This removes the queueing, the flaky reruns and the CI deadlock at once. Expected: the parallel pass
   close to the serial sum divided by the core count, a few minutes, with no reruns.
2. **Two tiers.** A fast tier (logic, parsing, layout guards, single-process tests) on every change, target under 2
   minutes; the slow tier (real broker, real sandbox, real processes, deadline tests) at release and in CI. Swift
   Testing tags (`.tags(.integration)`) and `--filter`/`--skip` in `scripts/test.sh` are enough.
3. **Retire superseded tests.** Revision units (U25 R2/R3, U39 x4, U7a x7) keep the earlier unit's tests beside the
   revision's. Where a later file asserts the same behavior on the same path, the earlier one can go. This needs a
   file-by-file read with the specs side by side; it was not done for this audit.
4. **Shorten designed waits.** The few 10-31 s tests wait out production timeouts; a test seam for the timeout
   (as the existing `AGENCIL_TEST_*` seams do) would cut them to under a second each.
5. **Stop the unbounded growth.** Acceptance tests per unit should cover the spec's acceptance lines once, not every
   combination: parameterized cases over all looks and sizes, or all harnesses, multiply fast.

## Not measured

- A full serial run of all 999 tests (would give the true total; estimated 10-20 minutes on this Mac from the
  averages above).
- Which tests have never failed and which duplicate another (needs the file-by-file read in item 3).

## Retired (2026-12-01)

This pass compares the U25, U7a, U39 and U6a/U6c/U6d families by assertion and execution path. It also removes
the repeated kit-control matrix in U37 and U8 and an identical U31 root render. No production code, guard,
security, sandbox, credential or protected broker-contract test was changed. Existing fixture edits are preserved.
Where a survivor lacked an assertion, that assertion was moved before the duplicate was retired.

Counts are a fresh static inventory of `Tests/**/*.swift`, not the earlier log snapshot in "Size":

| Measure | Before | After | Removed |
|---------|--------|-------|---------|
| `@Test` declarations | 993 | 981 | 12 |
| Swift files containing `@Test` | 115 | 114 | 1 |
| All Swift test and helper files | 138 | 137 | 1 |
| Swift test and helper lines | 20,614 | 20,508 | 106 |

The 999 / 127 figures above describe the earlier audit; they are not the baseline of this checkout. Declaration
counts do not expand parameterized arguments or loops. Four probe argument rows also went away. Control height
checks retain every look and both destructive/ordinary branches, with the full kit measured once per look.

File names below are under `Tests/AgencilCoreTests/` unless prefixed with `AgencilTests/` (under `Tests/`).
Survivors are written as `Suite.function`; each suite lives in the same-named Swift file.

| File | Test | Reason | Surviving test that still covers it |
|------|------|--------|------------------------------------|
| U25R2ChargeAcceptanceTests.swift (deleted) | `freeSeatReportingDollarsIsChargedZeroOnTheNormalPath` | Same normal exchange settlement of a provider report for a seat admitted free. R3 also changes the current plan; transferred answered state and zero reserved dollars. | `U25R3ChargeAcceptanceTests.freeSeatLaterConfiguredPaidIsStillChargedZero` |
| U25R2ChargeAcceptanceTests.swift (deleted) | `freeSeatReportingDollarsIsChargedZeroWhenCrashRecoveryEndsTheExchange` | Same hold-term stub, usage file, broker restart and recovery settlement. Transferred positive reservation, zero reserved dollars and interrupted-run checks. | `U25R3ChargeAcceptanceTests.freeSeatLaterConfiguredPaidIsChargedZeroWhenCrashRecoveryEndsTheExchange` |
| AgencilTests/U25R2SeatFormTests.swift | `presetFillCarriesVendorPlanAndHosted` | Same `filled()` / `applyPreset` call; all five field checks now precede the no-op assignments in the survivor. | `U25R2SeatFormTests.writingTheSameModelBackIsNotAnEdit` |
| U7aIndependenceAcceptanceTests.swift | `noConfiguredSynthesizerSkipsSynthesisAndFirstVerdictRow` | Same default council through CLI wake; moved the empty synthesis-observations check. The old test did not assert a verdict-row count. | `U7aLifecycleAcceptanceTests.verdictHasExactKeysAndTypesAndJSONEnvelope` |
| U7aRoundsAcceptanceTests.swift | `majorityBackedClaimIsAbsentFromMinority` | Identical council, blind claim and rebuttal supporter; moved the empty-minority check to the existing ledger scenario. | `U7aLifecycleAcceptanceTests.ledgerRecordsSnapshotBriefClaimsAssessmentsVerdictAndEverySeatRound` |
| U7aLifecycleAcceptanceTests.swift | `resultPassExitsZero` | Reused an already completed PASS sitting; kept the actual CLI `result --wait 15`, exit 0 and PASS assertion. | `U7aLifecycleAcceptanceTests.verdictHasExactKeysAndTypesAndJSONEnvelope` |
| U7aLifecycleAcceptanceTests.swift | `resultBlockExitsOne` | Identical two-block-vote majority scenario; moved CLI result, exit 1 and BLOCK assertion. | `U7aRoundsAcceptanceTests.rebuttalOffUsesBlindVotesAndOnlyOneRound` |
| U7aLifecycleAcceptanceTests.swift | `resultIncompleteExitsTwo` | Same quorum loss from two abstentions and same completed-result path; moved CLI result, exit 2 and INCOMPLETE assertion. The survivor additionally proves quorum precedes high-risk independence. | `U7aVerdictAcceptanceTests.quorumLossWinsOverHighRiskIndependence` |
| U7aVerdictAcceptanceTests.swift | `synthesizerFailureWinsOverAllApprovals` | Same configured synthesizer process failure after healthy probing; moved probe, launch-count and valid approval checks to U29's no-fallback assertion. | `U29SynthesisAcceptanceTests.configuredSynthesizerFailureIsIncompleteWithoutFallback` |
| U7aVerdictAcceptanceTests.swift | `unparsableSynthesizerIsIncomplete` | Same configured synthesis parser exhausting its retry. U29 already checks two calls and INCOMPLETE; moved healthy-preflight and no-successful-seat-run checks to the configured/unrepaired case. | `U29SynthesisAcceptanceTests.malformedSynthesisRetriesOnceWithErrorAndUsesRoleFailureRule` |
| U6aThreadAcceptanceTests.swift | `answeredResultAndStatusRemainReadableByCLI` | Same completed thread reader. Survivor now rereads the completed result, reads status, and checks answer/state and null substitution after its pending-to-answered transition. | `U6aThreadAcceptanceTests.shortCLIWaitReturnsPendingExitTwoThenLongResultAnswers` |
| AgencilTests/U37SetupAcceptanceTests.swift | `setupRowControlsMeasure28PointsInEveryLook` | Never rendered Setup controls: it constructed ordinary `ChipButton`s and the same gallery as U2/U8. Those height paths remain covered in every look. | `HouseKitLayoutTests.panelAndControlsInEveryLook` and `U8PanelLayoutTests.rowControlsAre28PointsInEveryLook` |
| U25R2PreflightAcceptanceTests.swift | `exitZeroReplyIsClassifiedByWhatItSays`: `Sure, here you go`, `Okay` | Same nonempty, unrecognized exit-zero reply branch, including persistence and cached availability. | Same test, `OK, done` case |
| U25R2PreflightAcceptanceTests.swift | `exitZeroReplyIsClassifiedByWhatItSays`: `OK!`, `Ok` | Same punctuation trimming and case normalization before the exact OK comparison. Named failure classifications remain separate. | Same test, `ok.` case; plain `OK` also remains in `U25PreflightAcceptanceTests.ownerProbeClassifiesEveryRequiredMode` (`ok`) |
| AgencilTests/Layout/U8PanelLayoutTests.swift | `rowControlsAre28PointsInEveryLook`: seven extra ordinary labels | Same fixed-height ordinary button branch. Retained the longest ordinary label and the destructive Stop variant in all looks. | Same test, `Rerun with other seats` and `Stop` cases |
| AgencilTests/Layout/U8PanelLayoutTests.swift | `rowControlsAre28PointsInEveryLook`: `KitGallery.controls` loop | Identical gallery controls, looks, measurement and tolerance; the survivor also pins the 28-point token. | `HouseKitLayoutTests.panelAndControlsInEveryLook` |
| AgencilTests/Layout/U31CostsLayoutTests.swift | `costsFollowBudgetsAndRenderAtMinimumSizeInEveryLook`: second demo-root render | The root always receives a fresh `SettingsStore.demo()`, never the empty/populated costs store. Retained one root render per look and every empty/populated/group pane case. | Same test, root render in the `empty == false` case |

Doubtful overlaps left in place:

- U25 R2 `stopWhileSecondOpencodeSeatWaitsOnGateNeverLaunchesIt` versus R3's stop tests: council gate wait,
  ordinary ask gate wait, and non-OpenCode capacity wait are different cancellation paths.
- U25 preflight classifications versus R2 exit-zero replies: nonzero process failure and exit-zero answer
  validation differ. The three hardened probe adapters also build different argv; none was collapsed.
- U7a `signedOutSeatIsReplacedBySpare` versus U25 `healthySpareSitsAndVerdictRecordsFallback`: discovery sign-in
  failure and model-probe failure have different admission paths. CLI and socket-only recusal tests remain.
- U39 `securityReadPastDeadlineDiscardsItemAndReturnsPromptly` versus `closedStdoutDoesNotBypassSecurityDeadline`,
  and profile-text versus real-sandbox credential denials: protected, with different EOF and kernel paths.
- U6a hardened argv versus U6d confinement/brief tests: unconfined adapter construction, hosted policy admission,
  repo-copy handling and sandbox denial are separate paths. U6d was left unchanged.
- U6c explicit/default output caps, provider/missing/failed usage, recovery reservations and concurrency stress:
  each retains a distinct branch or race. Six admission races and the specified 1,000-ask stress were not treated
  as interchangeable parameter rows. U6c test bodies were left unchanged.
- U7a config boundaries and answer-parser failures remain separate validation branches. Layout look matrices
  remain where bezel/pane or dark/light rendering differs; no dedicated source or design guard was removed.

Validation (no test suite run, so no gate-time improvement claimed):

- Static inventory confirms all 12 retired methods have table entries and all 13 named survivor methods exist.
- All 12 modified Swift files pass `xcrun swiftc -frontend -parse` (exit 0). This is syntax parsing, not typechecking.
- `git diff --check` passes. Modified files are ASCII and under 500 lines; no Swift test file exceeds 500 lines.
- All changed-file hash entries match, and the deleted file has no remaining manifest entry. The scan checked
  231 entries across 37 manifests; 18 entries for untouched files were already stale, listed below. Both their
  test bytes and their original manifest lines match the starting checkout; they were not re-sealed here.
- `swift build --build-tests --scratch-path "$HOME/.cache/agencil-build"` exited 1: the sandbox denied writes to
  the Clang module cache (`Operation not permitted`) and the scratch build database (`attempt to write a readonly
  database`). Compilation is not verified. The command printed `Build complete!` after those errors; that line
  does not make the failed build successful.
- Independent review through Agencil was refused with `refused: file outside the caller's repo`; no alternate
  route was used. No commit or push was made.

Pre-existing stale hashes left in place (manifest paths relative to `Tests/`, target basenames omit `.swift`):

| Manifest | Untouched targets with stale entries |
|----------|-------------------------------------|
| Acceptance/U30AcceptanceTests.sha256 | U30FollowupAcceptanceTests |
| Fixtures/U4Acceptance.sha256 | HarnessDiscoveryAcceptanceTests, ModelDiscoveryAcceptanceTests |
| Fixtures/u11-acceptance.sha256 | U11OutcomesAcceptanceTests |
| Fixtures/u18-acceptance.sha256 | U18BrokerListsAcceptanceTests |
| Fixtures/u25r3-acceptance.sha256 | U25R3StopAcceptanceTests |
| Fixtures/u5-acceptance.sha256 | BrokerAcceptanceSupport, BrokerAcceptanceTests, BrokerInstallAcceptanceTests |
| Fixtures/u6a-acceptance.sha256 | U6aAdapterAcceptanceTests |
| Fixtures/u6c-acceptance.sha256 | U6cCapacityAcceptanceTests |
| Fixtures/u6d-acceptance.sha256 | U6dPacketAcceptanceTests |
| Fixtures/u7a-acceptance.sha256 | U7aConfigAcceptanceTests |
| Fixtures/u7b-acceptance.sha256 | BrokerAcceptanceSupport |
| U2AcceptanceTests.sha256 | GuardScanner, SourceGuardTests |
| U3AcceptanceTests.sha256 | ConfigAcceptanceTests, ProcessAcceptanceTests |
