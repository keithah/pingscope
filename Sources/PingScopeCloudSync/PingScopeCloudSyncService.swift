@preconcurrency import CloudKit
import Foundation
import PingScopeCore

public enum PingScopeCloudSyncPreference {
    static let requiresConsentKey = "PingScope.CloudSync.RequiresConsentAfterPurge"
    public static let enabledKey = "PingScope.CloudSync.Enabled"
    public static let automaticStartFailureCountKey = "PingScope.CloudSync.AutomaticStartFailureCount"

    // The activation controller and the service run on different actors. Keep
    // the opt-in and purge writes ordered as pairs, even across those actors.
    private static let consentLock = NSRecursiveLock()

    static func recordConsent(_ allowed: Bool, in defaults: UserDefaults) {
        consentLock.withLock {
            if allowed {
                defaults.removeObject(forKey: requiresConsentKey)
            } else {
                defaults.set(true, forKey: requiresConsentKey)
            }
            defaults.set(allowed, forKey: enabledKey)
        }
    }

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        consentLock.withLock {
            !defaults.bool(forKey: requiresConsentKey) && defaults.bool(forKey: enabledKey)
        }
    }
}

private actor CloudSyncRemoteReceiver {
    private let historyStore: any PingHistoryStore
    private let hostStore: any SharedHostStoring
    private let versions: CloudSyncHostVersionRegistry
    private let tombstoneStore: any PendingSampleDeletionStoring
    private let now: @Sendable () -> Date
    private var acceptedHostStateHandler: PingScopeCloudSyncAcceptedHostStateHandler?
    private var activeSampleApplyCount = 0
    private var deferredSampleDeletionConfirmations: Set<UUID> = []
    private var inFlightSampleDeletionConfirmations: [UUID: Set<UUID>] = [:]

    init(
        historyStore: any PingHistoryStore,
        hostStore: any SharedHostStoring,
        versions: CloudSyncHostVersionRegistry,
        tombstoneStore: any PendingSampleDeletionStoring,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.historyStore = historyStore
        self.hostStore = hostStore
        self.versions = versions
        self.tombstoneStore = tombstoneStore
        self.now = now
    }

    func setAcceptedHostStateHandler(_ handler: PingScopeCloudSyncAcceptedHostStateHandler?) {
        acceptedHostStateHandler = handler
    }

    @discardableResult
    func apply(records: [CKRecord], deletions: [CloudSyncRemoteDeletion]) async -> Bool {
        let capturedHostOrder = CloudSyncHostSnapshotOrder()
        // Defense in depth: only ever apply our own zone's changes, even if
        // a database subscription delivers another zone's records.
        let records = records.filter { $0.recordID.zoneID == PingScopeCloudKitModel.zoneID }
        let deletions = deletions.filter { $0.recordID.zoneID == PingScopeCloudKitModel.zoneID }
        let sampleRecords = records.filter {
            $0.recordType == PingScopeCloudKitModel.RecordType.pingSample
        }
        // Register before the first await: even persistence preparation can
        // suspend while a deletion drain confirms one of these older samples.
        // A confirmation already in storage may have cleared its tombstone,
        // so suppress those IDs before writing, rather than deleting them later.
        let confirmationsAtStart = inFlightSampleDeletionConfirmations.values.reduce(
            into: deferredSampleDeletionConfirmations
        ) { $0.formUnion($1) }
        if !sampleRecords.isEmpty { activeSampleApplyCount += 1 }
        // Production startup prepares persistence before starting the engine.
        // Retain this guard for direct callers, which must not bypass import.
        guard await versions.preparePersistence(tombstoneStore: tombstoneStore) else {
            if !sampleRecords.isEmpty {
                do { try await finishSampleApply() }
                catch { DebugLog.write("CloudKit deferred sample confirmation failed: \(cloudSyncErrorSummary(error))") }
            }
            DebugLog.write("CloudKit remote apply refused before legacy metadata import completed")
            return false
        }
        var appliedSuccessfully = true
        if !sampleRecords.isEmpty {
            // Never resurrect samples this device has already deleted locally
            // and is still trying to delete in CloudKit (pending tombstones),
            // e.g. when a fresh engine refetches before the deletion drain.
            do {
                let pendingSampleDeletions = try await pendingTombstones(for: sampleRecords)
                    .union(confirmationsAtStart)
                let visibleSampleRecords = sampleRecords.filter { record in
                    guard let id = UUID(uuidString: record.recordID.recordName) else { return true }
                    return !pendingSampleDeletions.contains(id)
                }
                try await CloudSyncRemoteChangeApplier.apply(sampleRecords: visibleSampleRecords, to: historyStore)
                // A local delete can commit after the tombstone snapshot above
                // and before this write. Reconcile against tombstones recorded
                // during the apply so a deleted sample does not stay restored.
                let currentTombstones = try await pendingTombstones(for: visibleSampleRecords)
                let newlyTombstonedIDs = visibleSampleRecords.compactMap { record -> UUID? in
                    guard let id = UUID(uuidString: record.recordID.recordName),
                          currentTombstones.contains(id),
                          !pendingSampleDeletions.contains(id) else { return nil }
                    return id
                }
                if !newlyTombstonedIDs.isEmpty {
                    try await historyStore.deleteSamples(ids: newlyTombstonedIDs)
                }
            } catch {
                // Keep the engine's pre-fetch checkpoint for replay whenever
                // any local write fails; partial applications are idempotent.
                DebugLog.write("CloudKit remote sample apply failed: \(cloudSyncErrorSummary(error))")
                appliedSuccessfully = false
            }
            // End before host callbacks, which may themselves wait for a
            // network drain. Confirmation never waits for an active apply.
            do { try await finishSampleApply() }
            catch {
                DebugLog.write("CloudKit deferred sample confirmation failed: \(cloudSyncErrorSummary(error))")
                appliedSuccessfully = false
            }
        }

        var hostState = hostStore.load().state ?? SharedHostStoreState(hosts: [])
        let originalHostState = hostState
        let sanitizedLocalHosts = HostConfig.sanitizedHosts(hostState.hosts, limit: 64)
        var hostOrder = sanitizedLocalHosts.map(\.id)
        var hostsByID = Dictionary(uniqueKeysWithValues: sanitizedLocalHosts.map { ($0.id, $0) })
        var acceptedVersionsByID: [UUID: CloudSyncHostVersion] = [:]
        for record in records where record.recordType == PingScopeCloudKitModel.RecordType.monitoredHost {
            guard let remote = MonitoredHostRecordMapper.monitoredHost(from: record) else { continue }
            guard !(await versions.isPendingDeletion(remote.config.id)) else { continue }
            let receivedAt = now()
            let farFutureCutoff: Date?
            do {
                farFutureCutoff = try await versions.farFutureCutoff(
                    for: remote.config.id,
                    wireModifiedAt: remote.modifiedAt,
                    receivedAt: receivedAt
                )
            } catch {
                DebugLog.write("CloudKit remote host deferred by metadata failure: \(cloudSyncErrorSummary(error))")
                appliedSuccessfully = false
                continue
            }
            let latestAcceptable = farFutureCutoff
                ?? receivedAt.addingTimeInterval(CloudSyncHostVersionRegistry.maximumClockSkew)
            let remoteEffectiveModifiedAt = CloudSyncHostVersionRegistry.effectiveTimestamp(
                remote.modifiedAt,
                at: receivedAt,
                latestAcceptable: latestAcceptable
            )
            let remoteVersion = CloudSyncHostVersion(
                config: remote.config,
                modifiedAt: remoteEffectiveModifiedAt,
                originalModifiedAt: remote.modifiedAt
            )
            if let localConfig = hostsByID[remote.config.id] {
                // A poisoned far-future record must not replace an existing
                // sane host version, including a stale redelivery after a
                // newer local edit. The cutoff is anchored to first receipt,
                // so a redelivery cannot slip in later.
                if farFutureCutoff != nil {
                    DebugLog.write(
                        "CloudKit remote host skipped far-future modifiedAt host=\(remote.config.id.uuidString)"
                    )
                    continue
                }
                let localVersion: CloudSyncHostVersion
                if let acceptedVersion = acceptedVersionsByID[localConfig.id] {
                    localVersion = acceptedVersion
                } else {
                    localVersion = await versions.conflictVersion(for: localConfig)
                }
                guard CloudSyncConflictResolver.resolve(local: localVersion, remote: remoteVersion) == remoteVersion else {
                    continue
                }
            }
            if hostsByID.updateValue(remote.config, forKey: remote.config.id) == nil {
                hostOrder.append(remote.config.id)
            }
            acceptedVersionsByID[remote.config.id] = remoteVersion
        }

        let sampleDeletionIDs = deletions
            .filter { $0.recordType == PingScopeCloudKitModel.RecordType.pingSample }
            .map(\.recordID)
        do {
            try await CloudSyncRemoteChangeApplier.deleteSampleRecordIDs(sampleDeletionIDs, from: historyStore)
            let remotelyDeletedSampleIDs = sampleDeletionIDs.compactMap { UUID(uuidString: $0.recordName) }
            if !remotelyDeletedSampleIDs.isEmpty {
                // Only clear tombstones after the local delete actually
                // succeeded: clearing them on failure would leave the local
                // row stuck with no retry (the engine will not redeliver).
                try await confirmSampleDeletions(remotelyDeletedSampleIDs)
            }
        } catch {
            DebugLog.write("CloudKit remote sample delete failed; tombstones kept: \(cloudSyncErrorSummary(error))")
            appliedSuccessfully = false
        }

        let confirmedDeletionIDs = Set(deletions.compactMap { deletion -> UUID? in
            guard deletion.recordType == PingScopeCloudKitModel.RecordType.monitoredHost else { return nil }
            return UUID(uuidString: deletion.recordID.recordName)
        })
        // Sample changes are already applied. Host storage may be unreadable
        // independently and must not prevent acknowledgement of a sample batch.
        guard !confirmedDeletionIDs.isEmpty || records.contains(where: {
            $0.recordType == PingScopeCloudKitModel.RecordType.monitoredHost
        }) else { return appliedSuccessfully }
        for id in confirmedDeletionIDs {
            hostsByID[id] = nil
            acceptedVersionsByID[id] = nil
        }

        hostOrder.removeAll { hostsByID[$0] == nil }
        let finalHostIDs = Array(hostOrder.prefix(64))
        let finalHostIDSet = Set(finalHostIDs)
        hostState.hosts = finalHostIDs.compactMap { hostsByID[$0] }
        if let primaryHostID = hostState.primaryHostID, !finalHostIDSet.contains(primaryHostID) {
            hostState.primaryHostID = nil
        }
        if let selectedHostID = hostState.selectedHostID, !finalHostIDSet.contains(selectedHostID) {
            hostState.selectedHostID = nil
        }
        let acceptedVersions = finalHostIDs.compactMap { acceptedVersionsByID[$0] }

        do {
            if let committedState = try await versions.commitRemoteHostState(
                hostState,
                replacing: originalHostState,
                versions: acceptedVersions,
                confirmingDeletions: confirmedDeletionIDs,
                capturedOrder: capturedHostOrder,
                hostStore: hostStore
            ) {
                await acceptedHostStateHandler?(committedState)
            }
        } catch {
            DebugLog.write("CloudKit remote host save failed: \(cloudSyncErrorSummary(error))")
            return false
        }
        return appliedSuccessfully
    }

    /// A positive acknowledgement can finish its drain while an older apply
    /// is suspended, but its durable tombstone must continue to guard SQLite
    /// inserts until that apply has finished writing and reconciling.
    @discardableResult
    func confirmSampleDeletions(_ ids: [UUID]) async throws -> Bool {
        guard !ids.isEmpty else { return true }
        deferredSampleDeletionConfirmations.formUnion(ids)
        return try await flushSampleDeletionConfirmations()
    }

    private func finishSampleApply() async throws {
        activeSampleApplyCount -= 1
        _ = try await flushSampleDeletionConfirmations()
    }

    private func flushSampleDeletionConfirmations() async throws -> Bool {
        guard activeSampleApplyCount == 0 else { return false }
        guard !deferredSampleDeletionConfirmations.isEmpty else { return true }
        let ids = deferredSampleDeletionConfirmations
        deferredSampleDeletionConfirmations.subtract(ids)
        let operation = UUID()
        inFlightSampleDeletionConfirmations[operation] = ids
        defer { inFlightSampleDeletionConfirmations[operation] = nil }
        do {
            try await tombstoneStore.confirmSampleDeletions(Array(ids))
            return true
        } catch {
            deferredSampleDeletionConfirmations.formUnion(ids)
            throw error
        }
    }

    private func pendingTombstones(for records: [CKRecord]) async throws -> Set<UUID> {
        let ids = records.compactMap { UUID(uuidString: $0.recordID.recordName) }
        if let metadataStore = historyStore as? any CloudSyncHistoryMetadataStoring {
            return try await metadataStore.pendingSampleDeletions(matching: ids)
        }
        return try await tombstoneStore.pendingSampleDeletions().intersection(ids)
    }
}

public actor PingScopeCloudSyncService {
    private static let sampleUploadBatchLimit = 300
    private static let acknowledgementRetryLimit = 3
    private static let sampleDrainAccumulationDelay = Duration.milliseconds(10)
    private static let defaultSampleRetryDelay = Duration.seconds(1)

    private let historyStore: any PingHistoryStore
    private let hostStore: any SharedHostStoring
    private let receiver: CloudSyncRemoteReceiver
    private let coordinator: PingScopeCloudSyncCoordinator
    private let syncDefaults: UserDefaults
    private let versions: CloudSyncHostVersionRegistry
    private let tombstoneStore: any PendingSampleDeletionStoring
    private var acceptedHostStateHandler: PingScopeCloudSyncAcceptedHostStateHandler?

    private var zoneDeletionGeneration: UInt = 0
    private var zoneReplayTask: Task<Void, Never>?
    private var hostReplayPending = false
    private var hostReplayRetryTask: Task<Void, Never>?
    private var hostReplayFailures = 0
    private var hostReplayServerDeadline: ContinuousClock.Instant?
    private var pendingHostReconciliations: [UUID: PendingHostReconciliation] = [:]
    private let sleep: @Sendable (Duration) async throws -> Void
    private let beforeDisableCoordinatorTeardown: @Sendable () async -> Void
    private let afterDisableAuthorizationTeardown: @Sendable () async -> Void
    private var syncPausedAfterPurge: (@MainActor @Sendable () -> Void)?
    private var requestedSyncEnabled = false
    private var requestedHosts: [HostConfig] = []
    private var isSyncEnabled = false
    private var lifecycleGeneration: UInt = 0
    private var drainGeneration: UInt = 0
    private var drainRequested = false
    private var drainTask: Task<Void, Never>?
    private var accumulationTask: Task<Void, Never>?
    private var accumulationGeneration: UInt = 0
    private var retryTask: Task<Void, Never>?
    private var retryGeneration: UInt = 0
    private var retryIsDeferredContinuation = false
    private var consecutiveRetryCount = 0
    private var sampleIDsAwaitingLocalAcknowledgement: [UUID] = []
    private var lastDrainReachedEmptyQueue = false
    /// Deferred rows remain at the front of the outbox. Carry their scan
    /// position across bounded passes, then wrap to retry them on recovery.
    private var sampleDrainCursor: PingHistoryOutboxCursor?
    private var sampleDeletionDrainTask: Task<Void, Never>?
    private(set) var sampleDeletionDrainRequested = false
    private var sampleDeletionRetryTask: Task<Void, Never>?
    private var sampleDeletionRetryGeneration: UInt = 0
    private var sampleDeletionConsecutiveRetryCount = 0
    private struct DeletionUploadResult {
        let confirmedIDs: Set<UUID>?
        var retryAfter: Duration?
        var needsSampleRetry = true
    }
    private var hostDeletionUploadTail: Task<DeletionUploadResult, Never>?
    private var hostDeletionUploadTailID: UUID?
    private var hostDeletionRetryTask: Task<Void, Never>?
    private var hostDeletionRetryGeneration: UInt = 0
    private var hostDeletionRetryWindow: (startedAt: ContinuousClock.Instant, delay: Duration)?
    private var hostDeletionDeferredIDs: Set<UUID> = []
    private var hostDeletionRetryBlocksAll = false
    private var hostDeletionRetryFailures = 0

    /// A scan is settled only after both its worker and any continuation end.
    var isSampleDrainIdle: Bool {
        drainTask == nil && retryTask == nil && accumulationTask == nil
    }

    public init(
        historyStore: any PingHistoryStore,
        hostStore: any SharedHostStoring,
        registrySuiteName: String? = nil
    ) {
        self.syncDefaults = registrySuiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        let versions = CloudSyncHostVersionRegistry(
            suiteName: registrySuiteName,
            metadataStore: historyStore as? any CloudSyncHistoryMetadataStoring
        )
        let tombstoneStore = (historyStore as? any PendingSampleDeletionStoring) ?? versions
        let receiver = CloudSyncRemoteReceiver(
            historyStore: historyStore,
            hostStore: hostStore,
            versions: versions,
            tombstoneStore: tombstoneStore
        )
        let boundary = CKSyncEngineBoundary { records, deletions in
            guard await receiver.apply(records: records, deletions: deletions) else {
                throw CloudSyncBoundaryError.remoteApplyFailed
            }
        }
        self.historyStore = historyStore
        self.hostStore = hostStore
        self.receiver = receiver
        self.versions = versions
        self.tombstoneStore = tombstoneStore
        self.coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        self.sleep = { try await Task.sleep(for: $0) }
        self.beforeDisableCoordinatorTeardown = {}
        self.afterDisableAuthorizationTeardown = {}
    }

    init(
        historyStore: any PingHistoryStore,
        hostStore: any SharedHostStoring,
        boundary: any CloudSyncEngineBoundary,
        recordBuilder: any CloudSyncRecordBuilding,
        registrySuiteName: String,
        registryPersistenceObserver: @escaping @Sendable () -> Void = {},
        beforeDisableCoordinatorTeardown: @escaping @Sendable () async -> Void = {},
        afterDisableAuthorizationTeardown: @escaping @Sendable () async -> Void = {},
        receiverNow: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.syncDefaults = UserDefaults(suiteName: registrySuiteName) ?? .standard
        let versions = CloudSyncHostVersionRegistry(
            suiteName: registrySuiteName,
            metadataStore: historyStore as? any CloudSyncHistoryMetadataStoring,
            onPersist: registryPersistenceObserver
        )
        let tombstoneStore = (historyStore as? any PendingSampleDeletionStoring) ?? versions
        let receiver = CloudSyncRemoteReceiver(
            historyStore: historyStore,
            hostStore: hostStore,
            versions: versions,
            tombstoneStore: tombstoneStore,
            now: receiverNow
        )
        self.historyStore = historyStore
        self.hostStore = hostStore
        self.receiver = receiver
        self.versions = versions
        self.tombstoneStore = tombstoneStore
        self.coordinator = PingScopeCloudSyncCoordinator(
            boundary: boundary,
            recordBuilder: recordBuilder
        )
        self.sleep = sleep
        self.beforeDisableCoordinatorTeardown = beforeDisableCoordinatorTeardown
        self.afterDisableAuthorizationTeardown = afterDisableAuthorizationTeardown
    }

    @discardableResult
    func applyRemoteChanges(records: [CKRecord], deletions: [CloudSyncRemoteDeletion] = []) async -> Bool {
        await receiver.apply(records: records, deletions: deletions)
    }

    public func setAcceptedHostStateHandler(
        _ handler: PingScopeCloudSyncAcceptedHostStateHandler?
    ) async {
        acceptedHostStateHandler = handler
        await receiver.setAcceptedHostStateHandler(handler)
    }

    public func setPurgePauseHandler(_ handler: @escaping @MainActor @Sendable () -> Void) {
        syncPausedAfterPurge = handler
    }

    public func setEnabled(_ enabled: Bool, hosts: [HostConfig]) async {
        // A startup task may already be queued when a purge retires the zone.
        // Only a fresh user opt-in clears the marker. Do not advance the
        // lifecycle or cancel the purge callback for a stale enable.
        guard !enabled || !syncDefaults.bool(forKey: PingScopeCloudSyncPreference.requiresConsentKey) else { return }
        // Capture the input before actor hops. A later remote acceptance
        // must not give this request a fresh timestamp or queue position.
        let snapshotModifiedAt = Date()
        let snapshotOrder = CloudSyncHostSnapshotOrder()
        requestedSyncEnabled = enabled
        requestedHosts = hosts
        lifecycleGeneration &+= 1
        let transition = lifecycleGeneration
        // Every enable update changes the retry's lifecycle. A timer from
        // the previous generation must not suppress later append signals.
        cancelScheduledSampleDrainRetry()
        cancelScheduledSampleDeletionRetry()
        cancelScheduledHostDeletionRetry()
        guard enabled else {
            cancelHostReplay()
            let cancelledDrain = beginStoppingSampleDrain()
            await beforeDisableCoordinatorTeardown()
            guard isCurrentTransition(transition) else { return }
            await coordinator.setRecoveryHandler(nil)
            guard isCurrentTransition(transition) else { return }
            await coordinator.setAccountRecoveryAuthorizationHandler { false }
            guard isCurrentTransition(transition) else { return }
            await afterDisableAuthorizationTeardown()
            guard isCurrentTransition(transition) else { return }
            await coordinator.setAccountChangeHandler(nil)
            guard isCurrentTransition(transition) else { return }
            await coordinator.setEnabled(false, serviceLifecycleGeneration: transition)
            guard isCurrentTransition(transition) else { return }
            await cancelledDrain?.value
            return
        }
        guard await versions.preparePersistence(tombstoneStore: tombstoneStore),
              isCurrentTransition(transition), requestedSyncEnabled else { return }
        await coordinator.setZonePurgeHandler { [weak self] in
            await self?.handleZonePurge()
        }
        guard isCurrentTransition(transition), requestedSyncEnabled else { return }
        await coordinator.setZoneDeletionHandler { [weak self] in
            await self?.handleZoneDeletion()
        }
        guard isCurrentTransition(transition), requestedSyncEnabled else { return }
        await coordinator.setAccountChangeHandler { [weak self] in
            await self?.suspendSampleDrainForAccountChange()
        }
        guard isCurrentTransition(transition), requestedSyncEnabled else { return }
        await coordinator.setAccountRecoveryAuthorizationHandler { [weak self] in
            await self?.isSyncRequested() ?? false
        }
        guard isCurrentTransition(transition), requestedSyncEnabled else { return }
        await coordinator.setRecoveryHandler { [weak self] in
            await self?.resumeAfterCoordinatorAccountRecovery()
        }
        guard isCurrentTransition(transition), requestedSyncEnabled else { return }
        guard !isSyncEnabled else {
            await drainPendingHostDeletions()
            guard isCurrentLifecycle(transition) else { return }
            await uploadHosts(hosts, modifiedAt: snapshotModifiedAt, snapshotOrder: snapshotOrder)
            guard isCurrentLifecycle(transition) else { return }
            requestSampleDrain()
            schedulePendingSampleDeletionDrain()
            return
        }
        await coordinator.setEnabled(enabled, serviceLifecycleGeneration: transition)
        let coordinatorStatus = await coordinator.status
        guard transition == lifecycleGeneration, coordinatorStatus == .idle else {
            guard transition == lifecycleGeneration else { return }
            isSyncEnabled = false
            return
        }
        isSyncEnabled = true
        await drainPendingHostDeletions()
        guard isCurrentLifecycle(transition) else { return }
        await resumeUploads(transition: transition)
    }

    private func resumeAfterCoordinatorAccountRecovery() async {
        guard requestedSyncEnabled else { return }
        guard await coordinator.status == .idle, requestedSyncEnabled else { return }
        resetRetryState()
        let transition = lifecycleGeneration
        isSyncEnabled = true
        await drainPendingHostDeletions()
        guard isCurrentLifecycle(transition), requestedSyncEnabled else { return }
        await resumeUploads(transition: transition)
    }

    private func resumeUploads(transition: UInt) async {
        let account = await coordinator.accountIdentifier()
        guard isCurrentLifecycle(transition), requestedSyncEnabled else { return }
        let confirmedAccount = await versions.confirmedAccount()
        guard isCurrentLifecycle(transition), requestedSyncEnabled else { return }
        let skipUnchanged = account != nil && confirmedAccount == account && !hostReplayPending
        if !skipUnchanged {
            // Invalidate evidence before any attempted upload so a failed
            // account switch cannot leave stale skip evidence for a relaunch.
            hostReplayPending = true
            await versions.clearConfirmedAccount()
        }
        guard isCurrentLifecycle(transition), requestedSyncEnabled else { return }
        await uploadInitialHosts(
            skipUnchanged: skipUnchanged, accountIdentifier: account, expectedLifecycle: transition
        )
        guard isCurrentLifecycle(transition), requestedSyncEnabled else { return }
        _ = await flushSampleDrain()
        guard isCurrentLifecycle(transition), requestedSyncEnabled else { return }
        schedulePendingSampleDeletionDrain()
    }

    private func cancelHostReplay() {
        zoneReplayTask?.cancel()
        zoneReplayTask = nil
        resetHostReplayRetry()
    }

    private func suspendSampleDrainForAccountChange() {
        guard requestedSyncEnabled else { return }
        lifecycleGeneration &+= 1
        cancelHostReplay()
        pendingHostReconciliations.removeAll()
        isSyncEnabled = false
        drainGeneration &+= 1
        drainRequested = false
        cancelAccumulatedSampleDrain()
        resetRetryState()
        cancelScheduledSampleDeletionRetry()
        cancelScheduledHostDeletionRetry()
        sampleDrainCursor = nil
        let task = drainTask
        drainTask = nil
        task?.cancel()
        sampleIDsAwaitingLocalAcknowledgement.removeAll(keepingCapacity: false)
        lastDrainReachedEmptyQueue = false
    }

    private func isSyncRequested() -> Bool {
        requestedSyncEnabled
    }

    private func handleZonePurge() async {
        zoneDeletionGeneration &+= 1
        lifecycleGeneration &+= 1
        let transition = lifecycleGeneration
        requestedSyncEnabled = false
        cancelHostReplay()
        cancelScheduledHostDeletionRetry()
        _ = beginStoppingSampleDrain()
        // A newer user opt-in may arrive at the first suspension. Never
        // overwrite it when retirement finishes.
        PingScopeCloudSyncPreference.recordConsent(false, in: syncDefaults)
        hostReplayPending = true
        await coordinator.retirePurgedZone(serviceLifecycleGeneration: transition)
        await versions.clearConfirmedAccount()
        if isCurrentTransition(transition) { await syncPausedAfterPurge?() }
    }

    private func handleZoneDeletion() async {
        // Recreated zones are empty even when the same account remains signed in.
        zoneDeletionGeneration &+= 1
        resetHostReplayRetry()
        hostReplayPending = true
        await versions.clearConfirmedAccount()
        guard requestedSyncEnabled, isSyncEnabled else { return }
        zoneReplayTask?.cancel()
        zoneReplayTask = Task { [weak self] in await self?.replayPendingHosts() }
    }

    /// Compatibility entry point for callers that have already persisted samples.
    /// The durable outbox is authoritative, including any intervening deletions.
    @discardableResult
    public func uploadSamples(_: [PingResult]) async -> Bool {
        await flushPendingChanges()
    }

    @discardableResult
    public func flushPendingChanges() async -> Bool {
        let drained = await flushSampleDrain()
        if isSyncEnabled {
            // Pending deletions must progress even if the sample queue never
            // becomes empty during this bounded flush.
            await drainPendingHostDeletions()
            schedulePendingSampleDeletionDrain()
        }
        return drained
    }

    private struct SampleValidationReadError: Error {
        let code: Int
    }

    private enum SampleUploadResult {
        case validationReadFailed(Int)
        case confirmation(CloudSyncUploadConfirmation)
        case failure(CKError?)
    }

    private func uploadSampleBatch(_ samples: [PingResult]) async -> SampleUploadResult {
        do {
            guard let confirmation = try await coordinator.uploadWithConfirmation(
                samples: samples,
                hosts: [],
                samplesValidator: { [historyStore] candidates in
                    do {
                        let liveIDs = try await historyStore.unsyncedSampleIDs(matching: candidates.map(\.id))
                        return candidates.filter { liveIDs.contains($0.id) }
                    } catch {
                        // Keep a failed read distinct from an invalidated
                        // lifecycle or a permanent server-side rejection.
                        throw SampleValidationReadError(code: (error as NSError).code)
                    }
                }
            ) else {
                return .failure(nil)
            }
            return .confirmation(confirmation)
        } catch let error as SampleValidationReadError {
            return .validationReadFailed(error.code)
        } catch let error as CKError {
            return .failure(error)
        } catch {
            return .failure(nil)
        }
    }

    /// Persist local edit timestamp floors before waiting for an earlier upload.
    /// Uploading rechecks the current versions; reservation neither sends nor
    /// acknowledges records. Capture snapshotOrder with the hosts, before
    /// queuing asynchronous work, and reuse it for the corresponding upload.
    public func reserveHostEdits(
        _ hosts: [HostConfig],
        modifiedAt: Date,
        snapshotOrder: CloudSyncHostSnapshotOrder = CloudSyncHostSnapshotOrder()
    ) async {
        await versions.reserveHostEdits(hosts, modifiedAt: modifiedAt, snapshotOrder: snapshotOrder)
    }

    @discardableResult
    public func uploadHosts(
        _ hosts: [HostConfig],
        modifiedAt: Date = Date(),
        snapshotOrder: CloudSyncHostSnapshotOrder = CloudSyncHostSnapshotOrder()
    ) async -> Bool {
        let transition = lifecycleGeneration
        await reconcileConfirmedHosts(lifecycle: transition)
        if hostReplayPending {
            await replayPendingHosts()
            return isCurrentLifecycle(transition) && !hostReplayPending
        }
        // Avoid queueing a no-op behind a slow sample send. Only hosts
        // admitted here can be reconsidered by the serialized worker.
        let candidates = await versions.uploadPlan(
            for: hosts, modifiedAt: modifiedAt, orderToken: snapshotOrder.value, recordObserved: false
        ).versions
        guard !candidates.isEmpty else { return true }
        let result = await uploadHostVersions(candidates, lifecycle: transition) { [versions] in
            await versions.changedVersions(
                for: candidates.map(\.config), modifiedAt: modifiedAt, snapshotOrder: snapshotOrder
            )
        }
        return result.confirmed
    }

    /// Use the coordinator's single upload queue for initial publication,
    /// incremental edits and restorations released by a deletion confirmation.
    /// Positive acknowledgements commit before the next upload can start.
    private func uploadHostVersions(
        _ candidates: [CloudSyncHostVersion],
        lifecycle: UInt,
        prepare: (@Sendable () async throws -> [CloudSyncHostVersion])? = nil
    ) async -> (confirmed: Bool, retryAfter: Duration?) {
        guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return (false, nil) }
        guard !candidates.isEmpty || prepare != nil else { return (true, nil) }
        let zone = zoneDeletionGeneration
        let confirmation: CloudSyncUploadConfirmation?
        do {
            confirmation = try await coordinator.uploadWithConfirmation(
                samples: [],
                hosts: candidates,
                afterHostConfirmation: { [weak self] confirmed, _ in
                    await self?.recordConfirmedHostUpload(confirmed, lifecycle: lifecycle, zone: zone)
                },
                hostVersionsValidator: { [weak self] versions in
                    guard let self, await self.canUploadHosts(lifecycle: lifecycle, zone: zone) else { return [] }
                    let planned: [CloudSyncHostVersion]
                    if let prepare {
                        planned = try await prepare()
                    } else {
                        planned = versions
                    }
                    let current = await self.versions.filterStillCurrent(planned)
                    guard await self.canUploadHosts(lifecycle: lifecycle, zone: zone) else { return [] }
                    return current
                }
            )
        } catch {
            return (false, (error as? CKError).flatMap(Self.serverRetryDelay))
        }
        guard let confirmation, canUploadHosts(lifecycle: lifecycle, zone: zone) else { return (false, nil) }
        // Callback delivery may itself enqueue work. Release the upload queue
        // first, so a client awaiting another upload cannot deadlock this one.
        await reconcileConfirmedHosts(lifecycle: lifecycle)
        let retryAfter = confirmation.failedRecordSaveErrors.values.compactMap(Self.serverRetryDelay).max()
        return (confirmation.allRecordsConfirmed, retryAfter)
    }

    private func canUploadHosts(lifecycle: UInt, zone: UInt) -> Bool {
        isCurrentLifecycle(lifecycle) && requestedSyncEnabled && !Task.isCancelled && zone == zoneDeletionGeneration
    }

    private func recordConfirmedHostUpload(
        _ confirmed: [CloudSyncHostVersion], lifecycle: UInt, zone: UInt
    ) async {
        guard !confirmed.isEmpty, canUploadHosts(lifecycle: lifecycle, zone: zone) else { return }
        let pending = await versions.recordIfNotSuperseded(confirmed)
        guard canUploadHosts(lifecycle: lifecycle, zone: zone) else { return }
        pendingHostReconciliations.merge(pending) { _, new in new }
    }

    private func uploadInitialHosts(
        skipUnchanged: Bool, accountIdentifier: String?, expectedLifecycle: UInt
    ) async {
        guard isCurrentLifecycle(expectedLifecycle) else { return }
        let zone = zoneDeletionGeneration
        await reconcileConfirmedHosts(lifecycle: expectedLifecycle)
        // Read after startup fetch and again at admission. An unreadable store
        // is not evidence that an empty host list has been synchronized.
        let result = await uploadHostVersions([], lifecycle: expectedLifecycle) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.initialHostVersions(
                skipUnchanged: skipUnchanged, accountIdentifier: accountIdentifier,
                lifecycle: expectedLifecycle, zone: zone
            )
        }
        guard canUploadHosts(lifecycle: expectedLifecycle, zone: zone) else { return }
        hostReplayPending = !result.confirmed
        guard result.confirmed else {
            scheduleHostReplayRetry(serverDelay: result.retryAfter)
            return
        }
        resetHostReplayRetry()
        if let accountIdentifier { await versions.setConfirmedAccount(accountIdentifier) }
    }

    private func initialHostVersions(
        skipUnchanged: Bool, accountIdentifier: String?, lifecycle: UInt, zone: UInt
    ) async throws -> [CloudSyncHostVersion] {
        let confirmedAccount = await versions.confirmedAccount()
        let canSkip = skipUnchanged && accountIdentifier != nil && confirmedAccount == accountIdentifier
        for _ in 0..<3 {
            guard canUploadHosts(lifecycle: lifecycle, zone: zone) else { throw CancellationError() }
            let order = CloudSyncHostSnapshotOrder()
            let revision = hostStore.revision()
            let snapshot = hostStore.load()
            guard snapshot.source != .unreadable else { throw CloudSyncHostSnapshotUnstableError() }
            // A legacy NaN threshold compares unequal across two decodes.
            // Plan and validate the same normalized hosts the app can persist.
            let hosts = HostConfig.sanitizedHosts(snapshot.state?.hosts ?? requestedHosts)
            let planned = await versions.initialVersions(
                for: hosts, capturedAt: Date(), snapshotOrder: order, skipUnchanged: canSkip
            )
            let check = hostStore.load()
            if check.source == snapshot.source,
               HostConfig.sanitizedHosts(check.state?.hosts ?? requestedHosts) == hosts,
               hostStore.revision() == revision {
                return planned
            }
        }
        throw CloudSyncHostSnapshotUnstableError()
    }

    private func resetHostReplayRetry() {
        hostReplayRetryTask?.cancel()
        hostReplayRetryTask = nil
        hostReplayFailures = 0
        hostReplayServerDeadline = nil
    }

    static func hostReplayDelay(previousFailures: Int, serverDelay: Duration?) -> Duration {
        let exponent = min(max(previousFailures, 0), 6)
        let localDelay = Duration.seconds(min(5 << exponent, 300))
        return max(localDelay, serverDelay ?? .zero)
    }

    private func scheduleHostReplayRetry(serverDelay: Duration?) {
        guard requestedSyncEnabled, isSyncEnabled else { return }
        if let serverDelay {
            let now = ContinuousClock.now
            hostReplayServerDeadline = max(hostReplayServerDeadline ?? now, now.advanced(by: serverDelay))
        }
        let remaining = hostReplayServerDeadline.map { ContinuousClock.now.duration(to: $0) }
        let delay = Self.hostReplayDelay(previousFailures: hostReplayFailures, serverDelay: remaining)
        hostReplayFailures = min(hostReplayFailures + 1, 6)
        hostReplayRetryTask?.cancel()
        let sleep = sleep
        hostReplayRetryTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            await self?.fireHostReplayRetry()
        }
    }

    private func fireHostReplayRetry() async {
        guard !Task.isCancelled else { return }
        hostReplayRetryTask = nil
        await replayPendingHosts()
    }

    private func replayPendingHosts() async {
        guard requestedSyncEnabled, isSyncEnabled, hostReplayPending, !Task.isCancelled else { return }
        if let deadline = hostReplayServerDeadline, ContinuousClock.now < deadline { return }
        let transition = lifecycleGeneration
        let accountIdentifier = await coordinator.accountIdentifier()
        guard isCurrentLifecycle(transition), requestedSyncEnabled, !Task.isCancelled else { return }
        await uploadInitialHosts(
            skipUnchanged: false, accountIdentifier: accountIdentifier, expectedLifecycle: transition
        )
    }

    /// A remote edit can temporarily displace a queued local edit which then
    /// wins on the server. Repair only the untouched remote revision. Retain
    /// evidence across failed local writes so the next upload can retry.
    private func reconcileConfirmedHosts(lifecycle: UInt) async {
        guard !pendingHostReconciliations.isEmpty else { return }
        for _ in 0..<3 {
            guard isCurrentLifecycle(lifecycle), requestedSyncEnabled else { return }
            let revision = hostStore.revision()
            guard var state = hostStore.load().state else { return }
            let original = state.hosts
            var changedIDs = Set<UUID>()
            for (id, entry) in pendingHostReconciliations {
                let deleted = await versions.isPendingDeletion(id)
                let current = await versions.config(for: id)
                guard pendingHostReconciliations[id]?.version == entry.version else { continue }
                guard !deleted, current == entry.version.config,
                      let index = state.hosts.firstIndex(where: { $0.id == id }),
                      state.hosts[index] == entry.remoteConfig,
                      hostStore.hostRevision(id) == entry.remoteRevision else {
                    pendingHostReconciliations[id] = nil
                    continue
                }
                state.hosts[index] = entry.version.config
                changedIDs.insert(id)
            }
            guard !changedIDs.isEmpty, isCurrentLifecycle(lifecycle), requestedSyncEnabled else { return }
            do {
                guard try hostStore.save(
                    state, ifHostListMatches: original, matchingRevision: revision
                ) else { continue }
            } catch {
                DebugLog.write("CloudKit host reconciliation save failed: \(cloudSyncErrorSummary(error))")
                return
            }
            for id in changedIDs { pendingHostReconciliations[id] = nil }
            await acceptedHostStateHandler?(state)
            return
        }
        DebugLog.write("CloudKit host reconciliation deferred after three revision conflicts")
    }

    func samplesDidBecomeDurable() {
        guard isSyncEnabled else { return }
        if drainTask != nil || retryTask != nil {
            // A cursor continuation must remember new rows ahead of its
            // position so it can revisit the front after finishing the scan.
            drainRequested = true
            cancelAccumulatedSampleDrain()
            return
        }
        scheduleAccumulatedSampleDrain()
    }

    private func requestSampleDrain() {
        guard isSyncEnabled else { return }
        cancelAccumulatedSampleDrain()
        if retryIsDeferredContinuation {
            cancelScheduledSampleDrainRetry()
        }
        drainRequested = true
        guard drainTask == nil else { return }
        // An explicit flush can take over a deferred continuation. Preserve
        // its fresh-prefix signal until that cursor reaches the scan's end.
        startSampleDrain(continuingDeferredScan: sampleDrainCursor != nil)
    }

    private func startSampleDrain(continuingDeferredScan: Bool = false) {
        guard isSyncEnabled, drainTask == nil else { return }
        if !continuingDeferredScan {
            drainRequested = false
        }
        lastDrainReachedEmptyQueue = false
        let generation = drainGeneration
        let retryEpoch = retryGeneration
        drainTask = Task { [weak self] in
            await self?.runSampleDrain(
                generation: generation,
                retryEpoch: retryEpoch,
                continuingDeferredScan: continuingDeferredScan
            )
        }
    }

    private func flushSampleDrain() async -> Bool {
        guard isSyncEnabled else { return false }
        requestSampleDrain()
        // Chase restarts spawned by fresh durable signals during the flush
        // (they carry newer samples the caller expects included), but join
        // at most four owners. A running owner can still keep processing
        // its live queue while new samples continue arriving.
        var generations = 0
        while let task = drainTask, generations < 4 {
            await task.value
            generations += 1
            if lastDrainReachedEmptyQueue { break }
        }
        return lastDrainReachedEmptyQueue
    }

    private func beginStoppingSampleDrain() -> Task<Void, Never>? {
        isSyncEnabled = false
        drainGeneration &+= 1
        drainRequested = false
        cancelAccumulatedSampleDrain()
        resetRetryState()
        cancelScheduledSampleDeletionRetry()
        sampleDrainCursor = nil
        let task = drainTask
        drainTask = nil
        task?.cancel()
        sampleIDsAwaitingLocalAcknowledgement.removeAll(keepingCapacity: false)
        lastDrainReachedEmptyQueue = false
        return task
    }

    private func runSampleDrain(
        generation: UInt,
        retryEpoch: UInt,
        continuingDeferredScan: Bool
    ) async {
        var reachedEmptyQueue = false
        var scheduledRetryDelay: Duration?
        var needsDeferredContinuation = false
        var shouldStopDrain = false
        var deferredSampleCount = 0
        var wrappedScan = false
        var scheduledPendingDeletions = false
        while isCurrentDrain(generation) {
            if !sampleIDsAwaitingLocalAcknowledgement.isEmpty {
                guard await acknowledgeConfirmedSamples(generation: generation) else {
                    // Keep confirmed IDs at the front of the next drain.
                    // A locked database can outlast the short in-place retries.
                    guard isCurrentDrain(generation) else { break }
                    scheduledRetryDelay = max(scheduledRetryDelay ?? .zero, localSampleRetryDelay)
                    break
                }
                if scheduledRetryDelay != nil || shouldStopDrain { break }
            }
            guard isCurrentDrain(generation) else { break }
            let samples: [PingResult]
            do {
                samples = try await historyStore.unsyncedSamples(
                    limit: Self.sampleUploadBatchLimit,
                    after: sampleDrainCursor
                )
            } catch {
                guard isCurrentDrain(generation), !Task.isCancelled else { break }
                DebugLog.write("cloud sample outbox read failed code=\((error as NSError).code), retrying")
                scheduledRetryDelay = max(scheduledRetryDelay ?? .zero, localSampleRetryDelay)
                break
            }
            guard isCurrentDrain(generation) else { break }
            guard !samples.isEmpty else {
                if sampleDrainCursor != nil {
                    sampleDrainCursor = nil
                    // Automatic scans stop at the end instead of repeatedly
                    // wrapping into a permanently failed prefix. A fresh
                    // durable signal still earns one visit to newer rows.
                    if !wrappedScan, deferredSampleCount == 0,
                       !continuingDeferredScan || drainRequested {
                        wrappedScan = true
                        drainRequested = false
                        continue
                    }
                } else {
                    reachedEmptyQueue = true
                }
                break
            }
            let previousCursor = sampleDrainCursor
            let upload = await uploadSampleBatch(samples)
            guard isCurrentDrain(generation) else { break }
            var continueAfterSkippedDeferred = false
            switch upload {
            case let .validationReadFailed(code):
                DebugLog.write("cloud sample validation read failed code=\(code), retrying")
                scheduledRetryDelay = max(scheduledRetryDelay ?? .zero, localSampleRetryDelay)
            case let .failure(error):
                if let error, isRetryableSampleSaveError(error) {
                    scheduledRetryDelay = retryDelay(for: error)
                } else {
                    shouldStopDrain = true
                    if let error, Self.isServerTransientDeferred(error) {
                        scheduledRetryDelay = retryDelay(for: error)
                    }
                }
            case let .confirmation(confirmation):
                if !scheduledPendingDeletions {
                    // Preserve initial sample priority, then let persisted
                    // deletions progress even while the live queue stays busy.
                    // An entirely filtered snapshot still reaches this point.
                    scheduledPendingDeletions = true
                    schedulePendingSampleDeletionDrain()
                }
                // The coordinator can intentionally omit deleted snapshots.
                // Only records actually submitted need confirmation/retry.
                let requestedIDs = Set(samples.map(\.id)).intersection(
                    confirmation.requestedRecordIDs.compactMap { UUID(uuidString: $0.recordName) }
                )
                if requestedIDs.isEmpty { continue }
                let confirmedIDs = Set(confirmation.confirmedRecordIDs.compactMap {
                    UUID(uuidString: $0.recordName)
                }).intersection(requestedIDs)
                let failedErrors = Dictionary(
                    confirmation.failedRecordSaveErrors.compactMap { key, error -> (UUID, CKError)? in
                        guard let id = UUID(uuidString: key.recordName), requestedIDs.contains(id) else {
                            return nil
                        }
                        return (id, error)
                    },
                    uniquingKeysWith: { first, _ in first }
                )
                let terminalIDs = Set(failedErrors.compactMap { id, error in
                    sampleSaveDisposition(for: error) == .terminal ? id : nil
                })
                let transientErrors = failedErrors.values.filter {
                    sampleSaveDisposition(for: $0) == .retry
                }
                let deferredErrors = failedErrors.filter {
                    sampleSaveDisposition(for: $0.value) == .deferred
                }
                if !deferredErrors.isEmpty {
                    let perRecordDeferred = deferredErrors.values.allSatisfy {
                        Self.isPerRecordDeferred($0)
                    }
                    if perRecordDeferred {
                        // Skip these rows for the rest of this drain so older
                        // healthy rows behind them can upload.
                        sampleDrainCursor = samples.last.map { PingHistoryOutboxCursor(sample: $0) }
                        deferredSampleCount += deferredErrors.count
                        continueAfterSkippedDeferred = true
                        // Bound look-ahead work even when an entire backlog
                        // has permission failures. Keep these rows for recovery.
                        if deferredErrors.count == requestedIDs.count ||
                            deferredSampleCount >= Self.sampleUploadBatchLimit {
                            shouldStopDrain = true
                            // A full page can hide older healthy rows. Resume
                            // from its cursor after a delay; a short page has
                            // already reached the end of this scan.
                            needsDeferredContinuation = samples.count == Self.sampleUploadBatchLimit
                        }
                    } else {
                        shouldStopDrain = true
                    }
                    // Account/lifecycle deferred errors (not-authenticated,
                    // operation-cancelled, ...) deliberately wait for the
                    // lifecycle/account-recovery signal instead of polling.
                    // Server-transient deferred errors (quota, internal,
                    // unknown) have no such signal guaranteed, so schedule a
                    // retry using server hints and the capped local backoff.
                    let deferredDelays = deferredErrors.values
                        .filter { Self.isServerTransientDeferred($0) }
                        .map { retryDelay(for: $0) }
                    if let delay = deferredDelays.max() {
                        scheduledRetryDelay = max(scheduledRetryDelay ?? .zero, delay)
                    }
                }
                if !terminalIDs.isEmpty {
                    DebugLog.write(
                        "cloud sample upload terminal errors quarantined count=\(terminalIDs.count) codes=\(terminalIDs.sorted(by: { $0.uuidString < $1.uuidString }).compactMap { failedErrors[$0]?.code.rawValue })"
                    )
                }
                let unknownIDs = requestedIDs
                    .subtracting(confirmedIDs)
                    .subtracting(Set(failedErrors.keys))
                sampleIDsAwaitingLocalAcknowledgement = samples.map(\.id).filter {
                    confirmedIDs.contains($0) || terminalIDs.contains($0)
                }
                if !transientErrors.isEmpty || !unknownIDs.isEmpty {
                    // A timed retry must revisit the unconfirmed part of
                    // this page rather than skipping it with deferred rows.
                    sampleDrainCursor = previousCursor
                    var retryCandidates = transientErrors.map { retryDelay(for: $0) }
                    if !unknownIDs.isEmpty {
                        retryCandidates.append(Self.defaultSampleRetryDelay)
                    }
                    if let candidate = retryCandidates.max() {
                        scheduledRetryDelay = max(scheduledRetryDelay ?? .zero, candidate)
                    }
                }
                if sampleIDsAwaitingLocalAcknowledgement.isEmpty,
                   !continueAfterSkippedDeferred {
                    break
                }
            }

            if sampleIDsAwaitingLocalAcknowledgement.isEmpty,
               shouldStopDrain || scheduledRetryDelay != nil {
                break
            }
        }

        guard generation == drainGeneration else { return }
        lastDrainReachedEmptyQueue = reachedEmptyQueue
        drainTask = nil
        if reachedEmptyQueue {
            sampleDrainCursor = nil
            resetRetryState()
        }
        if let scheduledRetryDelay,
                  isSyncEnabled,
                  retryEpoch == retryGeneration {
            if !continuingDeferredScan {
                drainRequested = false
            }
            consecutiveRetryCount = min(consecutiveRetryCount + 1, 6)
            scheduleSampleDrainRetry(
                after: scheduledRetryDelay,
                lifecycleGeneration: lifecycleGeneration,
                drainGeneration: generation,
                continuingDeferredScan: continuingDeferredScan
            )
        } else if needsDeferredContinuation,
                  isSyncEnabled,
                  retryEpoch == retryGeneration {
            scheduleSampleDrainRetry(
                after: Self.defaultSampleRetryDelay,
                lifecycleGeneration: lifecycleGeneration,
                drainGeneration: generation,
                continuingDeferredScan: true,
                isDeferredContinuation: true
            )
        } else if drainRequested, isSyncEnabled {
            startSampleDrain()
        }
    }

    private func acknowledgeConfirmedSamples(generation: UInt) async -> Bool {
        let ids = sampleIDsAwaitingLocalAcknowledgement
        for attempt in 0..<Self.acknowledgementRetryLimit {
            guard isCurrentDrain(generation) else { return false }
            do {
                try await historyStore.markSamplesSynced(ids: ids)
                guard isCurrentDrain(generation),
                      sampleIDsAwaitingLocalAcknowledgement == ids else {
                    return false
                }
                sampleIDsAwaitingLocalAcknowledgement.removeAll(keepingCapacity: true)
                return true
            } catch {
                guard attempt + 1 < Self.acknowledgementRetryLimit else {
                    DebugLog.write("cloud sample acknowledgement failed code=\((error as NSError).code), retrying")
                    return false
                }
                let delay = Duration.milliseconds(10 * (1 << attempt))
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return false
                }
            }
        }
        return false
    }

    private enum SampleSaveDisposition {
        case retry
        case terminal
        case deferred
    }

    private func sampleSaveDisposition(for error: CKError) -> SampleSaveDisposition {
        switch error.code {
        case .networkUnavailable, .networkFailure, .serviceUnavailable, .requestRateLimited,
             .zoneBusy, .batchRequestFailed:
            .retry
        case .invalidArguments, .constraintViolation:
            // Only demonstrably deterministic per-record poison is terminal
            // (marked synced locally and never re-offered). Everything else
            // that used to be here — serverRejectedRequest,
            // assetFileNotFound, permissionFailure — is plausibly transient
            // or account-related, so it defers to the outbox instead of
            // silently stranding the batch's cloud copies.
            .terminal
        default:
            // Account/lifecycle and unfamiliar failures are not proof that a
            // record itself is poison. Keep it in the outbox without spinning;
            // a later lifecycle or durable-sample signal can try it again.
            .deferred
        }
    }

    private func isRetryableSampleSaveError(_ error: CKError) -> Bool {
        sampleSaveDisposition(for: error) == .retry
    }

    private static func isPerRecordDeferred(_ error: CKError) -> Bool {
        switch error.code {
        case .permissionFailure, .serverRejectedRequest, .assetFileNotFound:
            return true
        default:
            return false
        }
    }

    private static func isServerTransientDeferred(_ error: CKError) -> Bool {
        // Only errors that can clear without changing the request get a timed
        // retry. serverRejectedRequest/permissionFailure stay parked in the
        // outbox until a new sample, toggle, or account recovery re-offers them.
        switch error.code {
        case .quotaExceeded, .internalError:
            return true
        default:
            // CKError.Code raw value 1 is UnknownError (not exposed as a case
            // on every SDK).
            return error.code.rawValue == 1
        }
    }

    private var localSampleRetryDelay: Duration {
        .seconds(min(1 << min(consecutiveRetryCount, 6), 60))
    }

    private func retryDelay(for error: CKError) -> Duration {
        max(localSampleRetryDelay, Self.serverRetryDelay(error) ?? .zero)
    }

    private func scheduleSampleDrainRetry(
        after delay: Duration,
        lifecycleGeneration: UInt,
        drainGeneration: UInt,
        continuingDeferredScan: Bool = false,
        isDeferredContinuation: Bool = false
    ) {
        cancelScheduledSampleDrainRetry()
        retryGeneration &+= 1
        let retryID = retryGeneration
        retryIsDeferredContinuation = isDeferredContinuation
        retryTask = Task { [weak self] in
            do {
                try await self?.sleep(delay)
            } catch {
                return
            }
            await self?.fireSampleDrainRetry(
                retryID: retryID,
                lifecycleGeneration: lifecycleGeneration,
                drainGeneration: drainGeneration,
                continuingDeferredScan: continuingDeferredScan
            )
        }
    }

    private func fireSampleDrainRetry(
        retryID: UInt,
        lifecycleGeneration: UInt,
        drainGeneration: UInt,
        continuingDeferredScan: Bool
    ) {
        guard retryID == retryGeneration else { return }
        // Clear only this timer's handle, including stale-lifecycle exits.
        retryTask = nil
        retryIsDeferredContinuation = false
        guard lifecycleGeneration == self.lifecycleGeneration,
              drainGeneration == self.drainGeneration,
              isSyncEnabled,
              !Task.isCancelled else {
            return
        }
        if continuingDeferredScan {
            startSampleDrain(continuingDeferredScan: true)
        } else {
            requestSampleDrain()
        }
    }

    private func cancelScheduledSampleDrainRetry() {
        retryGeneration &+= 1
        retryTask?.cancel()
        retryTask = nil
        retryIsDeferredContinuation = false
    }

    private func resetRetryState() {
        consecutiveRetryCount = 0
        cancelScheduledSampleDrainRetry()
    }

    private func scheduleAccumulatedSampleDrain() {
        guard accumulationTask == nil, retryTask == nil else { return }
        accumulationGeneration &+= 1
        let accumulationID = accumulationGeneration
        let lifecycle = lifecycleGeneration
        let drain = drainGeneration
        accumulationTask = Task { [weak self] in
            do {
                try await self?.sleep(Self.sampleDrainAccumulationDelay)
            } catch {
                return
            }
            await self?.fireAccumulatedSampleDrain(
                accumulationID: accumulationID,
                lifecycleGeneration: lifecycle,
                drainGeneration: drain
            )
        }
    }

    private func fireAccumulatedSampleDrain(
        accumulationID: UInt,
        lifecycleGeneration: UInt,
        drainGeneration: UInt
    ) {
        guard accumulationID == accumulationGeneration,
              lifecycleGeneration == self.lifecycleGeneration,
              drainGeneration == self.drainGeneration,
              isSyncEnabled,
              !Task.isCancelled else {
            return
        }
        accumulationTask = nil
        requestSampleDrain()
    }

    private func cancelAccumulatedSampleDrain() {
        accumulationGeneration &+= 1
        accumulationTask?.cancel()
        accumulationTask = nil
    }

    private func isCurrentDrain(_ generation: UInt) -> Bool {
        isSyncEnabled && generation == drainGeneration && !Task.isCancelled
    }

    private func isCurrentLifecycle(_ generation: UInt) -> Bool {
        isSyncEnabled && generation == lifecycleGeneration
    }

    private func isCurrentTransition(_ generation: UInt) -> Bool {
        generation == lifecycleGeneration
    }

    private func drainPendingHostDeletions() async {
        let lifecycle = lifecycleGeneration
        guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return }
        resumeHostDeletionRetryIfNeeded()
        guard !hostDeletionRetryBlocksAll else { return }
        let pendingOrders = await versions.pendingDeletionOrders()
        let pendingIDs = pendingOrders.keys.sorted { $0.uuidString < $1.uuidString }
        let batchSize = 200
        for startIndex in stride(from: 0, to: pendingIDs.count, by: batchSize) {
            guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return }
            let endIndex = min(pendingIDs.count, startIndex + batchSize)
            let batch = Array(pendingIDs[startIndex..<endIndex])
            let result = await uploadHostDeletions(batch, orders: pendingOrders, lifecycle: lifecycle)
            guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return }
            if let confirmedIDs = result.confirmedIDs {
                await confirmHostDeletions(confirmedIDs, orders: pendingOrders, lifecycle: lifecycle)
            }
            // A whole-send hint pauses this host pass. Per-record hints only
            // defer its unconfirmed IDs; other pages can still progress.
            if hostDeletionRetryBlocksAll { return }
        }
    }

    private func confirmHostDeletions(
        _ ids: Set<UUID>,
        orders: [UUID: CloudSyncHostSnapshotOrder],
        lifecycle: UInt
    ) async {
        var restorations: [CloudSyncHostVersion] = []
        for id in ids {
            guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return }
            guard let order = orders[id] else { continue }
            if let restoration = await versions.confirmDeletion(id, snapshotOrder: order) {
                restorations.append(restoration)
            }
        }
        guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return }
        // Reuse the original reservation, execution-time validator and positive
        // acknowledgement path. No new timestamp or app edit is needed after
        // a delayed deletion finally releases a current restoration.
        guard !restorations.isEmpty else { return }
        let zone = zoneDeletionGeneration
        let result = await uploadHostVersions(restorations, lifecycle: lifecycle)
        guard !result.confirmed, canUploadHosts(lifecycle: lifecycle, zone: zone) else { return }
        // The tombstone is gone. Re-read the latest saved host list on retry
        // so a later edit or another deletion wins over this restoration.
        hostReplayPending = true
        scheduleHostReplayRetry(serverDelay: result.retryAfter)
    }

    private func uploadHostDeletions(
        _ ids: [UUID],
        orders: [UUID: CloudSyncHostSnapshotOrder],
        lifecycle: UInt
    ) async -> DeletionUploadResult {
        let previous = hostDeletionUploadTail
        let tailID = UUID()
        let task = Task {
            _ = await previous?.value
            guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return DeletionUploadResult(confirmedIDs: nil) }
            resumeHostDeletionRetryIfNeeded()
            guard !hostDeletionRetryBlocksAll else { return DeletionUploadResult(confirmedIDs: nil) }
            // Re-check after the tail wait as well as inside the coordinator.
            // An earlier confirmation or remote acceptance may retire D1.
            let currentIDs = await versions.pendingDeletions(matching: orders)
            guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return DeletionUploadResult(confirmedIDs: nil) }
            let eligible = ids.filter { currentIDs.contains($0) && !hostDeletionDeferredIDs.contains($0) }
            guard !eligible.isEmpty else { return DeletionUploadResult(confirmedIDs: []) }
            let result = await uploadDeletions(eligible, hostDeletionOrders: orders)
            guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return result }
            let unconfirmed = Set(eligible).subtracting(result.confirmedIDs ?? [])
            if !unconfirmed.isEmpty {
                if let delay = result.retryAfter {
                    recordHostDeletionRetry(after: delay, ids: unconfirmed, blocksAll: result.confirmedIDs == nil)
                } else if hostDeletionRetryTask == nil {
                    // An offline send may have no server hint. Wake the drain
                    // without blocking explicit retries or subsequent pages.
                    let delay = Self.hostReplayDelay(previousFailures: hostDeletionRetryFailures, serverDelay: nil)
                    hostDeletionRetryFailures = min(hostDeletionRetryFailures + 1, 6)
                    armHostDeletionRetry(after: delay)
                }
            }
            return result
        }
        // Register the result's hint before the next host send may start.
        // Local acknowledgement cleanup stays outside this tail so another
        // deletion can proceed while an unrelated metadata cleanup suspends.
        hostDeletionUploadTail = task
        hostDeletionUploadTailID = tailID
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if hostDeletionUploadTailID == tailID {
            hostDeletionUploadTail = nil
            hostDeletionUploadTailID = nil
        }
        return result
    }

    private func recordHostDeletionRetry(after delay: Duration, ids: Set<UUID>, blocksAll: Bool) {
        let now = ContinuousClock.now
        let remaining = hostDeletionRetryWindow.map { $0.delay - $0.startedAt.duration(to: now) } ?? .zero
        let delay = max(delay, remaining)
        // Keep elapsed time separately instead of adding a potentially huge
        // valid server duration to an absolute clock instant.
        hostDeletionRetryWindow = (now, delay)
        hostDeletionDeferredIDs.formUnion(ids)
        hostDeletionRetryBlocksAll = hostDeletionRetryBlocksAll || blocksAll
        cancelScheduledHostDeletionRetry()
        armHostDeletionRetry(after: delay)
    }

    private func resumeHostDeletionRetryIfNeeded() {
        guard hostDeletionRetryTask == nil, let window = hostDeletionRetryWindow else { return }
        let remaining = window.delay - window.startedAt.duration(to: .now)
        guard remaining > .zero else {
            clearHostDeletionRetryWindow()
            return
        }
        armHostDeletionRetry(after: remaining)
    }

    private func armHostDeletionRetry(after delay: Duration) {
        guard hostDeletionRetryTask == nil, isSyncEnabled, requestedSyncEnabled else { return }
        hostDeletionRetryGeneration &+= 1
        let retryID = hostDeletionRetryGeneration
        let lifecycle = lifecycleGeneration
        let sleep = sleep
        hostDeletionRetryTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            await self?.fireHostDeletionRetry(retryID: retryID, lifecycle: lifecycle)
        }
    }

    private func fireHostDeletionRetry(retryID: UInt, lifecycle: UInt) async {
        guard retryID == hostDeletionRetryGeneration else { return }
        hostDeletionRetryTask = nil
        guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return }
        clearHostDeletionRetryWindow()
        // Reload IDs and capture orders after the delay; never replay the
        // failed batch after a newer delete, recreation, or remote acceptance.
        await drainPendingHostDeletions()
        if hostDeletionRetryTask == nil { hostDeletionRetryFailures = 0 }
    }

    private func clearHostDeletionRetryWindow() {
        hostDeletionRetryWindow = nil
        hostDeletionDeferredIDs.removeAll(keepingCapacity: true)
        hostDeletionRetryBlocksAll = false
    }

    private func cancelScheduledHostDeletionRetry() {
        hostDeletionRetryGeneration &+= 1
        hostDeletionRetryTask?.cancel()
        hostDeletionRetryTask = nil
        hostDeletionRetryFailures = 0
        // Keep the remaining monotonic delay across same-session toggles and
        // account recovery. Opt-out cancels work without retrying early later.
    }

    private func uploadDeletions(
        _ ids: [UUID],
        hostDeletionOrders: [UUID: CloudSyncHostSnapshotOrder]? = nil
    ) async -> DeletionUploadResult {
        guard !ids.isEmpty else { return DeletionUploadResult(confirmedIDs: []) }
        let recordIDs = ids.map {
            CKRecord.ID(recordName: $0.uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        }
        let deletionValidator: (@Sendable ([CKRecord.ID]) async -> [CKRecord.ID])?
        if let hostDeletionOrders {
            let capturedOrders = Dictionary(uniqueKeysWithValues: ids.compactMap { id in
                hostDeletionOrders[id].map { (id, $0) }
            })
            deletionValidator = { [versions] candidates in
                let currentIDs = await versions.pendingDeletions(matching: capturedOrders)
                return candidates.filter { recordID in
                    UUID(uuidString: recordID.recordName).map(currentIDs.contains) == true
                }
            }
        } else {
            deletionValidator = nil
        }
        do {
            guard let confirmation = try await coordinator.uploadWithConfirmation(
                samples: [], hosts: [], deletions: recordIDs, deletionsValidator: deletionValidator
            ) else { return DeletionUploadResult(confirmedIDs: nil) }
            let confirmedIDs = Set(zip(ids, recordIDs).compactMap { id, recordID in
                confirmation.confirmedRecordIDs.contains(recordID) ? id : nil
            })
            let retryAfter = confirmation.failedRecordDeleteErrors.values
                .compactMap(Self.serverRetryDelay).max()
            let needsSampleRetry = recordIDs.contains { id in
                guard !confirmation.confirmedRecordIDs.contains(id) else { return false }
                return Self.shouldRetrySampleDeletion(confirmation.failedRecordDeleteErrors[id])
            }
            return DeletionUploadResult(
                confirmedIDs: confirmedIDs, retryAfter: retryAfter, needsSampleRetry: needsSampleRetry
            )
        } catch {
            // CloudKit deletions are idempotent, but only the boundary's
            // per-record acknowledgement proves a particular ID is absent.
            let cloudError = error as? CKError
            return DeletionUploadResult(
                confirmedIDs: nil, retryAfter: cloudError.flatMap(Self.serverRetryDelay),
                needsSampleRetry: Self.shouldRetrySampleDeletion(cloudError)
            )
        }
    }

    private static func shouldRetrySampleDeletion(_ error: CKError?) -> Bool {
        // Keep durable tombstones until a positive acknowledgement. Do not
        // wake the radio every minute for a policy or validation rejection.
        // A new drain, account recovery or server hint can resume the work.
        guard let error, serverRetryDelay(error) == nil else { return true }
        switch error.code {
        case .permissionFailure, .serverRejectedRequest, .invalidArguments, .constraintViolation,
             .notAuthenticated, .missingEntitlement, .badContainer, .badDatabase:
            return false
        default:
            return true
        }
    }

    private static func serverRetryDelay(_ error: CKError) -> Duration? {
        var delay: Duration?
        if let seconds = error.retryAfterSeconds, seconds.isFinite, seconds > 0,
           seconds < Double(Int64.max) {
            // Ignore malformed or unrepresentable metadata. Valid server
            // delays keep their full value rather than the local backoff cap.
            delay = .seconds(seconds)
        }
        if let partialErrors = error.partialErrorsByItemID {
            for nested in partialErrors.values {
                guard let nested = nested as? CKError,
                      let nestedDelay = serverRetryDelay(nested) else { continue }
                delay = max(delay ?? .zero, nestedDelay)
            }
        }
        return delay
    }

    /// Durably records a host tombstone without attempting the CloudKit
    /// upload, so a deletion queued behind in-flight uploads survives a quit
    /// (the cloud record would otherwise resurrect the host on the next
    /// fetch). `deleteHost` re-marks idempotently before uploading.
    public func markHostDeletion(
        _ id: UUID,
        snapshotOrder: CloudSyncHostSnapshotOrder = CloudSyncHostSnapshotOrder()
    ) async {
        await versions.markPendingDeletion(id, snapshotOrder: snapshotOrder)
    }

    public func deleteHost(id: UUID, snapshotOrder: CloudSyncHostSnapshotOrder? = nil) async {
        let lifecycle = lifecycleGeneration
        let deletionOrder = await versions.markPendingDeletion(id, snapshotOrder: snapshotOrder)
        let result = await uploadHostDeletions([id], orders: [id: deletionOrder], lifecycle: lifecycle)
        guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled,
              result.confirmedIDs?.contains(id) == true else { return }
        await confirmHostDeletions([id], orders: [id: deletionOrder], lifecycle: lifecycle)
    }

    /// Records sample deletions durably before attempting upload, mirroring
    /// host tombstones: a failed/interrupted upload is retried with backoff
    /// while enabled instead of leaving cloud copies to resurrect locally-pruned
    /// history on other devices (and this one, after a token reset).
    public func deleteSamples(ids: [UUID]) async throws {
        try await markSampleDeletions(ids)
        // The retry owns the durable queue until the server deadline. A
        // newly recorded deletion need not keep this caller waiting for it.
        await startPendingSampleDeletionDrain()?.value
    }

    /// Durably queues sample deletions without attempting upload, so local
    /// deletion paths (prune loops, explicit deletes) never wait on
    /// CloudKit round-trips. Drain separately (or on next enable).
    public func markSampleDeletions(_ ids: [UUID]) async throws {
        // Queue while sync is requested, even during account recovery when
        // isSyncEnabled is temporarily false: the drain still requires an
        // active session before sending anything, and dropping the tombstone
        // would let a later fetch restore the sample. A parked runtime keeps
        // the saved preference; an explicit opt-out clears both signals.
        guard !ids.isEmpty, await shouldMirrorSampleDeletions() else { return }
        try await tombstoneStore.markPendingSampleDeletions(ids)
    }

    func shouldMirrorSampleDeletions() async -> Bool {
        if requestedSyncEnabled { return true }
        return await versions.isSyncPreferred()
    }

    /// Schedules the pending-deletion drain so enabling sync (and the
    /// activation state derived from it) never waits on a deletion backlog.
    /// The coordinator serializes uploads,
    /// and failures stay queued for the next drain.
    public func schedulePendingSampleDeletionDrain() {
        _ = startPendingSampleDeletionDrain()
    }

    /// Explicit synchronization barrier for callers that need to observe
    /// the next attempt. Pruning and local edits use the nonblocking scheduler.
    public func drainPendingSampleDeletions() async {
        if let retry = sampleDeletionRetryTask {
            await retry.value
            return
        }
        await startPendingSampleDeletionDrain()?.value
    }

    private func startPendingSampleDeletionDrain() -> Task<Void, Never>? {
        guard isSyncEnabled, requestedSyncEnabled else { return nil }
        sampleDeletionDrainRequested = true
        if let sampleDeletionDrainTask { return sampleDeletionDrainTask }
        guard sampleDeletionRetryTask == nil else { return nil }
        let drainLifecycle = lifecycleGeneration
        let task = Task { await self.runPendingSampleDeletionDrain(lifecycle: drainLifecycle) }
        sampleDeletionDrainTask = task
        return task
    }

    private func runPendingSampleDeletionDrain(lifecycle drainLifecycle: UInt) async {
        var needsRetry = false
        var serverRetryDelay: Duration?
        defer {
            sampleDeletionDrainTask = nil
            // A new enable may have joined an old generation's in-flight
            // upload. Give that new lifecycle its own drain after teardown.
            if needsRetry || sampleDeletionDrainRequested,
               isSyncEnabled, requestedSyncEnabled, !Task.isCancelled {
                if drainLifecycle != lifecycleGeneration {
                    _ = startPendingSampleDeletionDrain()
                } else {
                    scheduleSampleDeletionRetry(serverDelay: serverRetryDelay)
                }
            }
        }
        guard drainLifecycle == lifecycleGeneration else { return }
        sampleDeletionDrainRequested = false
        guard await versions.preparePersistence(tombstoneStore: tombstoneStore) else {
            needsRetry = true
            return
        }
        do {
            var cursor: UUID?
            while drainLifecycle == lifecycleGeneration, isSyncEnabled, requestedSyncEnabled, !Task.isCancelled {
                let batch: [UUID]
                if let metadataStore = historyStore as? any CloudSyncHistoryMetadataStoring {
                    batch = try await metadataStore.pendingSampleDeletionBatch(limit: 200, after: cursor)
                } else {
                    batch = Array(try await tombstoneStore.pendingSampleDeletions()
                        .filter { id in cursor.map { id.uuidString > $0.uuidString } ?? true }
                        .sorted { $0.uuidString < $1.uuidString }.prefix(200))
                }
                guard drainLifecycle == lifecycleGeneration, isSyncEnabled, requestedSyncEnabled else { return }
                if batch.isEmpty {
                    if !needsRetry {
                        sampleDeletionConsecutiveRetryCount = 0
                        if sampleDeletionDrainRequested {
                            sampleDeletionDrainRequested = false
                            cursor = nil
                            continue
                        }
                    }
                    return
                }
                // A whole-send failure stops this pass. Per-ID failures keep
                // their tombstones but cannot hide later pages in the queue.
                let result = await uploadDeletions(batch)
                if let retryAfter = result.retryAfter {
                    serverRetryDelay = max(serverRetryDelay ?? .zero, retryAfter)
                }
                guard let confirmedIDs = result.confirmedIDs else {
                    needsRetry = needsRetry || result.needsSampleRetry
                    return
                }
                guard drainLifecycle == lifecycleGeneration, isSyncEnabled, requestedSyncEnabled else { return }
                let cleared = try await receiver.confirmSampleDeletions(batch.filter(confirmedIDs.contains))
                // Deferred confirmations keep the durable queue intact. Use
                // the existing backoff if an apply stays suspended or its
                // eventual storage clear fails, rather than spinning here.
                if !cleared || result.needsSampleRetry { needsRetry = true }
                cursor = batch.last
            }
        } catch {
            needsRetry = true
            DebugLog.write("CloudKit sample deletion drain storage failed; queue retained: \(cloudSyncErrorSummary(error))")
        }
    }

    private func scheduleSampleDeletionRetry(serverDelay: Duration? = nil) {
        guard sampleDeletionRetryTask == nil else { return }
        sampleDeletionRetryGeneration &+= 1
        let retryID = sampleDeletionRetryGeneration
        let lifecycle = lifecycleGeneration
        let localDelay = Duration.seconds(min(1 << min(sampleDeletionConsecutiveRetryCount, 6), 60))
        let delay = max(localDelay, serverDelay ?? .zero)
        sampleDeletionConsecutiveRetryCount = min(sampleDeletionConsecutiveRetryCount + 1, 6)
        sampleDeletionRetryTask = Task { [weak self] in
            do {
                try await self?.sleep(delay)
            } catch {
                return
            }
            await self?.fireSampleDeletionRetry(retryID: retryID, lifecycle: lifecycle)
        }
    }

    private func fireSampleDeletionRetry(retryID: UInt, lifecycle: UInt) async {
        guard retryID == sampleDeletionRetryGeneration else { return }
        sampleDeletionRetryTask = nil
        guard lifecycle == lifecycleGeneration, !Task.isCancelled else { return }
        await startPendingSampleDeletionDrain()?.value
    }

    private func cancelScheduledSampleDeletionRetry() {
        sampleDeletionRetryGeneration &+= 1
        sampleDeletionRetryTask?.cancel()
        sampleDeletionRetryTask = nil
        sampleDeletionConsecutiveRetryCount = 0
    }

    public func status() async -> PingScopeCloudSyncStatus {
        await coordinator.status
    }

    public func statusUpdates() async -> AsyncStream<PingScopeCloudSyncStatus> {
        await coordinator.statusUpdates()
    }
}

public struct CloudSyncingHistoryStore: PingHistoryStore {
    private let destination: any PingHistoryStore
    private let service: PingScopeCloudSyncService

    public init(destination: any PingHistoryStore, service: PingScopeCloudSyncService) {
        self.destination = destination
        self.service = service
    }

    public func append(_ result: PingResult) async {
        await destination.append(result)
        await service.samplesDidBecomeDurable()
    }

    public func append(_ results: [PingResult]) async {
        await destination.append(results)
        await service.samplesDidBecomeDurable()
    }

    public func appendAndWait(_ results: [PingResult]) async throws {
        try await destination.appendAndWait(results)
        await service.samplesDidBecomeDurable()
    }

    public func upsertRemoteSamples(_ results: [PingResult]) async throws {
        try await destination.upsertRemoteSamples(results)
    }

    public func deleteSamples(ids: [UUID]) async throws {
        try await deleteLocallyAndQueue(ids: ids)
        Task.detached { await service.schedulePendingSampleDeletionDrain() }
    }

    private func deleteLocallyAndQueue(ids: [UUID]) async throws {
        if let atomicStore = destination as? any CloudSyncHistoryMetadataStoring,
           await service.shouldMirrorSampleDeletions() {
            // Both writes share one SQLite transaction: either failure rolls
            // back both, and a crash cannot lose a committed tombstone.
            try await atomicStore.deleteSamplesAndMarkPendingDeletions(ids: ids)
        } else {
            // Nonpersistent stores retain their in-memory fallback. Never
            // enqueue a remote deletion if their local delete fails.
            try await destination.deleteSamples(ids: ids)
            try await service.markSampleDeletions(ids)
        }
    }

    public func sampleIDs(olderThan cutoff: Date, limit: Int) async throws -> [UUID] {
        try await destination.sampleIDs(olderThan: cutoff, limit: limit)
    }

    public func unsyncedSamples(limit: Int) async throws -> [PingResult] {
        try await destination.unsyncedSamples(limit: limit)
    }

    public func unsyncedSamples(limit: Int, after cursor: PingHistoryOutboxCursor?) async throws -> [PingResult] {
        try await destination.unsyncedSamples(limit: limit, after: cursor)
    }

    public func unsyncedSampleIDs(matching ids: [UUID]) async throws -> Set<UUID> {
        try await destination.unsyncedSampleIDs(matching: ids)
    }

    public func markSamplesSynced(ids: [UUID]) async throws {
        try await destination.markSamplesSynced(ids: ids)
    }

    public func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        await destination.samples(hostID: hostID, since: since, limit: limit)
    }

    public func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        await destination.latestSamples(hostID: hostID, since: since, limit: limit)
    }

    public func latestSamples(
        hostIDs: [UUID],
        since: Date,
        limitPerHost: Int
    ) async -> [UUID: [PingResult]] {
        await destination.latestSamples(hostIDs: hostIDs, since: since, limitPerHost: limitPerHost)
    }

    public func weeklyDigestSamples(
        hostIDs: [UUID],
        since: Date,
        through: Date
    ) async -> [HistoryWeeklyDigestSample] {
        await destination.weeklyDigestSamples(hostIDs: hostIDs, since: since, through: through)
    }

    public func weeklyDigestSampleStream(
        hostIDs: [UUID],
        since: Date,
        through: Date
    ) -> AsyncStream<HistoryWeeklyDigestSample> {
        destination.weeklyDigestSampleStream(hostIDs: hostIDs, since: since, through: through)
    }

    public func forEachWeeklyDigestSample(
        hostIDs: [UUID],
        since: Date,
        through: Date,
        onSample: @escaping @Sendable (HistoryWeeklyDigestSample) -> Void
    ) async {
        await destination.forEachWeeklyDigestSample(
            hostIDs: hostIDs, since: since, through: through, onSample: onSample
        )
    }

    public func historyRevision() async -> UInt64 {
        await destination.historyRevision()
    }

    public func historyMutationRevision() async -> UInt64 {
        await destination.historyMutationRevision()
    }

    public func exportSamples(host: HostConfig, since: Date, format: HistoryExportFormat, to url: URL) async throws -> Int {
        try await destination.exportSamples(host: host, since: since, format: format, to: url)
    }

    public func prune(olderThan cutoff: Date) async {
        guard await service.shouldMirrorSampleDeletions() else {
            await destination.prune(olderThan: cutoff)
            return
        }
        // Mirror the prune to CloudKit chunk by chunk so cloud copies do
        // not grow without bound or resurrect pruned history on peers.
        // Progress-guarded: if the local delete keeps failing (or a store
        // enumerates IDs it cannot delete), stop instead of spinning on
        // the same chunk forever. Retention pruning inside the local
        // store on append is captured separately via the store's
        // retention-prune handler.
        var previousIDs: Set<UUID> = []
        var mirrorFailed = false
        while !Task.isCancelled {
            do {
                let ids = try await destination.sampleIDs(olderThan: cutoff, limit: 1_000)
                guard !ids.isEmpty else { break }
                let batch = Set(ids)
                guard batch != previousIDs else {
                    DebugLog.write("CloudKit mirrored prune stopped because the local delete made no progress")
                    mirrorFailed = true
                    break
                }
                previousIDs = batch
                try Task.checkCancellation()
                try await deleteLocallyAndQueue(ids: ids)
            } catch {
                if !Task.isCancelled {
                    DebugLog.write("CloudKit mirrored prune failed, rows retained: \(cloudSyncErrorSummary(error))")
                }
                mirrorFailed = true
                break
            }
        }
        // Do not delete locally through the fallback when the mirrored
        // read or delete failed: those rows still need their CloudKit tombstones.
        if !mirrorFailed, !Task.isCancelled {
            await destination.prune(olderThan: cutoff)
        }
        // One drain for the whole prune, not one per chunk.
        Task.detached { await service.schedulePendingSampleDeletionDrain() }
    }
    public func deleteAll() async {
        // Local reset only. Propagating deleteAll would erase every
        // device's synced history from the shared private database on a
        // single device's reset; targeted deleteSamples/prune (retention,
        // explicit deletion) are the operations mirrored to CloudKit.
        await destination.deleteAll()
    }
}
