@testable import PingScopeCore
import XCTest

final class AsyncPrimitiveTests: XCTestCase {
    func testAsyncPermitPoolResumesWaitersInFIFOOrder() async throws {
        let pool = AsyncPermitPool(permits: 1)
        let recorder = IntRecorder()
        try await pool.acquire()

        let first = Task {
            try await pool.acquire()
            await recorder.append(1)
        }
        try await Task.sleep(for: .milliseconds(20))
        let second = Task {
            try await pool.acquire()
            await recorder.append(2)
        }
        try await Task.sleep(for: .milliseconds(20))

        await pool.release()
        try await Task.sleep(for: .milliseconds(20))
        await pool.release()
        try await first.value
        try await second.value

        let values = await recorder.values
        XCTAssertEqual(values, [1, 2])
    }

    func testAsyncPermitPoolCancelledWaiterDoesNotConsumePermit() async throws {
        let pool = AsyncPermitPool(permits: 1)
        try await pool.acquire()
        let cancelledWaiter = Task {
            try await pool.acquire()
        }
        try await Task.sleep(for: .milliseconds(20))
        cancelledWaiter.cancel()

        do {
            try await cancelledWaiter.value
            XCTFail("Expected waiter cancellation")
        } catch is CancellationError {
        }

        await pool.release()
        try await pool.acquire()
    }

    func testAsyncPermitLeaseIgnoresDoubleRelease() async throws {
        let pool = AsyncPermitPool(permits: 0)
        let lease = AsyncPermitLease(pool: pool)
        await lease.release()
        await lease.release()

        try await pool.acquire()
        let secondAcquireFinished = XCTestExpectation(description: "Second acquire should remain waiting")
        secondAcquireFinished.isInverted = true
        let second = Task {
            try await pool.acquire()
            secondAcquireFinished.fulfill()
        }

        await fulfillment(of: [secondAcquireFinished], timeout: 0.1)
        second.cancel()
        _ = try? await second.value
    }

    func testAsyncFirstResultResumesAllWaitersAndIgnoresLaterFinishes() async throws {
        let firstResult = AsyncFirstResult<Int>()
        async let firstValue = firstResult.value()
        async let secondValue = firstResult.value()

        await firstResult.finish(7)
        await firstResult.finish(9)

        let values = try await [firstValue, secondValue, firstResult.value()]
        XCTAssertEqual(values, [7, 7, 7])
    }

    func testAsyncFirstResultCancelledWaiterThrowsInsteadOfSuspending() async {
        let firstResult = AsyncFirstResult<Int>()
        let cancelled = expectation(description: "Registered waiter observes cancellation")
        let finished = expectation(description: "Waiter finishes after cleanup")
        let waiter = Task {
            defer { finished.fulfill() }
            do {
                _ = try await firstResult.value()
                XCTFail("Expected CancellationError")
            } catch is CancellationError {
                cancelled.fulfill()
            } catch {
                XCTFail("Expected CancellationError, got \(error)")
            }
        }
        defer { waiter.cancel() }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while await firstResult.pendingWaiterCount == 0, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let registeredWaiters = await firstResult.pendingWaiterCount
        XCTAssertEqual(registeredWaiters, 1, "Cancellation must target a suspended, registered waiter")
        waiter.cancel()
        await fulfillment(of: [cancelled], timeout: 1)

        // A broken cancellation handler must fail the observation without
        // leaving the test's continuation or task suspended indefinitely.
        await firstResult.finish(0)
        await fulfillment(of: [finished], timeout: 1)
    }
}

private actor IntRecorder {
    private var stored: [Int] = []

    var values: [Int] {
        stored
    }

    func append(_ value: Int) {
        stored.append(value)
    }
}
