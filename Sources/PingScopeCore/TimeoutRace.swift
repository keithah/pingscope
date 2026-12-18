import Foundation

/// Outcome of a `TimeoutRace.run`: the first of completion, deadline, or
/// caller cancellation decides. Cancelled losers are joined only up to
/// `joinTimeout` before the outcome is returned, so a non-cooperative child
/// can add at most that bounded delay (pass `.zero` for immediate return).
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
/// child that ignores cancellation is abandoned after `joinTimeout` (two
/// seconds by default) instead of pinning its caller.
public enum TimeoutRace {
    /// Runs `operation`, returning `.timeout` if `duration` elapses first.
    /// If the caller is cancelled, the outcome is `.cancelled` and both
    /// children are cancelled. After the outcome settles, `run` awaits a
    /// bounded join of both children (`joinTimeout`, two seconds by default)
    /// before returning; a non-cooperative child is abandoned after that
    /// bound rather than pinning its caller. Pass `joinTimeout: .zero` when
    /// the caller needs the outcome without waiting for cleanup.
    public static func run<Value: Sendable>(
        _ duration: Duration,
        joinTimeout: Duration = .seconds(2),
        operation: @escaping @Sendable () async throws -> Value
    ) async -> TimeoutRaceOutcome<Value> {
        await run(
            duration,
            joinTimeout: joinTimeout,
            joinTimeoutSleeper: { timeout in try? await Task.sleep(for: timeout) },
            operation: operation
        )
    }

    static func run<Value: Sendable>(
        _ duration: Duration,
        joinTimeout: Duration,
        joinTimeoutSleeper: @escaping @Sendable (Duration) async -> Void,
        operation: @escaping @Sendable () async throws -> Value
    ) async -> TimeoutRaceOutcome<Value> {
        // A caller that is already cancelled must not be able to race a fast
        // operation to `.success` before the cancellation handler installs.
        if Task.isCancelled { return .cancelled }
        let race = SynchronousFirstResult<TimeoutRaceOutcome<Value>>()
        return await withTaskCancellationHandler {
            if Task.isCancelled {
                race.finish(.cancelled)
                return .cancelled
            }
            let operationTask = BoundedTaskLifetime {
                if Task.isCancelled {
                    race.finish(.cancelled)
                    return
                }
                do {
                    race.finish(.success(try await operation()))
                } catch is CancellationError {
                    if Task.isCancelled {
                        race.finish(.cancelled)
                    } else {
                        race.finish(.failure(.init(error: CancellationError())))
                    }
                } catch {
                    race.finish(.failure(.init(error: error)))
                }
            }
            let timeoutTask = BoundedTaskLifetime {
                // Unconditional finish: it is a no-op once the race has a winner,
                // and it still resolves the race if the caller's cancellation
                // tears down this sleep before anyone else finishes.
                try? await Task.sleep(for: duration)
                race.finish(.timeout)
            }
            if Task.isCancelled {
                race.finish(.cancelled)
                operationTask.task.cancel()
                timeoutTask.task.cancel()
            }
            let outcome = await race.value()
            await BoundedTaskLifetime.cancelAndJoin(
                [operationTask, timeoutTask],
                within: joinTimeout,
                timeoutSleeper: joinTimeoutSleeper
            )
            return outcome
        } onCancel: {
            // The handler is installed before either task can publish; a
            // cancellation arriving before handles register is observed by
            // the post-registration Task.isCancelled checks and cancels them.
            race.finish(.cancelled)
        }
    }
}
