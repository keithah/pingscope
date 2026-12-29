import XCTest
@testable import PingScopeCore

final class TimeoutRaceTests: XCTestCase {
    func testOperationCompletingBeforeDeadlineWins() async {
        let outcome = await TimeoutRace.run(.seconds(5)) { "done" }

        guard case .success(let value) = outcome else {
            return XCTFail("expected success, got \(outcome)")
        }
        XCTAssertEqual(value, "done")
    }

    func testDeadlineExpiresAsTimeoutEvenWhenOperationIgnoresCancellation() async {
        let gate = TimeoutRaceUncancellableGate()
        defer { gate.close() }
        let operationStarted = expectation(description: "Uncancellable operation starts")
        let operationFinished = expectation(description: "Released operation finishes")
        let raceFinished = expectation(description: "Timeout returns before operation is released")
        let clock = ContinuousClock()
        let race = Task {
            let start = clock.now
            let outcome = await TimeoutRace.run(.milliseconds(50)) { () -> String in
                operationStarted.fulfill()
                // A callback bridge may stay parked after its task is
                // cancelled. Only explicit cleanup can resume this gate.
                await gate.wait()
                XCTAssertTrue(Task.isCancelled, "the timed-out operation must be cancelled")
                operationFinished.fulfill()
                return "late"
            }
            let elapsed = start.duration(to: clock.now)
            raceFinished.fulfill()
            return (outcome, elapsed)
        }
        defer { race.cancel() }

        // This observation stays bounded even if the production join loses
        // its deadline and would otherwise wait forever on the gate.
        await fulfillment(of: [operationStarted, raceFinished], timeout: 3)
        XCTAssertTrue(gate.isWaiting, "the race must return while the operation is still suspended")

        gate.close()
        race.cancel()
        let cleanupFinished = expectation(description: "Race task finishes after gate cleanup")
        let cleanup = Task {
            defer { cleanupFinished.fulfill() }
            let (outcome, elapsed) = await race.value
            guard case .timeout = outcome else {
                return XCTFail("expected timeout, got \(outcome)")
            }
            XCTAssertGreaterThanOrEqual(elapsed, .seconds(2), "the parked operation must exercise the join bound")
            XCTAssertLessThan(elapsed, .seconds(3), "the two-second join needs to bound the timeout result")
        }
        defer { cleanup.cancel() }
        await fulfillment(of: [operationFinished, cleanupFinished], timeout: 1)
    }

    func testDeadlineWaitsForConfiguredJoinBudgetWhenOperationIgnoresCancellation() async {
        // A continuation that never observes Task cancellation: this is a
        // genuinely non-cooperative operation. A controllable join sleeper
        // makes the cleanup budget deterministic without wall-clock timing.
        let gate = CancellationIgnoringGate()
        let joinSleeper = ControllableJoinTimeoutSleeper()
        let raceDone = CompletionFlag()
        let raceTask = Task {
            let outcome = await TimeoutRace.run(
                .milliseconds(50),
                joinTimeout: .milliseconds(100),
                joinTimeoutSleeper: { timeout in await joinSleeper.sleep(timeout) }
            ) { () -> String in
                await gate.wait()
                return "late"
            }
            await raceDone.set()
            return outcome
        }
        let started = await gate.waitUntilStarted(timeout: .seconds(1))
        guard started else {
            raceTask.cancel()
            await joinSleeper.release()
            await gate.release()
            return XCTFail("operation never started before the deadline")
        }
        guard let requestedJoinTimeout = await joinSleeper.waitForRequest(timeout: .seconds(1)) else {
            raceTask.cancel()
            await joinSleeper.release()
            await gate.release()
            return XCTFail("deadline never entered the cleanup join")
        }
        XCTAssertEqual(requestedJoinTimeout, .milliseconds(100))
        let returnedBeforeCleanupBudget = await raceDone.isSet()
        XCTAssertFalse(returnedBeforeCleanupBudget, "race must wait for its configured cleanup join before returning")

        await joinSleeper.release()
        guard let outcome = await awaitTaskValue(raceTask, timeout: .seconds(1)) else {
            raceTask.cancel()
            await gate.release()
            return XCTFail("TimeoutRace did not return after releasing its cleanup budget")
        }
        await gate.release()

        guard case .timeout = outcome else {
            return XCTFail("expected timeout, got \(outcome)")
        }
    }

    func testOperationInternalCancellationErrorSurfacesAsFailure() async {
        let outcome = await TimeoutRace.run(.seconds(5)) { () -> String in
            throw CancellationError()
        }

        guard case let .failure(failure) = outcome else {
            return XCTFail("expected failure, got \(outcome)")
        }
        XCTAssertTrue(failure.error is CancellationError)
    }

    func testOperationErrorSurfacesAsFailure() async {
        struct ProbeError: Error, Equatable {}

        let outcome = await TimeoutRace.run(.seconds(5)) { () -> String in
            throw ProbeError()
        }

        guard case .failure(let failure) = outcome else {
            return XCTFail("expected failure, got \(outcome)")
        }
        XCTAssertTrue(failure.error is ProbeError)
    }

    func testAlreadyCancelledCallerReturnsCancelledBeforeStartingOperation() async {
        let ran = TimeoutRaceStartSignal()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await TimeoutRace.run(.seconds(30)) { () -> String in
                await ran.signal()
                return "fast"
            }
        }

        let outcome = await task.value
        guard case .cancelled = outcome else {
            return XCTFail("expected cancelled, got \(outcome)")
        }
        let operationRan = await ran.waitUntilStarted(timeout: .milliseconds(100))
        XCTAssertFalse(operationRan, "a pre-cancelled caller must not start the operation")
    }

    func testCancelledCallerJoinsNonCooperativeChildOnlyUntilJoinTimeout() async {
        let gate = CancellationIgnoringGate()
        let joinSleeper = ControllableJoinTimeoutSleeper()
        let raceDone = CompletionFlag()
        let raceTask = Task {
            let outcome = await TimeoutRace.run(
                .seconds(30),
                joinTimeout: .milliseconds(300),
                joinTimeoutSleeper: { timeout in await joinSleeper.sleep(timeout) }
            ) { () -> String in
                await gate.wait()
                return "late"
            }
            await raceDone.set()
            return outcome
        }
        let started = await gate.waitUntilStarted(timeout: .seconds(1))
        guard started else {
            raceTask.cancel()
            await joinSleeper.release()
            await gate.release()
            return XCTFail("operation never started before cancellation")
        }
        raceTask.cancel()
        guard let requestedJoinTimeout = await joinSleeper.waitForRequest(timeout: .seconds(1)) else {
            raceTask.cancel()
            await joinSleeper.release()
            await gate.release()
            return XCTFail("cancellation never entered the cleanup join")
        }
        XCTAssertEqual(requestedJoinTimeout, .milliseconds(300))
        let returnedBeforeCleanupBudget = await raceDone.isSet()
        XCTAssertFalse(returnedBeforeCleanupBudget, "cancelled race must wait for its configured cleanup join")

        await joinSleeper.release()
        guard let outcome = await awaitTaskValue(raceTask, timeout: .seconds(1)) else {
            raceTask.cancel()
            await gate.release()
            return XCTFail("cancelled TimeoutRace did not return after releasing its cleanup budget")
        }
        await gate.release()

        guard case .cancelled = outcome else {
            return XCTFail("expected cancelled, got \(outcome)")
        }
    }

    func testCallerCancellationReturnsCancelled() async {
        let started = TimeoutRaceStartSignal()
        let task = Task {
            await TimeoutRace.run(.seconds(30)) { () -> String in
                await started.signal()
                try? await Task.sleep(for: .seconds(60))
                return "late"
            }
        }
        let didStart = await started.waitUntilStarted()
        XCTAssertTrue(didStart, "the race operation must start before cancellation")
        task.cancel()

        let outcome = await task.value
        guard case .cancelled = outcome else {
            return XCTFail("expected cancelled, got \(outcome)")
        }
    }

    func testCancelledCallerDoesNotStartOperation() async {
        let probe = TimeoutRaceStartedProbe()
        let task = Task {
            try? await Task.sleep(for: .seconds(30))
            return await TimeoutRace.run(.seconds(30)) { () -> String in
                probe.markStarted()
                return "late"
            }
        }
        task.cancel()

        let outcome = await task.value
        guard case .cancelled = outcome else {
            return XCTFail("expected cancelled, got \(outcome)")
        }
        XCTAssertFalse(probe.started, "a cancelled caller must not start the raced operation")
    }

    func testCancellationWinsWhenRunningOperationReturnsAfterCancellation() async throws {
        let started = AsyncFirstResult<Bool>()
        let task = Task {
            await TimeoutRace.run(.seconds(30)) { () -> String in
                await started.finish(true)
                // A callback bridge can still produce a value while its
                // cancelled waiter unwinds; that value must not win.
                try? await Task.sleep(for: .seconds(30))
                return "late success"
            }
        }
        _ = try await started.value()
        task.cancel()

        let outcome = await task.value
        guard case .cancelled = outcome else {
            return XCTFail("cancellation must retain the first result, got \(outcome)")
        }
    }
}

private final class TimeoutRaceUncancellableGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isClosed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let shouldResume = lock.withLock {
                guard !isClosed else { return true }
                waiters.append(continuation)
                return false
            }
            if shouldResume { continuation.resume() }
        }
    }

    var isWaiting: Bool {
        lock.withLock { !waiters.isEmpty }
    }

    func close() {
        let pending = lock.withLock {
            isClosed = true
            let pending = waiters
            waiters.removeAll()
            return pending
        }
        pending.forEach { $0.resume() }
    }
}

private final class TimeoutRaceStartedProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func markStarted() {
        lock.withLock { value = true }
    }

    var started: Bool {
        lock.withLock { value }
    }
}

private actor TimeoutRaceStartSignal {
    private var started = false

    func signal() {
        started = true
    }

    func waitUntilStarted(timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if started { return true }
            if Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return started
    }
}

private actor CancellationIgnoringGate {
    private var started = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        started = true
        if released { return }
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume()
            } else {
                self.continuation = continuation
            }
        }
    }

    func waitUntilStarted(timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !started {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func release() {
        released = true
        let continuation = continuation
        self.continuation = nil
        continuation?.resume()
    }
}

private actor ControllableJoinTimeoutSleeper {
    private var requested: Duration?
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func sleep(_ duration: Duration) async {
        requested = duration
        if released { return }
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume()
            } else {
                self.continuation = continuation
            }
        }
    }

    func waitForRequest(timeout: Duration) async -> Duration? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while requested == nil {
            if ContinuousClock.now >= deadline || Task.isCancelled { return nil }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return requested
    }

    func release() {
        released = true
        let continuation = continuation
        self.continuation = nil
        continuation?.resume()
    }
}

private actor CompletionFlag {
    private var completed = false

    func set() { completed = true }

    func isSet() -> Bool { completed }
}

private enum TimeoutRaceTestValue<T: Sendable>: Sendable {
    case value(T)
    case timedOut
}

private actor TimeoutRaceTestBox<T: Sendable> {
    private var finished = false
    private var value: T?
    private var continuation: CheckedContinuation<TimeoutRaceTestValue<T>, Never>?

    func finish(_ value: T?) {
        guard !finished else { return }
        finished = true
        self.value = value
        let continuation = continuation
        self.continuation = nil
        if let value {
            continuation?.resume(returning: .value(value))
        } else {
            continuation?.resume(returning: .timedOut)
        }
    }

    func wait() async -> TimeoutRaceTestValue<T> {
        if finished {
            return value.map(TimeoutRaceTestValue.value) ?? .timedOut
        }
        return await withCheckedContinuation { continuation in
            if finished {
                if let value { continuation.resume(returning: .value(value)) }
                else { continuation.resume(returning: .timedOut) }
            } else {
                self.continuation = continuation
            }
        }
    }
}

private func awaitTaskValue<T: Sendable>(
    _ task: Task<T, Never>,
    timeout: Duration
) async -> T? {
    let box = TimeoutRaceTestBox<T>()
    let waiter = Task {
        let value = await task.value
        await box.finish(value)
    }
    let timer = Task {
        try? await Task.sleep(for: timeout)
        await box.finish(nil)
    }
    let outcome = await box.wait()
    waiter.cancel()
    timer.cancel()
    switch outcome {
    case let .value(value): return value
    case .timedOut: return nil
    }
}
