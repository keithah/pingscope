import Foundation

public actor AsyncFirstResult<Value: Sendable> {
    private var result: Value?
    private var continuationsByID: [UUID: CheckedContinuation<Value, Error>] = [:]

    public init() {}

    var pendingWaiterCount: Int { continuationsByID.count }

    public func finish(_ value: Value) {
        guard result == nil else { return }
        result = value
        let continuations = continuationsByID
        continuationsByID.removeAll()
        for continuation in continuations.values {
            continuation.resume(returning: value)
        }
    }

    /// Cancellation-aware: a cancelled waiter is removed and thrown out
    /// instead of suspending (and retaining its continuation) forever when
    /// no finisher ever runs.
    public func value() async throws -> Value {
        if let result {
            return result
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                continuationsByID[id] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let continuation = continuationsByID.removeValue(forKey: id) else { return }
        continuation.resume(throwing: CancellationError())
    }
}
