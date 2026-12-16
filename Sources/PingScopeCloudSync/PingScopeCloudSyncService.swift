@preconcurrency import CloudKit
import Foundation
import PingScopeCore

/// Maximum tolerated forward clock skew for host-version timestamps. The
/// same ceiling is used at load, on incoming remote versions, and on reads,
/// so valid peer skew survives a relaunch without a poisoned far-future value
/// surviving indefinitely.
let cloudSyncMaximumClockSkew: TimeInterval = 300

private struct CloudSyncHostSnapshotUnstableError: Error {}

private struct PendingHostReconciliation {
    let version: CloudSyncHostVersion
    let remoteConfig: HostConfig
    let remoteRevision: UInt64
}

public enum PingScopeCloudSyncPreference {
    public static let enabledKey = "PingScope.CloudSync.Enabled"
    public static let automaticStartFailureCountKey = "PingScope.CloudSync.AutomaticStartFailureCount"

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }
}

public typealias PingScopeCloudSyncAcceptedHostStateHandler = @Sendable (
    SharedHostStoreState
) async -> Void

/// Host version registry: LWW timestamps, configs, and tombstones.
/// Internal (not private) so the supersede/clamp rules are directly
/// testable — they are the guards that decide whether a local edit uploads.
actor CloudSyncHostVersionRegistry {
    private static let defaultsKey = "PingScope.CloudSync.HostModifiedAt"
    private static let configDefaultsKey = "PingScope.CloudSync.HostConfig"
    private static let originalModifiedAtDefaultsKey = "PingScope.CloudSync.HostOriginalModifiedAt"
    private static let pendingDeletionDefaultsKey = "PingScope.CloudSync.PendingHostDeletions"
    private static let pendingSampleDeletionDefaultsKey = "PingScope.CloudSync.PendingSampleDeletions"
    private static let confirmedAccountDefaultsKey = "PingScope.CloudSync.ConfirmedAccountIdentifier"
    private let defaults: UserDefaults
    private let onPersist: @Sendable () -> Void
    private var modifiedAtByID: [UUID: Date]
    private var originalModifiedAtByID: [UUID: Date]
    private var confirmedAccountIdentifier: String?
    private var configByID: [UUID: HostConfig]
    /// Monotonic process-local order in which a REMOTE version was last
    /// accepted for a host. Queued-upload guards compare against this instead
    /// of wall-clock dates (peer skew or an NTP step backwards cannot invert
    /// queue-vs-accept ordering). Not persisted: a queued upload cannot
    /// survive a relaunch.
    private var remoteAcceptedOrderByID: [UUID: UInt64]
    /// Modified timestamp of the accepted remote version that set
    /// `remoteAcceptedOrderByID`, so the queued-upload guard can let a local
    /// edit with a later LWW timestamp win instead of dropping it blindly.
    private var remoteAcceptedModifiedAtByID: [UUID: Date]
    /// Last locally confirmed/known config, kept separately from
    /// `configByID` when a remote version is accepted so a queued batch can
    /// tell an unedited host (same as this baseline) from a pending local edit.
    private var localConfirmedConfigByID: [UUID: HostConfig]
    /// Last local config presented to `uploadPlan`, used to recognize a
    /// local edit that reverted to the confirmed baseline (A -> B -> A)
    /// while a queued batch waits behind a remote acceptance.
    private var observedLocalConfigByID: [UUID: HostConfig]
    /// Queue token of the snapshot that last set `observedLocalConfigByID`,
    /// so a stale queued snapshot predating a later no-op observation is not
    /// mistaken for a genuine A -> B -> A revert.
    private var observedLocalOrderByID: [UUID: UInt64]
    /// Last config accepted from a remote record per host (cleared once a
    /// local upload is confirmed), distinguishing a remote config that a
    /// confirmed upload superseded from a local revert to the prior config.
    private var remoteAcceptedConfigByID: [UUID: HostConfig]
    private var remoteAcceptedConfigRevisionByID: [UUID: UInt64]
    /// Monotonic queue token of the latest confirmed local upload per host;
    /// an older pre-wait snapshot must not upload after a newer local state
    /// has been confirmed, even if its timestamp is later.
    private var latestConfirmedOrderByID: [UUID: UInt64] = [:]
    private var pendingDeletionIDs: Set<UUID>
    private var pendingSampleDeletionIDs: Set<UUID>

    init(
        suiteName: String? = nil,
        onPersist: @escaping @Sendable () -> Void = {}
    ) {
        let defaults = suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        self.defaults = defaults
        self.onPersist = onPersist
        let persisted = defaults.dictionary(forKey: Self.defaultsKey) as? [String: Double] ?? [:]
        // Repair poisoned entries persisted before incoming-version clamping:
        // a far-future stored timestamp makes the receiver's LWW comparison
        // see every remote version as older, so no remote edit could ever be
        // accepted again. Clamp to the same accept-time ceiling (now + 300s):
        // genuine peer-clock skew stays valid across a relaunch, while an
        // arbitrarily poisoned value is bounded. The queued-upload guard does
        // not read this value — it compares monotonic capture/accept tokens
        // (see `remoteAcceptedOrderByID`).
        let loadedAt = Date().addingTimeInterval(cloudSyncMaximumClockSkew)
        var clampedAnyTimestamp = false
        let persistedOriginal = defaults.dictionary(forKey: Self.originalModifiedAtDefaultsKey) as? [String: Double] ?? [:]
        var loadedModified: [UUID: Date] = [:]
        var loadedOriginal: [UUID: Date] = [:]
        for (key, value) in persisted {
            guard let id = UUID(uuidString: key) else { continue }
            let stored = Date(timeIntervalSince1970: value)
            let original = persistedOriginal[key].map { Date(timeIntervalSince1970: $0) } ?? stored
            let clamped = min(stored, loadedAt)
            if clamped < stored { clampedAnyTimestamp = true }
            loadedModified[id] = clamped
            loadedOriginal[id] = original
        }
        self.modifiedAtByID = loadedModified
        self.originalModifiedAtByID = loadedOriginal
        self.confirmedAccountIdentifier = defaults.string(forKey: Self.confirmedAccountDefaultsKey)
        self.remoteAcceptedConfigByID = [:]
        self.remoteAcceptedConfigRevisionByID = [:]
        self.remoteAcceptedOrderByID = [:]
        self.remoteAcceptedModifiedAtByID = [:]
        let persistedConfigs: [String: HostConfig]
        if let data = defaults.data(forKey: Self.configDefaultsKey) {
            let decoder = JSONDecoder()
            decoder.nonConformingFloatDecodingStrategy = .convertFromString(
                positiveInfinity: "+Infinity",
                negativeInfinity: "-Infinity",
                nan: "NaN"
            )
            persistedConfigs = (try? decoder.decode([String: HostConfig].self, from: data)) ?? [:]
        } else {
            persistedConfigs = [:]
        }
        let loadedConfigs = Dictionary(uniqueKeysWithValues: persistedConfigs.compactMap { key, config in
            UUID(uuidString: key).map { ($0, config) }
        })
        self.configByID = loadedConfigs
        self.localConfirmedConfigByID = loadedConfigs
        self.observedLocalConfigByID = loadedConfigs
        self.observedLocalOrderByID = [:]
        self.pendingDeletionIDs = Set(
            (defaults.stringArray(forKey: Self.pendingDeletionDefaultsKey) ?? [])
                .compactMap(UUID.init(uuidString:))
        )
        self.pendingSampleDeletionIDs = Set(
            (defaults.stringArray(forKey: Self.pendingSampleDeletionDefaultsKey) ?? [])
                .compactMap(UUID.init(uuidString:))
        )
        if clampedAnyTimestamp {
            Self.persistModifiedAtMaps(
                modified: modifiedAtByID,
                original: originalModifiedAtByID,
                defaults: defaults
            )
        }
    }

    func modifiedAt(for id: UUID) -> Date? {
        // Clamp stored values too: entries persisted before incoming-version
        // clamping may already carry a poisoned future timestamp.
        modifiedAtByID[id].map { min($0, Date().addingTimeInterval(cloudSyncMaximumClockSkew)) }
    }

    /// Original (unclamped) edit timestamp used only to order two versions
    /// that both exceeded the clock-skew ceiling.
    func originalModifiedAt(for id: UUID) -> Date? {
        originalModifiedAtByID[id] ?? modifiedAtByID[id]
    }

    func config(for id: UUID) -> HostConfig? { configByID[id] }

    func confirmedAccount() -> String? { confirmedAccountIdentifier }

    func setConfirmedAccount(_ identifier: String) {
        guard confirmedAccountIdentifier != identifier else { return }
        confirmedAccountIdentifier = identifier
        defaults.set(identifier, forKey: Self.confirmedAccountDefaultsKey)
    }

    func clearConfirmedAccount() {
        guard confirmedAccountIdentifier != nil else { return }
        confirmedAccountIdentifier = nil
        defaults.removeObject(forKey: Self.confirmedAccountDefaultsKey)
    }

    struct UploadPlan {
        let versions: [CloudSyncHostVersion]
        let skippedSupersededEdits: Bool
    }

    func uploadPlan(
        for hosts: [HostConfig],
        modifiedAt: Date,
        orderToken: UInt64,
        recordObserved: Bool = true
    ) -> UploadPlan {
        var versions: [CloudSyncHostVersion] = []
        var skippedSupersededEdits = false
        for host in hosts {
            guard !pendingDeletionIDs.contains(host.id) else { continue }
            if configByID[host.id] == host {
                // A snapshot matching the current config is not uploaded.
                // Record it as observed during admission, or during preflight
                // when that config came from an accepted remote version, so a
                // later queued revert can still compare its timestamp.
                if recordObserved || remoteAcceptedOrderByID[host.id] != nil {
                    observedLocalConfigByID[host.id] = host
                    observedLocalOrderByID[host.id] = orderToken
                }
                continue
            }
            if let latestConfirmedOrder = latestConfirmedOrderByID[host.id],
               latestConfirmedOrder > orderToken {
                skippedSupersededEdits = true
                continue
            }
            // A queued upload captured before a newer REMOTE edit was
            // accepted must not overwrite it. A host that matches the last
            // locally confirmed baseline was not edited by this batch, so
            // its old config is dropped regardless of the batch's queue
            // timestamp. A genuinely edited host may still win under
            // last-modified-wins when its timestamp is later than the
            // accepted remote version. Compare monotonic capture/accept
            // tokens for ordering (wall-clock dates can invert after peer
            // skew/NTP) and the accepted remote timestamp for the LWW
            // conflict itself.
            if let remoteAcceptedOrder = remoteAcceptedOrderByID[host.id], remoteAcceptedOrder > orderToken {
                let matchesConfirmed = localConfirmedConfigByID[host.id] == host
                let isUneditedStaleBatch: Bool = {
                    guard matchesConfirmed else { return false }
                    guard let observedConfig = observedLocalConfigByID[host.id] else { return true }
                    if observedConfig == host { return true }
                    // A different observed config proves a local edit only
                    // when that observation predates this snapshot. A later
                    // observation (e.g. a no-op enable snapshot of the
                    // accepted remote config) means this snapshot is older
                    // than the latest observed state and stays unedited.
                    let observedOrder = observedLocalOrderByID[host.id] ?? 0
                    return observedOrder >= orderToken
                }()
                if isUneditedStaleBatch {
                    // Unedited host in a queued batch: accepted remote wins
                    // regardless of the batch's queue timestamp.
                    continue
                }
                let acceptedRemoteModifiedAt = remoteAcceptedModifiedAtByID[host.id]
                    ?? modifiedAtByID[host.id]
                    ?? .distantFuture
                if modifiedAt < acceptedRemoteModifiedAt {
                    // Preserve the observation of a superseded local edit even
                    // during non-mutating preflight so a later revert can be
                    // recognized as a genuine local edit and upload.
                    observedLocalConfigByID[host.id] = host
                    observedLocalOrderByID[host.id] = orderToken
                    skippedSupersededEdits = true
                    continue
                }
            }
            if recordObserved {
                observedLocalConfigByID[host.id] = host
                observedLocalOrderByID[host.id] = orderToken
            }
            versions.append(CloudSyncHostVersion(config: host, modifiedAt: modifiedAt))
        }
        return UploadPlan(versions: versions, skippedSupersededEdits: skippedSupersededEdits)
    }

    /// Records snapshots that already match the registry's current config as
    /// observed (no upload needed), preserving revert detection for a later
    /// queued edit back to the confirmed baseline.
    func recordObservedCurrentConfigs(_ hosts: [HostConfig], orderToken: UInt64) {
        for host in hosts {
            guard !pendingDeletionIDs.contains(host.id),
                  configByID[host.id] == host,
                  remoteAcceptedOrderByID[host.id] != nil else { continue }
            observedLocalConfigByID[host.id] = host
            observedLocalOrderByID[host.id] = orderToken
        }
    }

    /// Builds the initial host upload versions from the latest host list and
    /// the registry's config/timestamps read together in one actor turn.
    func initialUploadVersions(
        for hosts: [HostConfig],
        skipUnchanged: Bool,
        now: Date
    ) -> [CloudSyncHostVersion] {
        var versions: [CloudSyncHostVersion] = []
        versions.reserveCapacity(hosts.count)
        for host in hosts {
            guard !pendingDeletionIDs.contains(host.id) else { continue }
            let knownConfig = configByID[host.id]
            // A host already recorded in the version registry needs no
            // upload just because sync started: re-uploading an accepted
            // remote host would replace its retained original timestamp
            // with the bounded effective one.
            if skipUnchanged, knownConfig == host { continue }
            // Reuse the stored timestamp only while the host still matches
            // the registry config; a config edited during account lookup is a
            // new local edit and must not inherit the old version's time.
            let matchesKnownConfig = knownConfig == host
            let modifiedAt = matchesKnownConfig ? (modifiedAtByID[host.id] ?? now) : now
            let originalModifiedAt = matchesKnownConfig
                ? (originalModifiedAtByID[host.id] ?? modifiedAt)
                : modifiedAt
            // Wire policy: CloudKit records carry the bounded `modifiedAt`;
            // `originalModifiedAt` stays local registry ordering metadata.
            versions.append(CloudSyncHostVersion(
                config: host,
                modifiedAt: modifiedAt,
                originalModifiedAt: originalModifiedAt
            ))
        }
        return versions
    }

    func changedVersions(
        for hosts: [HostConfig],
        modifiedAt: Date,
        orderToken: UInt64 = CloudSyncUploadOrder.next()
    ) -> [CloudSyncHostVersion] {
        uploadPlan(for: hosts, modifiedAt: modifiedAt, orderToken: orderToken).versions
    }

    func pendingDeletions() -> Set<UUID> { pendingDeletionIDs }
    func isPendingDeletion(_ id: UUID) -> Bool { pendingDeletionIDs.contains(id) }

    func markPendingDeletion(_ id: UUID) {
        pendingDeletionIDs.insert(id)
        persist()
    }

    /// Records versions after CloudKit confirmed their save. Once the upload
    /// succeeds CloudKit stores this value, so the registry must match it
    /// even if a remote record was accepted locally while the save was in
    /// flight; otherwise CloudKit and the registry stay divergent.
    ///
    /// The remote-accept guard is deliberately not cleared by later local
    /// confirmations: a pre-accept snapshot (direct upload path, not the
    /// serialized queue) may still be pending and must remain blocked from
    /// overwriting the accepted remote edit. Future local uploads always have
    /// newer monotonic tokens and pass the guard; deletions clear it.
    struct ConfirmedUploadContext {
        let previousConfigs: [UUID: HostConfig]
        let previousRemoteAcceptedConfigs: [UUID: HostConfig]
        let previousRemoteAcceptedRevisions: [UUID: UInt64]
    }

    @discardableResult
    func recordConfirmed(_ versions: [CloudSyncHostVersion], orderToken: UInt64) -> ConfirmedUploadContext {
        var previousConfigs: [UUID: HostConfig] = [:]
        var previousRemoteAccepted: [UUID: HostConfig] = [:]
        var previousRemoteAcceptedRevisions: [UUID: UInt64] = [:]
        guard !versions.isEmpty else {
            return ConfirmedUploadContext(
                previousConfigs: [:],
                previousRemoteAcceptedConfigs: [:],
                previousRemoteAcceptedRevisions: [:]
            )
        }
        for version in versions {
            previousConfigs[version.config.id] = configByID[version.config.id]
            previousRemoteAccepted[version.config.id] = remoteAcceptedConfigByID[version.config.id]
            previousRemoteAcceptedRevisions[version.config.id] = remoteAcceptedConfigRevisionByID[version.config.id]
            remoteAcceptedConfigByID[version.config.id] = nil
            remoteAcceptedConfigRevisionByID[version.config.id] = nil
            modifiedAtByID[version.config.id] = version.modifiedAt
            originalModifiedAtByID[version.config.id] = version.originalModifiedAt
            configByID[version.config.id] = version.config
            localConfirmedConfigByID[version.config.id] = version.config
            observedLocalConfigByID[version.config.id] = version.config
            latestConfirmedOrderByID[version.config.id] = max(
                latestConfirmedOrderByID[version.config.id] ?? 0,
                orderToken
            )
        }
        persist()
        return ConfirmedUploadContext(
            previousConfigs: previousConfigs,
            previousRemoteAcceptedConfigs: previousRemoteAccepted,
            previousRemoteAcceptedRevisions: previousRemoteAcceptedRevisions
        )
    }

    func applyBatch(
        _ versions: [CloudSyncHostVersion],
        confirmingDeletions deletionIDs: Set<UUID>,
        hostRevisions: [UUID: UInt64] = [:]
    ) {
        guard !versions.isEmpty || !deletionIDs.isEmpty else { return }
        let acceptedOrder = CloudSyncUploadOrder.next()
        let acceptedCeiling = Date().addingTimeInterval(cloudSyncMaximumClockSkew)
        for version in versions {
            let effectiveModifiedAt = min(version.modifiedAt, acceptedCeiling)
            modifiedAtByID[version.config.id] = effectiveModifiedAt
            originalModifiedAtByID[version.config.id] = version.originalModifiedAt
            configByID[version.config.id] = version.config
            remoteAcceptedConfigByID[version.config.id] = version.config
            remoteAcceptedConfigRevisionByID[version.config.id] = hostRevisions[version.config.id] ?? 0
            remoteAcceptedOrderByID[version.config.id] = acceptedOrder
            remoteAcceptedModifiedAtByID[version.config.id] = effectiveModifiedAt
        }
        for id in deletionIDs {
            pendingDeletionIDs.remove(id)
            modifiedAtByID[id] = nil
            originalModifiedAtByID[id] = nil
            configByID[id] = nil
            localConfirmedConfigByID[id] = nil
            observedLocalConfigByID[id] = nil
            observedLocalOrderByID[id] = nil
            latestConfirmedOrderByID[id] = nil
            remoteAcceptedConfigByID[id] = nil
            remoteAcceptedConfigRevisionByID[id] = nil
            remoteAcceptedOrderByID[id] = nil
            remoteAcceptedModifiedAtByID[id] = nil
        }
        persist()
    }

    func confirmDeletion(_ id: UUID) {
        pendingDeletionIDs.remove(id)
        modifiedAtByID[id] = nil
        originalModifiedAtByID[id] = nil
        configByID[id] = nil
        localConfirmedConfigByID[id] = nil
        observedLocalConfigByID[id] = nil
        observedLocalOrderByID[id] = nil
        latestConfirmedOrderByID[id] = nil
        remoteAcceptedConfigByID[id] = nil
        remoteAcceptedConfigRevisionByID[id] = nil
        remoteAcceptedOrderByID[id] = nil
        remoteAcceptedModifiedAtByID[id] = nil
        persist()
    }

    func pendingSampleDeletions() -> Set<UUID> { pendingSampleDeletionIDs }

    func markPendingSampleDeletions(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        pendingSampleDeletionIDs.formUnion(ids)
        // Bound the durable queue: while sync is off, retention-pruned IDs
        // accumulate here with no drain. Past the cap, drop arbitrary
        // tombstones (their cloud copies may resurrect) rather than growing
        // UserDefaults without limit.
        let cap = 50_000
        if pendingSampleDeletionIDs.count > cap {
            let excess = pendingSampleDeletionIDs.count - cap
            for id in pendingSampleDeletionIDs.prefix(excess) {
                pendingSampleDeletionIDs.remove(id)
            }
        }
        persist()
    }

    func confirmSampleDeletions(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        pendingSampleDeletionIDs.subtract(ids)
        persist()
    }

    private func persistModifiedAt() {
        Self.persistModifiedAtMaps(
            modified: modifiedAtByID,
            original: originalModifiedAtByID,
            defaults: defaults
        )
    }

    private static func persistModifiedAtMaps(
        modified: [UUID: Date],
        original: [UUID: Date],
        defaults: UserDefaults
    ) {
        defaults.set(
            Dictionary(uniqueKeysWithValues: modified.map {
                ($0.key.uuidString, $0.value.timeIntervalSince1970)
            }),
            forKey: Self.defaultsKey
        )
        defaults.set(
            Dictionary(uniqueKeysWithValues: original.map {
                ($0.key.uuidString, $0.value.timeIntervalSince1970)
            }),
            forKey: Self.originalModifiedAtDefaultsKey
        )
    }

    private func persist() {
        persistModifiedAt()
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "+Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        let configs = Dictionary(uniqueKeysWithValues: configByID.map { ($0.key.uuidString, $0.value) })
        if let data = try? encoder.encode(configs) {
            defaults.set(data, forKey: Self.configDefaultsKey)
        }
        defaults.set(
            pendingDeletionIDs.map(\.uuidString).sorted(),
            forKey: Self.pendingDeletionDefaultsKey
        )
        defaults.set(
            pendingSampleDeletionIDs.map(\.uuidString).sorted(),
            forKey: Self.pendingSampleDeletionDefaultsKey
        )
        onPersist()
    }
}

private actor CloudSyncRemoteReceiver {
    private let historyStore: any PingHistoryStore
    private let hostStore: any SharedHostStoring
    private let versions: CloudSyncHostVersionRegistry
    private var acceptedHostStateHandler: PingScopeCloudSyncAcceptedHostStateHandler?

    init(
        historyStore: any PingHistoryStore,
        hostStore: any SharedHostStoring,
        versions: CloudSyncHostVersionRegistry
    ) {
        self.historyStore = historyStore
        self.hostStore = hostStore
        self.versions = versions
    }

    func setAcceptedHostStateHandler(_ handler: PingScopeCloudSyncAcceptedHostStateHandler?) {
        acceptedHostStateHandler = handler
    }

    func apply(records: [CKRecord], deletions: [CloudSyncRemoteDeletion]) async {
        // Defense in depth: only ever apply our own zone's changes, even if
        // a database subscription delivers another zone's records.
        let records = records.filter { $0.recordID.zoneID == PingScopeCloudKitModel.zoneID }
        let deletions = deletions.filter { $0.recordID.zoneID == PingScopeCloudKitModel.zoneID }
        let sampleRecords = records.filter {
            $0.recordType == PingScopeCloudKitModel.RecordType.pingSample
        }
        // Never resurrect samples this device has already deleted locally
        // and is still trying to delete in CloudKit (pending tombstones),
        // e.g. when a fresh engine refetches before the deletion drain.
        let pendingSampleDeletions = await versions.pendingSampleDeletions()
        let visibleSampleRecords = sampleRecords.filter { record in
            guard let id = UUID(uuidString: record.recordID.recordName) else { return true }
            return !pendingSampleDeletions.contains(id)
        }
        do {
            try await CloudSyncRemoteChangeApplier.apply(sampleRecords: visibleSampleRecords, to: historyStore)
        } catch {
            // The fetched-changes event is acknowledged on return, so a
            // local apply failure cannot be retried by the engine; log it
            // rather than silently dropping remote history.
            DebugLog.write("CloudKit remote sample apply failed: \(cloudSyncErrorSummary(error))")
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
            // Clamp future timestamps: a peer with a fast clock must not
            // poison LWW permanently with a far-future modifiedAt that our
            // registry then stores and re-uploads.
            let clampedModifiedAt = min(remote.modifiedAt, Date().addingTimeInterval(cloudSyncMaximumClockSkew))
            let remoteVersion = CloudSyncHostVersion(
                config: remote.config,
                modifiedAt: clampedModifiedAt,
                originalModifiedAt: remote.modifiedAt
            )
            if let localConfig = hostsByID[remote.config.id] {
                let localModifiedAt: Date
                let localOriginalModifiedAt: Date
                if let acceptedVersion = acceptedVersionsByID[localConfig.id] {
                    localModifiedAt = acceptedVersion.modifiedAt
                    localOriginalModifiedAt = acceptedVersion.originalModifiedAt
                } else {
                    localModifiedAt = await versions.modifiedAt(for: localConfig.id) ?? .distantPast
                    localOriginalModifiedAt = await versions.originalModifiedAt(for: localConfig.id) ?? localModifiedAt
                }
                let localVersion = CloudSyncHostVersion(
                    config: localConfig,
                    modifiedAt: localModifiedAt,
                    originalModifiedAt: localOriginalModifiedAt
                )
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
                await versions.confirmSampleDeletions(remotelyDeletedSampleIDs)
            }
        } catch {
            DebugLog.write("CloudKit remote sample delete failed; tombstones kept: \(cloudSyncErrorSummary(error))")
        }

        let confirmedDeletionIDs = Set(deletions.compactMap { deletion -> UUID? in
            guard deletion.recordType == PingScopeCloudKitModel.RecordType.monitoredHost else { return nil }
            return UUID(uuidString: deletion.recordID.recordName)
        })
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

        let didChangeHostState = hostState != originalHostState
        if didChangeHostState {
            do {
                try hostStore.save(hostState)
            } catch {
                return
            }
        }
        let hostRevisions = Dictionary(
            uniqueKeysWithValues: acceptedVersions.map { version in
                (version.config.id, hostStore.hostRevision(version.config.id))
            }
        )
        await versions.applyBatch(
            acceptedVersions,
            confirmingDeletions: confirmedDeletionIDs,
            hostRevisions: hostRevisions
        )
        if didChangeHostState {
            await acceptedHostStateHandler?(hostState)
        }
    }
}

public actor PingScopeCloudSyncService {
    private static let sampleUploadBatchLimit = 300
    private static let acknowledgementRetryLimit = 3
    private static let sampleDrainAccumulationDelay = Duration.milliseconds(10)
    private static let defaultSampleRetryDelay = Duration.seconds(1)
    private static let maximumSampleRetryDelay = 60_000.0

    private let historyStore: any PingHistoryStore
    private let hostStore: any SharedHostStoring
    private let receiver: CloudSyncRemoteReceiver
    private let coordinator: PingScopeCloudSyncCoordinator
    private let versions: CloudSyncHostVersionRegistry
    private var acceptedHostStateHandler: PingScopeCloudSyncAcceptedHostStateHandler?

    private var zoneDeletionGeneration: UInt = 0
    private var zoneReplayTask: Task<Void, Never>?
    private var hostReplayPending = false
    private var hostReplayRetryTask: Task<Void, Never>?
    private var pendingHostReconciliations: [UUID: PendingHostReconciliation] = [:]
    private let sleep: @Sendable (Duration) async throws -> Void
    private let beforeDisableCoordinatorTeardown: @Sendable () async -> Void
    private let afterDisableAuthorizationTeardown: @Sendable () async -> Void
    private var requestedSyncEnabled = false
    private var requestedHosts: [HostConfig] = []
    private var isSyncEnabled = false
    private var pendingSampleDeletionDrainTask: Task<Void, Never>?
    private var pendingSampleDeletionDrainRequested = false
    private var lifecycleGeneration: UInt = 0
    private var drainGeneration: UInt = 0
    private var drainRequested = false
    private var drainTask: Task<Void, Never>?
    private var accumulationTask: Task<Void, Never>?
    private var accumulationGeneration: UInt = 0
    private var retryTask: Task<Void, Never>?
    private var retryGeneration: UInt = 0
    private var consecutiveRetryCount = 0
    private var sampleIDsAwaitingLocalAcknowledgement: [UUID] = []
    private var lastDrainReachedEmptyQueue = false

    public init(
        historyStore: any PingHistoryStore,
        hostStore: any SharedHostStoring
    ) {
        let versions = CloudSyncHostVersionRegistry()
        let receiver = CloudSyncRemoteReceiver(
            historyStore: historyStore,
            hostStore: hostStore,
            versions: versions
        )
        let boundary = CKSyncEngineBoundary { records, deletions in
            await receiver.apply(records: records, deletions: deletions)
        }
        self.historyStore = historyStore
        self.hostStore = hostStore
        self.receiver = receiver
        self.versions = versions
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
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        let versions = CloudSyncHostVersionRegistry(
            suiteName: registrySuiteName,
            onPersist: registryPersistenceObserver
        )
        let receiver = CloudSyncRemoteReceiver(
            historyStore: historyStore,
            hostStore: hostStore,
            versions: versions
        )
        self.historyStore = historyStore
        self.hostStore = hostStore
        self.receiver = receiver
        self.versions = versions
        self.coordinator = PingScopeCloudSyncCoordinator(
            boundary: boundary,
            recordBuilder: recordBuilder
        )
        self.sleep = sleep
        self.beforeDisableCoordinatorTeardown = beforeDisableCoordinatorTeardown
        self.afterDisableAuthorizationTeardown = afterDisableAuthorizationTeardown
    }

    func applyRemoteChanges(records: [CKRecord], deletions: [CloudSyncRemoteDeletion] = []) async {
        await receiver.apply(records: records, deletions: deletions)
    }

    public func setAcceptedHostStateHandler(
        _ handler: PingScopeCloudSyncAcceptedHostStateHandler?
    ) async {
        acceptedHostStateHandler = handler
        await receiver.setAcceptedHostStateHandler(handler)
    }

    public func setEnabled(_ enabled: Bool, hosts: [HostConfig]) async {
        requestedSyncEnabled = enabled
        requestedHosts = hosts
        // Capture the host snapshot's edit time and queue token before any
        // suspension: a remote edit accepted while enabling/syncing waits
        // must not be overwritten by this pre-wait snapshot.
        let snapshotModifiedAt = Date()
        let snapshotOrderToken = CloudSyncUploadOrder.next()
        lifecycleGeneration &+= 1
        let transition = lifecycleGeneration
        guard enabled else {
            zoneReplayTask?.cancel()
            zoneReplayTask = nil
            hostReplayRetryTask?.cancel()
            hostReplayRetryTask = nil
            let cancelledDrain = beginStoppingSampleDrain()
            await beforeDisableCoordinatorTeardown()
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
        await coordinator.setZoneDeletionHandler { [weak self] in
            await self?.handleZoneDeletion()
        }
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
            schedulePendingSampleDeletionDrain()
            guard isCurrentLifecycle(transition) else { return }
            if hostReplayPending {
                let accountIdentifier = await coordinator.accountIdentifier()
                guard isCurrentLifecycle(transition) else { return }
                await uploadInitialHosts(
                    hosts,
                    skipUnchanged: false,
                    accountIdentifier: accountIdentifier,
                    expectedLifecycle: transition
                )
            } else {
                await uploadHosts(
                    hosts,
                    modifiedAt: snapshotModifiedAt,
                    orderToken: snapshotOrderToken
                )
            }
            guard isCurrentLifecycle(transition) else { return }
            requestSampleDrain()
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
        schedulePendingSampleDeletionDrain()
        guard isCurrentLifecycle(transition) else { return }
        // start() fetches and applies remote changes first. Read the reconciled
        // shared store afterward so a remote edit/deletion is not overwritten by
        // the pre-fetch app snapshot captured when enable began.
        let pendingDeletionIDs = await versions.pendingDeletions()
        guard isCurrentLifecycle(transition) else { return }
        let reconciledHosts = (hostStore.load().state?.hosts ?? hosts).filter {
            !pendingDeletionIDs.contains($0.id)
        }
        let accountIdentifier = await coordinator.accountIdentifier()
        guard isCurrentLifecycle(transition) else { return }
        let confirmedAccount = await versions.confirmedAccount()
        // Startup skip is only valid when the current account is known and
        // matches the account that confirmed the persisted versions. A nil or
        // different identity invalidates the old evidence before upload so a
        // failed upload under a switched account cannot leave stale evidence
        // that skips its configs on the next launch under the old account.
        let sameKnownAccount = accountIdentifier != nil && confirmedAccount == accountIdentifier
        if !sameKnownAccount {
            await versions.clearConfirmedAccount()
            hostReplayPending = true
        }
        let skipUnchanged = sameKnownAccount
        await uploadInitialHosts(
            reconciledHosts,
            skipUnchanged: skipUnchanged,
            accountIdentifier: accountIdentifier,
            expectedLifecycle: transition
        )
        guard isCurrentLifecycle(transition) else { return }
        _ = await flushSampleDrain()
    }

    private func resumeAfterCoordinatorAccountRecovery() async {
        guard requestedSyncEnabled else { return }
        guard await coordinator.status == .idle, requestedSyncEnabled else { return }
        resetRetryState()
        let transition = lifecycleGeneration
        isSyncEnabled = true
        await drainPendingHostDeletions()
        schedulePendingSampleDeletionDrain()
        guard isCurrentLifecycle(transition), requestedSyncEnabled else { return }
        let pendingDeletionIDs = await versions.pendingDeletions()
        guard isCurrentLifecycle(transition), requestedSyncEnabled else { return }
        let hosts = (hostStore.load().state?.hosts ?? requestedHosts).filter {
            !pendingDeletionIDs.contains($0.id)
        }
        let accountIdentifier = await coordinator.accountIdentifier()
        guard isCurrentLifecycle(transition), requestedSyncEnabled else { return }
        let confirmedAccount = await versions.confirmedAccount()
        let sameKnownAccount = accountIdentifier != nil && confirmedAccount == accountIdentifier
        if !sameKnownAccount {
            await versions.clearConfirmedAccount()
            hostReplayPending = true
        }
        await uploadInitialHosts(
            hosts,
            skipUnchanged: sameKnownAccount,
            accountIdentifier: accountIdentifier,
            expectedLifecycle: transition
        )
        guard isCurrentLifecycle(transition), requestedSyncEnabled else { return }
        _ = await flushSampleDrain()
    }

    private func suspendSampleDrainForAccountChange() {
        guard requestedSyncEnabled else { return }
        lifecycleGeneration &+= 1
        isSyncEnabled = false
        drainGeneration &+= 1
        drainRequested = false
        cancelAccumulatedSampleDrain()
        resetRetryState()
        let task = drainTask
        drainTask = nil
        task?.cancel()
        sampleIDsAwaitingLocalAcknowledgement.removeAll(keepingCapacity: false)
        lastDrainReachedEmptyQueue = false
    }

    private func isSyncRequested() -> Bool {
        requestedSyncEnabled
    }

    private func handleZoneDeletion() async {
        // The recreated zone starts empty: force the next initial upload to
        // send every host even when the same account remains signed in, and
        // invalidate any initial upload already queued/confirmed in flight.
        zoneDeletionGeneration &+= 1
        await versions.clearConfirmedAccount()
        hostReplayPending = true
        guard requestedSyncEnabled else { return }
        zoneReplayTask?.cancel()
        zoneReplayTask = Task { [weak self] in
            await self?.replayHostsAfterZoneDeletion()
        }
    }

    private func replayHostsAfterZoneDeletion() async {
        guard requestedSyncEnabled, isSyncEnabled else { return }
        let pending = await versions.pendingDeletions()
        guard let state = hostStore.load().state else {
            // Unavailable host storage is not evidence of an empty host list;
            // keep the account unconfirmed so a later readable enable uploads.
            scheduleHostReplayRetry()
            return
        }
        let hosts = state.hosts.filter {
            !pending.contains($0.id)
        }
        guard requestedSyncEnabled, isSyncEnabled else { return }
        let transition = lifecycleGeneration
        let accountIdentifier = await coordinator.accountIdentifier()
        guard requestedSyncEnabled, isSyncEnabled, isCurrentLifecycle(transition) else { return }
        await uploadInitialHosts(
            hosts,
            skipUnchanged: false,
            accountIdentifier: accountIdentifier,
            expectedLifecycle: transition
        )
    }

    @discardableResult
    public func uploadSamples(_ samples: [PingResult]) async -> Bool {
        _ = samples
        let drained = await flushSampleDrain()
        // Deletion tombstones persisted before/during the drain must not wait
        // for a later full flush or lifecycle event if this bounded drain
        // chase did not reach an empty sample queue. Only run while enabled;
        // deletion work stays durably queued for the next enable when off.
        if isSyncEnabled {
            await drainPendingHostDeletions()
            schedulePendingSampleDeletionDrain()
        }
        return drained
    }

    private enum SampleUploadResult {
        case confirmation(CloudSyncUploadConfirmation)
        case failure(CKError?)
    }

    private func uploadSampleBatch(_ samples: [PingResult]) async -> SampleUploadResult {
        do {
            guard let confirmation = try await coordinator.uploadWithConfirmation(samples: samples, hosts: []) else {
                return .failure(nil)
            }
            return .confirmation(confirmation)
        } catch let error as CKError {
            return .failure(error)
        } catch {
            return .failure(nil)
        }
    }

    @discardableResult
    public func uploadHosts(
        _ hosts: [HostConfig],
        modifiedAt: Date = Date(),
        orderToken: UInt64 = CloudSyncUploadOrder.next()
    ) async -> Bool {
        await retryPendingHostReconciliations()
        if hostReplayPending {
            // Retry a pending full replay from the current host store and
            // lifecycle instead of using this captured incremental snapshot.
            guard isSyncEnabled, requestedSyncEnabled else { return false }
            let transition = lifecycleGeneration
            let accountIdentifier = await coordinator.accountIdentifier()
            guard isSyncEnabled, requestedSyncEnabled, isCurrentLifecycle(transition) else { return false }
            await uploadInitialHosts(
                hosts,
                skipUnchanged: false,
                accountIdentifier: accountIdentifier,
                expectedLifecycle: transition
            )
            return !hostReplayPending
        }
        // Fast skip when there is nothing to upload: do not queue a no-op
        // behind an in-flight sample upload (a redundant enable with an
        // unchanged host list must return immediately).
        let initialVersions = await versions.uploadPlan(
            for: hosts,
            modifiedAt: modifiedAt,
            orderToken: orderToken,
            recordObserved: false
        ).versions
        guard !initialVersions.isEmpty else {
            // No upload is needed, but a snapshot matching the accepted remote
            // config still counts as observed so a later queued revert to the
            // confirmed config can upload instead of looking unedited.
            await versions.recordObservedCurrentConfigs(hosts, orderToken: orderToken)
            return true
        }
        // Only the hosts admitted by preflight may be reconsidered at
        // admission: a host preflight rejected (deleted or unchanged) must
        // not be readmitted if its registry state changes while waiting.
        let admittedCandidates = initialVersions.map(\.config)
        let versions = self.versions
        let service = self
        let uploadLifecycle = lifecycleGeneration
        do {
            let result = try await coordinator.uploadPreparedHosts {
                // Recompute the plan for the preflight-admitted hosts after
                // the coordinator's queue wait: a remote acceptance arriving
                // while this upload waited must supersede the captured snapshot.
                return await versions.uploadPlan(
                    for: admittedCandidates,
                    modifiedAt: modifiedAt,
                    orderToken: orderToken
                ).versions
            } afterHostConfirmation: { confirmedHosts, _ in
                guard !confirmedHosts.isEmpty else { return }
                await service.recordConfirmedHostUpload(
                    confirmedHosts,
                    orderToken: orderToken,
                    expectedLifecycle: uploadLifecycle
                )
            }
            guard let confirmation = result.confirmation,
                  confirmation.allRecordsConfirmed else {
                return false
            }
            // A superseded skip (empty admitted list) is a successful policy
            // decision, not an upload failure: reporting false would schedule
            // a backed-off retry that mints a newer token and could overwrite
            // the accepted remote edit.
            return true
        } catch {
            return false
        }
    }

    private func uploadInitialHosts(
        _ hosts: [HostConfig],
        skipUnchanged: Bool,
        accountIdentifier: String?,
        expectedLifecycle: UInt
    ) async {
        guard isCurrentLifecycle(expectedLifecycle) else { return }
        await retryPendingHostReconciliations()
        let uploadOrder = CloudSyncUploadOrder.next()
        let versions = self.versions
        let hostStore = self.hostStore
        let capturedHosts = hosts
        let zoneGenerationAtStart = zoneDeletionGeneration
        if capturedHosts.isEmpty {
            guard let loadedState = hostStore.load().state else {
                // Unreadable host storage is not proof of an empty host list;
                // keep replay/account confirmation pending.
                hostReplayPending = true
                scheduleHostReplayRetry()
                return
            }
            if loadedState.hosts.isEmpty {
                hostReplayPending = false
                if let accountIdentifier {
                    await versions.setConfirmedAccount(accountIdentifier)
                }
                return
            }
        }
        let lifecycleIsCurrent: @Sendable () async -> Bool = { [weak self] in
            await self?.isCurrentLifecycle(expectedLifecycle) ?? false
        }
        let service = self
        let result: (confirmation: CloudSyncUploadConfirmation?, admittedHosts: [CloudSyncHostVersion])?
        do {
            result = try await coordinator.uploadPreparedHosts({
                guard await lifecycleIsCurrent() else { return [] }
                let effectiveSkip = await service.initialUploadCanSkipUnchanged(
                    captured: skipUnchanged,
                    accountIdentifier: accountIdentifier,
                    expectedZoneGeneration: zoneGenerationAtStart
                )
                // Re-read the reconciled host list and registry timestamps
                // together at admission, retrying if the host store changes
                // while the plan is being built: a remote edit accepted in
                // that window must not upload a stale captured config with a
                // fresh timestamp. Edited/new configs receive actual admission
                // time, not the pre-queue timestamp.
                for _ in 0..<3 {
                    guard let stateBefore = hostStore.load().state else {
                        throw CloudSyncHostSnapshotUnstableError()
                    }
                    let revisionBefore = hostStore.revision()
                    let currentHosts = stateBefore.hosts
                    let planned = await versions.initialUploadVersions(
                        for: currentHosts,
                        skipUnchanged: effectiveSkip,
                        now: Date()
                    )
                    guard let stateAfter = hostStore.load().state else {
                        throw CloudSyncHostSnapshotUnstableError()
                    }
                    let revisionAfter = hostStore.revision()
                    if revisionAfter == revisionBefore,
                       stateAfter.hosts == stateBefore.hosts {
                        return planned
                    }
                }
                // No stable snapshot after bounded retries: leave admission
                // failed so replay stays pending for a later sync request.
                throw CloudSyncHostSnapshotUnstableError()
            }, afterHostConfirmation: { confirmedHosts, confirmation in
                await service.recordConfirmedInitialUpload(
                    confirmedHosts,
                    orderToken: uploadOrder,
                    expectedLifecycle: expectedLifecycle,
                    accountIdentifier: accountIdentifier,
                    expectedZoneGeneration: zoneGenerationAtStart,
                    allRecordsConfirmed: confirmation.allRecordsConfirmed
                )
            })
        } catch {
            hostReplayPending = true
            scheduleHostReplayRetry()
            return
        }
        guard let confirmation = result?.confirmation,
              confirmation.allRecordsConfirmed else {
            hostReplayPending = true
            scheduleHostReplayRetry()
            return
        }
        if hostReplayPending {
            scheduleHostReplayRetry()
        }
    }

    private func scheduleHostReplayRetry() {
        guard requestedSyncEnabled, isSyncEnabled, hostReplayRetryTask == nil else { return }
        hostReplayRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }
            await self?.runHostReplayRetry()
        }
    }

    private func runHostReplayRetry() async {
        hostReplayRetryTask = nil
        guard requestedSyncEnabled, isSyncEnabled, hostReplayPending else { return }
        let transition = lifecycleGeneration
        let accountIdentifier = await coordinator.accountIdentifier()
        guard requestedSyncEnabled, isSyncEnabled, isCurrentLifecycle(transition) else { return }
        let hosts = hostStore.load().state?.hosts ?? requestedHosts
        await uploadInitialHosts(
            hosts,
            skipUnchanged: false,
            accountIdentifier: accountIdentifier,
            expectedLifecycle: transition
        )
        if hostReplayPending {
            scheduleHostReplayRetry()
        }
    }

    private func recordConfirmedHostUpload(
        _ admittedHosts: [CloudSyncHostVersion],
        orderToken: UInt64,
        expectedLifecycle: UInt
    ) async {
        guard !admittedHosts.isEmpty else { return }
        let confirmedContext = await versions.recordConfirmed(
            admittedHosts,
            orderToken: orderToken
        )
        guard isCurrentLifecycle(expectedLifecycle) else { return }
        await reconcileLocalHostsAfterConfirmedUpload(
            admittedHosts,
            previousRegistryConfigs: confirmedContext.previousConfigs,
            previousRemoteAcceptedConfigs: confirmedContext.previousRemoteAcceptedConfigs,
            previousRemoteAcceptedRevisions: confirmedContext.previousRemoteAcceptedRevisions
        )
    }

    private func initialUploadCanSkipUnchanged(
        captured: Bool,
        accountIdentifier: String?,
        expectedZoneGeneration: UInt
    ) async -> Bool {
        guard captured,
              expectedZoneGeneration == zoneDeletionGeneration,
              let accountIdentifier else { return false }
        return await versions.confirmedAccount() == accountIdentifier
    }

    private func recordConfirmedInitialUpload(
        _ admittedHosts: [CloudSyncHostVersion],
        orderToken: UInt64,
        expectedLifecycle: UInt,
        accountIdentifier: String?,
        expectedZoneGeneration: UInt,
        allRecordsConfirmed: Bool
    ) async {
        guard isCurrentLifecycle(expectedLifecycle) else { return }
        if !admittedHosts.isEmpty {
            let confirmedContext = await versions.recordConfirmed(
                admittedHosts,
                orderToken: orderToken
            )
            guard isCurrentLifecycle(expectedLifecycle) else { return }
            await reconcileLocalHostsAfterConfirmedUpload(
                admittedHosts,
                previousRegistryConfigs: confirmedContext.previousConfigs,
                previousRemoteAcceptedConfigs: confirmedContext.previousRemoteAcceptedConfigs,
                previousRemoteAcceptedRevisions: confirmedContext.previousRemoteAcceptedRevisions
            )
        }
        guard isCurrentLifecycle(expectedLifecycle),
              expectedZoneGeneration == zoneDeletionGeneration else { return }
        // Only a fully confirmed initial upload proves the account owns the
        // complete host set; partial confirmations record individual hosts
        // above but leave the account marker unconfirmed.
        if allRecordsConfirmed {
            hostReplayPending = false
            hostReplayRetryTask?.cancel()
            hostReplayRetryTask = nil
            if let accountIdentifier {
                await versions.setConfirmedAccount(accountIdentifier)
            }
        }
    }

    /// After CloudKit confirms a local host upload, make the shared host
    /// store match what CloudKit now holds when it still contains the remote
    /// version that briefly superseded the queued local edit. A newer local
    /// edit that is not the replaced registry config is left untouched.
    private func retryPendingHostReconciliations() async {
        guard !pendingHostReconciliations.isEmpty else { return }
        let entries = Array(pendingHostReconciliations.values)
        var previousRemoteConfigs: [UUID: HostConfig] = [:]
        var previousRemoteRevisions: [UUID: UInt64] = [:]
        for entry in entries {
            previousRemoteConfigs[entry.version.config.id] = entry.remoteConfig
            previousRemoteRevisions[entry.version.config.id] = entry.remoteRevision
        }
        await reconcileLocalHostsAfterConfirmedUpload(
            entries.map(\.version),
            previousRegistryConfigs: [:],
            previousRemoteAcceptedConfigs: previousRemoteConfigs,
            previousRemoteAcceptedRevisions: previousRemoteRevisions
        )
    }

    private func reconcileLocalHostsAfterConfirmedUpload(
        _ confirmedVersions: [CloudSyncHostVersion],
        previousRegistryConfigs: [UUID: HostConfig],
        previousRemoteAcceptedConfigs: [UUID: HostConfig],
        previousRemoteAcceptedRevisions: [UUID: UInt64]
    ) async {
        guard !confirmedVersions.isEmpty else { return }
        // Preserve the evidence so a transient local save failure can be
        // retried on the next sync operation instead of being lost.
        for version in confirmedVersions {
            if let remoteConfig = previousRemoteAcceptedConfigs[version.config.id],
               let remoteRevision = previousRemoteAcceptedRevisions[version.config.id] {
                pendingHostReconciliations[version.config.id] = PendingHostReconciliation(
                    version: version,
                    remoteConfig: remoteConfig,
                    remoteRevision: remoteRevision
                )
            }
        }
        // The tombstone check suspends, so save conditionally against the host
        // list loaded in this pass; retry against the newer store state rather
        // than overwriting a concurrent host edit.
        for _ in 0..<3 {
            guard let state = hostStore.load().state else { return }
            let loadedRevision = hostStore.revision()
            let loadedHosts = state.hosts
            var hosts = loadedHosts
            var changedIDs = Set<UUID>()
            for version in confirmedVersions {
                guard !(await versions.isPendingDeletion(version.config.id)) else { continue }
                guard let index = hosts.firstIndex(where: { $0.id == version.config.id }) else { continue }
                let currentHost = hosts[index]
                // Only replace when the store still holds the untouched remote
                // config this upload superseded, with the exact host revision
                // from remote acceptance; a local edit that changed values and
                // reverted to the same config must remain until its own upload
                // confirms.
                guard currentHost != version.config,
                      currentHost == previousRemoteAcceptedConfigs[version.config.id],
                      hostStore.hostRevision(version.config.id) == previousRemoteAcceptedRevisions[version.config.id] else {
                    pendingHostReconciliations[version.config.id] = nil
                    continue
                }
                hosts[index] = version.config
                changedIDs.insert(version.config.id)
            }
            guard !changedIDs.isEmpty else { return }
            let updatedState = SharedHostStoreState(
                hosts: hosts,
                primaryHostID: state.primaryHostID,
                selectedHostID: state.selectedHostID
            )
            do {
                let saved = try hostStore.save(
                    updatedState,
                    ifHostListMatches: loadedHosts,
                    matchingRevision: loadedRevision
                )
                guard saved else { continue }
            } catch {
                // Keep pendingHostReconciliations recorded for a later retry.
                return
            }
            for id in changedIDs {
                pendingHostReconciliations[id] = nil
            }
            await acceptedHostStateHandler?(updatedState)
            return
        }
    }

    func samplesDidBecomeDurable() {
        guard isSyncEnabled else { return }
        if drainTask != nil {
            drainRequested = true
            cancelAccumulatedSampleDrain()
            return
        }
        scheduleAccumulatedSampleDrain()
    }

    private func requestSampleDrain() {
        guard isSyncEnabled else { return }
        cancelAccumulatedSampleDrain()
        drainRequested = true
        guard drainTask == nil else { return }
        startSampleDrain()
    }

    private func startSampleDrain() {
        guard isSyncEnabled, drainTask == nil else { return }
        drainRequested = false
        lastDrainReachedEmptyQueue = false
        let generation = drainGeneration
        let retryEpoch = retryGeneration
        drainTask = Task { [weak self] in
            await self?.runSampleDrain(generation: generation, retryEpoch: retryEpoch)
        }
    }

    private func flushSampleDrain() async -> Bool {
        guard isSyncEnabled else { return false }
        requestSampleDrain()
        // Chase restarts spawned by fresh durable signals during the flush
        // (they carry newer samples the caller expects included), but bound
        // the chase: a producer faster than the drain must not keep
        // setEnabled/uploadSamples waiting forever.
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
        let task = drainTask
        drainTask = nil
        task?.cancel()
        sampleIDsAwaitingLocalAcknowledgement.removeAll(keepingCapacity: false)
        lastDrainReachedEmptyQueue = false
        return task
    }

    private func runSampleDrain(generation: UInt, retryEpoch: UInt) async {
        var reachedEmptyQueue = false
        var scheduledRetryDelay: Duration?
        var shouldStopDrain = false
        while isCurrentDrain(generation) {
            if !sampleIDsAwaitingLocalAcknowledgement.isEmpty {
                guard await acknowledgeConfirmedSamples(generation: generation) else { break }
                if scheduledRetryDelay != nil || shouldStopDrain { break }
            }
            guard isCurrentDrain(generation) else { break }
            guard let samples = try? await historyStore.unsyncedSamples(
                limit: Self.sampleUploadBatchLimit
            ) else {
                break
            }
            guard isCurrentDrain(generation) else { break }
            guard !samples.isEmpty else {
                reachedEmptyQueue = true
                break
            }
            let upload = await uploadSampleBatch(samples)
            guard isCurrentDrain(generation) else { break }
            switch upload {
            case let .failure(error):
                if let error, isRetryableSampleSaveError(error) {
                    scheduledRetryDelay = retryDelay(for: error)
                } else {
                    shouldStopDrain = true
                    if let error, Self.isServerTransientDeferred(error) {
                        scheduledRetryDelay = deferredRetryDelay()
                    }
                }
            case let .confirmation(confirmation):
                let requestedIDs = Set(samples.map(\.id))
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
                if failedErrors.values.contains(where: {
                    sampleSaveDisposition(for: $0) == .deferred
                }) {
                    shouldStopDrain = true
                    // Account/lifecycle deferred errors (not-authenticated,
                    // operation-cancelled, ...) deliberately wait for the
                    // lifecycle/account-recovery signal instead of polling.
                    // Server-transient deferred errors (quota, internal,
                    // unknown) have no such signal guaranteed, so schedule a
                    // capped-backoff retry for those.
                    if failedErrors.values.contains(where: { Self.isServerTransientDeferred($0) }) {
                        scheduledRetryDelay = max(scheduledRetryDelay ?? .zero, deferredRetryDelay())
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
                    var retryCandidates = transientErrors.map { retryDelay(for: $0) }
                    if !unknownIDs.isEmpty {
                        retryCandidates.append(Self.defaultSampleRetryDelay)
                    }
                    if let candidate = retryCandidates.max() {
                        scheduledRetryDelay = max(scheduledRetryDelay ?? .zero, candidate)
                    }
                }
                if sampleIDsAwaitingLocalAcknowledgement.isEmpty { break }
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
            resetRetryState()
        }
        if drainRequested, isSyncEnabled {
            cancelScheduledSampleDrainRetry()
            startSampleDrain()
        } else if let scheduledRetryDelay,
                  isSyncEnabled,
                  retryEpoch == retryGeneration {
            consecutiveRetryCount = min(consecutiveRetryCount + 1, 6)
            scheduleSampleDrainRetry(
                after: scheduledRetryDelay,
                lifecycleGeneration: lifecycleGeneration,
                drainGeneration: generation
            )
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
                guard attempt + 1 < Self.acknowledgementRetryLimit else { return false }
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

    private func deferredRetryDelay() -> Duration {
        .seconds(min(1 << min(consecutiveRetryCount, 6), 60))
    }

    private static func isServerTransientDeferred(_ error: CKError) -> Bool {
        // CKError.Code raw value 1 is UnknownError (not exposed as a case on
        // every SDK). serverRejectedRequest/permissionFailure are deferred
        // (not terminal) since the terminal narrowing; without a retry they
        // would stall the outbox on an idle app until the next sample/toggle.
        switch error.code {
        case .quotaExceeded, .internalError, .serverRejectedRequest, .permissionFailure:
            return true
        default:
            return error.code.rawValue == 1
        }
    }

    private func retryDelay(for error: CKError) -> Duration {
        let fallbackSeconds = min(1 << min(consecutiveRetryCount, 6), 60)
        guard let retryAfter = (error.userInfo[CKErrorRetryAfterKey] as? NSNumber)?.doubleValue,
              retryAfter.isFinite,
              retryAfter > 0 else {
            return .seconds(fallbackSeconds)
        }
        let milliseconds = min(
            max(retryAfter, Double(fallbackSeconds)) * 1_000,
            Self.maximumSampleRetryDelay
        )
        return .milliseconds(Int64(milliseconds.rounded(.up)))
    }

    private func scheduleSampleDrainRetry(
        after delay: Duration,
        lifecycleGeneration: UInt,
        drainGeneration: UInt
    ) {
        cancelScheduledSampleDrainRetry()
        retryGeneration &+= 1
        let retryID = retryGeneration
        retryTask = Task { [weak self] in
            do {
                try await self?.sleep(delay)
            } catch {
                return
            }
            await self?.fireSampleDrainRetry(
                retryID: retryID,
                lifecycleGeneration: lifecycleGeneration,
                drainGeneration: drainGeneration
            )
        }
    }

    private func fireSampleDrainRetry(
        retryID: UInt,
        lifecycleGeneration: UInt,
        drainGeneration: UInt
    ) {
        guard retryID == retryGeneration,
              lifecycleGeneration == self.lifecycleGeneration,
              drainGeneration == self.drainGeneration,
              isSyncEnabled,
              !Task.isCancelled else {
            return
        }
        retryTask = nil
        requestSampleDrain()
    }

    private func cancelScheduledSampleDrainRetry() {
        retryGeneration &+= 1
        retryTask?.cancel()
        retryTask = nil
    }

    private func resetRetryState() {
        consecutiveRetryCount = 0
        cancelScheduledSampleDrainRetry()
    }

    private func scheduleAccumulatedSampleDrain() {
        guard accumulationTask == nil else { return }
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
        let pendingIDs = await versions.pendingDeletions().sorted { $0.uuidString < $1.uuidString }
        let batchSize = 200
        for startIndex in stride(from: 0, to: pendingIDs.count, by: batchSize) {
            let endIndex = min(pendingIDs.count, startIndex + batchSize)
            let batch = Array(pendingIDs[startIndex..<endIndex])
            guard await uploadHostDeletions(batch) else { continue }
            for id in batch {
                await versions.confirmDeletion(id)
            }
        }
    }

    private func uploadHostDeletions(_ ids: [UUID]) async -> Bool {
        guard !ids.isEmpty else { return true }
        let recordIDs = ids.map {
            CKRecord.ID(recordName: $0.uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        }
        do {
            return try await coordinator.upload(samples: [], hosts: [], deletions: recordIDs)
        } catch let error as CKError where error.code == .unknownItem {
            // CloudKit deletions are idempotent; an already-absent record is success.
            return true
        } catch {
            return false
        }
    }

    private func uploadHostDeletion(_ id: UUID) async -> Bool {
        await uploadHostDeletions([id])
    }

    /// Durably records a host tombstone without attempting the CloudKit
    /// upload, so a deletion queued behind in-flight uploads survives a quit
    /// (the cloud record would otherwise resurrect the host on the next
    /// fetch). `deleteHost` re-marks idempotently before uploading.
    public func markHostDeletion(_ id: UUID) async {
        await versions.markPendingDeletion(id)
    }

    public func deleteHost(id: UUID) async {
        await versions.markPendingDeletion(id)
        guard await uploadHostDeletion(id) else { return }
        await versions.confirmDeletion(id)
    }

    /// Records sample deletions durably before attempting upload, mirroring
    /// host tombstones: a failed/interrupted upload is retried on the next
    /// enable instead of leaving cloud copies to resurrect locally-pruned
    /// history on other devices (and this one, after a token reset).
    public func deleteSamples(ids: [UUID]) async {
        await markSampleDeletions(ids)
        await drainPendingSampleDeletions()
    }

    /// Durably queues sample deletions without attempting upload, so local
    /// deletion paths (prune loops, explicit deletes) never wait on
    /// CloudKit round-trips. Drain separately (or on next enable).
    public func markSampleDeletions(_ ids: [UUID]) async {
        guard !ids.isEmpty else { return }
        await versions.markPendingSampleDeletions(ids)
    }

    /// Runs the pending-deletion drain detached so enabling sync (and the
    /// activation state derived from it) never waits on a backlog of up to
    /// ~250 CloudKit deletion batches. The coordinator serializes uploads,
    /// and failures stay queued for the next drain. Single-flight so repeated
    /// callers cannot overlap drains and re-send unconfirmed batches.
    private func schedulePendingSampleDeletionDrain() {
        guard isSyncEnabled else { return }
        if pendingSampleDeletionDrainTask != nil {
            // A tombstone may have been added after the active pass snapshotted
            // the queue; ensure one follow-up pass runs after it completes.
            pendingSampleDeletionDrainRequested = true
            return
        }
        pendingSampleDeletionDrainTask = Task.detached { [weak self] in
            await self?.runScheduledSampleDeletionDrain()
        }
    }

    private func runScheduledSampleDeletionDrain() async {
        repeat {
            await drainPendingSampleDeletions()
        } while await finishScheduledSampleDeletionDrainPass()
    }

    private func finishScheduledSampleDeletionDrainPass() -> Bool {
        if pendingSampleDeletionDrainRequested, isSyncEnabled {
            pendingSampleDeletionDrainRequested = false
            return true
        }
        pendingSampleDeletionDrainTask = nil
        pendingSampleDeletionDrainRequested = false
        return false
    }

    public func drainPendingSampleDeletions() async {
        guard isSyncEnabled else { return }
        let pendingIDs = await versions.pendingSampleDeletions().sorted { $0.uuidString < $1.uuidString }
        let batchSize = 200
        for startIndex in stride(from: 0, to: pendingIDs.count, by: batchSize) {
            guard isSyncEnabled else { return }
            let endIndex = min(pendingIDs.count, startIndex + batchSize)
            let batch = Array(pendingIDs[startIndex..<endIndex])
            guard await uploadSampleDeletions(batch) else { continue }
            await versions.confirmSampleDeletions(batch)
        }
    }

    private func uploadSampleDeletions(_ ids: [UUID]) async -> Bool {
        guard !ids.isEmpty else { return true }
        let recordIDs = ids.map {
            CKRecord.ID(recordName: $0.uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        }
        do {
            return try await coordinator.upload(samples: [], hosts: [], deletions: recordIDs)
        } catch let error as CKError where error.code == .unknownItem {
            return true
        } catch {
            return false
        }
    }

    public func status() async -> PingScopeCloudSyncStatus {
        await coordinator.status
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
        // Delete locally first: if the local delete fails, no cloud
        // tombstone is queued for rows that still exist here. Then queue
        // the cloud deletion durably and drain detached (retries on next
        // enable if needed) so callers never wait on upload round-trips.
        try await destination.deleteSamples(ids: ids)
        await service.markSampleDeletions(ids)
        Task.detached { await service.drainPendingSampleDeletions() }
    }

    public func sampleIDs(olderThan cutoff: Date, limit: Int) async -> [UUID] {
        await destination.sampleIDs(olderThan: cutoff, limit: limit)
    }

    public func unsyncedSamples(limit: Int) async throws -> [PingResult] {
        try await destination.unsyncedSamples(limit: limit)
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
        // Mirror the prune to CloudKit chunk by chunk so cloud copies do
        // not grow without bound or resurrect pruned history on peers.
        // Progress-guarded: if the local delete keeps failing (or a store
        // enumerates IDs it cannot delete), stop instead of spinning on
        // the same chunk forever. Retention pruning inside the local
        // store on append is captured separately via the store's
        // retention-prune handler.
        var previousIDs: [UUID]?
        while true {
            let ids = await destination.sampleIDs(olderThan: cutoff, limit: 1_000)
            guard !ids.isEmpty, ids != previousIDs else { break }
            previousIDs = ids
            do {
                try await destination.deleteSamples(ids: ids)
            } catch {
                break
            }
            await service.markSampleDeletions(ids)
        }
        await destination.prune(olderThan: cutoff)
        // One drain for the whole prune, not one per chunk.
        await service.drainPendingSampleDeletions()
    }
    public func deleteAll() async {
        // Local reset only. Propagating deleteAll would erase every
        // device's synced history from the shared private database on a
        // single device's reset; targeted deleteSamples/prune (retention,
        // explicit deletion) are the operations mirrored to CloudKit.
        await destination.deleteAll()
    }
}
