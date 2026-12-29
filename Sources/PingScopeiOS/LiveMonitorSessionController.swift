import Foundation
import PingScopeCore
import PingScopeHistoryKit
import os

private let liveMonitorHistoryLogger = Logger(
    subsystem: "com.hadm.PingScope",
    category: "LiveHistory"
)

public typealias PingScopeIOSHistorySampleEnricher = @Sendable (PingResult) -> PingResult
public typealias PingScopeIOSMeasurementObserver = @Sendable (
    _ result: PingResult,
    _ previousStatus: HealthStatus,
    _ currentStatus: HealthStatus
) async -> Void

public enum PingScopeIOSResourceEfficiency {
    /// Preserves the former flattened `max` semantics without allocating a
    /// combined sample array. Individual series are not assumed chronological.
    public static func latestResult(in series: [PingScopeIOSHostGraphSeries]) -> PingResult? {
        series.compactMap { $0.samples.max { $0.timestamp < $1.timestamp } }
            .max { $0.timestamp < $1.timestamp }
    }
}

public enum PingScopeIOSWidgetCheapPublishGate {
    /// Conservatively skips sample construction only when no possible sample
    /// change could make the existing publish policy save this snapshot.
    public static func canSkipSampleConstruction(
        candidateWithoutSamples: WidgetSnapshot,
        previousSnapshot: WidgetSnapshot?,
        lastTimelineReloadAt: Date?,
        policy: WidgetSnapshotPublishPolicy
    ) -> Bool {
        guard let previousSnapshot,
              candidateWithoutSamples.hasSameWidgetState(as: previousSnapshot) else { return false }
        let heartbeatDue = candidateWithoutSamples.generatedAt.timeIntervalSince(previousSnapshot.generatedAt)
            >= policy.heartbeatInterval
        let sampleSaveCouldBeDue = candidateWithoutSamples.generatedAt.timeIntervalSince(
            lastTimelineReloadAt ?? .distantPast
        ) >= policy.timelineReloadInterval
        return !heartbeatDue && !sampleSaveCouldBeDue
    }
}

public enum PingScopeIOSRefreshCadence {
    public static let maximumCountdownRefreshInterval: Duration = .seconds(2)
    // The next-probe deadline only advances when a probe completes, so while
    // a probe is in flight this poll runs for its whole duration (up to the
    // host timeout). 250ms meant a full snapshot fan-out + presentation +
    // widget-candidate build at 4Hz on the main actor for that entire
    // window; 1s keeps the UI responsive without the burn.
    public static let inFlightProbePollInterval: Duration = .seconds(1)
    /// Keeps the widget/control snapshot heartbeat fresh even when a host's
    /// probe interval is longer than the widget staleness window.
    public static let maximumContinuousRefreshInterval: Duration = .seconds(300)

    public static func interval(
        nextProbeDeadline: Date,
        duration: MonitorSessionDuration,
        now: Date
    ) -> Duration {
        let remainingSeconds = nextProbeDeadline.timeIntervalSince(now)
        let probeAlignedInterval = remainingSeconds > 0
            ? Duration.seconds(remainingSeconds)
            : inFlightProbePollInterval
        guard duration != .continuous else {
            return min(probeAlignedInterval, maximumContinuousRefreshInterval)
        }
        return min(probeAlignedInterval, maximumCountdownRefreshInterval)
    }
}

/// Owns the refresh task without allowing the suspended task to retain its
/// owner. The iteration closure returns the absolute-deadline-derived sleep.
@MainActor
public final class PingScopeIOSRefreshLoopDriver {
    public typealias Sleeper = @Sendable (Duration) async throws -> Void

    private let sleeper: Sleeper
    private var task: Task<Void, Never>?
    private var generation = 0
    public private(set) var isRunning = false

    public init(sleeper: @escaping Sleeper = { duration in
        try await Task.sleep(for: duration)
    }) {
        self.sleeper = sleeper
    }

    public func start(
        iteration: @escaping @MainActor @Sendable () async -> Duration?
    ) {
        cancel()
        generation += 1
        let taskGeneration = generation
        let sleeper = sleeper
        isRunning = true
        task = Task { @MainActor [weak self] in
            defer { self?.finish(generation: taskGeneration) }
            while !Task.isCancelled {
                guard self != nil else { return }
                guard let interval = await iteration() else { return }
                do {
                    try await sleeper(interval)
                } catch {
                    return
                }
            }
        }
    }

    public func cancel() {
        generation += 1
        isRunning = false
        task?.cancel()
        task = nil
    }

    deinit {
        task?.cancel()
    }

    private func finish(generation taskGeneration: Int) {
        guard generation == taskGeneration else { return }
        isRunning = false
        task = nil
    }
}

public struct LiveMonitorSessionSnapshot: Equatable, Sendable {
    public var host: HostConfig
    public var session: MonitorSessionState?
    public var health: HostHealth
    public var series: SampleSeries

    public init(host: HostConfig, session: MonitorSessionState?, health: HostHealth, series: SampleSeries? = nil) {
        self.host = host
        self.session = session
        self.health = health
        self.series = series ?? SampleSeries(hostID: host.id)
    }
}

public actor LiveMonitorSessionController {
    private var host: HostConfig
    private let probeFactory: any ProbeFactory
    private let policy: MonitorSessionPolicy
    private let backgroundRuntimeLimit: Duration?
    private let historyStore: (any PingHistoryStore)?
    private let historyWriter: LiveHistoryWriteBuffer?
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private let historySampleEnricher: PingScopeIOSHistorySampleEnricher
    private let measurementObserver: PingScopeIOSMeasurementObserver
    private var session: MonitorSessionState?
    private var health: HostHealth
    private var series: SampleSeries
    private var loopTask: Task<Void, Never>?
    private var loopGeneration = 0
    private var cadenceInputs: CadenceInputs = .default
    private var currentNextProbeInterval: Duration
    private var currentNextProbeDeadline: Date

    /// `clock` paces the probe loop and `now` supplies its wall-clock reads, so
    /// tests can drive the loop deterministically instead of racing real sleeps.
    public init(
        host: HostConfig,
        probeFactory: any ProbeFactory = DefaultProbeFactory(flavor: .appStore),
        policy: MonitorSessionPolicy = MonitorSessionPolicy(),
        backgroundRuntimeLimit: Duration? = nil,
        historyStore: (any PingHistoryStore)? = nil,
        clock: any Clock<Duration> = ContinuousClock(),
        now: @escaping @Sendable () -> Date = { Date() },
        cadenceInputs: CadenceInputs = .default,
        historySampleEnricher: @escaping PingScopeIOSHistorySampleEnricher = { $0 },
        measurementObserver: @escaping PingScopeIOSMeasurementObserver = { _, _, _ in }
    ) {
        self.host = BuildFlavor.appStore.normalizedHost(host)
        self.probeFactory = probeFactory
        self.policy = policy
        self.backgroundRuntimeLimit = backgroundRuntimeLimit
        self.historyStore = historyStore
        self.historyWriter = historyStore.map { LiveHistoryWriteBuffer(store: $0) }
        self.clock = clock
        self.now = now
        self.cadenceInputs = cadenceInputs
        self.historySampleEnricher = historySampleEnricher
        self.measurementObserver = measurementObserver
        self.health = HostHealth(hostID: self.host.id, thresholds: self.host.thresholds)
        self.series = SampleSeries(hostID: self.host.id)
        self.currentNextProbeInterval = policy.probeInterval
        self.currentNextProbeDeadline = now().addingTimeInterval(policy.probeInterval.seconds)
    }

    /// Replaces focused monitoring while sharing the predecessor's pending
    /// history and destination. Call after stopping the predecessor; accepted
    /// samples (including a late observer completion) keep their original
    /// metadata and remain covered by the replacement's flush deadline.
    public init(
        replacing predecessor: LiveMonitorSessionController,
        host: HostConfig,
        policy: MonitorSessionPolicy = MonitorSessionPolicy(),
        cadenceInputs: CadenceInputs = .default
    ) {
        self.host = BuildFlavor.appStore.normalizedHost(host)
        self.probeFactory = predecessor.probeFactory
        self.policy = policy
        self.backgroundRuntimeLimit = predecessor.backgroundRuntimeLimit
        self.historyStore = predecessor.historyStore
        self.historyWriter = predecessor.historyWriter
        self.clock = predecessor.clock
        self.now = predecessor.now
        self.cadenceInputs = cadenceInputs
        self.historySampleEnricher = predecessor.historySampleEnricher
        self.measurementObserver = predecessor.measurementObserver
        self.health = HostHealth(hostID: self.host.id, thresholds: self.host.thresholds)
        self.series = SampleSeries(hostID: self.host.id)
        self.currentNextProbeInterval = policy.probeInterval
        self.currentNextProbeDeadline = predecessor.now().addingTimeInterval(policy.probeInterval.seconds)
    }

    public func start(duration: MonitorSessionDuration) async {
        await start(duration: duration, at: now())
    }

    public func setCadenceInputs(_ inputs: CadenceInputs) {
        cadenceInputs = inputs
    }

    public func start(duration: MonitorSessionDuration, at date: Date) async {
        cancelLoop()
        // Capture before the flush: a stop() landing during it bumps the
        // generation, and installing afterward would resurrect the session
        // the user just stopped.
        let generation = loopGeneration
        await historyWriter?.flushNow()
        guard generation == loopGeneration else { return }
        let newSession = MonitorSessionState(
            hostID: host.id,
            duration: duration,
            startedAt: date,
            policy: policy
        )
        session = newSession
        health = HostHealth(hostID: host.id, thresholds: host.thresholds)
        series = SampleSeries(hostID: host.id)
        currentNextProbeInterval = policy.probeInterval
        currentNextProbeDeadline = date
        startProbeLoop(startedAt: date, generation: generation)
    }

    public func stop(reason: MonitorSessionEndReason = .userStopped) async {
        await stop(reason: reason, at: now())
    }

    public func stop(reason: MonitorSessionEndReason, at date: Date) async {
        cancelLoop()
        finish(reason: reason, at: date)
        await historyWriter?.flushNow()
    }

    /// Drains buffered history without ending or resetting the live session.
    /// A failed write, deadline, or accepted sample still crossing its observer
    /// leaves completion unconfirmed so a later call can retry.
    @discardableResult
    public func flushHistory() async -> Bool {
        await historyWriter?.flushNow() ?? true
    }

    public func snapshot() -> LiveMonitorSessionSnapshot {
        LiveMonitorSessionSnapshot(host: host, session: session, health: health, series: series)
    }

    /// Restores the exact observable controller state captured before a
    /// reconciliation that was superseded while `stop()` was awaiting its
    /// history flush. Monitoring resumes on the preserved session without an
    /// immediate extra probe or resetting accumulated health and samples.
    public func restoreAfterSupersededReconciliation(
        from snapshot: LiveMonitorSessionSnapshot
    ) async {
        cancelLoop()
        host = BuildFlavor.appStore.normalizedHost(snapshot.host)
        session = snapshot.session
        health = snapshot.health
        series = snapshot.series
        let resumeBaseInterval = snapshot.session?.policy.probeInterval ?? policy.probeInterval
        let resumeInterval = cadenceInputs.effectiveInterval(base: resumeBaseInterval)
        currentNextProbeInterval = resumeInterval
        currentNextProbeDeadline = now().addingTimeInterval(resumeInterval.seconds)
        guard let restoredSession = snapshot.session,
              restoredSession.phase(at: now()) != .ended else {
            return
        }
        let generation = loopGeneration
        startProbeLoop(
            startedAt: restoredSession.startedAt,
            generation: generation,
            initialDelay: resumeInterval
        )
    }

    /// Applies presentation-only metadata without disturbing the active probe
    /// loop, session accounting, health, or accumulated samples.
    @discardableResult
    public func updatePresentationHost(_ updatedHost: HostConfig) -> Bool {
        guard host.id == updatedHost.id,
              host.isEnabled == updatedHost.isEnabled,
              host.hasSameProbeConfiguration(as: updatedHost) else {
            return false
        }
        // The caller supplies the complete accepted host, so equal fallback
        // values must also replace older foreign presentation metadata.
        host = updatedHost
        host.displayColor = updatedHost.displayColor?.validatedComponents
        return true
    }

    public func nextProbeInterval() async -> Duration {
        currentNextProbeInterval
    }

    public func nextProbeDeadline() async -> Date {
        currentNextProbeDeadline
    }

    func historyWriterDiagnosticsForTesting() async -> (
        pendingCount: Int,
        consecutiveFailureCount: Int,
        activeForcedFlushWaiterCount: Int
    )? {
        await historyWriter?.diagnosticsForTesting()
    }

    private func cancelLoop() {
        loopGeneration += 1
        guard let task = loopTask else { return }
        loopTask = nil
        task.cancel()
    }

    private struct ProbeLoopStep: Sendable {
        let idleBackoff: ProbeIdleBackoffTracker
        let nextInterval: Duration?
    }

    /// The task deliberately holds the controller weakly between iterations.
    /// A continuous session can sleep for a long time; retaining the actor for
    /// that sleep would make a dropped scope/controller impossible to release.
    private func startProbeLoop(
        startedAt: Date,
        generation: Int,
        initialDelay: Duration? = nil
    ) {
        let clock = clock
        loopTask = Task { [weak self, clock] in
            var idleBackoff = ProbeIdleBackoffTracker()
            var delay = initialDelay

            while !Task.isCancelled {
                if let delay {
                    do {
                        try await clock.sleep(for: delay)
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled,
                      let step = await self?.runProbeLoopStep(
                          startedAt: startedAt,
                          generation: generation,
                          idleBackoff: idleBackoff
                      ) else {
                    return
                }
                idleBackoff = step.idleBackoff
                guard let nextInterval = step.nextInterval else { return }
                delay = nextInterval
            }
        }
    }

    private func runProbeLoopStep(
        startedAt: Date,
        generation: Int,
        idleBackoff: ProbeIdleBackoffTracker
    ) async -> ProbeLoopStep? {
        guard generation == loopGeneration else { return nil }
        guard host.isEnabled else {
            finish(reason: .completed, at: self.now())
            return nil
        }
        guard host.hasSupportedMethod else {
            // Never probe a foreign method with the TCP fallback. Surface the
            // unsupported reason in the UI and session rather than ending as
            // a normal timed completion with no explanation.
            let unsupportedResult = PingResult.failure(
                hostID: host.id,
                reason: .unsupportedMethod,
                timestamp: self.now()
            ).withHostMetadata(from: host)
            health.latestResult = unsupportedResult
            session = session?.updating(with: unsupportedResult)
            finish(reason: .unsupportedMethod, at: self.now())
            return nil
        }
        let now = now()
        if shouldEndForSelectedDuration(at: now) {
            finish(reason: .completed, at: now)
            return nil
        }
        if shouldEndForBackgroundRuntime(startedAt: startedAt, at: now) {
            finish(reason: .backgroundRuntimeExpired, at: now)
            return nil
        }

        let probe = await probeFactory.makeProbe(for: host.method)
        let result = await probe.measure(host)
        guard !Task.isCancelled, generation == loopGeneration else { return nil }
        let statusTransition = await ingest(result)
        var nextIdleBackoff = idleBackoff
        let nextInterval = nextIdleBackoff.interval(
            after: result,
            previousStatus: statusTransition.previous,
            currentStatus: statusTransition.current,
            baseInterval: policy.probeInterval
        )
        let effectiveInterval = cadenceInputs.effectiveInterval(base: nextInterval)
        currentNextProbeInterval = effectiveInterval
        currentNextProbeDeadline = self.now().addingTimeInterval(effectiveInterval.seconds)
        return ProbeLoopStep(idleBackoff: nextIdleBackoff, nextInterval: effectiveInterval)
    }

    private func shouldEndForSelectedDuration(at date: Date) -> Bool {
        guard let session else { return true }
        guard let scheduledEndAt = session.scheduledEndAt else { return false }
        return date >= scheduledEndAt
    }

    private func shouldEndForBackgroundRuntime(startedAt: Date, at date: Date) -> Bool {
        guard let backgroundRuntimeLimit else { return false }
        return date.timeIntervalSince(startedAt) >= backgroundRuntimeLimit.seconds
    }

    private func ingest(_ result: PingResult) async -> (previous: HealthStatus, current: HealthStatus) {
        // Register synchronously before live acceptance can cross an await.
        // Focused replacements share this writer and must see the same work.
        historyWriter?.beginAcceptedIngest()
        defer { historyWriter?.endAcceptedIngest() }
        let previousStatus = health.status
        health.ingest(result)
        let currentStatus = health.status
        series.append(result)
        session = session?.updating(with: result)
        await measurementObserver(result, previousStatus, currentStatus)
        // The measurement was already accepted into live health/series
        // above; preserve it in history even if a stop landed during the
        // observer (the buffer's delayed flush still persists it). The
        // generation guard in runProbeLoopStep prevents further probes.
        await historyWriter?.append(historySampleEnricher(result))
        return (previousStatus, currentStatus)
    }

    private func finish(reason: MonitorSessionEndReason, at date: Date) {
        session = session?.ending(at: date, reason: reason)
    }
}

private final class LiveHistoryAcceptedIngests: @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        var count = 0
        var revision: UInt64 = 0
    }

    private let lock = NSLock()
    private var value = Snapshot()

    func begin() {
        lock.withLock {
            value.count += 1
            value.revision &+= 1
        }
    }

    func end() {
        lock.withLock { value.count -= 1 }
    }

    func snapshot() -> Snapshot {
        lock.withLock { value }
    }
}

actor LiveHistoryWriteBuffer {
    private let store: any PingHistoryStore
    private let maxBatchSize: Int
    private let flushDelay: Duration
    private let flushDeadline: Duration
    private var pending: BoundedBuffer<PingResult>
    private var flushTask: Task<Void, Never>?
    private var forcedDrain: AsyncFirstResult<Bool>?
    private var consecutiveFailureCount = 0
    private var lastFailureLogAt: Date?
    private var activeForcedFlushWaiterCount = 0
    private nonisolated let acceptedIngests = LiveHistoryAcceptedIngests()
    private var flushWaitObserverForTesting: (@Sendable () async -> Void)?

    init(
        store: any PingHistoryStore,
        maxBatchSize: Int = 16,
        maxPendingResults: Int = 512,
        flushDelay: Duration = .seconds(2),
        flushDeadline: Duration = .seconds(2)
    ) {
        self.store = store
        self.maxBatchSize = max(1, maxBatchSize)
        self.pending = BoundedBuffer(capacity: max(self.maxBatchSize, maxPendingResults))
        self.flushDelay = flushDelay
        self.flushDeadline = flushDeadline
    }

    func append(_ result: PingResult) {
        pending.append(result)
        if pending.count >= maxBatchSize {
            scheduleImmediateFlush()
        } else {
            scheduleDelayedFlush()
        }
    }

    nonisolated func beginAcceptedIngest() {
        acceptedIngests.begin()
    }

    nonisolated func endAcceptedIngest() {
        acceptedIngests.end()
    }

    @discardableResult
    func flushNow() async -> Bool {
        let acceptanceBeforeFlush = acceptedIngests.snapshot()
        // Bound the entire drain (default 2s) so a failing store
        // (retry backoff up to 8s, or a stuck append) cannot wedge flush
        // callers. Retain the same drain across deadlines, including any
        // scheduled write already in flight, so later flushes join it.
        // Only the completion observer and deadline are cancelled; the
        // durable write continues and is never duplicated.
        let completion = startForcedDrain()
        activeForcedFlushWaiterCount += 1
        defer { activeForcedFlushWaiterCount -= 1 }
        // Stop can run from an already-cancelled lifecycle task. Shield the
        // bounded wait from cancellation while leaving the durable drain
        // independent of any caller's deadline.
        let completed = await Task.detached { [flushDeadline, flushWaitObserverForTesting] in
            let outcome = await TimeoutRace.run(flushDeadline, joinTimeout: .zero) {
                await flushWaitObserverForTesting?()
                return try await completion.value()
            }
            guard case let .success(drained) = outcome else { return false }
            return drained
        }.value
        let acceptanceAfterFlush = acceptedIngests.snapshot()
        // A stable, empty acceptance set proves no live sample is still
        // waiting to enter this writer. Changes during the attempt return
        // false conservatively, even if that new sample has already landed.
        let fullyDrained = completed
            && acceptanceBeforeFlush.count == 0
            && acceptanceBeforeFlush == acceptanceAfterFlush
        if !fullyDrained {
            NSLog("PingScope iOS history forced flush incomplete pending=\(pending.count)")
        }
        return fullyDrained
    }

    private func startForcedDrain() -> AsyncFirstResult<Bool> {
        if let forcedDrain { return forcedDrain }
        let completion = AsyncFirstResult<Bool>()
        forcedDrain = completion
        let scheduled = flushTask
        flushTask = nil
        scheduled?.cancel()
        Task {
            await scheduled?.value
            let completed = await drainAll()
            forcedDrain = nil
            if !pending.isEmpty { scheduleDelayedFlush() }
            await completion.finish(completed)
        }
        return completion
    }

    func diagnosticsForTesting() -> (pendingCount: Int, consecutiveFailureCount: Int, activeForcedFlushWaiterCount: Int) {
        (pending.count, consecutiveFailureCount, activeForcedFlushWaiterCount)
    }

    func setFlushWaitObserverForTesting(_ observer: (@Sendable () async -> Void)?) {
        flushWaitObserverForTesting = observer
    }

    private func scheduleDelayedFlush() {
        guard flushTask == nil, forcedDrain == nil else { return }
        flushTask = Task { [flushDelay] in
            do {
                try await Task.sleep(for: flushDelay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await flushScheduled()
        }
    }

    private func scheduleImmediateFlush() {
        guard flushTask == nil, forcedDrain == nil else { return }
        flushTask = Task {
            guard !Task.isCancelled else { return }
            await flushScheduled()
        }
    }

    private func flushScheduled() async {
        await drainOneBatch()
        flushTask = nil
        if pending.count >= maxBatchSize {
            scheduleImmediateFlush()
        } else if !pending.isEmpty {
            scheduleDelayedFlush()
        }
    }

    @discardableResult
    private func drainAll() async -> Bool {
        while !pending.isEmpty {
            guard await drainOneBatch() else { return false }
        }
        return true
    }

    @discardableResult
    private func drainOneBatch() async -> Bool {
        guard !pending.isEmpty else { return true }
        let batch = pending.popPrefix(maxBatchSize)
        do {
            try await store.appendAndWait(batch)
            if consecutiveFailureCount > 0 {
                NSLog("PingScope iOS history writes recovered pending=\(pending.count)")
            }
            consecutiveFailureCount = 0
            lastFailureLogAt = nil
            return true
        } catch {
            pending.prepend(contentsOf: batch)
            consecutiveFailureCount += 1
            logFailureIfNeeded(error)
            await retryBackoff()
            return false
        }
    }

    private func logFailureIfNeeded(_ error: Error) {
        let now = Date()
        if let lastFailureLogAt, now.timeIntervalSince(lastFailureLogAt) < 60 {
            return
        }
        lastFailureLogAt = now
        liveMonitorHistoryLogger.error(
            "History write failed failures=\(self.consecutiveFailureCount, privacy: .public) pending=\(self.pending.count, privacy: .public) dropped=\(self.pending.droppedCount, privacy: .public) error=\(error.localizedDescription, privacy: .private)"
        )
    }

    private func retryBackoff() async {
        let exponent = min(consecutiveFailureCount - 1, 5)
        let milliseconds = 250 * (1 << exponent)
        try? await Task.sleep(for: .milliseconds(Double(milliseconds)))
    }

}
