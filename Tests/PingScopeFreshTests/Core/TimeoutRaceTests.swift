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

    func testCallerCancellationReturnsCancelled() async {
        let task = Task {
            await TimeoutRace.run(.seconds(30)) { () -> String in
                try? await Task.sleep(for: .seconds(60))
                return "late"
            }
        }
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
