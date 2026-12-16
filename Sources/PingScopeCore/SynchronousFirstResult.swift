import Foundation

/// A first-result cell whose winner can be claimed synchronously from a task
/// cancellation handler. Actor hops are deliberately avoided so cancellation
/// ordering cannot be inverted by executor scheduling.
final class SynchronousFirstResult<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Value?
    private var continuations: [CheckedContinuation<Value, Never>] = []

    func finish(_ value: Value) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Value, Never>] in
            guard result == nil else { return [] }
            result = value
            let waiting = continuations
            continuations.removeAll()
            return waiting
        }
        waiting.forEach { $0.resume(returning: value) }
    }

    func value() async -> Value {
        await withCheckedContinuation { continuation in
            let completed = lock.withLock { () -> Value? in
                if let result {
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
