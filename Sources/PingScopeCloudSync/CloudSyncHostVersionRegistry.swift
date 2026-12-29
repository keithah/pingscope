@preconcurrency import CloudKit
import Foundation
import PingScopeCore

struct CloudSyncHostSnapshotUnstableError: Error {}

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
    let value: UInt64

    public init() { value = CloudSyncUploadOrder.next() }

    init(token: UInt64) { value = token }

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
    private struct HostEditState {
        var confirmedConfig: HostConfig?
        var observation: (config: HostConfig, order: UInt64)?
        var admittedOrder: UInt64?
        var confirmedOrder: UInt64?
        var acceptedRemote: (config: HostConfig, revision: UInt64)?
    }
    private var editState: [UUID: HostEditState]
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

    // Decode each dictionary value independently. One unreadable entry
    // must not make valid peers look like newly edited local hosts.
    private struct StoredConfig: Decodable {
        let config: HostConfig?

        init(from decoder: Decoder) {
            config = try? HostConfig(from: decoder)
        }
    }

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
            do {
                let entries = try decoder.decode([String: StoredConfig].self, from: data)
                persistedConfigs = entries.compactMapValues(\.config)
                let dropped = entries.count - persistedConfigs.count
                if dropped > 0 { DebugLog.write("CloudKit host baselines skipped unreadable entries count=\(dropped)") }
            } catch {
                DebugLog.write("CloudKit host baseline dictionary could not be decoded")
                persistedConfigs = [:]
            }
        } else {
            persistedConfigs = [:]
        }
        self.configByID = Self.hostValues(persistedConfigs.filter { UUID(uuidString: $0.key) == $0.value.id })
        self.editState = configByID.mapValues { HostEditState(confirmedConfig: $0) }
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
        guard editState[host.id]?.observation.map({ $0.order <= orderToken }) ?? true else { return }
        editState[host.id, default: HostEditState()].observation = (host, orderToken)
    }

    func recordObservedCurrentConfigs(_ hosts: [HostConfig], orderToken: UInt64) {
        for host in hosts where !pendingDeletionIDs.contains(host.id) && configByID[host.id] == host {
            observe(host, orderToken: orderToken)
        }
    }

    /// For pre-accept snapshots, require evidence of a distinct local edit.
    /// A rolled-forward wall clock or an entire stale host list is insufficient.
    private func isNewerQueuedEdit(_ host: HostConfig, modifiedAt: Date, orderToken: UInt64) -> Bool {
        guard let baseline = editState[host.id]?.confirmedConfig,
              let remote = editState[host.id]?.acceptedRemote,
              remote.config != host,
              let accepted = modifiedAtByID[host.id],
              modifiedAt > accepted else { return false }
        if baseline != host || editState[host.id]?.admittedOrder == orderToken { return true }
        guard let observed = editState[host.id]?.observation else { return false }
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
            guard editState[host.id]?.confirmedOrder.map({ $0 <= orderToken }) ?? true else {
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
                    if editState[host.id]?.confirmedConfig != host {
                        observe(host, orderToken: orderToken)
                        skippedSupersededEdits = true
                    }
                    return nil
                }
            }
            if !recordObserved {
                return CloudSyncHostVersion(config: host, modifiedAt: modifiedAt, queuedAt: modifiedAt, snapshotOrder: snapshotOrder)
            }
            editState[host.id, default: HostEditState()].admittedOrder = orderToken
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
        if let confirmed = editState[version.config.id]?.confirmedOrder,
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
            if let previous = editState[id]?.confirmedOrder, previous > order { continue }
            let remote = editState[id]?.acceptedRemote
            editState[id]?.acceptedRemote = nil
            if let remote, remote.config != version.config {
                pending[id] = PendingHostReconciliation(
                    version: version, remoteConfig: remote.config, remoteRevision: remote.revision
                )
            }
            editState[id, default: HostEditState()].confirmedOrder = order
            observe(version.config, orderToken: order)
            modifiedAtByID[id] = version.modifiedAt
            originalModifiedAtByID[id] = version.originalModifiedAt
            configByID[id] = version.config
            editState[id, default: HostEditState()].confirmedConfig = version.config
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
            // Restoring a protected host may displace a remote addition at
            // capacity. Match the store's limit before computing accepted
            // versions and notifying observers of the committed state.
            state = state.sanitized()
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
            editState[version.config.id, default: HostEditState()].acceptedRemote = (version.config, hostStore?.hostRevision(version.config.id) ?? 0)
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
        editState[id] = nil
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
