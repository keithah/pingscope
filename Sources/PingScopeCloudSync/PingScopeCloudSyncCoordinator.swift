@preconcurrency import CloudKit
import Foundation
import PingScopeCore

public enum CloudSyncAccountAvailability: Equatable, Sendable {
    case privateAccount
    case unavailable
    case notPrivateAccount
}

public enum PingScopeCloudSyncStatus: Equatable, Sendable {
    case off
    case checkingAccount
    case idle
    case syncing
    case accountUnavailable
    case failed(String)

    public var settingsText: String {
        switch self {
        case .off: "Off"
        case .checkingAccount: "Checking iCloud account…"
        case .idle: "Sync enabled"
        case .syncing: "Syncing…"
        case .accountUnavailable: "Private iCloud account unavailable"
        case let .failed(message): "Sync error: \(message)"
        }
    }
}

public struct CloudSyncHostVersion: Equatable, Sendable {
    public let config: HostConfig
    public let modifiedAt: Date
    /// Wire time before clock-skew repair, retained for ordering clamped versions.
    public let originalModifiedAt: Date
    /// Original wall-clock capture, kept separate from snapshot ordering and
    /// the reserved wire timestamp.
    public let queuedAt: Date?
    /// Local snapshot ordering is never encoded into the CloudKit record.
    public let snapshotOrder: CloudSyncHostSnapshotOrder?

    public init(
        config: HostConfig,
        modifiedAt: Date,
        originalModifiedAt: Date? = nil,
        queuedAt: Date? = nil,
        snapshotOrder: CloudSyncHostSnapshotOrder? = nil
    ) {
        self.config = config
        self.modifiedAt = modifiedAt
        self.originalModifiedAt = originalModifiedAt ?? modifiedAt
        self.queuedAt = queuedAt
        self.snapshotOrder = snapshotOrder
    }

}

public struct CloudSyncUploadConfirmation: @unchecked Sendable {
    public let requestedRecordIDs: Set<CKRecord.ID>
    public let confirmedRecordIDs: Set<CKRecord.ID>
    public let failedRecordSaveErrors: [CKRecord.ID: CKError]
    public let failedRecordDeleteErrors: [CKRecord.ID: CKError]

    public init(
        requestedRecordIDs: Set<CKRecord.ID>,
        confirmedRecordIDs: Set<CKRecord.ID>,
        failedRecordSaveErrors: [CKRecord.ID: CKError] = [:],
        failedRecordDeleteErrors: [CKRecord.ID: CKError] = [:]
    ) {
        self.requestedRecordIDs = requestedRecordIDs
        self.confirmedRecordIDs = confirmedRecordIDs
        self.failedRecordSaveErrors = failedRecordSaveErrors
        self.failedRecordDeleteErrors = failedRecordDeleteErrors
    }

    public init(confirming records: [CKRecord], deletions: [CKRecord.ID] = []) {
        let recordIDs = Set(records.map(\.recordID) + deletions)
        self.init(requestedRecordIDs: recordIDs, confirmedRecordIDs: recordIDs)
    }

    public var allRecordsConfirmed: Bool {
        requestedRecordIDs.isSubset(of: confirmedRecordIDs)
    }
}

public protocol CloudSyncEngineBoundary: Sendable {
    func accountAvailability() async throws -> CloudSyncAccountAvailability
    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) async
    func start() async throws
    func stop() async
    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation
    /// Opaque identity for the signed-in private database account, when the
    /// boundary can provide one. Used only to decide whether persisted host
    /// versions were confirmed under the current account.
    func accountIdentifier() async -> String?
    /// Called when the app's private database zone is deleted by the server so
    /// local confirmation evidence for its records can be invalidated.
    func setZoneDeletionHandler(_ handler: (@Sendable () async -> Void)?) async
    /// A user purge or encryption reset requires a new explicit opt-in.
    func setZonePurgeHandler(_ handler: (@Sendable () async -> Void)?) async
}

public extension CloudSyncEngineBoundary {
    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) async {
        _ = handler
    }

    func setZonePurgeHandler(_ handler: (@Sendable () async -> Void)?) async { _ = handler }
    func accountIdentifier() async -> String? { nil }
    func setZoneDeletionHandler(_ handler: (@Sendable () async -> Void)?) async {
        _ = handler
    }
}

public protocol CloudSyncRecordBuilding: Sendable {
    func sampleRecord(from sample: PingResult) async -> CKRecord
    func hostRecord(from host: CloudSyncHostVersion) async throws -> CKRecord
}

public struct DefaultCloudSyncRecordBuilder: CloudSyncRecordBuilding, Sendable {
    private let codingContext: PingSampleRecordCodingContext

    public init() {
        codingContext = PingSampleRecordCodingContext()
    }

    public func sampleRecord(from sample: PingResult) async -> CKRecord {
        PingSampleRecordMapper.record(from: sample, codingContext: codingContext)
    }

    public func hostRecord(from host: CloudSyncHostVersion) async throws -> CKRecord {
        try MonitoredHostRecordMapper.record(from: host.config, modifiedAt: host.modifiedAt)
    }
}

/// Owns the opt-in privacy gate. Record materialization happens only after both
/// the persisted user preference and private-account availability are confirmed.
public actor PingScopeCloudSyncCoordinator {
    private var statusObservers: [UUID: AsyncStream<PingScopeCloudSyncStatus>.Continuation] = [:]
    public private(set) var status: PingScopeCloudSyncStatus = .off {
        didSet {
            guard oldValue != status else { return }
            for observer in statusObservers.values { observer.yield(status) }
        }
    }

    /// Subscribe and read the initial value in one actor turn. A slow UI
    /// only needs the latest status, even during a burst of uploads.
    func statusUpdates() -> AsyncStream<PingScopeCloudSyncStatus> {
        let id = UUID()
        let (stream, observer) = AsyncStream.makeStream(of: PingScopeCloudSyncStatus.self, bufferingPolicy: .bufferingNewest(1))
        observer.onTermination = { [weak self] _ in
            Task { await self?.removeStatusObserver(id) }
        }
        statusObservers[id] = observer
        observer.yield(status)
        return stream
    }

    private func removeStatusObserver(_ id: UUID) {
        statusObservers[id] = nil
    }

    deinit {
        for observer in statusObservers.values { observer.finish() }
    }

    private let boundary: any CloudSyncEngineBoundary
    private let recordBuilder: any CloudSyncRecordBuilding
    private var isEnabled = false
    private var hasStarted = false
    private var lifecycleGeneration: UInt = 0
    private var joinedEnableWaitObserver: (@Sendable () -> Void)?

    func setJoinedEnableWaitObserverForTesting(_ observer: (@Sendable () -> Void)?) {
        joinedEnableWaitObserver = observer
    }
    private var latestServiceLifecycleGeneration: UInt = 0
    private var nextLifecycleWorkID: UInt = 0
    private var activeLifecycleWork: LifecycleWork?
    private var nextBoundaryStopID: UInt = 0
    private var activeBoundaryStop: BoundaryStop?
    private var accountChangeHandler: (@concurrent @Sendable () async -> Void)?
    private var accountRecoveryAuthorizationHandler: (@Sendable () async -> Bool)?
    private var recoveryHandler: (@Sendable () async -> Void)?
    /// Serializes uploadWithConfirmation: the boundary delegate keys all
    /// staging/confirmation state by record ID alone, so concurrent uploads
    /// (sample drain vs fire-and-forget host uploads) would consume each
    /// other's confirmations and wipe each other's staged records.
    private var uploadTail: Task<Void, Never>?
    private var uploadTailID: UUID?

    private struct BoundaryStop {
        let id: UInt
        let task: Task<Void, Never>
        let clearsAccountChangeHandler: Bool
    }

    private struct LifecycleWork {
        let id: UInt
        let task: Task<Void, Never>
    }

    public init(
        boundary: any CloudSyncEngineBoundary,
        recordBuilder: any CloudSyncRecordBuilding = DefaultCloudSyncRecordBuilder()
    ) {
        self.boundary = boundary
        self.recordBuilder = recordBuilder
    }

    func setRecoveryHandler(_ handler: (@Sendable () async -> Void)?) {
        recoveryHandler = handler
    }

    func accountIdentifier() async -> String? {
        await boundary.accountIdentifier()
    }

    func setZonePurgeHandler(_ handler: (@Sendable () async -> Void)?) async {
        await boundary.setZonePurgeHandler(handler)
    }

    func setZoneDeletionHandler(_ handler: (@Sendable () async -> Void)?) async {
        await boundary.setZoneDeletionHandler(handler)
    }

    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) {
        accountChangeHandler = handler
    }

    func setAccountRecoveryAuthorizationHandler(
        _ handler: (@Sendable () async -> Bool)?
    ) {
        accountRecoveryAuthorizationHandler = handler
    }

    public func setEnabled(_ enabled: Bool) async {
        await setEnabled(enabled, serviceLifecycleGeneration: nil)
    }

    func setEnabled(_ enabled: Bool, serviceLifecycleGeneration: UInt?) async {
        if let serviceLifecycleGeneration {
            guard serviceLifecycleGeneration >= latestServiceLifecycleGeneration else { return }
            latestServiceLifecycleGeneration = serviceLifecycleGeneration
        }
        if enabled,
           isEnabled,
           !hasStarted,
           let activeWork = activeLifecycleWork {
            joinedEnableWaitObserver?()
            await awaitLifecycleWork(activeWork)
            return
        }
        guard !enabled || !isEnabled || !hasStarted else { return }
        lifecycleGeneration &+= 1
        let transition = lifecycleGeneration
        guard enabled else {
            let stop = beginDisable()
            await stop.task.value
            finishBoundaryStop(id: stop.id)
            guard transition == lifecycleGeneration else { return }
            status = .off
            return
        }

        guard !isEnabled || !hasStarted else { return }
        if let stop = activeBoundaryStop {
            await stop.task.value
            finishBoundaryStop(id: stop.id)
            guard transition == lifecycleGeneration else { return }
        }
        isEnabled = true
        let work = beginLifecycleWork { [weak self] workID in
            await self?.performEnable(transition: transition, workID: workID)
        }
        await awaitLifecycleWork(work)
    }

    private func beginDisable() -> BoundaryStop {
        isEnabled = false
        hasStarted = false
        accountChangeHandler = nil
        // Register retirement before any suspension. A later enable must
        // join this stop before it can install a fresh engine.
        return beginBoundaryStop(clearingAccountChangeHandler: true)
    }

    func retirePurgedZone(serviceLifecycleGeneration generation: UInt) {
        guard generation >= latestServiceLifecycleGeneration else { return }
        latestServiceLifecycleGeneration = generation
        lifecycleGeneration &+= 1
        // CloudKit is still in its delegate callback. Register the stop
        // now, but never await cancellation from inside that callback.
        _ = beginDisable()
        status = .off
    }

    private func recoverAfterAccountChange() async {
        guard await accountRecoveryAuthorizationHandler?() ?? true else { return }
        lifecycleGeneration &+= 1
        let transition = lifecycleGeneration
        guard isEnabled else { return }
        hasStarted = false
        let work = beginLifecycleWork { [weak self] workID in
            await self?.performRecovery(transition: transition, workID: workID)
        }
        await awaitLifecycleWork(work)
    }

    /// Waits for the given lifecycle work and any newer work that supersedes
    /// it (e.g. an account recovery replacing a cancelled enable), so callers
    /// never observe an intermediate status or return before recovery ends.
    private func awaitLifecycleWork(_ work: LifecycleWork) async {
        var current = work
        while true {
            let workID = current.id
            await current.task.value
            guard let successor = activeLifecycleWork, successor.id != workID else {
                return
            }
            current = successor
        }
    }

    private func performEnable(transition: UInt, workID: UInt) async {
        defer { finishLifecycleWork(id: workID) }
        await boundary.setAccountChangeHandler { [weak self] in
            await self?.recoverAfterAccountChange()
        }
        guard transition == lifecycleGeneration, isEnabled else { return }
        _ = await startAfterAccountRevalidation(transition: transition)
    }

    private func performRecovery(transition: UInt, workID: UInt) async {
        defer { finishLifecycleWork(id: workID) }
        await accountChangeHandler?()
        guard transition == lifecycleGeneration, isEnabled else { return }
        status = .checkingAccount
        let stop = beginBoundaryStop()
        await stop.task.value
        finishBoundaryStop(id: stop.id)
        guard transition == lifecycleGeneration, isEnabled else { return }
        guard await startAfterAccountRevalidation(transition: transition) else { return }
        await recoveryHandler?()
    }

    private func beginLifecycleWork(
        _ operation: @escaping @Sendable (UInt) async -> Void
    ) -> LifecycleWork {
        nextLifecycleWorkID &+= 1
        let id = nextLifecycleWorkID
        // Supersede any in-flight lifecycle work instead of letting two
        // enable/recovery operations interleave at actor reentrancy points.
        activeLifecycleWork?.task.cancel()
        let work = LifecycleWork(
            id: id,
            task: Task { await operation(id) }
        )
        activeLifecycleWork = work
        return work
    }

    private func finishLifecycleWork(id: UInt) {
        guard activeLifecycleWork?.id == id else { return }
        activeLifecycleWork = nil
    }

    @discardableResult
    private func startAfterAccountRevalidation(transition: UInt) async -> Bool {
        status = .checkingAccount
        let availability: CloudSyncAccountAvailability
        do {
            availability = try await boundary.accountAvailability()
        } catch {
            guard transition == lifecycleGeneration else { return false }
            hasStarted = false
            status = .failed(cloudSyncErrorSummary(error))
            return false
        }
        guard availability == .privateAccount else {
            guard transition == lifecycleGeneration else { return false }
            hasStarted = false
            status = .accountUnavailable
            return false
        }
        guard transition == lifecycleGeneration, isEnabled else { return false }
        do {
            try await boundary.start()
            guard transition == lifecycleGeneration, isEnabled else {
                if !isEnabled {
                    let stop = beginBoundaryStop()
                    await stop.task.value
                    finishBoundaryStop(id: stop.id)
                }
                return false
            }
            hasStarted = true
            status = .idle
            return true
        } catch {
            guard transition == lifecycleGeneration else { return false }
            hasStarted = false
            status = .failed(cloudSyncErrorSummary(error))
            return false
        }
    }

    private func beginBoundaryStop(clearingAccountChangeHandler: Bool = false) -> BoundaryStop {
        if let inFlight = activeBoundaryStop {
            guard clearingAccountChangeHandler, !inFlight.clearsAccountChangeHandler else {
                return inFlight
            }
            // The in-flight stop does not clear the account-change handler,
            // but this caller (disable/retirement) needs it cleared. Chain a
            // stop that waits for the in-flight one and then clears, so
            // ownership stays single and ordering stays deterministic.
            nextBoundaryStopID &+= 1
            let stop = BoundaryStop(
                id: nextBoundaryStopID,
                task: Task { [boundary] in
                    await inFlight.task.value
                    await boundary.setAccountChangeHandler(nil)
                },
                clearsAccountChangeHandler: true
            )
            activeBoundaryStop = stop
            return stop
        }
        nextBoundaryStopID &+= 1
        let stop = BoundaryStop(
            id: nextBoundaryStopID,
            task: Task { [boundary] in
                if clearingAccountChangeHandler {
                    await boundary.setAccountChangeHandler(nil)
                }
                await boundary.stop()
            },
            clearsAccountChangeHandler: clearingAccountChangeHandler
        )
        activeBoundaryStop = stop
        return stop
    }

    private func finishBoundaryStop(id: UInt) {
        guard activeBoundaryStop?.id == id else { return }
        activeBoundaryStop = nil
    }

    public func upload(
        samples: [PingResult],
        hosts: [CloudSyncHostVersion],
        deletions: [CKRecord.ID] = [],
        hostVersionsValidator: (@Sendable ([CloudSyncHostVersion]) async -> [CloudSyncHostVersion])? = nil
    ) async throws -> Bool {
        try await uploadWithConfirmation(
            samples: samples,
            hosts: hosts,
            deletions: deletions,
            hostVersionsValidator: hostVersionsValidator
        )?.allRecordsConfirmed == true
    }

    public func uploadWithConfirmation(
        samples: [PingResult],
        hosts: [CloudSyncHostVersion],
        deletions: [CKRecord.ID] = [],
        afterHostConfirmation: (@Sendable ([CloudSyncHostVersion], CloudSyncUploadConfirmation) async -> Void)? = nil,
        hostVersionsValidator: (@Sendable ([CloudSyncHostVersion]) async throws -> [CloudSyncHostVersion])? = nil,
        deletionsValidator: (@Sendable ([CKRecord.ID]) async -> [CKRecord.ID])? = nil,
        samplesValidator: (@Sendable ([PingResult]) async throws -> [PingResult])? = nil
    ) async throws -> CloudSyncUploadConfirmation? {
        // Capture the generation at REQUEST time: an upload queued behind a
        // slow send must not execute under a later generation (e.g. a new
        // account after sign-out/sign-in) and leak the previous account's
        // records into it.
        let requestedGeneration = lifecycleGeneration
        let cancellationFlag = UploadCancellationFlag()
        let previous = uploadTail
        let tailID = UUID()
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return nil as CloudSyncUploadConfirmation? }
            return try await self.uploadWithConfirmationLocked(
                samples: samples,
                hosts: hosts,
                deletions: deletions,
                deletionsValidator: deletionsValidator,
                samplesValidator: samplesValidator,
                afterHostConfirmation: afterHostConfirmation,
                hostVersionsValidator: hostVersionsValidator,
                requestedGeneration: requestedGeneration,
                cancellationFlag: cancellationFlag
            )
        }
        uploadTail = Task {
            _ = await task.result
        }
        uploadTailID = tailID
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                cancellationFlag.cancel()
            }
            if uploadTailID == tailID {
                uploadTail = nil
                uploadTailID = nil
            }
            return result
        } catch {
            if uploadTailID == tailID {
                uploadTail = nil
                uploadTailID = nil
            }
            throw error
        }
    }

    private func uploadWithConfirmationLocked(
        samples: [PingResult],
        hosts: [CloudSyncHostVersion],
        deletions: [CKRecord.ID] = [],
        deletionsValidator: (@Sendable ([CKRecord.ID]) async -> [CKRecord.ID])? = nil,
        samplesValidator: (@Sendable ([PingResult]) async throws -> [PingResult])? = nil,
        afterHostConfirmation: (@Sendable ([CloudSyncHostVersion], CloudSyncUploadConfirmation) async -> Void)? = nil,
        hostVersionsValidator: (@Sendable ([CloudSyncHostVersion]) async throws -> [CloudSyncHostVersion])? = nil,
        requestedGeneration: UInt,
        cancellationFlag: UploadCancellationFlag
    ) async throws -> CloudSyncUploadConfirmation? {
        // This guard deliberately precedes every mapper call: OFF means no
        // CKRecord is created, queued, or uploaded.
        guard isEnabled, hasStarted else { return nil }
        guard requestedGeneration == lifecycleGeneration, !cancellationFlag.isCancelled else { return nil }
        let uploadLifecycleGeneration = requestedGeneration
        status = .syncing
        defer {
            // Early generation-guard returns below must not latch `.syncing`,
            // which would make later enable paths believe we never started.
            if status == .syncing, uploadLifecycleGeneration == lifecycleGeneration {
                restoreStatusAfterFailedUpload(lifecycleGeneration: uploadLifecycleGeneration)
            }
        }
        do {
            // A queued snapshot may outlive both a local row and its already
            // confirmed tombstone. Validate inside this serialized operation
            // so an earlier deletion cannot be followed by a stale save.
            let samplesToUpload: [PingResult]
            if let samplesValidator {
                samplesToUpload = try await samplesValidator(samples)
            } else {
                samplesToUpload = samples
            }
            // Re-check host version currency inside the serialized worker. A
            // remote edit accepted while this upload waited must not be
            // overwritten by records built from the stale snapshot.
            let hostsToUpload: [CloudSyncHostVersion]
            if let hostVersionsValidator {
                hostsToUpload = try await hostVersionsValidator(hosts)
            } else {
                hostsToUpload = hosts
            }
            guard uploadLifecycleGeneration == lifecycleGeneration, !cancellationFlag.isCancelled,
                  isEnabled,
                  hasStarted else { return nil }
            var records: [CKRecord] = []
            records.reserveCapacity(samplesToUpload.count + hostsToUpload.count)
            for sample in samplesToUpload {
                guard uploadLifecycleGeneration == lifecycleGeneration, !cancellationFlag.isCancelled,
                      isEnabled,
                      hasStarted else { return nil }
                records.append(await recordBuilder.sampleRecord(from: sample))
                guard uploadLifecycleGeneration == lifecycleGeneration, !cancellationFlag.isCancelled,
                      isEnabled,
                      hasStarted else { return nil }
            }
            for host in hostsToUpload {
                guard uploadLifecycleGeneration == lifecycleGeneration, !cancellationFlag.isCancelled,
                      isEnabled,
                      hasStarted else { return nil }
                records.append(try await recordBuilder.hostRecord(from: host))
                guard uploadLifecycleGeneration == lifecycleGeneration, !cancellationFlag.isCancelled,
                      isEnabled,
                      hasStarted else { return nil }
            }
            // A captured tombstone may already be retired while this work
            // waits in the queue or builds records. Validate just before send.
            let deletionsToUpload: [CKRecord.ID]
            if let deletionsValidator {
                deletionsToUpload = await deletionsValidator(deletions)
            } else {
                deletionsToUpload = deletions
            }
            guard uploadLifecycleGeneration == lifecycleGeneration, !cancellationFlag.isCancelled,
                  isEnabled,
                  hasStarted else { return nil }
            let confirmation: CloudSyncUploadConfirmation
            if records.isEmpty && deletionsToUpload.isEmpty {
                confirmation = CloudSyncUploadConfirmation(requestedRecordIDs: [], confirmedRecordIDs: [])
            } else {
                confirmation = try await boundary.upload(records: records, deletions: deletionsToUpload)
            }
            guard uploadLifecycleGeneration == lifecycleGeneration, !cancellationFlag.isCancelled,
                  isEnabled, hasStarted else { return nil }
            if let afterHostConfirmation {
                // Record positive acknowledgements before admitting the next
                // queued upload, including partial batches and empty replays.
                let confirmedHosts = hostsToUpload.filter { version in
                    confirmation.confirmedRecordIDs.contains(CKRecord.ID(
                        recordName: version.config.id.uuidString, zoneID: PingScopeCloudKitModel.zoneID
                    ))
                }
                await afterHostConfirmation(confirmedHosts, confirmation)
                guard uploadLifecycleGeneration == lifecycleGeneration, !cancellationFlag.isCancelled,
                      isEnabled, hasStarted else { return nil }
            }
            status = .idle
            return confirmation
        } catch {
            restoreStatusAfterFailedUpload(lifecycleGeneration: uploadLifecycleGeneration)
            throw error
        }
    }

    private func restoreStatusAfterFailedUpload(lifecycleGeneration: UInt) {
        guard lifecycleGeneration == self.lifecycleGeneration else { return }
        if isEnabled, hasStarted {
            status = .idle
        } else if isEnabled {
            status = .checkingAccount
        } else {
            status = .off
        }
    }
}

/// One-shot cancellation flag handed from an upload caller to its queued
/// serialized execution (the queued task itself is independent of the
/// caller's cancellation by design).
private final class UploadCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

public enum CloudSyncConflictResolver {
    /// Last-modified wins. Local wins exact ties so retry order cannot oscillate.
    public static func resolve(
        local: CloudSyncHostVersion,
        remote: CloudSyncHostVersion
    ) -> CloudSyncHostVersion {
        let localWasClamped = local.originalModifiedAt != local.modifiedAt
        let remoteWasClamped = remote.originalModifiedAt != remote.modifiedAt
        if localWasClamped, remoteWasClamped {
            return remote.originalModifiedAt > local.originalModifiedAt ? remote : local
        }
        // A repaired wire time stays bounded even after the skew window
        // advances. Only two repaired versions need their original ordering.
        return remote.modifiedAt > local.modifiedAt ? remote : local
    }
}

public enum CloudSyncRemoteChangeApplier {
    public static func apply(
        sampleRecords: [CKRecord],
        to store: any PingHistoryStore
    ) async throws {
        let codingContext = PingSampleRecordCodingContext()
        try await store.upsertRemoteSamples(sampleRecords.compactMap {
            PingSampleRecordMapper.pingResult(from: $0, codingContext: codingContext)
        })
    }

    public static func deleteSampleRecordIDs(
        _ recordIDs: [CKRecord.ID],
        from store: any PingHistoryStore
    ) async throws {
        try await store.deleteSamples(ids: recordIDs.compactMap { UUID(uuidString: $0.recordName) })
    }
}
