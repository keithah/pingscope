import Foundation

public struct LiveMonitorBackgroundTaskID: Equatable, Hashable, Sendable {
    public var rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }
}

public protocol LiveMonitorBackgroundTaskClient: Sendable {
    func beginBackgroundTask(named name: String, expirationHandler: @escaping @Sendable () -> Void) async -> LiveMonitorBackgroundTaskID?
    func endBackgroundTask(_ id: LiveMonitorBackgroundTaskID) async
}

public actor LiveMonitorBackgroundRuntime {
    private let client: any LiveMonitorBackgroundTaskClient
    private var activeTaskID: LiveMonitorBackgroundTaskID?
    private var expiringTaskID: LiveMonitorBackgroundTaskID?
    private var expirationHandler: (@Sendable () async -> Void)?
    private var stintGeneration = 0

    /// How long the app-level cleanup may run once the OS expiration handler has
    /// fired, before the background task is ended regardless. The default is
    /// well inside the few-second watchdog grace period.
    private let expirationCleanupDeadline: Duration

    public init(
        client: any LiveMonitorBackgroundTaskClient,
        expirationCleanupDeadline: Duration = .seconds(2)
    ) {
        self.client = client
        self.expirationCleanupDeadline = expirationCleanupDeadline
    }

    public func begin(expirationHandler: @escaping @Sendable () async -> Void) async {
        await end()
        stintGeneration += 1
        let generation = stintGeneration
        self.expirationHandler = expirationHandler

        let taskID = await client.beginBackgroundTask(named: "PingScope Live Monitor") { [weak self] in
            Task {
                await self?.expire(ifGeneration: generation)
            }
        }
        // Reentrancy guard: a concurrent begin() may have superseded this
        // stint while the begin call was suspended. End the orphaned task
        // immediately instead of leaking its ID (the generation-guarded
        // expiration path would refuse to end it later).
        guard generation == stintGeneration, activeTaskID == nil else {
            if let taskID {
                await client.endBackgroundTask(taskID)
            }
            return
        }
        activeTaskID = taskID
    }

    public func end() async {
        // Invalidate any begin() still suspended in the client call: it
        // would otherwise resume after we returned and install its task,
        // leaving an active background task with nobody to end it (the
        // generation guard in begin() then ends the orphan instead).
        stintGeneration += 1
        guard let activeTaskID else {
            expirationHandler = nil
            return
        }

        self.activeTaskID = nil
        expirationHandler = nil
        await client.endBackgroundTask(activeTaskID)
    }

    private func expire(ifGeneration generation: Int) async {
        // The OS expiration callback carries no task identity, so a delayed
        // expiration from a previous stint could otherwise end a freshly begun
        // task and run the new stint's cleanup with a full time budget left.
        guard generation == stintGeneration else { return }
        guard let activeTaskID else { return }

        self.activeTaskID = nil
        let handler = expirationHandler
        expirationHandler = nil

        // UIKit requires the background task to be ended promptly once its
        // expiration handler fires; overrunning the grace period gets the
        // process killed by the watchdog (0x8badf00d). But ending the OS task
        // first frees iOS to suspend the process before any cleanup has run,
        // losing the SQLite flush and leaving a stale Live Activity behind.
        // Give the cleanup a bounded slice of the grace period instead; the
        // deadline task guarantees endBackgroundTask fires even if the cleanup
        // stalls on I/O, and actor isolation makes ending exactly-once.
        expiringTaskID = activeTaskID
        let deadline = Task { [weak self, expirationCleanupDeadline] in
            try? await Task.sleep(for: expirationCleanupDeadline)
            guard !Task.isCancelled else { return }
            await self?.finishExpiration()
        }
        await handler?()
        deadline.cancel()
        await finishExpiration()
    }

    private func finishExpiration() async {
        guard let expiringTaskID else { return }
        self.expiringTaskID = nil
        await client.endBackgroundTask(expiringTaskID)
    }
}
