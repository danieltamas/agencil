import Foundation

/// A synchronous caller waiting on async work that owns nothing it must clean up (docs/U42-SPEC.md). The work runs in
/// a detached task, which needs threads of the cooperative pool; when every pool thread is held by a blocked caller
/// (3 on a 3-core Mac) it may never start or never finish. The wait is bounded by `limit`: past it the caller gets nil.
/// Work that had not started never runs; work that is still running finishes on its own and its result is dropped.
/// Process work is not passed here: `ProcessRunner.runBlocking` needs no pool thread and reaps before it returns.
enum Blocking {
    /// `environment` is the caller's: under the test seams, `AGENCIL_TEST_STARVE_POOL=1` leaves the work unstarted, as
    /// a saturated pool would (macOS grows the pool for blocked threads, so a test cannot saturate it in-process).
    static func run<Value: Sendable>(limit: Duration, environment: [String: String] = [:],
                                     _ work: @escaping @Sendable () async -> Value) -> Value? {
        let state = State<Value>()
        let finished = DispatchSemaphore(value: 0)
        let starved = environment["AGENCIL_TEST_SEAMS"] == "1" && environment["AGENCIL_TEST_STARVE_POOL"] == "1"
        if !starved {
            Task.detached {
                guard state.begin() else { return }
                state.finish(await work())
                finished.signal()
            }
        }
        let (seconds, attoseconds) = limit.components
        let deadline = DispatchTime.now() + .seconds(Int(seconds)) + .nanoseconds(Int(attoseconds / 1_000_000_000))
        guard finished.wait(timeout: deadline) == .success else {
            state.abandon()
            return nil
        }
        return state.value
    }

    private final class State<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var abandoned = false
        private var stored: Value?

        /// False once the caller gave up: the work is then never run.
        func begin() -> Bool { lock.withLock { !abandoned } }
        func abandon() { lock.withLock { abandoned = true } }
        func finish(_ value: Value) { lock.withLock { stored = value } }
        var value: Value? { lock.withLock { stored } }
    }
}
