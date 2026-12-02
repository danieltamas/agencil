@testable import AgencilCore
import Darwin
import Foundation
import Testing

// One test per new automated acceptance line in docs/U42-SPEC.md. Budget: three minutes.
// ProcessAcceptanceTests remain unchanged; full-gate timing is a manual measurement.
@Suite(.serialized)
struct U42BlockingAcceptanceTests {
    @Test func runBlockingMatchesAsyncOutputTimeoutAndOutputLimit() async throws {
        let runner = ProcessRunner()
        let argv = ["/bin/sh", "-c", "printf ready; printf diagnostic >&2; exit 0"]
        // clock-wait: ceiling for the exiting command, not a deliberate delay.
        let asynchronous = try await runner.run(argv, timeout: .seconds(5), gracePeriod: .milliseconds(50))
        try await u42OnThread {
            // clock-wait: same ceiling as the async command being compared.
            let blocking = try runner.runBlocking(argv, timeout: .seconds(5), gracePeriod: .milliseconds(50))
            #expect(blocking.status == 0)
            #expect(blocking.stdout == Data("ready".utf8))
            #expect(blocking.stderr == "diagnostic")
            #expect(blocking.status == asynchronous.status)
            #expect(blocking.stdout == asynchronous.stdout)
            #expect(blocking.stderr == asynchronous.stderr)

            let home = try BrokerHome()
            let pidFile = home.url.appendingPathComponent("pid")
            // clock-wait: the sleeper must outlive the 500 ms process deadline; exec keeps its PID.
            let script = "printf '%s' \"$$\" > \"$1\"; exec /bin/sleep 30"
            var groupGone = false
            defer {
                if !groupGone, let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = Int32(text), pid > 1 {
                    kill(pid, SIGKILL)
                }
            }
            do {
                _ = try runner.runBlocking(["/bin/sh", "-c", script, "fixture", pidFile.path],
                                           timeout: .milliseconds(500), gracePeriod: .milliseconds(50))
                Issue.record("Sleeping command returned success")
            } catch { #expect((error as? ProcessRunner.Failure) == .timedOut) }
            let text = try String(contentsOf: pidFile, encoding: .utf8)
            let pid = try #require(Int32(text))
            try #require(pid > 1)
            groupGone = killpg(pid, 0) == -1 && errno == ESRCH
            #expect(groupGone, "Process group survived timeout")

            do {
                // clock-wait: ceiling for producing enough output to hit the limit, not a sleep.
                _ = try runner.runBlocking(["/usr/bin/yes"], timeout: .seconds(60), gracePeriod: .milliseconds(50))
                Issue.record("Unlimited output returned success")
            } catch { #expect((error as? ProcessRunner.Failure) == .outputLimit) }
        }
        do {
            // clock-wait: compare the async output-limit failure using the same command and ceiling.
            _ = try await runner.run(["/usr/bin/yes"], timeout: .seconds(60), gracePeriod: .milliseconds(50))
            Issue.record("Unlimited async output returned success")
        } catch { #expect((error as? ProcessRunner.Failure) == .outputLimit) }
    }

    @Test func claudeLoginReturnsTokenAndBoundsTimeoutOnPlainThread() async throws {
        try await u42OnThread {
            let home = try BrokerHome()
            let item = try U39Support.item(token: "fixture-access", refresh: "fixture-refresh",
                                          expires: U39Support.now.addingTimeInterval(3_600))
            let stub = try U39Support.securityStub(in: home.url, item: item)
            let call = U42Call {
                try ClaudeLogin.secretEnvironment(environment: [
                    "AGENCIL_TEST_SEAMS": "1", "AGENCIL_TEST_SECURITY": stub.tool.path, "HOME": home.url.path
                ], now: U39Support.now)
            }
            // clock-wait: watchdog for the real security read; the stub exits immediately.
            let result = try call.finish(within: 14)
            #expect(result.value == [ClaudeLogin.variable: "fixture-access"])

            let timeout = U42Call {
                // clock-wait: reuse the unchanged U39 regression's 10 s timeout and empty-result assertion.
                try U39HardeningAcceptanceTests().securityReadPastDeadlineDiscardsItemAndReturnsPromptly()
            }
            // clock-wait: the acceptance line requires the sleeping security stub to return within 14 s.
            let timedOut = try timeout.finish(within: 14)
            #expect(timedOut.elapsed <= .seconds(14))
        }
    }

    @Test func blockingEnforcesTotalLimitAndGatesStarvationSeam() async throws {
        try await u42OnThread {
            let immediate = U42Call { Blocking.run(limit: .milliseconds(500)) { 42 } }
            // clock-wait: watchdog only; completed work must return its value.
            let value = try immediate.finish(within: 1.5).value
            #expect(value == 42)

            let entered = DispatchSemaphore(value: 0)
            let (stream, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            let running = U42Call {
                Blocking.run(limit: .milliseconds(500)) {
                    entered.signal()
                    for await _ in stream {}
                    return 99
                }
            }
            try #require(entered.wait(timeout: .now() + .milliseconds(500)) == .success)
            // clock-wait: running work must return nil within its 500 ms limit plus 1 s.
            let abandoned = try running.finish(within: 1.5)
            #expect(abandoned.value == nil)
            #expect(abandoned.elapsed <= .milliseconds(1_500))
            release.finish()

            let starvedEntry = DispatchSemaphore(value: 0)
            let starved = U42Call {
                Blocking.run(limit: .milliseconds(100), environment: [
                    "AGENCIL_TEST_SEAMS": "1", "AGENCIL_TEST_STARVE_POOL": "1"
                ]) {
                    starvedEntry.signal()
                    return 99
                }
            }
            // clock-wait: starved work must return nil within its 100 ms limit plus 1 s.
            let unstarted = try starved.finish(within: 1.1)
            #expect(unstarted.value == nil)
            #expect(unstarted.elapsed <= .milliseconds(1_100))
            // Acceptance explicitly observes that the work never runs, including after return.
            #expect(starvedEntry.wait(timeout: .now() + .milliseconds(100)) == .timedOut)

            let ungated = U42Call {
                Blocking.run(limit: .milliseconds(500), environment: ["AGENCIL_TEST_STARVE_POOL": "1"]) { 42 }
            }
            // clock-wait: watchdog only; the starvation variable alone must not change the result.
            let unaffected = try ungated.finish(within: 1.5).value
            #expect(unaffected == 42)
        }
    }

    @Test func starvedForcedDiscoveryPreservesPreviousProbesWithin62Seconds() async throws {
        try await u42OnThread {
            let home = try BrokerHome()
            let bin = home.url.appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let harness = bin.appendingPathComponent("claude")
            let script = """
            #!/bin/sh
            if [ "$1" = --version ]; then echo 'claude 1.2.3'; exit 0; fi
            if [ "$1 $2" = 'auth status' ]; then echo '{"loggedIn":true}'; exit 0; fi
            exit 0
            """
            try U34Support.put(harness, script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: harness.path)
            let environment = ["AGENCIL_TEST_SEAMS": "1", "AGENCIL_PATH_PREFIX": bin.path,
                               "HOME": home.url.path, "PATH": "/usr/bin:/bin"]
            let cache = DiscoveryCache()
            let warm = U42Call { cache.snapshot(environment: environment, home: home.url, force: true) }
            // clock-wait: watchdog for seeding real probes; the harness stub exits immediately.
            let previous = try warm.finish(within: 62).value
            try #require(previous.contains { $0.kind == "claude" && $0.version == "1.2.3" })
            try U34Support.put(harness, script.replacingOccurrences(of: "1.2.3", with: "2.0.0"))
            let starvedEnvironment = environment.merging(["AGENCIL_TEST_STARVE_POOL": "1"]) { _, new in new }
            let refresh = U42Call {
                // clock-wait: this acceptance line measures the real discovery refresh's 60 s limit.
                cache.snapshot(environment: starvedEnvironment, home: home.url, force: true)
            }
            // clock-wait: the forced refresh must preserve all probes and return within 62 s.
            let refreshed = try refresh.finish(within: 62)
            #expect(refreshed.value == previous)
            #expect(refreshed.elapsed <= .seconds(62))
        }
    }
}

// Suspend the calling test instead of holding a cooperative-pool thread during synchronous waits.
private func u42OnThread(_ operation: @escaping @Sendable () throws -> Void) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        Thread.detachNewThread {
            do { try operation(); continuation.resume() }
            catch { continuation.resume(throwing: error) }
        }
    }
}

// Absolute watchdogs keep a broken synchronous bridge from hanging the suite.
private final class U42Call<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private let started = ContinuousClock.now
    private let deadlineBase = DispatchTime.now()
    private var result: Result<Value, any Error>?
    private var elapsed: Duration = .zero

    init(_ operation: @escaping @Sendable () throws -> Value) {
        Thread.detachNewThread { [self] in
            let value = Result { try operation() }
            lock.withLock {
                result = value
                elapsed = started.duration(to: .now)
            }
            done.signal()
        }
    }

    func finish(within seconds: Double) throws -> (value: Value, elapsed: Duration) {
        // clock-wait: absolute watchdog; each call site documents its acceptance deadline.
        let finished = done.wait(timeout: deadlineBase + seconds)
        try #require(finished == .success, "Call did not return within \(seconds) seconds")
        let (stored, duration) = lock.withLock { (result, elapsed) }
        let outcome = try #require(stored)
        return (try outcome.get(), duration)
    }
}
