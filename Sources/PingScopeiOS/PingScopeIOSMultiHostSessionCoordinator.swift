import Foundation
import PingScopeCore
import PingScopeHistoryKit

public protocol PingScopeIOSMultiHostSessionControlling: Sendable {
    func start(duration: MonitorSessionDuration, at date: Date) async
    func stop(reason: MonitorSessionEndReason, at date: Date) async
    func flushHistory() async -> Bool
    func restoreAfterSupersededReconciliation(from snapshot: LiveMonitorSessionSnapshot) async
    func snapshot() async -> LiveMonitorSessionSnapshot
    func setCadenceInputs(_ inputs: CadenceInputs) async
    func nextProbeInterval() async -> Duration
    func nextProbeDeadline() async -> Date
}

public extension PingScopeIOSMultiHostSessionControlling {
    func setCadenceInputs(_ inputs: CadenceInputs) async {}

    func nextProbeInterval() async -> Duration {
        MonitorSessionPolicy().probeInterval
    }

    func nextProbeDeadline() async -> Date {
        Date().addingTimeInterval((await nextProbeInterval()).seconds)
    }
}

extension LiveMonitorSessionController: PingScopeIOSMultiHostSessionControlling {}

public struct PingScopeIOSAllHostPresentationCache {
    public struct Resolution: Sendable {
        public let rows: [PingScopeIOSHostRowSnapshot]
        public let series: [PingScopeIOSHostGraphSeries]
        public let recomputedHostIDs: [UUID]
        public let reusedHostIDs: [UUID]
        public let hasPresentationChanges: Bool
        public let latestResult: PingResult?

        public func valueIfPresentationChanged<Value>(
            _ build: () -> Value
        ) -> Value? {
            guard hasPresentationChanges else { return nil }
            return build()
        }
    }

    private struct InputKey: Equatable {
        let host: HostConfig
        let health: HostHealth
        let samples: AppendOnlySequenceFingerprint<UUID>
        let isStale: Bool
    }

    private struct Entry {
        let key: InputKey
        let row: PingScopeIOSHostRowSnapshot
        let series: PingScopeIOSHostGraphSeries
        let latestResult: PingResult?
    }

    private var entriesByHostID: [UUID: Entry] = [:]
    private var orderedHostIDs: [UUID] = []

    public init() {}

    public mutating func resolve(_ snapshots: [LiveMonitorSessionSnapshot]) -> Resolution {
        var nextEntries: [UUID: Entry] = [:]
        nextEntries.reserveCapacity(snapshots.count)
        var rows: [PingScopeIOSHostRowSnapshot] = []
        var series: [PingScopeIOSHostGraphSeries] = []
        var recomputedHostIDs: [UUID] = []
        var reusedHostIDs: [UUID] = []
        rows.reserveCapacity(snapshots.count)
        series.reserveCapacity(snapshots.count)

        for snapshot in snapshots {
            let isStale = snapshot.session.map { $0.phase() != .live } ?? false
            let key = InputKey(
                host: snapshot.host,
                health: snapshot.health,
                samples: AppendOnlySequenceFingerprint(samples: snapshot.series.samples),
                isStale: isStale
            )
            let entry: Entry
            if let cached = entriesByHostID[snapshot.host.id], cached.key == key {
                entry = cached
                reusedHostIDs.append(snapshot.host.id)
            } else {
                entry = Entry(
                    key: key,
                    row: PingScopeIOSHostRowSnapshot(
                        host: snapshot.host,
                        health: snapshot.health,
                        samples: snapshot.series.samples,
                        isStale: isStale
                    ),
                    series: PingScopeIOSHostGraphSeries(
                        host: snapshot.host,
                        samples: snapshot.series.samples
                    ),
                    latestResult: snapshot.series.samples.max { $0.timestamp < $1.timestamp }
                )
                recomputedHostIDs.append(snapshot.host.id)
            }
            nextEntries[snapshot.host.id] = entry
            rows.append(entry.row)
            series.append(entry.series)
        }

        let nextOrder = snapshots.map(\.host.id)
        let hasPresentationChanges = nextOrder != orderedHostIDs
            || !recomputedHostIDs.isEmpty
            || nextEntries.count != entriesByHostID.count
        entriesByHostID = nextEntries
        orderedHostIDs = nextOrder
        return Resolution(
            rows: rows,
            series: series,
            recomputedHostIDs: recomputedHostIDs,
            reusedHostIDs: reusedHostIDs,
            hasPresentationChanges: hasPresentationChanges,
            latestResult: PingScopeIOSResourceEfficiency.latestResult(in: series)
        )
    }
}

public protocol PingScopeIOSMultiHostSessionControllerFactory: Sendable {
    func makeController(
        for host: HostConfig,
        historyStore: (any PingHistoryStore)?,
        historySampleEnricher: @escaping PingScopeIOSHistorySampleEnricher,
        measurementObserver: @escaping PingScopeIOSMeasurementObserver
    ) async -> any PingScopeIOSMultiHostSessionControlling
}

public struct DefaultPingScopeIOSMultiHostSessionControllerFactory: PingScopeIOSMultiHostSessionControllerFactory {
    public init() {}

    public func makeController(
        for host: HostConfig,
        historyStore: (any PingHistoryStore)?,
        historySampleEnricher: @escaping PingScopeIOSHistorySampleEnricher,
        measurementObserver: @escaping PingScopeIOSMeasurementObserver
    ) async -> any PingScopeIOSMultiHostSessionControlling {
        LiveMonitorSessionController(
            host: host,
            historyStore: historyStore,
            historySampleEnricher: historySampleEnricher,
            measurementObserver: measurementObserver
        )
    }
}

public struct PingScopeIOSMultiHostSessionState: Equatable, Sendable {
    public var duration: MonitorSessionDuration
    public var startedAt: Date
    public var endedAt: Date?
    public var endReason: MonitorSessionEndReason?

    public init(
        duration: MonitorSessionDuration,
        startedAt: Date,
        endedAt: Date? = nil,
        endReason: MonitorSessionEndReason? = nil
    ) {
        self.duration = duration
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.endReason = endReason
    }

    public var scheduledEndAt: Date? {
        guard let duration = duration.duration else { return nil }
        return startedAt.addingTimeInterval(duration.seconds)
    }

    public func remainingDuration(at date: Date = Date()) -> Duration {
        guard endedAt == nil, let scheduledEndAt else { return .zero }
        return .milliseconds(max(0, scheduledEndAt.timeIntervalSince(date)) * 1_000)
    }

    public func isActive(at date: Date = Date()) -> Bool {
        guard endedAt == nil else { return false }
        guard let scheduledEndAt else { return true }
        return date < scheduledEndAt
    }

    func ending(at date: Date, reason: MonitorSessionEndReason) -> Self {
        var copy = self
        copy.endedAt = date
        copy.endReason = reason
        return copy
    }
}

/// Keeps a queued widget's rows tied to their collection, run, and controller
/// lifetimes, even when distinct runs share a wall-clock start time.
public struct PingScopeIOSMultiHostWidgetInput: Sendable {
    public let session: PingScopeIOSMultiHostSessionState?
    public let snapshots: [LiveMonitorSessionSnapshot]
    fileprivate let sessionRevision: UInt
    fileprivate let controllerGenerations: [UUID]
    fileprivate let collectionToken: UUID
}

private actor PingScopeIOSMultiHostLifecycleTransactions {
    private var tail: Task<Void, Never>?

    func perform<Result: Sendable>(
        _ transaction: @escaping @Sendable () async -> Result
    ) async -> Result {
        let previous = tail
        // The detached transaction is intentionally independent of the caller:
        // cancelling one lifecycle caller must not abandon the shared queue.
        let result = Task.detached { [previous, transaction] in
            await previous?.value
            return await transaction()
        }
        tail = Task.detached {
            _ = await result.value
        }
        return await result.value
    }
}

public actor PingScopeIOSMultiHostSessionCoordinator {
    private struct ControllerEntry: Sendable {
        var host: HostConfig
        let controller: any PingScopeIOSMultiHostSessionControlling
        let generation = UUID()
    }

    private struct RetiredHistoryEntry: Sendable {
        let entry: ControllerEntry
        let retirementID = UUID()
    }

    private struct ConditionalReconciliation: Sendable {
        let beforeDestructiveCommit: @MainActor @Sendable () async -> Void
        let isCurrent: @MainActor @Sendable () -> Bool
    }

    private struct ReconciliationRollbackState: Sendable {
        let controllers: [UUID: ControllerEntry]
        let orderedHostIDs: [UUID]
        let aggregateSession: PingScopeIOSMultiHostSessionState?
        let pendingStartDuration: MonitorSessionDuration?
        let preservedSeries: [UUID: SampleSeries]
        let snapshotsByHostID: [UUID: LiveMonitorSessionSnapshot]
    }

    private let historyStore: (any PingHistoryStore)?
    private let controllerFactory: any PingScopeIOSMultiHostSessionControllerFactory
    private let now: @Sendable () -> Date
    private let historySampleEnricher: PingScopeIOSHistorySampleEnricher
    private let measurementObserver: PingScopeIOSMeasurementObserver
    private let lifecycleTransactions = PingScopeIOSMultiHostLifecycleTransactions()
    private var controllers: [UUID: ControllerEntry] = [:]
    private var retiredHistoryEntries: [UUID: RetiredHistoryEntry] = [:]
    private var orderedHostIDs: [UUID] = []
    /// The topology readers are allowed to see. Replaced wholesale only at
    /// reconcile commit/rollback, so concurrent snapshot/deadline readers
    /// never observe a half-applied transaction (some hosts replaced, others
    /// not yet). Transaction-internal writers keep using
    /// controllers/orderedHostIDs directly.
    private var visibleEntries: [ControllerEntry] = []
    private var aggregateSessionRevision: UInt = 0
    private var aggregateSession: PingScopeIOSMultiHostSessionState? {
        didSet { aggregateSessionRevision &+= 1 }
    }
    private var isStartingSession = false
    private var widgetSnapshotCollectionToken: UUID?
    /// Duration of a Start issued while no hosts were enabled. The aggregate
    /// session is shown as ended immediately (no phantom active session),
    /// but this intent lets a host enabled later start without a new Start.
    private var pendingStartDuration: MonitorSessionDuration?
    private var seriesPreservedForScopeRoundTrip: [UUID: SampleSeries] = [:]
    private var isSuspendedForScopeChange = false
    private var cadenceInputs: CadenceInputs = .default

    public init(
        historyStore: (any PingHistoryStore)? = nil,
        controllerFactory: any PingScopeIOSMultiHostSessionControllerFactory = DefaultPingScopeIOSMultiHostSessionControllerFactory(),
        now: @escaping @Sendable () -> Date = { Date() },
        historySampleEnricher: @escaping PingScopeIOSHistorySampleEnricher = { $0 },
        measurementObserver: @escaping PingScopeIOSMeasurementObserver = { _, _, _ in }
    ) {
        self.historyStore = historyStore
        self.controllerFactory = controllerFactory
        self.now = now
        self.historySampleEnricher = historySampleEnricher
        self.measurementObserver = measurementObserver
    }

    public func start(duration: MonitorSessionDuration) async {
        await lifecycleTransactions.perform { [weak self] in
            await self?.startTransaction(duration: duration)
        }
    }

    public func stop(reason: MonitorSessionEndReason = .userStopped) async {
        await lifecycleTransactions.perform { [weak self] in
            await self?.stopTransaction(reason: reason)
        }
    }

    /// Flushes current and retired history owners without changing live state.
    @discardableResult
    public func flushHistory() async -> Bool {
        await lifecycleTransactions.perform { [weak self] in
            guard let self else { return true }
            return await self.flushHistoryTransaction()
        }
    }

    public func setCadenceInputs(_ inputs: CadenceInputs) async {
        cadenceInputs = inputs
        let orderedEntries = orderedHostIDs.compactMap { controllers[$0] }
        await withTaskGroup(of: Void.self) { group in
            for entry in orderedEntries {
                group.addTask {
                    await entry.controller.setCadenceInputs(inputs)
                }
            }
        }
    }

    public func suspendForScopeChange() async {
        await lifecycleTransactions.perform { [weak self] in
            await self?.suspendForScopeChangeTransaction()
        }
    }

    public func reconcile(hosts: [HostConfig]) async {
        _ = await lifecycleTransactions.perform { [weak self] in
            guard let self else { return false }
            return await self.reconcileTransaction(hosts: hosts, conditional: nil)
        }
    }

    /// Applies an accepted host topology transactionally. If a newer host
    /// mutation arrives while a controller stop/start is suspended, the prior
    /// topology, aggregate session, and captured series are restored before
    /// the caller retries from the latest shared state.
    @discardableResult
    public func reconcileIfCurrent(
        hosts: [HostConfig],
        beforeDestructiveCommit: @escaping @MainActor @Sendable () async -> Void = {},
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async -> Bool {
        let conditional = ConditionalReconciliation(
            beforeDestructiveCommit: beforeDestructiveCommit,
            isCurrent: isCurrent
        )
        return await lifecycleTransactions.perform { [weak self] in
            guard let self else { return false }
            return await self.reconcileTransaction(hosts: hosts, conditional: conditional)
        }
    }

    private func startTransaction(duration: MonitorSessionDuration) async {
        isStartingSession = true
        defer {
            isStartingSession = false
            aggregateSessionRevision &+= 1
        }
        if !isSuspendedForScopeChange {
            seriesPreservedForScopeRoundTrip.removeAll(keepingCapacity: true)
        }
        isSuspendedForScopeChange = false
        let startedAt = now()
        let orderedEntries = orderedHostIDs.compactMap { controllers[$0] }
        guard !orderedEntries.isEmpty else {
            // Zero enabled hosts: don't publish a phantom active session, but
            // remember the Start intent so a host enabled later is monitored
            // without requiring another Start.
            pendingStartDuration = duration
            aggregateSession = PingScopeIOSMultiHostSessionState(duration: duration, startedAt: startedAt)
                .ending(at: startedAt, reason: .completed)
            return
        }
        pendingStartDuration = nil
        aggregateSession = PingScopeIOSMultiHostSessionState(duration: duration, startedAt: startedAt)
        await withTaskGroup(of: Void.self) { group in
            for entry in orderedEntries {
                group.addTask {
                    await entry.controller.start(duration: duration, at: startedAt)
                }
            }
        }
    }

    private func stopTransaction(reason: MonitorSessionEndReason) async {
        isSuspendedForScopeChange = false
        seriesPreservedForScopeRoundTrip.removeAll(keepingCapacity: true)
        // A zero-host start auto-ends as .completed, and the app reports that
        // completion through stop(.completed); keep the pending Start intent
        // in that case so enabling a host later still begins monitoring. A
        // user stop always clears it.
        let retainPendingZeroHostStart = reason == .completed
            && orderedHostIDs.isEmpty
            && aggregateSession?.endReason == .completed
            && pendingStartDuration != nil
        if !retainPendingZeroHostStart {
            pendingStartDuration = nil
        }
        await stopControllers(reason: reason)
    }

    private func flushHistoryTransaction() async -> Bool {
        let orderedEntries = orderedHostIDs.compactMap { controllers[$0] }
        let retiredEntries = Array(retiredHistoryEntries.values)
        return await withTaskGroup(of: (UUID, UUID?, Bool).self, returning: Bool.self) { group in
            for entry in orderedEntries {
                group.addTask { (entry.generation, nil, await entry.controller.flushHistory()) }
            }
            for retired in retiredEntries {
                group.addTask {
                    (retired.entry.generation, retired.retirementID, await retired.entry.controller.flushHistory())
                }
            }
            var completed = true
            for await (generation, retirementID, flushed) in group {
                if !flushed {
                    completed = false
                } else if let retirementID {
                    finishHistoryRetirement(generation: generation, retirementID: retirementID)
                }
            }
            return completed
        }
    }

    private func suspendForScopeChangeTransaction() async {
        pendingStartDuration = nil
        let snapshots = await orderedSnapshotsLocked()
        seriesPreservedForScopeRoundTrip = Dictionary(
            snapshots.map { ($0.host.id, $0.series) },
            uniquingKeysWith: { first, _ in first }
        )
        isSuspendedForScopeChange = true
        await stopControllers(reason: .scopeSuspended)
    }

    private func stopControllers(reason: MonitorSessionEndReason) async {
        let stoppedAt = now()
        // Publish the aggregate end before the fan-out: readers must never
        // observe a still-active aggregate over already-stopped controllers.
        aggregateSession = aggregateSession?.ending(at: stoppedAt, reason: reason)
        let orderedEntries = orderedHostIDs.compactMap { controllers[$0] }
        await withTaskGroup(of: Void.self) { group in
            for entry in orderedEntries {
                group.addTask {
                    await entry.controller.stop(reason: reason, at: stoppedAt)
                }
            }
        }
    }

    public func session() -> PingScopeIOSMultiHostSessionState? {
        aggregateSession
    }

    /// Returns snapshots in the saved enabled-host order used for lifecycle fan-out.
    /// Captures the published topology atomically at entry: a reconcile
    /// committing mid-fetch cannot leak a mixed-generation result, and the
    /// fetch itself deliberately does not queue behind lifecycle
    /// transactions (callers may hold gates that only a later reconcile
    /// releases).
    public func orderedSnapshots() async -> [LiveMonitorSessionSnapshot] {
        await orderedSnapshotsLocked()
    }

    /// Resolves the measurements and aggregate state for a queued widget write.
    /// A nil result defers a write while Start is incomplete, the run changes,
    /// or a newer collection supersedes this one. Readers never join the lifecycle queue.
    public func widgetSnapshotInput(
        reusing suppliedInput: PingScopeIOSMultiHostWidgetInput? = nil
    ) async -> PingScopeIOSMultiHostWidgetInput? {
        guard !isStartingSession else { return nil }
        let session = aggregateSession
        let sessionRevision = aggregateSessionRevision
        let entries = visibleEntries
        let controllerGenerations = entries.map(\.generation)
        func matchesCurrentRun(_ snapshots: [LiveMonitorSessionSnapshot]) -> Bool {
            guard snapshots.count == entries.count else { return false }
            return zip(snapshots, entries).allSatisfy { snapshot, entry in
                let effectiveHost = BuildFlavor.appStore.normalizedHost(entry.host)
                guard snapshot.host.id == entry.host.id,
                      snapshot.host.hasSameProbeConfiguration(as: effectiveHost) else { return false }
                if snapshot.session?.startedAt == session?.startedAt { return true }
                // A host added while stopped has no run yet. Its fresh empty
                // state is valid alongside the previous run's ended rows.
                return session?.endedAt != nil && snapshot.session == nil
                    && snapshot.series.samples.isEmpty && snapshot.health.latestResult == nil
            }
        }
        let snapshots: [LiveMonitorSessionSnapshot]
        let collectionToken: UUID
        if let suppliedInput,
           suppliedInput.sessionRevision == sessionRevision,
           suppliedInput.controllerGenerations == controllerGenerations,
           suppliedInput.collectionToken == widgetSnapshotCollectionToken,
           matchesCurrentRun(suppliedInput.snapshots) {
            snapshots = suppliedInput.snapshots
            collectionToken = suppliedInput.collectionToken
        } else {
            // Claim freshness before suspending: an older overlapping read
            // must not regain ownership merely by completing last.
            collectionToken = UUID()
            widgetSnapshotCollectionToken = collectionToken
            snapshots = await orderedSnapshotsLocked()
        }
        // A Start may reuse a wall-clock timestamp, so revalidate the mutation
        // revision as well as the controller topology after the fan-out.
        guard !isStartingSession,
              collectionToken == widgetSnapshotCollectionToken,
              sessionRevision == aggregateSessionRevision,
              controllerGenerations == visibleEntries.map(\.generation),
              matchesCurrentRun(snapshots) else { return nil }
        return PingScopeIOSMultiHostWidgetInput(
            session: session,
            snapshots: snapshots,
            sessionRevision: sessionRevision,
            controllerGenerations: controllerGenerations,
            collectionToken: collectionToken
        )
    }

    private func orderedSnapshotsLocked() async -> [LiveMonitorSessionSnapshot] {
        let orderedEntries = visibleEntries
        return await withTaskGroup(of: (Int, LiveMonitorSessionSnapshot).self, returning: [LiveMonitorSessionSnapshot].self) { group in
            for (index, entry) in orderedEntries.enumerated() {
                group.addTask {
                    var snapshot = await entry.controller.snapshot()
                    // The entry owns accepted metadata. Clear older foreign
                    // values before copying it, while retaining the controller's
                    // actual (possibly normalized) probe configuration.
                    snapshot.host.tier = entry.host.tier
                    snapshot.host.notifications = entry.host.notifications
                    snapshot.host = snapshot.host.applyingPresentationMetadata(from: entry.host)
                    return (index, snapshot)
                }
            }
            var snapshots = Array<LiveMonitorSessionSnapshot?>(repeating: nil, count: orderedEntries.count)
            for await (index, snapshot) in group {
                snapshots[index] = snapshot
            }
            var resolved = snapshots.compactMap { $0 }
            for index in resolved.indices {
                let hostID = resolved[index].host.id
                // A public read can outlive a remove/re-add of the same host.
                // Only its original controller may merge and write back the
                // preserved series belonging to the current entry.
                guard controllers[hostID]?.generation == orderedEntries[index].generation,
                      let preserved = seriesPreservedForScopeRoundTrip[hostID] else { continue }
                let merged = mergePreservedSeries(preserved, with: resolved[index].series)
                resolved[index].series = merged
                seriesPreservedForScopeRoundTrip[hostID] = merged
            }
            return resolved
        }
    }

    /// Returns a keyed lookup for a host ID. Dictionary iteration order is unspecified.
    public func snapshotsByHostID() async -> [UUID: LiveMonitorSessionSnapshot] {
        // Never trap on duplicate IDs, even if an unsanitized host list reaches
        // reconcile; keep the first (saved-order) snapshot for a duplicated ID.
        Dictionary(
            await orderedSnapshots().map { ($0.host.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// Returns a keyed host lookup. Dictionary iteration order is unspecified.
    public func snapshots() async -> [UUID: LiveMonitorSessionSnapshot] {
        await snapshotsByHostID()
    }

    public func nextProbeInterval() async -> Duration {
        let orderedEntries = visibleEntries
        guard !orderedEntries.isEmpty else { return MonitorSessionPolicy().probeInterval }
        return await withTaskGroup(of: Duration.self, returning: Duration.self) { group in
            for entry in orderedEntries {
                group.addTask { await entry.controller.nextProbeInterval() }
            }
            var shortest = ProbeIdleBackoffPolicy.maximumInterval
            for await interval in group {
                shortest = min(shortest, interval)
            }
            return shortest
        }
    }

    public func nextProbeDeadline() async -> Date {
        let orderedEntries = visibleEntries
        guard !orderedEntries.isEmpty else {
            // No hosts to probe: bounded deadline (not distantFuture) so
            // the refresh loop still wakes periodically and notices when
            // hosts return via reconcile.
            return Date().addingTimeInterval(30)
        }
        return await withTaskGroup(of: Date.self, returning: Date.self) { group in
            for entry in orderedEntries {
                group.addTask { await entry.controller.nextProbeDeadline() }
            }
            var earliest = Date.distantFuture
            for await deadline in group {
                earliest = min(earliest, deadline)
            }
            return earliest
        }
    }

    private func reconcileTransaction(
        hosts: [HostConfig],
        conditional: ConditionalReconciliation?
    ) async -> Bool {
        var desiredHostIDs = Set<UUID>()
        let enabledHosts = PingScopeIOSHostScopePresentation.enabledHosts(from: hosts).filter {
            $0.hasSupportedMethod && desiredHostIDs.insert($0.id).inserted
        }
        let reconciledAt = now()
        let rollbackState: ReconciliationRollbackState?
        if let conditional {
            var snapshotsByHostID: [UUID: LiveMonitorSessionSnapshot] = [:]
            snapshotsByHostID.reserveCapacity(orderedHostIDs.count)
            for hostID in orderedHostIDs {
                guard let entry = controllers[hostID] else { continue }
                snapshotsByHostID[hostID] = await entry.controller.snapshot()
            }
            rollbackState = ReconciliationRollbackState(
                controllers: controllers,
                orderedHostIDs: orderedHostIDs,
                aggregateSession: aggregateSession,
                pendingStartDuration: pendingStartDuration,
                preservedSeries: seriesPreservedForScopeRoundTrip,
                snapshotsByHostID: snapshotsByHostID
            )
            await conditional.beforeDestructiveCommit()
            guard await conditional.isCurrent() else { return false }
        } else {
            rollbackState = nil
        }
        var stoppedPreviousHostIDs = Set<UUID>()
        var createdEntries: [ControllerEntry] = []

        func rollbackIfNeeded() async -> Bool {
            guard let rollbackState else { return false }
            await rollbackReconciliation(
                to: rollbackState,
                stoppedPreviousHostIDs: stoppedPreviousHostIDs,
                createdEntries: createdEntries,
                at: reconciledAt
            )
            return false
        }

        func isStillCurrent() async -> Bool {
            guard let conditional else { return true }
            return await conditional.isCurrent()
        }

        let removalIDs = orderedHostIDs.filter { !desiredHostIDs.contains($0) }
        if !removalIDs.isEmpty {
            guard await isStillCurrent() else { return await rollbackIfNeeded() }
            // Parallel stops (like stopControllers): sequential stops each
            // await a history flush, wedging the lifecycle lane for minutes
            // on a sick store with many removals.
            let removalEntries = removalIDs.compactMap { controllers[$0] }
            await withTaskGroup(of: Void.self) { group in
                for entry in removalEntries {
                    group.addTask {
                        await entry.controller.stop(reason: .userStopped, at: reconciledAt)
                    }
                }
            }
            for hostID in removalIDs {
                forgetController(hostID: hostID)
                stoppedPreviousHostIDs.insert(hostID)
            }
            guard await isStillCurrent() else { return await rollbackIfNeeded() }
        }

        for host in enabledHosts {
            if var entry = controllers[host.id] {
                if entry.host.hasSameProbeConfiguration(as: host) {
                    entry.host = host
                    controllers[host.id] = entry
                } else {
                    guard await isStillCurrent() else { return await rollbackIfNeeded() }
                    await stopAndRemoveController(hostID: host.id, at: reconciledAt)
                    stoppedPreviousHostIDs.insert(host.id)
                    guard await isStillCurrent() else { return await rollbackIfNeeded() }
                }
            }
            guard controllers[host.id] == nil else { continue }
            guard await isStillCurrent() else { return await rollbackIfNeeded() }

            let controller = await controllerFactory.makeController(
                for: host,
                historyStore: historyStore,
                historySampleEnricher: historySampleEnricher,
                measurementObserver: measurementObserver
            )
            await controller.setCadenceInputs(cadenceInputs)
            let entry = ControllerEntry(host: host, controller: controller)
            createdEntries.append(entry)
            guard await isStillCurrent() else { return await rollbackIfNeeded() }
            controllers[host.id] = entry
            if let aggregateSession, aggregateSession.isActive(at: reconciledAt) {
                guard await isStillCurrent() else { return await rollbackIfNeeded() }
                await controller.start(duration: aggregateSession.duration, at: aggregateSession.startedAt)
                guard await isStillCurrent() else { return await rollbackIfNeeded() }
            }
        }

        // A pending Start from an empty host list begins a fresh full-duration
        // session once the first measurable host's controller is ready; time
        // spent creating controllers must not consume its countdown.
        var newSession: PingScopeIOSMultiHostSessionState?
        if aggregateSession?.isActive(at: reconciledAt) != true,
           !enabledHosts.isEmpty,
           let duration = pendingStartDuration {
            let startedAt = now()
            // Keep the previous, ended session visible until every controller
            // has started and the new topology can be published with it.
            newSession = PingScopeIOSMultiHostSessionState(duration: duration, startedAt: startedAt)
            for host in enabledHosts {
                guard await isStillCurrent() else { return await rollbackIfNeeded() }
                if let entry = controllers[host.id] {
                    await entry.controller.start(duration: duration, at: startedAt)
                    guard await isStillCurrent() else { return await rollbackIfNeeded() }
                }
            }
        }

        guard await isStillCurrent() else { return await rollbackIfNeeded() }
        orderedHostIDs = enabledHosts.map(\.id)
        if let newSession {
            aggregateSession = newSession
            pendingStartDuration = nil
        }
        if orderedHostIDs.isEmpty, let session = aggregateSession, session.endedAt == nil {
            // Only a committed empty topology ends the run. Replacement and
            // rollback may temporarily remove controllers before restoring them.
            aggregateSession = session.ending(at: reconciledAt, reason: .completed)
        }
        publishVisibleTopology()
        return true
    }

    private func publishVisibleTopology() {
        visibleEntries = orderedHostIDs.compactMap { controllers[$0] }
    }

    private func rollbackReconciliation(
        to state: ReconciliationRollbackState,
        stoppedPreviousHostIDs: Set<UUID>,
        createdEntries: [ControllerEntry],
        at date: Date
    ) async {
        for entry in createdEntries {
            await entry.controller.stop(reason: .userStopped, at: date)
            retainRetiredHistory(entry)
        }
        controllers = state.controllers
        for entry in state.controllers.values {
            retiredHistoryEntries.removeValue(forKey: entry.generation)
        }
        orderedHostIDs = state.orderedHostIDs
        aggregateSession = state.aggregateSession
        pendingStartDuration = state.pendingStartDuration
        publishVisibleTopology()
        seriesPreservedForScopeRoundTrip = state.preservedSeries
        for hostID in stoppedPreviousHostIDs {
            guard let entry = state.controllers[hostID],
                  let snapshot = state.snapshotsByHostID[hostID] else {
                continue
            }
            await entry.controller.restoreAfterSupersededReconciliation(from: snapshot)
        }
    }

    /// Removal bookkeeping shared by the sequential and parallel removal
    /// paths so the two cannot drift apart.
    private func forgetController(hostID: UUID) {
        if let entry = controllers.removeValue(forKey: hostID) {
            retainRetiredHistory(entry)
        }
        seriesPreservedForScopeRoundTrip.removeValue(forKey: hostID)
    }

    private func retainRetiredHistory(_ entry: ControllerEntry) {
        guard retiredHistoryEntries[entry.generation] == nil else { return }
        let retired = RetiredHistoryEntry(entry: entry)
        retiredHistoryEntries[entry.generation] = retired
        // Usually stop already drained the writer. Release that owner with a
        // bounded check off the lifecycle lane; failures remain in later
        // explicit flushes while the writer continues its own retry policy.
        Task.detached { [weak self] in
            guard await entry.controller.flushHistory() else { return }
            await self?.finishHistoryRetirement(
                generation: entry.generation,
                retirementID: retired.retirementID
            )
        }
    }

    private func finishHistoryRetirement(generation: UUID, retirementID: UUID) {
        // Rollback may restore and later retire the same controller again.
        // A completion from its earlier retirement cannot release that owner.
        guard retiredHistoryEntries[generation]?.retirementID == retirementID else { return }
        retiredHistoryEntries.removeValue(forKey: generation)
    }

    private func stopAndRemoveController(hostID: UUID, at date: Date) async {
        guard let entry = controllers[hostID] else { return }
        await entry.controller.stop(reason: .userStopped, at: date)
        forgetController(hostID: hostID)
    }

    private func mergePreservedSeries(_ preserved: SampleSeries, with current: SampleSeries) -> SampleSeries {
        var seenIDs = Set<UUID>()
        let samples = (preserved.samples + current.samples)
            .sorted { $0.timestamp < $1.timestamp }
            .filter { seenIDs.insert($0.id).inserted }
        var merged = SampleSeries(hostID: current.hostID, capacity: current.capacity)
        for sample in samples {
            merged.append(sample)
        }
        return merged
    }
}
