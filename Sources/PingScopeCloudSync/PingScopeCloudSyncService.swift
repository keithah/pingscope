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

private struct CloudSyncHostSnapshotUnstableError: Error {}

struct PendingHostReconciliation: Sendable {
    let version: CloudSyncHostVersion
    let remoteConfig: HostConfig
    let remoteRevision: UInt64
}

/// Process-local monotonic ordering for host-upload queue captures and remote
/// acceptances. Wall-clock `modifiedAt` remains the persisted LWW timestamp,
/// but this ordering value is used by the in-flight supersede guards so an
/// NTP step backwards cannot make a later local edit look older than an
/// already-accepted remote version. Queued uploads do not survive relaunch,
/// so the token does not need to be persisted.
public enum CloudSyncUploadOrder {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var value: UInt64 = 0

    public static func next() -> UInt64 {
        lock.withLock {
            value &+= 1
            return value
        }
    }
}

/// Process-local ordering for a captured host snapshot. Unlike its wire Date,
/// this order cannot move backward when the system clock is corrected.
public struct CloudSyncHostSnapshotOrder: Equatable, Sendable {
    fileprivate let value: UInt64

    public init() { value = CloudSyncUploadOrder.next() }

    fileprivate init(token: UInt64) { value = token }

    func precedes(_ other: Self) -> Bool { value < other.value }
}

public typealias PingScopeCloudSyncAcceptedHostStateHandler = @Sendable (
    SharedHostStoreState
) async -> Void

/// Host version registry: LWW timestamps, configs, and tombstones.
/// Internal (not private) so the supersede/clamp rules are directly
/// testable — they are the guards that decide whether a local edit uploads.
actor CloudSyncHostVersionRegistry: PendingSampleDeletionStoring {
    private static let originalModifiedAtDefaultsKey = "PingScope.CloudSync.HostOriginalModifiedAt"
    private static let confirmedAccountDefaultsKey = "PingScope.CloudSync.ConfirmedAccountIdentifier"
    private static let defaultsKey = "PingScope.CloudSync.HostModifiedAt"
    private static let queuedModifiedAtDefaultsKey = "PingScope.CloudSync.HostQueuedModifiedAt"
    private static let retiredQueuedModifiedAtDefaultsKey = "PingScope.CloudSync.HostRetiredQueuedModifiedAt"
    private static let configDefaultsKey = "PingScope.CloudSync.HostConfig"
    private static let pendingDeletionDefaultsKey = "PingScope.CloudSync.PendingHostDeletions"
    private static let legacySampleDeletionDefaultsKey = "PingScope.CloudSync.PendingSampleDeletions"
    private static let farFutureAnchorDefaultsKey = "PingScope.CloudSync.FarFutureHostAnchors"
    /// Maximum accepted peer clock skew (one day). Versions inside this
    /// horizon keep their wire timestamps so LWW ordering survives restarts.
    /// Records beyond it are poisoned clock skew and cannot block sane edits.
    static let maximumClockSkew: TimeInterval = 24 * 60 * 60
    /// Map a wire timestamp into the supported ordering domain. Sane skewed
    /// timestamps keep their original value so peers agree on LWW order;
    /// poisoned far-future values collapse to the receive time and cannot
    /// outrank later normal edits or stale redeliveries.
    static func effectiveTimestamp(
        _ date: Date,
        at now: Date,
        latestAcceptable: Date? = nil
    ) -> Date {
        let horizon = latestAcceptable ?? now.addingTimeInterval(maximumClockSkew)
        return date > horizon ? now : date
    }
    private let defaults: UserDefaults
    private let onPersist: @Sendable () -> Void
    private let metadataStore: (any CloudSyncHistoryMetadataStoring)?
    private var persistencePrepared = false
    private var preparationTask: Task<Bool, Never>?
    private var modifiedAtByID: [UUID: Date]
    private var originalModifiedAtByID: [UUID: Date]
    private var confirmedAccountIdentifier: String?
    /// Keep observations separate from committed values. A queued A -> B -> A
    /// is a real edit, while A in a batch editing another host is unchanged.
    private var localConfirmedConfigByID: [UUID: HostConfig]
    private var observations: [UUID: (config: HostConfig, order: UInt64)] = [:]
    private var admittedEditOrderByID: [UUID: UInt64] = [:]
    private var latestConfirmedOrderByID: [UUID: UInt64] = [:]
    private var acceptedRemoteByID: [UUID: (config: HostConfig, revision: UInt64)] = [:]
    /// Reserved wire timestamps are not upload acknowledgements. Persist the
    /// floor separately so a failed or unacknowledged save cannot cause a later
    /// edit to reuse its timestamp, including after the service is recreated.
    private var queuedModifiedAtByID: [UUID: Date]
    /// Deletion retires conflict protection for its incarnation, while the
    /// mint floor still orders future local edits. Bind retirement to the
    /// exact floor so a newer reservation from an older app stays protected.
    private var retiredQueuedModifiedAtByID: [UUID: Date]
    /// Keep the latest explicit reservation through acknowledgement. Older
    /// app tasks may still call uploadHosts after a newer reservation, and
    /// must neither mint another timestamp nor acknowledge their stale config.
    /// The app's tasks do not survive restart, so only the timestamp floor is
    /// persisted; the reserved config and queue identity stay in memory.
    private struct HostEditReservation {
        let version: CloudSyncHostVersion
        var isSuperseded = false
    }
    private var hostEditReservationsByID: [UUID: HostEditReservation] = [:]
    private var configByID: [UUID: HostConfig]
    /// Snapshot and acceptance ordering must not depend on either device's
    /// wall clock. This process-local order survives clock corrections but
    /// is not persisted: queued app snapshots cannot survive a relaunch.
    private var remoteAcceptedOrderByID: [UUID: CloudSyncHostSnapshotOrder]
    /// A remote operation may suspend before acceptance. Local deletions
    /// captured after its receipt still own their tombstones, even if their
    /// actor hop arrives after that acceptance. Saves keep the separate,
    /// later acceptance cutoff above.
    private var deletionSupersessionOrderByID: [UUID: CloudSyncHostSnapshotOrder] = [:]
    /// Clearing a positively acknowledged tombstone does not make an older
    /// in-flight receipt current. These process-local orders also protect a
    /// later recreation until every older receive operation has finished.
    private var confirmedDeletionOrderByID: [UUID: CloudSyncHostSnapshotOrder] = [:]
    private var pendingDeletionIDs: Set<UUID>
    private var pendingDeletionOrdersByID: [UUID: CloudSyncHostSnapshotOrder]
    // Nonpersistent history stores use this in-memory fallback. Production
    // SQLite stores keep their deletion outbox beside the history rows.
    private var pendingSampleDeletionIDs: Set<UUID> = []
    /// First receive time for a host record whose wire timestamp was beyond
    /// the skew horizon. Anchoring the cutoff to that first receipt keeps a
    /// rejected redelivery rejected, even when it arrives after the horizon
    /// has moved forward.
    private struct FarFutureAnchor {
        let wireModifiedAt: Double
        let receivedAt: Double
    }
    private var farFutureAnchorsByID: [UUID: [FarFutureAnchor]]

    // UUID parsing ignores case, but defaults and JSON dictionary keys do not.
    // Prefer the canonical spelling written by persist() when aliases coexist.
    private static func hostValues<Value>(_ entries: [String: Value]) -> [UUID: Value] {
        var result: [UUID: Value] = [:]
        for key in entries.keys.sorted() {
            guard let id = UUID(uuidString: key), result[id] == nil else { continue }
            result[id] = entries[key]
        }
        return result
    }

    init(
        suiteName: String? = nil,
        metadataStore: (any CloudSyncHistoryMetadataStoring)? = nil,
        onPersist: @escaping @Sendable () -> Void = {}
    ) {
        let defaults = suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        self.defaults = defaults
        self.onPersist = onPersist
        self.metadataStore = metadataStore
        func timestamps(_ key: String) -> [UUID: Double] {
            Self.hostValues((defaults.dictionary(forKey: key) ?? [:]).compactMapValues { $0 as? Double })
        }
        let persisted = timestamps(Self.defaultsKey)
        // Preserve valid peer-clock skew ordering across restart. Old
        // poisoned far-future entries are repaired to the load time instead
        // of blocking later edits for the whole skew horizon.
        let loadedAt = Date()
        let latestRestorable = loadedAt.addingTimeInterval(Self.maximumClockSkew)
        func restoredDate(_ value: Double) -> Date? {
            guard value.isFinite else { return nil }
            let stored = Date(timeIntervalSince1970: value)
            return stored > latestRestorable ? loadedAt : stored
        }
        self.modifiedAtByID = persisted.compactMapValues(restoredDate)
        let originals = timestamps(Self.originalModifiedAtDefaultsKey)
        self.originalModifiedAtByID = persisted.reduce(into: [:]) { result, entry in
            guard entry.value.isFinite else { return }
            let original = originals[entry.key].flatMap { $0.isFinite ? $0 : nil } ?? entry.value
            result[entry.key] = Date(timeIntervalSince1970: original)
        }
        self.confirmedAccountIdentifier = defaults.string(forKey: Self.confirmedAccountDefaultsKey)
        // Persist the repair immediately so each launch does not move its floor.
        if persisted.values.contains(where: { !$0.isFinite || $0 > latestRestorable.timeIntervalSince1970 }) {
            Self.persistModifiedAtMaps(modified: modifiedAtByID, original: originalModifiedAtByID, defaults: defaults)
        }
        let queued = timestamps(Self.queuedModifiedAtDefaultsKey)
        self.queuedModifiedAtByID = queued.compactMapValues(restoredDate)
        let retiredQueued = timestamps(Self.retiredQueuedModifiedAtDefaultsKey)
        // Match stored values before skew repair: different poisoned
        // timestamps can collapse to the same load time.
        self.retiredQueuedModifiedAtByID = queued.filter { retiredQueued[$0.key] == $0.value }
            .compactMapValues(restoredDate)
        self.remoteAcceptedOrderByID = [:]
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
        self.configByID = Self.hostValues(persistedConfigs.filter { UUID(uuidString: $0.key) == $0.value.id })
        self.localConfirmedConfigByID = configByID
        let restoredDeletionIDs = Set(
            (defaults.stringArray(forKey: Self.pendingDeletionDefaultsKey) ?? [])
                .compactMap(UUID.init(uuidString:))
        )
        self.pendingDeletionIDs = restoredDeletionIDs
        // App upload tasks cannot survive relaunch. Anchor restored tombstones
        // before this service accepts any newly captured local snapshots.
        let restoredDeletionOrder = CloudSyncHostSnapshotOrder()
        self.pendingDeletionOrdersByID = Dictionary(uniqueKeysWithValues:
            restoredDeletionIDs.map { ($0, restoredDeletionOrder) }
        )
        let rawAnchors = defaults.dictionary(forKey: Self.farFutureAnchorDefaultsKey) ?? [:]
        self.farFutureAnchorsByID = Self.hostValues(rawAnchors).compactMapValues { values in
            let entries: [[String: Double]]
            if let previous = values as? [String: Double] {
                entries = [previous]
            } else {
                entries = values as? [[String: Double]] ?? []
            }
            let anchors = entries.compactMap { entry -> FarFutureAnchor? in
                guard let wire = entry["wire"], let received = entry["received"],
                      wire.isFinite, received.isFinite else { return nil }
                return FarFutureAnchor(wireModifiedAt: wire, receivedAt: received)
            }
            return anchors.isEmpty ? nil : anchors
        }
    }

    /// Import the previous defaults outboxes before fetching or draining.
    /// Keep the source until durable readback succeeds so a failed upgrade
    /// cannot silently lose a deletion. Concurrent callers share the import.
    func preparePersistence(tombstoneStore: any PendingSampleDeletionStoring) async -> Bool {
        if persistencePrepared { return true }
        if let preparationTask { return await preparationTask.value }
        let task = Task { await self.importLegacyPersistence(tombstoneStore: tombstoneStore) }
        preparationTask = task
        let ready = await task.value
        persistencePrepared = ready
        preparationTask = nil
        return ready
    }

    private func importLegacyPersistence(tombstoneStore: any PendingSampleDeletionStoring) async -> Bool {
        let ids = Set((defaults.stringArray(forKey: Self.legacySampleDeletionDefaultsKey) ?? [])
            .compactMap(UUID.init(uuidString:)))
        if !ids.isEmpty {
            do {
                try await tombstoneStore.markPendingSampleDeletions(Array(ids))
            } catch {
                DebugLog.write("CloudKit legacy sample deletion mark failed; source retained")
                return false
            }
            let persisted: Set<UUID>?
            if let metadataStore = tombstoneStore as? any CloudSyncHistoryMetadataStoring {
                persisted = try? await metadataStore.pendingSampleDeletions(matching: Array(ids))
            } else {
                persisted = try? await tombstoneStore.pendingSampleDeletions()
            }
            guard let persisted, ids.isSubset(of: persisted) else {
                DebugLog.write("CloudKit legacy sample deletion import failed; source retained")
                return false
            }
            if !(tombstoneStore is CloudSyncHostVersionRegistry) {
                defaults.removeObject(forKey: Self.legacySampleDeletionDefaultsKey)
            }
        }
        if let metadataStore {
            do {
                for (id, anchors) in farFutureAnchorsByID {
                    for anchor in anchors {
                        _ = try await metadataStore.rejectedHostVersionReceipt(
                            hostID: id,
                            wireModifiedAt: Date(timeIntervalSince1970: anchor.wireModifiedAt),
                            receivedAtIfNew: Date(timeIntervalSince1970: anchor.receivedAt)
                        )
                    }
                }
                defaults.removeObject(forKey: Self.farFutureAnchorDefaultsKey)
                farFutureAnchorsByID.removeAll()
            } catch {
                DebugLog.write("CloudKit legacy host rejection import failed: \(cloudSyncErrorSummary(error))")
                return false
            }
        }
        return true
    }

    func modifiedAt(for id: UUID) -> Date? {
        // Accepted values are bounded by applyBatch/persist/load. Reserved
        // upload versions must not appear as acknowledgements through this read.
        modifiedAtByID[id]
    }

    /// The currently persisted local configuration may be newer than its last
    /// acknowledged upload. Protect that configuration during startup fetches
    /// using the reserved version floor, without recording an acknowledgement.
    func conflictModifiedAt(for id: UUID) -> Date? {
        guard let reserved = queuedModifiedAtByID[id],
              retiredQueuedModifiedAtByID[id] != reserved else { return modifiedAtByID[id] }
        return max(modifiedAtByID[id] ?? .distantPast, reserved)
    }

    func conflictVersion(for host: HostConfig) -> CloudSyncHostVersion {
        let stamp = conflictModifiedAt(for: host.id) ?? .distantPast
        return CloudSyncHostVersion(
            config: host, modifiedAt: stamp,
            originalModifiedAt: stamp == modifiedAtByID[host.id] ? originalModifiedAtByID[host.id] : nil
        )
    }

    func config(for id: UUID) -> HostConfig? { configByID[id] }

    /// Original (unclamped) edit timestamp used only to order two versions
    /// that both exceeded the clock-skew ceiling.
    func originalModifiedAt(for id: UUID) -> Date? {
        originalModifiedAtByID[id] ?? modifiedAtByID[id]
    }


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

    private func observe(_ host: HostConfig, orderToken: UInt64) {
        guard observations[host.id].map({ $0.order <= orderToken }) ?? true else { return }
        observations[host.id] = (host, orderToken)
    }

    func recordObservedCurrentConfigs(_ hosts: [HostConfig], orderToken: UInt64) {
        for host in hosts where !pendingDeletionIDs.contains(host.id) && configByID[host.id] == host {
            observe(host, orderToken: orderToken)
        }
    }

    /// For pre-accept snapshots, require evidence of a distinct local edit.
    /// A rolled-forward wall clock or an entire stale host list is insufficient.
    private func isNewerQueuedEdit(_ host: HostConfig, modifiedAt: Date, orderToken: UInt64) -> Bool {
        guard let baseline = localConfirmedConfigByID[host.id],
              let remote = acceptedRemoteByID[host.id],
              remote.config != host,
              let accepted = modifiedAtByID[host.id],
              modifiedAt > accepted else { return false }
        if baseline != host || admittedEditOrderByID[host.id] == orderToken { return true }
        guard let observed = observations[host.id] else { return false }
        return observed.config != host && observed.order < orderToken
    }

    private func hasUnconfirmedVersion(for id: UUID) -> Bool {
        guard let reserved = queuedModifiedAtByID[id],
              retiredQueuedModifiedAtByID[id] != reserved else { return false }
        return reserved > (modifiedAtByID[id] ?? .distantPast)
    }

    private func reserveModifiedAt(for id: UUID, at now: Date) -> Date {
        let floor = max(
            modifiedAtByID[id] ?? .distantPast,
            queuedModifiedAtByID[id] ?? .distantPast
        )
        let reserved = max(now, floor.addingTimeInterval(0.001))
        queuedModifiedAtByID[id] = reserved
        retiredQueuedModifiedAtByID[id] = nil
        return reserved
    }

    func changedVersions(
        for hosts: [HostConfig],
        modifiedAt: Date,
        snapshotOrder: CloudSyncHostSnapshotOrder = CloudSyncHostSnapshotOrder()
    ) -> [CloudSyncHostVersion] {
        uploadPlan(for: hosts, modifiedAt: modifiedAt, orderToken: snapshotOrder.value).versions
    }

    func changedVersions(
        for hosts: [HostConfig], modifiedAt: Date, orderToken: UInt64
    ) -> [CloudSyncHostVersion] {
        uploadPlan(for: hosts, modifiedAt: modifiedAt, orderToken: orderToken).versions
    }

    func reserveHostEdits(
        _ hosts: [HostConfig],
        modifiedAt: Date,
        snapshotOrder: CloudSyncHostSnapshotOrder = CloudSyncHostSnapshotOrder()
    ) {
        let versions = uploadPlan(
            for: hosts, modifiedAt: modifiedAt, orderToken: snapshotOrder.value, reservingEdits: true
        ).versions
        for version in versions {
            hostEditReservationsByID[version.config.id] = HostEditReservation(version: version)
        }
    }

    func uploadPlan(
        for hosts: [HostConfig],
        modifiedAt: Date,
        orderToken: UInt64,
        recordObserved: Bool = true,
        reservingEdits: Bool = false
    ) -> UploadPlan {
        let snapshotOrder = CloudSyncHostSnapshotOrder(token: orderToken)
        var skippedSupersededEdits = false
        var reservedVersion = false
        let versions: [CloudSyncHostVersion] = hosts.compactMap { host in
            guard latestConfirmedOrderByID[host.id].map({ $0 <= orderToken }) ?? true else {
                skippedSupersededEdits = true
                return nil
            }
            let recreatesPendingDeletion = reservingEdits
                && pendingDeletionOrdersByID[host.id].map { $0.precedes(snapshotOrder) } == true
            guard !pendingDeletionIDs.contains(host.id) || recreatesPendingDeletion else { return nil }
            guard recreatesPendingDeletion || configByID[host.id] != host
                    || hasUnconfirmedVersion(for: host.id) else {
                observe(host, orderToken: orderToken)
                return nil
            }
            // A complete saved snapshot may include another host's pending
            // edit. Identical current intent keeps its original wire version
            // and capture order rather than acquiring that unrelated edit's time.
            // A restore can still wait behind its older deletion; a newer delete
            // or remote acceptance makes it a new intent instead of a retry.
            if reservingEdits,
               let reservation = hostEditReservationsByID[host.id],
               !reservation.isSuperseded,
               reservation.version.config == host,
               let reservedOrder = reservation.version.snapshotOrder,
               remoteAcceptedOrderByID[host.id].map({ !reservedOrder.precedes($0) }) ?? true,
               pendingDeletionOrdersByID[host.id].map({ $0.precedes(reservedOrder) }) ?? true {
                return nil
            }
            if let reservation = hostEditReservationsByID[host.id] {
                if !reservingEdits {
                    guard reservation.version.config == host,
                          isNotSuperseded(reservation.version) else { return nil }
                    return reservation.version
                }
                guard let priorOrder = reservation.version.snapshotOrder,
                      priorOrder.precedes(snapshotOrder) else { return nil }
            }
            if let accepted = remoteAcceptedOrderByID[host.id], snapshotOrder.precedes(accepted) {
                // Compare the original edit time, never the reserved wire
                // floor. A deletion has no accepted config and always wins.
                guard isNewerQueuedEdit(host, modifiedAt: modifiedAt, orderToken: orderToken) else {
                    if localConfirmedConfigByID[host.id] != host {
                        observe(host, orderToken: orderToken)
                        skippedSupersededEdits = true
                    }
                    return nil
                }
            }
            if !recordObserved {
                return CloudSyncHostVersion(config: host, modifiedAt: modifiedAt, queuedAt: modifiedAt, snapshotOrder: snapshotOrder)
            }
            admittedEditOrderByID[host.id] = orderToken
            observe(host, orderToken: orderToken)
            reservedVersion = true
            // A later local edit must outrank accepted and queued versions on
            // every peer, even before an earlier upload is acknowledged.
            let uploadModifiedAt = reserveModifiedAt(for: host.id, at: modifiedAt)
            return CloudSyncHostVersion(
                config: host, modifiedAt: uploadModifiedAt, queuedAt: modifiedAt, snapshotOrder: snapshotOrder
            )
        }
        if reservedVersion { persist() }
        return UploadPlan(versions: versions, skippedSupersededEdits: skippedSupersededEdits)
    }

    func initialVersions(
        for hosts: [HostConfig],
        capturedAt: Date,
        snapshotOrder: CloudSyncHostSnapshotOrder = CloudSyncHostSnapshotOrder(),
        now: Date = Date(),
        skipUnchanged: Bool = false
    ) -> [CloudSyncHostVersion] {
        var versions: [CloudSyncHostVersion] = []
        var reservedVersion = false
        versions.reserveCapacity(hosts.count)
        for host in hosts {
            guard !pendingDeletionIDs.contains(host.id) else { continue }
            if skipUnchanged, configByID[host.id] == host, modifiedAtByID[host.id] != nil,
               !hasUnconfirmedVersion(for: host.id) {
                observe(host, orderToken: snapshotOrder.value)
                continue
            }
            // A remote accept after the host snapshot makes that snapshot
            // stale; uploading it with the newer timestamp would regress it.
            if let acceptedOrder = remoteAcceptedOrderByID[host.id], snapshotOrder.precedes(acceptedOrder) {
                continue
            }
            if let reservation = hostEditReservationsByID[host.id] {
                if reservation.isSuperseded {
                    // Recovery still republishes the current accepted state.
                    // The invalidated reservation must not revive an older
                    // config or reserve a new timestamp for this snapshot.
                    guard configByID[host.id] == host, let stored = modifiedAtByID[host.id] else { continue }
                    versions.append(CloudSyncHostVersion(
                        config: host, modifiedAt: stored, originalModifiedAt: originalModifiedAtByID[host.id],
                        queuedAt: capturedAt, snapshotOrder: snapshotOrder
                    ))
                } else {
                    guard reservation.version.config == host,
                          isNotSuperseded(reservation.version) else { continue }
                    versions.append(reservation.version)
                }
                continue
            }
            let modifiedAt: Date
            if configByID[host.id] == host, !hasUnconfirmedVersion(for: host.id),
               let stored = modifiedAtByID[host.id] {
                modifiedAt = stored
            } else {
                modifiedAt = reserveModifiedAt(for: host.id, at: now)
                reservedVersion = true
            }
            versions.append(CloudSyncHostVersion(
                config: host, modifiedAt: modifiedAt,
                originalModifiedAt: modifiedAt == modifiedAtByID[host.id] ? originalModifiedAtByID[host.id] : nil,
                queuedAt: capturedAt, snapshotOrder: snapshotOrder
            ))
        }
        if reservedVersion { persist() }
        return versions
    }

    /// Returns a fixed cutoff when this record is beyond the clock-skew
    /// horizon. The cutoff is anchored to the first receive time for the same
    /// wire timestamp, so a redelivery cannot become acceptable later.
    func farFutureCutoff(
        for id: UUID,
        wireModifiedAt: Date,
        receivedAt: Date
    ) async throws -> Date? {
        let wire = wireModifiedAt.timeIntervalSince1970
        let received = receivedAt.timeIntervalSince1970
        if let metadataStore {
            guard await preparePersistence(tombstoneStore: metadataStore) else {
                throw CloudSyncBoundaryError.remoteApplyFailed
            }
            let anchor = try await metadataStore.rejectedHostVersionReceipt(
                hostID: id,
                wireModifiedAt: wireModifiedAt,
                receivedAtIfNew: wire > received + Self.maximumClockSkew ? receivedAt : nil
            )
            guard let anchor else { return nil }
            let cutoff = anchor.timeIntervalSince1970 + Self.maximumClockSkew
            return wire > cutoff ? Date(timeIntervalSince1970: cutoff) : nil
        }
        if let anchor = farFutureAnchorsByID[id]?.first(where: { $0.wireModifiedAt == wire }) {
            let cutoff = anchor.receivedAt + Self.maximumClockSkew
            return wire > cutoff ? Date(timeIntervalSince1970: cutoff) : nil
        }
        if wire > received + Self.maximumClockSkew {
            farFutureAnchorsByID[id, default: []].append(FarFutureAnchor(wireModifiedAt: wire, receivedAt: received))
            return Date(timeIntervalSince1970: received + Self.maximumClockSkew)
        }
        // A sane edit or another poisoned version must not erase earlier
        // rejections: CloudKit can redeliver those versions after the horizon moves.
        return nil
    }

    func pendingDeletions() -> Set<UUID> { pendingDeletionIDs }
    func isPendingDeletion(_ id: UUID) -> Bool { pendingDeletionIDs.contains(id) }

    func pendingDeletionOrders() -> [UUID: CloudSyncHostSnapshotOrder] { pendingDeletionOrdersByID }

    @discardableResult
    func markPendingDeletion(
        _ id: UUID,
        snapshotOrder: CloudSyncHostSnapshotOrder? = nil
    ) -> CloudSyncHostSnapshotOrder {
        let order = snapshotOrder ?? pendingDeletionOrdersByID[id] ?? CloudSyncHostSnapshotOrder()
        // Retired deletion tasks retain their old order. They must not recreate
        // a tombstone after its acknowledgement or a newer remote acceptance.
        if let accepted = deletionSupersessionOrderByID[id], !accepted.precedes(order) { return order }
        if let current = pendingDeletionOrdersByID[id], order.precedes(current) { return order }
        pendingDeletionIDs.insert(id)
        pendingDeletionOrdersByID[id] = order
        // Capture pre-deletion ownership before restart loses reservation order.
        // Retire only this exact older floor; later restores mint above it and
        // clear the marker, while unordered persisted floors stay protected.
        if let reservation = hostEditReservationsByID[id],
           let reservedOrder = reservation.version.snapshotOrder,
           !order.precedes(reservedOrder),
           queuedModifiedAtByID[id] == reservation.version.modifiedAt {
            retiredQueuedModifiedAtByID[id] = reservation.version.modifiedAt
        }
        persist()
        return order
    }

    func pendingDeletions(matching orders: [UUID: CloudSyncHostSnapshotOrder]) -> Set<UUID> {
        Set(orders.compactMap { id, order in
            pendingDeletionOrdersByID[id] == order ? id : nil
        })
    }

    private func isNotSuperseded(_ version: CloudSyncHostVersion) -> Bool {
        guard !pendingDeletionIDs.contains(version.config.id) else { return false }
        if let reservation = hostEditReservationsByID[version.config.id] {
            if reservation.isSuperseded {
                guard configByID[version.config.id] == version.config,
                      modifiedAtByID[version.config.id] == version.modifiedAt else { return false }
            } else {
                guard reservation.version == version else { return false }
            }
        }
        if let confirmed = latestConfirmedOrderByID[version.config.id],
           let order = version.snapshotOrder, order.value < confirmed { return false }
        guard let acceptedOrder = remoteAcceptedOrderByID[version.config.id] else { return true }
        guard let snapshotOrder = version.snapshotOrder else { return false }
        if !snapshotOrder.precedes(acceptedOrder) { return true }
        guard let queuedAt = version.queuedAt else { return false }
        return isNewerQueuedEdit(version.config, modifiedAt: queuedAt, orderToken: snapshotOrder.value)
    }

    /// Re-checks supersession inside a queued upload worker, just before it
    /// builds records. A later local reservation or accepted remote edit
    /// must not be overwritten by the stale local snapshot.
    func filterStillCurrent(_ versions: [CloudSyncHostVersion]) -> [CloudSyncHostVersion] {
        versions.filter(isNotSuperseded)
    }

    /// Filters out versions superseded by a local reservation or REMOTE
    /// acceptance while this upload was in flight, recording the survivors
    /// in one isolated step. Comparing and writing as separate actor calls would let a
    /// remote update land between them and be overwritten by a comparison
    /// made against stale state. Process-local capture ordering keeps clock
    /// corrections and peer wire timestamps out of this comparison.
    @discardableResult
    func recordIfNotSuperseded(_ versions: [CloudSyncHostVersion]) -> [UUID: PendingHostReconciliation] {
        recordConfirmed(versions.filter(isNotSuperseded))
    }

    /// Complete registry updates and capture reconciliation evidence in the
    /// same turn. Leave the remote acceptance cutoff in place for older tasks.
    @discardableResult
    func recordConfirmed(
        _ versions: [CloudSyncHostVersion], orderToken: UInt64? = nil
    ) -> [UUID: PendingHostReconciliation] {
        var pending: [UUID: PendingHostReconciliation] = [:]
        guard !versions.isEmpty else { return pending }
        for version in versions {
            let id = version.config.id
            guard !pendingDeletionIDs.contains(id) else { continue }
            let order = version.snapshotOrder?.value ?? orderToken ?? CloudSyncUploadOrder.next()
            if let previous = latestConfirmedOrderByID[id], previous > order { continue }
            if let remote = acceptedRemoteByID.removeValue(forKey: id), remote.config != version.config {
                pending[id] = PendingHostReconciliation(
                    version: version, remoteConfig: remote.config, remoteRevision: remote.revision
                )
            }
            latestConfirmedOrderByID[id] = order
            observe(version.config, orderToken: order)
            modifiedAtByID[id] = version.modifiedAt
            originalModifiedAtByID[id] = version.originalModifiedAt
            configByID[id] = version.config
            localConfirmedConfigByID[id] = version.config
        }
        persist()
        return pending
    }

    /// Admission, the synchronous host-store write, and accepted metadata
    /// commit share one registry turn. A local deletion cannot slip between
    /// the final tombstone check and retirement of older remote state.
    func commitRemoteHostState(
        _ proposedState: SharedHostStoreState,
        replacing originalState: SharedHostStoreState,
        versions: [CloudSyncHostVersion],
        confirmingDeletions deletionIDs: Set<UUID>,
        capturedOrder: CloudSyncHostSnapshotOrder,
        hostStore: any SharedHostStoring
    ) async throws -> SharedHostStoreState? {
        var protectedIDs = Set(pendingDeletionOrdersByID.compactMap { id, order in
            capturedOrder.precedes(order) ? id : nil
        }).union(confirmedDeletionOrderByID.compactMap { id, order in
            capturedOrder.precedes(order) ? id : nil
        })
        // The receiver can suspend after comparing versions. Recheck the
        // current reservation in the same turn as the store and metadata
        // writes so a winning local edit keeps its queued upload.
        var resolvedLocalEdits: [UUID: HostConfig] = [:]
        for remote in versions {
            let id = remote.config.id
            guard let reservation = hostEditReservationsByID[id], !reservation.isSuperseded,
                  retiredQueuedModifiedAtByID[id] != reservation.version.modifiedAt else { continue }
            let local = reservation.version
            if CloudSyncConflictResolver.resolve(local: local, remote: remote) == local {
                protectedIDs.insert(id)
            } else {
                resolvedLocalEdits[id] = local.config
            }
        }
        var state = proposedState
        if !protectedIDs.isEmpty {
            // Ignore this receipt's edits to a later local incarnation. Rebase
            // the remaining remote changes onto current storage so an absent
            // host stays absent, while a saved restoration and unrelated edits
            // survive. Merely removing protected IDs would erase that restore.
            let baselineHosts = HostConfig.sanitizedHosts(originalState.hosts, limit: 64)
            let baselineByID = Dictionary(uniqueKeysWithValues: baselineHosts.map { ($0.id, $0) })
            var desiredByID = Dictionary(uniqueKeysWithValues: state.hosts.map { ($0.id, $0) })
            for id in protectedIDs { desiredByID[id] = baselineByID[id] }
            let baselineIDs = Set(baselineByID.keys)
            let desiredOrder = baselineHosts.map(\.id) + state.hosts.map(\.id).filter { !baselineIDs.contains($0) }
            state.hosts = desiredOrder.compactMap { desiredByID[$0] }
            if let id = originalState.primaryHostID, protectedIDs.contains(id) { state.primaryHostID = id }
            if let id = originalState.selectedHostID, protectedIDs.contains(id) { state.selectedHostID = id }
        }
        // Another task can load this same store while the receipt is suspended.
        // Rebase from the receipt's own baseline, independent of the last reader.
        let revision = hostStore.revision()
        let current = hostStore.load()
        guard current.source != .unreadable else { throw CloudSyncHostSnapshotUnstableError() }
        let latest = current.state ?? SharedHostStoreState(hosts: [])
        if latest != originalState {
            let affected = Set(versions.map { $0.config.id }).union(deletionIDs).subtracting(protectedIDs)
            let before = Dictionary(uniqueKeysWithValues: originalState.sanitized().hosts.map { ($0.id, $0) })
            let after = Dictionary(uniqueKeysWithValues: latest.sanitized().hosts.map { ($0.id, $0) })
            // Only overwrite the exact local version that lost conflict resolution.
            for id in affected where before[id] != after[id] {
                guard let resolved = resolvedLocalEdits[id], after[id] == resolved else {
                    throw CloudSyncHostSnapshotUnstableError()
                }
            }
            state = SharedHostStoreReconciliation.mergingLocalChanges(from: originalState, desired: state, into: latest)
        }
        let hostIDs = Set(state.hosts.map(\.id))
        let acceptedVersions = versions.filter { hostIDs.contains($0.config.id) && !protectedIDs.contains($0.config.id) }
        let acceptedDeletionIDs = deletionIDs.subtracting(protectedIDs)
        let didChange = state != latest
        // A failed write leaves all registry metadata and tombstones intact.
        if didChange {
            guard try hostStore.save(state, ifHostListMatches: latest.hosts, matchingRevision: revision) else {
                throw CloudSyncHostSnapshotUnstableError()
            }
        }
        applyBatchMetadata(
            acceptedVersions, confirmingDeletions: acceptedDeletionIDs,
            capturedOrder: capturedOrder, hostStore: hostStore
        )
        for id in acceptedDeletionIDs { await removeRejectedHostVersions(for: id) }
        return didChange ? state : nil
    }

    func applyBatch(
        _ versions: [CloudSyncHostVersion],
        confirmingDeletions deletionIDs: Set<UUID>
    ) async {
        applyBatchMetadata(versions, confirmingDeletions: deletionIDs, capturedOrder: CloudSyncHostSnapshotOrder())
        for id in deletionIDs { await removeRejectedHostVersions(for: id) }
    }

    private func advanceDeletionSupersessionOrder(_ order: CloudSyncHostSnapshotOrder, for id: UUID) {
        if deletionSupersessionOrderByID[id].map({ $0.precedes(order) }) ?? true {
            deletionSupersessionOrderByID[id] = order
        }
    }

    private func applyBatchMetadata(
        _ versions: [CloudSyncHostVersion],
        confirmingDeletions deletionIDs: Set<UUID>,
        capturedOrder: CloudSyncHostSnapshotOrder,
        hostStore: (any SharedHostStoring)? = nil
    ) {
        guard !versions.isEmpty || !deletionIDs.isEmpty else { return }
        let acceptedAt = Date()
        let acceptedOrder = CloudSyncHostSnapshotOrder()
        let latestAcceptable = acceptedAt.addingTimeInterval(Self.maximumClockSkew)
        for version in versions {
            // Keep the original queue time for in-flight uploads: a remote
            // accept must not make an older queued snapshot look newer.
            modifiedAtByID[version.config.id] = Self.effectiveTimestamp(
                version.modifiedAt,
                at: acceptedAt,
                latestAcceptable: latestAcceptable
            )
            originalModifiedAtByID[version.config.id] = version.originalModifiedAt
            acceptedRemoteByID[version.config.id] = (version.config, hostStore?.hostRevision(version.config.id) ?? 0)
            configByID[version.config.id] = version.config
            remoteAcceptedOrderByID[version.config.id] = acceptedOrder
            advanceDeletionSupersessionOrder(capturedOrder, for: version.config.id)
            hostEditReservationsByID[version.config.id]?.isSuperseded = true
            // Remote acceptance can finish after the receiver's pending-delete
            // check. Only deletes captured before that remote operation retire;
            // saves retain their distinct acceptance-time supersession above.
            if let deletionOrder = pendingDeletionOrdersByID[version.config.id],
               deletionOrder.precedes(capturedOrder) {
                pendingDeletionIDs.remove(version.config.id)
                pendingDeletionOrdersByID[version.config.id] = nil
            }
        }
        for id in deletionIDs {
            if pendingDeletionOrdersByID[id].map({ capturedOrder.precedes($0) }) != true {
                pendingDeletionIDs.remove(id)
                pendingDeletionOrdersByID[id] = nil
            }
            clearHostMetadata(id)
            // A confirmed deletion supersedes saves queued before it, just
            // like an accepted edit. A later explicit recreation remains valid.
            remoteAcceptedOrderByID[id] = acceptedOrder
            advanceDeletionSupersessionOrder(capturedOrder, for: id)
            if confirmedDeletionOrderByID[id].map({ $0.precedes(capturedOrder) }) ?? true {
                confirmedDeletionOrderByID[id] = capturedOrder
            }
            hostEditReservationsByID[id]?.isSuperseded = true
            retiredQueuedModifiedAtByID[id] = queuedModifiedAtByID[id]
            farFutureAnchorsByID[id] = nil
        }
        persist()
    }

    @discardableResult
    func confirmDeletion(_ id: UUID, snapshotOrder: CloudSyncHostSnapshotOrder? = nil) async -> CloudSyncHostVersion? {
        let order = snapshotOrder ?? pendingDeletionOrdersByID[id] ?? CloudSyncHostSnapshotOrder()
        // A delayed D1 send cannot acknowledge a newer D2 request, or clear
        // a restored host after another send already retired its tombstone.
        if snapshotOrder != nil, pendingDeletionOrdersByID[id] != order { return nil }
        pendingDeletionIDs.remove(id)
        pendingDeletionOrdersByID[id] = nil
        // An actual later remote accept retains its configuration and cutoff.
        if let accepted = deletionSupersessionOrderByID[id], order.precedes(accepted) {
            persist()
            return nil
        }
        // Restart loses reservation ordering. An unconfirmed persisted floor
        // may belong to a later restore, so retain it when no reservation can
        // establish that it preceded this deletion. Snapshot before clearing
        // accepted metadata, which distinguishes acknowledged old floors.
        let hasUnorderedRestoration = hostEditReservationsByID[id] == nil
            && hasUnconfirmedVersion(for: id)
        let restoration = hostEditReservationsByID[id].flatMap { reservation -> CloudSyncHostVersion? in
            guard !reservation.isSuperseded,
                  reservation.version.snapshotOrder.map({ order.precedes($0) }) == true else { return nil }
            return reservation.version
        }
        let hasNewerRestoration = restoration != nil
        clearHostMetadata(id)
        // D can be newer than receipt but older than acceptance. Clearing its
        // deleted config must not reopen saves captured before that acceptance.
        if remoteAcceptedOrderByID[id].map({ $0.precedes(order) }) ?? true {
            remoteAcceptedOrderByID[id] = order
        }
        advanceDeletionSupersessionOrder(order, for: id)
        if confirmedDeletionOrderByID[id].map({ $0.precedes(order) }) ?? true {
            confirmedDeletionOrderByID[id] = order
        }
        if !hasNewerRestoration && !hasUnorderedRestoration {
            retiredQueuedModifiedAtByID[id] = queuedModifiedAtByID[id]
        }
        if let reservedOrder = hostEditReservationsByID[id]?.version.snapshotOrder,
           !order.precedes(reservedOrder) {
            hostEditReservationsByID[id]?.isSuperseded = true
        }
        farFutureAnchorsByID[id] = nil
        persist()
        await removeRejectedHostVersions(for: id)
        // Cleanup may suspend. Offer only the reservation released by this
        // acknowledgement, still current and not acknowledged by another caller.
        guard let restoration, isNotSuperseded(restoration),
              configByID[id] != restoration.config || hasUnconfirmedVersion(for: id) else { return nil }
        return restoration
    }

    private func clearHostMetadata(_ id: UUID) {
        modifiedAtByID[id] = nil
        originalModifiedAtByID[id] = nil
        configByID[id] = nil
        localConfirmedConfigByID[id] = nil
        acceptedRemoteByID[id] = nil
        observations[id] = nil
        latestConfirmedOrderByID[id] = nil
        admittedEditOrderByID[id] = nil
    }

    private func removeRejectedHostVersions(for id: UUID) async {
        do {
            try await metadataStore?.removeRejectedHostVersions(hostID: id)
        } catch {
            DebugLog.write("CloudKit host rejection cleanup failed: \(cloudSyncErrorSummary(error))")
        }
    }

    func pendingSampleDeletions() -> Set<UUID> { pendingSampleDeletionIDs }

    func isSyncPreferred() -> Bool { PingScopeCloudSyncPreference.isEnabled(in: defaults) }

    func markPendingSampleDeletions(_ ids: [UUID]) {
        pendingSampleDeletionIDs.formUnion(ids)
    }

    func confirmSampleDeletions(_ ids: [UUID]) {
        pendingSampleDeletionIDs.subtract(ids)
        // A nonpersistent store keeps the legacy source until confirmation.
        // Remove only acknowledged legacy IDs so relaunch cannot replay them.
        if let legacy = defaults.stringArray(forKey: Self.legacySampleDeletionDefaultsKey) {
            let confirmed = Set(ids)
            let remaining = legacy.filter { UUID(uuidString: $0).map { !confirmed.contains($0) } ?? false }
            if remaining.isEmpty {
                defaults.removeObject(forKey: Self.legacySampleDeletionDefaultsKey)
            } else {
                defaults.set(remaining, forKey: Self.legacySampleDeletionDefaultsKey)
            }
        }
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
        Self.persistModifiedAtMaps(modified: modifiedAtByID, original: originalModifiedAtByID, defaults: defaults)
        defaults.set(
            Dictionary(uniqueKeysWithValues: queuedModifiedAtByID.map { key, value in
                (key.uuidString, value.timeIntervalSince1970)
            }),
            forKey: Self.queuedModifiedAtDefaultsKey
        )
        defaults.set(
            Dictionary(uniqueKeysWithValues: retiredQueuedModifiedAtByID.map { key, value in
                (key.uuidString, value.timeIntervalSince1970)
            }),
            forKey: Self.retiredQueuedModifiedAtDefaultsKey
        )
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
        onPersist()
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
    private typealias DeletionUploadResult = (confirmedIDs: Set<UUID>?, retryAfter: Duration?)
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
        hostStore: any SharedHostStoring
    ) {
        self.syncDefaults = .standard
        let versions = CloudSyncHostVersionRegistry(metadataStore: historyStore as? any CloudSyncHistoryMetadataStoring)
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

    private enum SampleUploadResult {
        case confirmation(CloudSyncUploadConfirmation)
        case failure(CKError?)
    }

    private func uploadSampleBatch(_ samples: [PingResult]) async -> SampleUploadResult {
        do {
            guard let confirmation = try await coordinator.uploadWithConfirmation(
                samples: samples,
                hosts: [],
                samplesValidator: { [historyStore] candidates in
                    let liveIDs = try await historyStore.unsyncedSampleIDs(matching: candidates.map(\.id))
                    return candidates.filter { liveIDs.contains($0.id) }
                }
            ) else {
                return .failure(nil)
            }
            return .confirmation(confirmation)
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
        _ hosts: [HostConfig], modifiedAt: Date = Date(), orderToken: UInt64
    ) async -> Bool {
        await uploadHosts(hosts, modifiedAt: modifiedAt, snapshotOrder: CloudSyncHostSnapshotOrder(token: orderToken))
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
            } catch { return }
            for id in changedIDs { pendingHostReconciliations[id] = nil }
            await acceptedHostStateHandler?(state)
            return
        }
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
                guard await acknowledgeConfirmedSamples(generation: generation) else { break }
                if scheduledRetryDelay != nil || shouldStopDrain { break }
            }
            guard isCurrentDrain(generation) else { break }
            guard let samples = try? await historyStore.unsyncedSamples(
                limit: Self.sampleUploadBatchLimit,
                after: sampleDrainCursor
            ) else {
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

    private func retryDelay(for error: CKError) -> Duration {
        let localDelay = Duration.seconds(min(1 << min(consecutiveRetryCount, 6), 60))
        return max(localDelay, Self.serverRetryDelay(error) ?? .zero)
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
            guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return (nil, nil) as DeletionUploadResult }
            resumeHostDeletionRetryIfNeeded()
            guard !hostDeletionRetryBlocksAll else { return (nil, nil) as DeletionUploadResult }
            // Re-check after the tail wait as well as inside the coordinator.
            // An earlier confirmation or remote acceptance may retire D1.
            let currentIDs = await versions.pendingDeletions(matching: orders)
            guard isCurrentLifecycle(lifecycle), requestedSyncEnabled, !Task.isCancelled else { return (nil, nil) as DeletionUploadResult }
            let eligible = ids.filter { currentIDs.contains($0) && !hostDeletionDeferredIDs.contains($0) }
            guard !eligible.isEmpty else { return ([], nil) as DeletionUploadResult }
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
        guard !ids.isEmpty else { return ([], nil) }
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
            ) else { return (nil, nil) }
            let confirmedIDs = Set(zip(ids, recordIDs).compactMap { id, recordID in
                confirmation.confirmedRecordIDs.contains(recordID) ? id : nil
            })
            let retryAfter = confirmation.failedRecordDeleteErrors.values
                .compactMap(Self.serverRetryDelay).max()
            return (confirmedIDs, retryAfter)
        } catch {
            // CloudKit deletions are idempotent, but only the boundary's
            // per-record acknowledgement proves a particular ID is absent.
            return (nil, (error as? CKError).flatMap(Self.serverRetryDelay))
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
        await drainPendingSampleDeletions()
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
    private func schedulePendingSampleDeletionDrain() {
        _ = startPendingSampleDeletionDrain()
    }

    public func drainPendingSampleDeletions() async {
        await startPendingSampleDeletionDrain()?.value
    }

    private func startPendingSampleDeletionDrain() -> Task<Void, Never>? {
        guard isSyncEnabled, requestedSyncEnabled else { return nil }
        sampleDeletionDrainRequested = true
        if let sampleDeletionDrainTask { return sampleDeletionDrainTask }
        if let sampleDeletionRetryTask { return sampleDeletionRetryTask }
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
                    needsRetry = true
                    return
                }
                guard drainLifecycle == lifecycleGeneration, isSyncEnabled, requestedSyncEnabled else { return }
                let cleared = try await receiver.confirmSampleDeletions(batch.filter(confirmedIDs.contains))
                // Deferred confirmations keep the durable queue intact. Use
                // the existing backoff if an apply stays suspended or its
                // eventual storage clear fails, rather than spinning here.
                if !cleared || confirmedIDs.count < batch.count { needsRetry = true }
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
        Task.detached { await service.drainPendingSampleDeletions() }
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
        Task.detached { await service.drainPendingSampleDeletions() }
    }
    public func deleteAll() async {
        // Local reset only. Propagating deleteAll would erase every
        // device's synced history from the shared private database on a
        // single device's reset; targeted deleteSamples/prune (retention,
        // explicit deletion) are the operations mirrored to CloudKit.
        await destination.deleteAll()
    }
}
