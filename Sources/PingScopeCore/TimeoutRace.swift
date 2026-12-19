import Foundation

/// Outcome of a `TimeoutRace.run`: the first of completion, deadline, or
/// caller cancellation decides, and the losers are cancelled and joined
/// with a bound so none of them can wedge the caller.
public enum TimeoutRaceOutcome<Value: Sendable>: Sendable {
    case success(Value)
    case timeout
    case cancelled
    case failure(Failure)

    /// Box for operation errors: `any Error` is not Sendable, and the race
    /// cell must be.
    public struct Failure: @unchecked Sendable {
        public let error: any Error
    }
}

/// Shared timeout-vs-operation race. The CloudKit account-status probe and
/// the engine's deferred-cancellation stop each used to hand-roll this with
/// their own race cell, cancellation handling, and join policy; this gives
/// them one implementation with synchronous cancellation claiming (no actor
/// hop, so `.cancelled` cannot lose to the timeout) and a bounded join so a
/// child that ignores cancellation is abandoned after two seconds instead of
/// pinning its caller.
public enum TimeoutRace {
    /// Runs `operation`, returning `.timeout` if `duration` elapses first.
    /// If the caller is cancelled, resolves `.cancelled` without waiting for
    /// the operation, cancels both children, and joins them within two
    /// seconds.
    public static func run<Value: Sendable>(
        _ duration: Duration,
        operation: @escaping @Sendable () async throws -> Value
    ) async -> TimeoutRaceOutcome<Value> {
        if Task.isCancelled {
            return .cancelled
        }
        let race = SynchronousFirstResult<TimeoutRaceOutcome<Value>>()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return .cancelled }
            let operationTask = BoundedTaskLifetime {
                do {
                    try Task.checkCancellation()
                    race.finish(.success(try await operation()))
                } catch is CancellationError {
                    race.finish(.cancelled)
                } catch {
                    race.finish(.failure(.init(error: error)))
                }
            }
            // Late registration fires immediately if cancellation won while
            // the child was being created, so no child misses cancellation.
            race.onFinish { operationTask.task.cancel() }
            let timeoutTask = BoundedTaskLifetime {
                // Unconditional finish: it is a no-op once the race has a winner,
                // and it still resolves the race if the caller's cancellation
                // tears down this sleep before anyone else finishes.
                try? await Task.sleep(for: duration)
                race.finish(.timeout)
            }
            race.onFinish { timeoutTask.task.cancel() }
            let outcome = await race.value()
            await BoundedTaskLifetime.cancelAndJoin(
                [operationTask, timeoutTask],
                within: .seconds(2),
                log: DebugLog.write
            )
            return outcome
        } onCancel: {
            race.finish(.cancelled)
        }
    }
}
