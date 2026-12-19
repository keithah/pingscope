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
        let start = Date()
        let outcome = await TimeoutRace.run(.seconds(0.05)) { () -> String in
            // Swallows cancellation: the bounded join must still return
            // instead of pinning the caller for the full sleep.
            try? await Task.sleep(for: .seconds(30))
            return "late"
        }

        guard case .timeout = outcome else {
            return XCTFail("expected timeout, got \(outcome)")
        }
        // Success + the two-second join bound, with margin.
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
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
