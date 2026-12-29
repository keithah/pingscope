import Foundation

/// A first-result cell whose winner can be claimed synchronously from a task
/// cancellation handler. Actor hops are deliberately avoided so cancellation
/// ordering cannot be inverted by executor scheduling.
final class SynchronousFirstResult<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var hasFinished = false
    private var result: Value?
    private var continuations: [CheckedContinuation<Value, Never>] = []
    private var finishHandlers: [@Sendable () -> Void] = []

    func finish(_ value: Value) {
        let (waiting, handlers) = lock.withLock {
            guard !hasFinished else {
                return ([] as [CheckedContinuation<Value, Never>], [] as [@Sendable () -> Void])
            }
            hasFinished = true
            result = value
            let waiting = continuations
            continuations.removeAll()
            let handlers = finishHandlers
            finishHandlers.removeAll()
            return (waiting, handlers)
        }
        handlers.forEach { $0() }
        waiting.forEach { $0.resume(returning: value) }
    }

    /// Runs `handler` once the first result is set, or immediately if it is
    /// already set.
    func onFinish(_ handler: @escaping @Sendable () -> Void) {
        let runNow = lock.withLock { () -> Bool in
            if hasFinished { return true }
            finishHandlers.append(handler)
            return false
        }
        if runNow { handler() }
    }

    func value() async -> Value {
        await withCheckedContinuation { continuation in
            let completed = lock.withLock { () -> Value? in
                if hasFinished {
                    return result
                }
                continuations.append(continuation)
                return nil
            }
            if let completed {
                continuation.resume(returning: completed)
            }
        }
    }
}
