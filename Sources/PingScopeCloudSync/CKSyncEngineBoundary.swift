@preconcurrency import CloudKit
import Foundation
import PingScopeCore
import PingScopeObjCExceptionBoundary
#if os(macOS)
import Security
#endif

/// Error summary safe for logs/status: CKError code only, no server/record
/// payloads from full error descriptions in the shareable debug log.
func cloudSyncErrorSummary(_ error: Error) -> String {
    if let ckError = error as? CKError {
        return "CKError code=\(ckError.code.rawValue)"
    }
    if let boundaryError = error as? CloudSyncBoundaryError {
        switch boundaryError {
        case .inactive: return "inactive"
        case .missingContainerEntitlement(let containerID): return "missingContainerEntitlement(\(containerID))"
        case .accountStatusTimedOut: return "accountStatusTimedOut"
        case .remoteApplyFailed: return "remoteApplyFailed"
        case .unconfirmedDeletions: return "unconfirmedDeletions"
        }
    }
    // True NSError instances only: Swift enums bridge to NSError on cast
    // (and Mirror still reports them as enums), and those should fall
    // through to the case-name path below.
    let mirror = Mirror(reflecting: error)
    if mirror.displayStyle != .enum {
        let nsError = error as NSError
        return "NSError domain=\(nsError.domain) code=\(nsError.code)"
    }
    // Case-name only (strip any associated-value payload).
    if let name = mirror.children.first?.label { return name }
    let errorType = type(of: error)
    if errorType is any CustomStringConvertible.Type || errorType is any CustomDebugStringConvertible.Type {
        return String(describing: errorType)
    }
    return String(describing: error)
}

enum CloudSyncBoundaryError: Error, Equatable {
    case inactive
    case missingContainerEntitlement(String)
    case accountStatusTimedOut
    case remoteApplyFailed
    case unconfirmedDeletions
}

struct CloudSyncStartupState {
    private var hasCompleted = false
    private var remoteApplyFailedDuringStartup = false

    mutating func reset() {
        hasCompleted = false
        remoteApplyFailedDuringStartup = false
    }

    mutating func complete() throws {
        guard !remoteApplyFailedDuringStartup else { throw CloudSyncBoundaryError.remoteApplyFailed }
        hasCompleted = true
    }

    mutating func remoteApplyFailureNeedsRecovery() -> Bool {
        guard !hasCompleted else { return true }
        // This callback and complete() run on the boundary actor. Retain a
        // failure arriving after its final awaited delegate failure check.
        remoteApplyFailedDuringStartup = true
        return false
    }
}

struct CloudKitEngineHandle: Hashable, Sendable {
    fileprivate let id: UUID

    init(id: UUID = UUID()) {
        self.id = id
    }
}

protocol CloudKitEngineHosting: Sendable {
    func prepareResources() throws
    func accountAvailability() async throws -> CloudSyncAccountAvailability
    func accountIdentifier() async throws -> String?
    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?)
    func createEngine(
        stateSerialization: CKSyncEngine.State.Serialization?,
        delegate: any CKSyncEngineDelegate,
        subscriptionID: CKSubscription.ID
    ) throws -> CloudKitEngineHandle
    func addPendingDatabaseChanges(
        _ changes: [CKSyncEngine.PendingDatabaseChange],
        to handle: CloudKitEngineHandle
    )
    func addPendingRecordZoneChanges(
        _ changes: [CKSyncEngine.PendingRecordZoneChange],
        to handle: CloudKitEngineHandle
    )
    func sendChanges(on handle: CloudKitEngineHandle) async throws
    func fetchChanges(on handle: CloudKitEngineHandle) async throws
    func cancelOperations(on handle: CloudKitEngineHandle) async
    func releaseEngine(_ handle: CloudKitEngineHandle)
}

extension CloudKitEngineHosting {
    func accountIdentifier() async throws -> String? { nil }
}

protocol CloudKitContainerProviding: Sendable {
    func defaultContainer(for identifier: String) throws -> CKContainer
}

struct DefaultCloudKitContainerProvider: CloudKitContainerProviding, @unchecked Sendable {
    private static let containerIdentifiersEntitlement = "com.apple.developer.icloud-container-identifiers"
    private static let bundledContainerIdentifiersKey = "PingScopeICloudContainerIdentifiers"

    private let entitledContainerIdentifiers: () -> [String]
    private let makeDefaultContainer: () -> CKContainer

    init(
        entitledContainerIdentifiers: @escaping () -> [String] = Self.currentProcessContainerIdentifiers,
        makeDefaultContainer: @escaping () -> CKContainer = { CKContainer.default() }
    ) {
        self.entitledContainerIdentifiers = entitledContainerIdentifiers
        self.makeDefaultContainer = makeDefaultContainer
    }

    func defaultContainer(for identifier: String) throws -> CKContainer {
        guard entitledContainerIdentifiers().contains(identifier) else {
            throw CloudSyncBoundaryError.missingContainerEntitlement(identifier)
        }
        guard let container = PingScopePerformCatchingObjCException({ makeDefaultContainer() }) as? CKContainer else {
            throw CloudSyncBoundaryError.missingContainerEntitlement(identifier)
        }
        guard container.containerIdentifier == identifier else {
            throw CloudSyncBoundaryError.missingContainerEntitlement(identifier)
        }
        return container
    }

    private static func currentProcessContainerIdentifiers() -> [String] {
        #if targetEnvironment(simulator)
        // Simulator builds are ad-hoc signed without the app's iCloud
        // entitlement. Calling CKContainer.default() here raises CKException.
        return []
        #elseif os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(
                  task,
                  containerIdentifiersEntitlement as CFString,
                  nil
              ) else {
            return []
        }
        return value as? [String] ?? []
        #else
        // iOS does not expose SecTask. Couple container construction to the
        // signed target's explicit bundle declaration instead of iCloud Drive.
        return Bundle.main.object(forInfoDictionaryKey: bundledContainerIdentifiersKey) as? [String] ?? []
        #endif
    }
}

private final class CloudKitAccountChangeObserver: @unchecked Sendable {
    private let notificationCenter: NotificationCenter
    private let lock = NSLock()
    private var handler: (@concurrent @Sendable () async -> Void)?
    private var observer: NSObjectProtocol?

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
        observer = notificationCenter.addObserver(
            forName: .CKAccountChanged,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.notify()
        }
    }

    deinit {
        if let observer {
            notificationCenter.removeObserver(observer)
        }
    }

    func setHandler(_ handler: (@concurrent @Sendable () async -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    private func notify() {
        guard let handler = lock.withLock({ handler }) else { return }
        Task { await handler() }
    }
}

final class LiveCloudKitEngineHost: CloudKitEngineHosting, @unchecked Sendable {
    private let containerIdentifier: String
    private let containerProvider: any CloudKitContainerProviding
    private let injectedAccountStatus: (@Sendable () async throws -> CKAccountStatus)?
    private let accountStatusTimeout: Duration
    private let accountChangeObserver = CloudKitAccountChangeObserver()
    private let lock = NSLock()
    private var resources: Resources?
    private var engines: [CloudKitEngineHandle: CKSyncEngine] = [:]

    private struct Resources {
        let container: CKContainer
        let database: CKDatabase
    }

    init(
        containerIdentifier: String,
        containerProvider: any CloudKitContainerProviding = DefaultCloudKitContainerProvider(),
        accountStatus: (@Sendable () async throws -> CKAccountStatus)? = nil,
        accountStatusTimeout: Duration = .seconds(10)
    ) {
        self.containerIdentifier = containerIdentifier
        self.containerProvider = containerProvider
        self.injectedAccountStatus = accountStatus
        self.accountStatusTimeout = accountStatusTimeout
    }

    func prepareResources() throws {
        _ = try ensureResources()
    }

    func accountAvailability() async throws -> CloudSyncAccountAvailability {
        let operation: @Sendable () async throws -> CKAccountStatus
        if let injectedAccountStatus {
            operation = injectedAccountStatus
        } else {
            let resources = try ensureResources()
            operation = { try await resources.container.accountStatus() }
        }
        let status = try await accountStatusWithRetry(operation)
        return status == .available ? .privateAccount : .unavailable
    }

    func accountIdentifier() async throws -> String? {
        let resources = try ensureResources()
        let outcome: TimeoutRaceOutcome<String?> = await TimeoutRace.run(
            accountStatusTimeout
        ) {
            try await resources.container.userRecordID().recordName
        }
        switch outcome {
        case let .success(identifier): return identifier
        case let .failure(failure): throw failure.error
        case .timeout: throw CloudSyncBoundaryError.accountStatusTimedOut
        case .cancelled: throw CancellationError()
        }
    }

    private func accountStatusWithRetry(
        _ operation: @escaping @Sendable () async throws -> CKAccountStatus
    ) async throws -> CKAccountStatus {
        var lastError: Error?
        for attempt in 0..<3 {
            do {
                return try await accountStatusWithTimeout(operation)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                guard attempt < 2, Self.isRetryableAccountStatusError(error) else { throw error }
                let retryAfter = (error as? CKError)?
                    .userInfo[CKErrorRetryAfterKey] as? TimeInterval
                let exponential = 0.1 * Double(1 << attempt)
                let localDelay = min(
                    exponential + Double.random(in: 0...(exponential * 0.2)),
                    60
                )
                let delay: TimeInterval
                if let retryAfter, retryAfter > 0 {
                    // Honor the server deadline. If it exceeds the interactive
                    // startup budget, surface the error instead of retrying early.
                    guard retryAfter <= 60 else { throw error }
                    delay = retryAfter
                } else {
                    delay = localDelay
                }
                try await Task.sleep(for: .seconds(delay))
            }
        }
        throw lastError ?? CloudSyncBoundaryError.accountStatusTimedOut
    }

    private func accountStatusWithTimeout(
        _ operation: @escaping @Sendable () async throws -> CKAccountStatus
    ) async throws -> CKAccountStatus {
        // Shared timeout race: synchronous cancellation claiming, bounded join
        // of both children (accountStatusTimeout plus joinTimeout, 2s default),
        // so a hung container call cannot pin enable.
        let outcome: TimeoutRaceOutcome<CKAccountStatus> = await TimeoutRace.run(
            accountStatusTimeout,
            operation: { try await operation() }
        )
        switch outcome {
        case let .success(status): return status
        case let .failure(failure): throw failure.error
        case .timeout: throw CloudSyncBoundaryError.accountStatusTimedOut
        case .cancelled: throw CancellationError()
        }
    }

    private static func isRetryableAccountStatusError(_ error: Error) -> Bool {
        guard let error = error as? CKError else { return false }
        switch error.code {
        case .networkFailure, .networkUnavailable, .requestRateLimited,
             .serviceUnavailable, .zoneBusy:
            return true
        default:
            return false
        }
    }

    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) {
        accountChangeObserver.setHandler(handler)
    }

    func createEngine(
        stateSerialization: CKSyncEngine.State.Serialization?,
        delegate: any CKSyncEngineDelegate,
        subscriptionID: CKSubscription.ID
    ) throws -> CloudKitEngineHandle {
        let resources = try ensureResources()
        var configuration = CKSyncEngine.Configuration(
            database: resources.database,
            stateSerialization: stateSerialization,
            delegate: delegate
        )
        configuration.automaticallySync = true
        configuration.subscriptionID = subscriptionID
        // A semantically invalid restored serialization can raise an ObjC
        // exception straight through this call; route it through the same
        // exception boundary as container creation.
        guard let engine = PingScopePerformCatchingObjCException({ CKSyncEngine(configuration) }) as? CKSyncEngine else {
            throw CloudSyncBoundaryError.inactive
        }
        let handle = CloudKitEngineHandle()
        lock.withLock { engines[handle] = engine }
        return handle
    }

    func addPendingDatabaseChanges(
        _ changes: [CKSyncEngine.PendingDatabaseChange],
        to handle: CloudKitEngineHandle
    ) {
        engine(for: handle)?.state.add(pendingDatabaseChanges: changes)
    }

    func addPendingRecordZoneChanges(
        _ changes: [CKSyncEngine.PendingRecordZoneChange],
        to handle: CloudKitEngineHandle
    ) {
        engine(for: handle)?.state.add(pendingRecordZoneChanges: changes)
    }

    func sendChanges(on handle: CloudKitEngineHandle) async throws {
        guard let engine = engine(for: handle) else { throw CloudSyncBoundaryError.inactive }
        try await engine.sendChanges()
    }

    func fetchChanges(on handle: CloudKitEngineHandle) async throws {
        guard let engine = engine(for: handle) else { throw CloudSyncBoundaryError.inactive }
        try await engine.fetchChanges()
    }

    func cancelOperations(on handle: CloudKitEngineHandle) async {
        guard let engine = engine(for: handle) else { return }
        await engine.cancelOperations()
    }

    func releaseEngine(_ handle: CloudKitEngineHandle) {
        lock.withLock { engines[handle] = nil }
    }

    private func ensureResources() throws -> Resources {
        try lock.withLock {
            if let resources { return resources }
            let container = try containerProvider.defaultContainer(for: containerIdentifier)
            guard container.containerIdentifier == containerIdentifier else {
                throw CloudSyncBoundaryError.missingContainerEntitlement(containerIdentifier)
            }
            let resources = Resources(
                container: container,
                database: container.privateCloudDatabase
            )
            self.resources = resources
            return resources
        }
    }

    private func engine(for handle: CloudKitEngineHandle) -> CKSyncEngine? {
        lock.withLock { engines[handle] }
    }
}

public struct CloudSyncRemoteDeletion: Equatable, Sendable {
    public let recordID: CKRecord.ID
    public let recordType: String

    public init(recordID: CKRecord.ID, recordType: String) {
        self.recordID = recordID
        self.recordType = recordType
    }
}

enum PingScopeCKSyncAccountChangePolicy {
    enum Disposition: Equatable {
        case continueSync
        case stopSync
    }

    static func disposition(
        for changeType: CKSyncEngine.Event.AccountChange.ChangeType
    ) -> Disposition {
        switch changeType {
        case .signIn:
            .continueSync
        case .signOut, .switchAccounts:
            .stopSync
        @unknown default:
            .stopSync
        }
    }
}

/// The live CloudKit edge. CloudKit resources are created lazily, only after
/// the coordinator has passed the opt-in gate and checks account availability.
public actor CKSyncEngineBoundary: CloudSyncEngineBoundary {
    public typealias RemoteChangeHandler = @Sendable ([CKRecord], [CloudSyncRemoteDeletion]) async throws -> Void
    typealias SyncEngineCancellation = @Sendable (CKSyncEngine) async -> Void

    private let stateKey: String
    private let subscriptionID: CKSubscription.ID
    private let engineHost: any CloudKitEngineHosting
    private let onRemoteChanges: RemoteChangeHandler
    private let cancelSyncEngine: SyncEngineCancellation
    private let forceCancelTimeout: Duration
    private var resourcesInitialized = false
    private var delegate: PingScopeCKSyncEngineDelegate?
    private var engineHandle: CloudKitEngineHandle?
    private var uploadsAccepting = false
    private var uploadGateGeneration: UInt = 0
    private var accountChangeHandler: (@concurrent @Sendable () async -> Void)?
    private var zonePurgeHandler: (@Sendable () async -> Void)?
    private var zoneDeletionHandler: (@Sendable () async -> Void)?
    private var isHandlingAccountChange = false
    private var hasPendingAccountChange = false
    private var startupState = CloudSyncStartupState()
    private var remoteApplyRecoveryTask: Task<Void, Never>?

    public init(
        containerIdentifier: String = PingScopeCloudKitModel.containerIdentifier,
        stateKey: String = "PingScope.CloudSync.CKSyncEngineState",
        subscriptionID: CKSubscription.ID = "PingScope.CloudSync.PrivateDatabase",
        onRemoteChanges: @escaping RemoteChangeHandler = { _, _ in }
    ) {
        self.stateKey = stateKey
        self.subscriptionID = subscriptionID
        self.engineHost = LiveCloudKitEngineHost(containerIdentifier: containerIdentifier)
        self.onRemoteChanges = onRemoteChanges
        self.cancelSyncEngine = { await $0.cancelOperations() }
        self.forceCancelTimeout = .seconds(5)
    }

    init(
        engineHost: any CloudKitEngineHosting,
        stateKey: String,
        subscriptionID: CKSubscription.ID,
        onRemoteChanges: @escaping RemoteChangeHandler = { _, _ in },
        forceCancelTimeout: Duration = .seconds(5),
        cancelSyncEngine: @escaping SyncEngineCancellation = { await $0.cancelOperations() }
    ) {
        self.stateKey = stateKey
        self.subscriptionID = subscriptionID
        self.engineHost = engineHost
        self.onRemoteChanges = onRemoteChanges
        self.cancelSyncEngine = cancelSyncEngine
        self.forceCancelTimeout = forceCancelTimeout
    }

    public func accountAvailability() async throws -> CloudSyncAccountAvailability {
        let availability = try await engineHost.accountAvailability()
        resourcesInitialized = true
        return availability
    }

    public func accountIdentifier() async -> String? {
        try? await engineHost.accountIdentifier()
    }

    public func setZonePurgeHandler(_ handler: (@Sendable () async -> Void)?) async {
        zonePurgeHandler = handler
    }

    public func setZoneDeletionHandler(_ handler: (@Sendable () async -> Void)?) async {
        zoneDeletionHandler = handler
    }

    public func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) async {
        accountChangeHandler = handler
        // CKAccountChanged reports availability, not an identity transition.
        // Typed engine events decide whether saved state belongs to an old account.
        engineHost.setAccountChangeHandler { [weak self] in
            await self?.accountDidChange()
        }
    }

    public func start() async throws {
        guard engineHandle == nil else { return }
        startupState.reset()
        uploadGateGeneration &+= 1
        let startGateGeneration = uploadGateGeneration
        try engineHost.prepareResources()
        resourcesInitialized = true
        let delegate = ensureDelegate()
        await delegate.setActive(true)
        guard startGateGeneration == uploadGateGeneration, self.delegate === delegate else {
            throw CloudSyncBoundaryError.inactive
        }
        let engineHandle: CloudKitEngineHandle
        do {
            engineHandle = try engineHost.createEngine(
                stateSerialization: delegate.restoredStateSerialization(),
                delegate: delegate,
                subscriptionID: subscriptionID
            )
        } catch CloudSyncBoundaryError.inactive {
            // Only the exception-guarded engine-construction failure (the
            // persisted serialization is syntactically decodable but the
            // engine rejects it: older format / account mismatch) earns a
            // discard-and-retry. Transient resource errors keep their state.
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            engineHandle = try engineHost.createEngine(
                stateSerialization: nil,
                delegate: delegate,
                subscriptionID: subscriptionID
            )
        }
        self.engineHandle = engineHandle

        engineHost.addPendingDatabaseChanges([
            .saveZone(CKRecordZone(zoneID: PingScopeCloudKitModel.zoneID))
        ], to: engineHandle)
        do {
            DebugLog.write("CloudKit engine startup sending pending changes")
            try await engineHost.sendChanges(on: engineHandle)
            DebugLog.write("CloudKit engine startup finished sending pending changes")
            guard !(await delegate.hasRemoteApplyFailure()) else {
                throw CloudSyncBoundaryError.remoteApplyFailed
            }
            let isActiveAfterSend = await delegate.isActive()
            guard isActiveAfterSend, startGateGeneration == uploadGateGeneration, self.engineHandle == engineHandle,
                  self.delegate === delegate else {
                // Account change or a fetched apply failure can retire the
                // delegate after the failure read above. Reuse failure
                // cleanup; an aborted startup must never report success.
                throw CloudSyncBoundaryError.inactive
            }
            DebugLog.write("CloudKit engine startup fetching changes")
            try await engineHost.fetchChanges(on: engineHandle)
            guard !(await delegate.hasRemoteApplyFailure()) else {
                throw CloudSyncBoundaryError.remoteApplyFailed
            }
            let isActiveAfterFetch = await delegate.isActive()
            guard isActiveAfterFetch, startGateGeneration == uploadGateGeneration, self.engineHandle == engineHandle,
                  self.delegate === delegate else {
                throw CloudSyncBoundaryError.inactive
            }
            try startupState.complete()
            DebugLog.write("CloudKit engine startup finished fetching changes")
        } catch {
            // Cancellation may return while admitted callbacks are still
            // finishing. Revoke persistence before the first cleanup await.
            delegate.retirePersistedStateOwnership()
            DebugLog.write("CloudKit engine startup failed: \(cloudSyncErrorSummary(error))")
            await cancelEngineWithinDeadline(engineHandle)
            engineHost.releaseEngine(engineHandle)
            // Drop this activation before the state-actor await so a retry
            // cannot reuse it and accept a delayed failure callback. A newer
            // startup may already own a different handle/delegate.
            if self.engineHandle == engineHandle, self.delegate === delegate {
                self.engineHandle = nil
                self.delegate = nil
                uploadsAccepting = false
                await delegate.setActive(false)
            }
            throw error
        }
        if self.engineHandle == engineHandle, uploadGateGeneration == startGateGeneration {
            uploadsAccepting = true
        }
    }

    /// Cancellation may never return, including after a failed startup.
    /// Keep the request scoped to this handle. An already cancelled caller
    /// must still initiate teardown, so give cleanup its own bounded task.
    private func cancelEngineWithinDeadline(_ handle: CloudKitEngineHandle) async {
        await Task { [engineHost, forceCancelTimeout] in
            let outcome = await TimeoutRace.run(forceCancelTimeout, joinTimeout: .zero) {
                await engineHost.cancelOperations(on: handle)
            }
            if case .timeout = outcome {
                DebugLog.write("CloudKit engine cancellation timed out before release")
            }
        }.value
    }

    public func stop() async {
        startupState.reset()
        remoteApplyRecoveryTask?.cancel()
        remoteApplyRecoveryTask = nil
        // Invalidate in-flight uploads synchronously before any teardown
        // suspension so no new CloudKit handoff starts after opt-out.
        uploadGateGeneration &+= 1
        uploadsAccepting = false
        guard resourcesInitialized else { return }
        let completedDeferredCancellation: Bool
        if let delegate {
            delegate.retirePersistedStateOwnership()
            // Bounded via the shared race: a hung engine cancellation must
            // not hang disable or recovery forever. The 5s race timeout plus
            // the bounded join (2s default) caps this at about 7s, then we
            // allow at most 5s for the fallback cancellation before release.
            let outcome = await TimeoutRace.run(.seconds(5)) {
                await delegate.awaitDeferredCancellation()
            }
            switch outcome {
            case .success(let completed):
                completedDeferredCancellation = completed
                if !completed {
                    DebugLog.write("CloudKit deferred cancellation did not complete; proceeding with force cancel")
                }
            case .timeout:
                completedDeferredCancellation = false
                DebugLog.write("CloudKit deferred cancellation timed out; proceeding with force cancel")
            case .cancelled:
                completedDeferredCancellation = false
                DebugLog.write("CloudKit deferred cancellation was cancelled; proceeding with force cancel")
            case .failure(let failure):
                completedDeferredCancellation = false
                DebugLog.write(
                    "CloudKit deferred cancellation failed: \(cloudSyncErrorSummary(failure.error)); proceeding with force cancel"
                )
            }
        } else {
            completedDeferredCancellation = false
        }
        if let engineHandle, !completedDeferredCancellation {
            await cancelEngineWithinDeadline(engineHandle)
        }
        // Never delete the CKDatabaseSubscription here: it is shared by
        // every device on the iCloud account, and deleting it while another
        // device still has sync enabled would stop prompt remote-change
        // delivery for peers. Stopping this device's engine is sufficient;
        // the subscription carries no history content and is inert without
        // an active sync engine.
        if let engineHandle {
            engineHost.releaseEngine(engineHandle)
        }
        self.engineHandle = nil
        self.delegate = nil
        uploadsAccepting = false
        resourcesInitialized = false
    }

    public func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        guard uploadsAccepting,
              let engineHandle, let delegate,
              await delegate.prepare(records: records, deletions: deletions),
              uploadsAccepting,
              self.engineHandle == engineHandle,
              self.delegate === delegate else {
            throw CloudSyncBoundaryError.inactive
        }
        guard await delegate.stage(records: records),
              uploadsAccepting,
              self.engineHandle == engineHandle,
              self.delegate === delegate else {
            throw CloudSyncBoundaryError.inactive
        }
        let delegateStillActive = await delegate.isActive()
        // No suspension between this final state check and handing the
        // staged records to the engine.
        guard delegateStillActive,
              uploadsAccepting,
              self.engineHandle == engineHandle,
              self.delegate === delegate else {
            throw CloudSyncBoundaryError.inactive
        }
        engineHost.addPendingRecordZoneChanges(
            records.map { .saveRecord($0.recordID) }
                + deletions.map(CKSyncEngine.PendingRecordZoneChange.deleteRecord),
            to: engineHandle
        )
        do {
            try await engineHost.sendChanges(on: engineHandle)
        } catch {
            _ = await delegate.consumeSaveConfirmation(for: records.map(\.recordID))
            _ = await delegate.consumeDeleteConfirmation(for: deletions)
            throw error
        }
        let saves = await delegate.consumeSaveConfirmation(for: records.map(\.recordID))
        let deletes = await delegate.consumeDeleteConfirmation(for: deletions)
        // A failed or missing peer acknowledgement must not discard positive
        // per-ID results. The caller retains and retries only unconfirmed IDs.
        return CloudSyncUploadConfirmation(
            requestedRecordIDs: saves.requestedRecordIDs.union(deletions),
            confirmedRecordIDs: saves.confirmedRecordIDs.union(deletes.confirmedIDs),
            failedRecordSaveErrors: saves.failedRecordSaveErrors,
            failedRecordDeleteErrors: deletes.failures
        )
    }

    private func ensureDelegate() -> PingScopeCKSyncEngineDelegate {
        if let delegate { return delegate }
        let delegate = PingScopeCKSyncEngineDelegate(
            stateKey: stateKey,
            onRemoteChanges: onRemoteChanges,
            onAccountChange: { [weak self] source, changeType in
                Task.detached { await self?.handleAccountChange(from: source, changeType: changeType) }
            },
            onRemoteApplyFailure: { [weak self] source in
                Task.detached { await self?.handleRemoteApplyFailure(from: source) }
            },
            onZoneDeleted: { [weak self] source, purged in
                await self?.handleZoneDeletion(from: source, purged: purged)
            },
            cancelSyncEngine: cancelSyncEngine
        )
        self.delegate = delegate
        return delegate
    }

    func handleZoneDeletion(from source: PingScopeCKSyncEngineDelegate, purged: Bool) async {
        guard delegate === source else { return }
        if purged {
            uploadsAccepting = false
            uploadGateGeneration &+= 1
            source.retirePersistedStateOwnership()
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            await zonePurgeHandler?()
        } else {
            await zoneDeletionHandler?()
        }
    }

    func handleRemoteApplyFailure(from source: PingScopeCKSyncEngineDelegate) {
        guard delegate === source, startupState.remoteApplyFailureNeedsRecovery(),
              accountChangeHandler != nil, remoteApplyRecoveryTask == nil else { return }
        // Startup failures already surface through start(). A runtime failure
        // gets one deferred recovery; if its new startup also fails, the
        // coordinator reports that failure instead of creating a retry loop.
        startupState.reset()
        remoteApplyRecoveryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            await self?.recoverAfterRemoteApplyFailure(from: source)
        }
    }

    private func recoverAfterRemoteApplyFailure(from source: PingScopeCKSyncEngineDelegate) async {
        guard delegate === source, !Task.isCancelled else { return }
        remoteApplyRecoveryTask = nil
        // Reuse the coordinator's authorized stop/revalidate/start sequence
        // for same-account replay without discarding its pre-fetch checkpoint.
        await accountChangeHandler?()
    }

    func handleAccountChange(
        from source: PingScopeCKSyncEngineDelegate,
        changeType: CKSyncEngine.Event.AccountChange.ChangeType
    ) async {
        guard delegate === source else { return }
        switch changeType {
        case .signOut, .switchAccounts:
            source.retirePersistedStateOwnership()
            // A confirmed identity transition invalidates the old account's
            // tokens, including when availability recovery is already running.
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
        case .signIn:
            break
        @unknown default:
            break
        }
        await accountDidChange()
    }

    private func accountDidChange() async {
        uploadGateGeneration &+= 1
        uploadsAccepting = false
        hasPendingAccountChange = true
        guard !isHandlingAccountChange else { return }
        isHandlingAccountChange = true
        defer { isHandlingAccountChange = false }
        while hasPendingAccountChange {
            hasPendingAccountChange = false
            await accountChangeHandler?()
        }
    }
}

actor PingScopeCKSyncEngineDelegateState {
    private var active = false
    private var remoteApplyFailed = false
    private var zoneFetchFailed = false
    private var acceptsDeferredCancellation = true
    private var deferredCancellation: Task<Void, Never>?
    private var stagedRecords: [CKRecord.ID: CKRecord] = [:]
    private var awaitingRecordSaveIDs: Set<CKRecord.ID> = []
    private var confirmedRecordSaveIDs: Set<CKRecord.ID> = []
    private var failedRecordSaves: [CKRecord.ID: CKError] = [:]
    private var awaitingDeletionIDs: Set<CKRecord.ID> = []
    private var confirmedDeletionIDs: Set<CKRecord.ID> = []
    private var failedDeletions: [CKRecord.ID: CKError] = [:]

    func setActive(_ value: Bool) {
        active = value
        if value {
            acceptsDeferredCancellation = true
            remoteApplyFailed = false
        }
    }

    func recordRemoteApplyFailure() { remoteApplyFailed = true }
    func hasRemoteApplyFailure() -> Bool { remoteApplyFailed }
    func beginFetchSession() { zoneFetchFailed = false }
    func recordZoneFetchFailure() { zoneFetchFailed = true }
    func hasZoneFetchFailure() -> Bool { zoneFetchFailed }

    func scheduleCancellation(operation: @escaping @Sendable () async -> Void) {
        active = false
        guard acceptsDeferredCancellation else { return }
        let previousCancellation = deferredCancellation
        deferredCancellation = Task.detached {
            await previousCancellation?.value
            await operation()
        }
    }

    func deactivateAndAwaitDeferredCancellation() async -> Bool {
        active = false
        acceptsDeferredCancellation = false
        let completedDeferredCancellation = deferredCancellation != nil
        await deferredCancellation?.value
        deferredCancellation = nil
        stagedRecords.removeAll(keepingCapacity: false)
        awaitingRecordSaveIDs.removeAll(keepingCapacity: false)
        confirmedRecordSaveIDs.removeAll(keepingCapacity: false)
        failedRecordSaves.removeAll(keepingCapacity: false)
        awaitingDeletionIDs.removeAll(keepingCapacity: false)
        confirmedDeletionIDs.removeAll(keepingCapacity: false)
        failedDeletions.removeAll(keepingCapacity: false)
        return completedDeferredCancellation
    }

    @discardableResult
    func stage(_ records: [CKRecord]) -> Bool {
        guard active else { return false }
        for record in records { stagedRecords[record.recordID] = record }
        return true
    }

    func record(for id: CKRecord.ID) -> CKRecord? {
        guard active else { return nil }
        return stagedRecords[id]
    }

    func isStaged(_ id: CKRecord.ID) -> Bool {
        stagedRecords[id] != nil
    }

    /// Partitions pendings into kept vs unstaged saves and optionally removes
    /// the unstaged ones while the actor is still isolated. A concurrent
    /// stage() cannot slip a freshly staged record into the removal set
    /// between the check and the engine-state removal.
    func partitionPendingSaves(
        _ pending: [CKSyncEngine.PendingRecordZoneChange],
        removeUnstaged: (@Sendable ([CKSyncEngine.PendingRecordZoneChange]) -> Void)? = nil
    ) -> (kept: [CKSyncEngine.PendingRecordZoneChange], unstagedSaves: [CKSyncEngine.PendingRecordZoneChange]) {
        var kept: [CKSyncEngine.PendingRecordZoneChange] = []
        var unstagedSaves: [CKSyncEngine.PendingRecordZoneChange] = []
        for change in pending {
            switch change {
            case let .saveRecord(recordID):
                if stagedRecords[recordID] != nil {
                    kept.append(change)
                } else {
                    unstagedSaves.append(change)
                }
            default:
                kept.append(change)
            }
        }
        if let removeUnstaged, !unstagedSaves.isEmpty {
            removeUnstaged(unstagedSaves)
        }
        return (kept, unstagedSaves)
    }

    func remove(_ ids: [CKRecord.ID]) {
        for id in ids { stagedRecords[id] = nil }
    }

    @discardableResult
    func prepare(records: [CKRecord], deletions: [CKRecord.ID]) -> Bool {
        guard active else { return false }
        for id in records.map(\.recordID) {
            awaitingRecordSaveIDs.insert(id)
            confirmedRecordSaveIDs.remove(id)
            failedRecordSaves[id] = nil
        }
        for id in deletions {
            awaitingDeletionIDs.insert(id)
            confirmedDeletionIDs.remove(id)
            failedDeletions[id] = nil
        }
        return true
    }

    func recordSaveResults(savedRecordIDs: [CKRecord.ID], failures: [CKRecord.ID: CKError]) {
        guard active else { return }
        for id in savedRecordIDs where awaitingRecordSaveIDs.contains(id) {
            confirmedRecordSaveIDs.insert(id)
            failedRecordSaves[id] = nil
        }
        for (id, error) in failures where awaitingRecordSaveIDs.contains(id) {
            confirmedRecordSaveIDs.remove(id)
            failedRecordSaves[id] = error
        }
    }

    func consumeSaveConfirmation(for ids: [CKRecord.ID]) -> CloudSyncUploadConfirmation {
        let requestedIDs = Set(ids)
        let confirmedIDs = confirmedRecordSaveIDs.intersection(requestedIDs)
        let failures = Dictionary(uniqueKeysWithValues: requestedIDs.compactMap { id in
            failedRecordSaves[id].map { (id, $0) }
        })
        awaitingRecordSaveIDs.subtract(requestedIDs)
        confirmedRecordSaveIDs.subtract(requestedIDs)
        for id in requestedIDs {
            stagedRecords[id] = nil
            failedRecordSaves[id] = nil
        }
        return CloudSyncUploadConfirmation(
            requestedRecordIDs: requestedIDs,
            confirmedRecordIDs: confirmedIDs,
            failedRecordSaveErrors: failures
        )
    }

    func recordDeleteFailures(_ failures: [CKRecord.ID: CKError]) {
        guard active else { return }
        for (id, error) in failures where awaitingDeletionIDs.contains(id) {
            if error.code == .unknownItem {
                // A per-record absence confirms this ID, including after an
                // earlier failed attempt within the same send operation.
                confirmedDeletionIDs.insert(id)
                failedDeletions[id] = nil
            } else {
                confirmedDeletionIDs.remove(id)
                failedDeletions[id] = error
            }
        }
    }

    func recordDeleteSuccess(_ ids: [CKRecord.ID]) {
        guard active else { return }
        for id in ids where awaitingDeletionIDs.contains(id) {
            confirmedDeletionIDs.insert(id)
            failedDeletions[id] = nil
        }
    }

    func deleteFailure(for ids: [CKRecord.ID]) -> CKError? {
        ids.lazy.compactMap { self.failedDeletions[$0] }.first
    }

    func consumeDeleteConfirmation(for ids: [CKRecord.ID]) -> (
        allConfirmed: Bool, failure: CKError?, confirmedIDs: Set<CKRecord.ID>, failures: [CKRecord.ID: CKError]
    ) {
        let requestedIDs = Set(ids)
        let confirmedIDs = confirmedDeletionIDs.intersection(requestedIDs)
        let failures = Dictionary(uniqueKeysWithValues: requestedIDs.compactMap { id in
            failedDeletions[id].map { (id, $0) }
        })
        let result = (requestedIDs.isSubset(of: confirmedIDs), deleteFailure(for: ids), confirmedIDs, failures)
        awaitingDeletionIDs.subtract(requestedIDs)
        confirmedDeletionIDs.subtract(requestedIDs)
        for id in requestedIDs { failedDeletions[id] = nil }
        return result
    }

    func isActive() -> Bool { active }

    func cacheCounts() -> (
        stagedRecords: Int,
        awaitingRecordSaves: Int,
        confirmedRecordSaves: Int,
        failedRecordSaves: Int,
        awaitingDeletions: Int,
        confirmedDeletions: Int,
        failedDeletions: Int
    ) {
        (
            stagedRecords.count,
            awaitingRecordSaveIDs.count,
            confirmedRecordSaveIDs.count,
            failedRecordSaves.count,
            awaitingDeletionIDs.count,
            confirmedDeletionIDs.count,
            failedDeletions.count
        )
    }
}

/// Lets the delegate-state actor remove unstaged restored pendings from the
/// engine while the actor lock is held, so a concurrent stage/upload cannot
/// register a fresh save between the check and the removal.
private struct CKSyncEngineStateRemover: @unchecked Sendable {
    let state: CKSyncEngine.State

    func remove(_ changes: [CKSyncEngine.PendingRecordZoneChange]) {
        state.remove(pendingRecordZoneChanges: changes)
    }
}

final class PingScopeCKSyncEngineDelegate: CKSyncEngineDelegate, @unchecked Sendable {
    enum FetchCheckpointEvent: Sendable {
        case willFetchChanges
        case didFetchRecordZoneChanges(error: CKError?)
        case didFetchChanges
    }

    private enum PersistenceOwnership {
        case unactivated
        case active
        case retired
    }

    private let state = PingScopeCKSyncEngineDelegateState()
    // One boundary owns each stateKey. Retirement and complete defaults
    // mutations share this lock, so admitted callbacks cannot write after
    // that boundary starts a replacement activation.
    private let persistenceLock = NSLock()
    private var persistenceOwnership = PersistenceOwnership.unactivated
    private let stateKey: String
    private let onRemoteChanges: CKSyncEngineBoundary.RemoteChangeHandler
    private let onAccountChange: @Sendable (PingScopeCKSyncEngineDelegate, CKSyncEngine.Event.AccountChange.ChangeType) -> Void
    private let onRemoteApplyFailure: @Sendable (PingScopeCKSyncEngineDelegate) -> Void
    private let onZoneDeleted: @Sendable (PingScopeCKSyncEngineDelegate, Bool) async -> Void
    private let cancelSyncEngine: CKSyncEngineBoundary.SyncEngineCancellation

    init(
        stateKey: String,
        onRemoteChanges: @escaping CKSyncEngineBoundary.RemoteChangeHandler,
        onAccountChange: @escaping @Sendable (PingScopeCKSyncEngineDelegate, CKSyncEngine.Event.AccountChange.ChangeType) -> Void,
        onRemoteApplyFailure: @escaping @Sendable (PingScopeCKSyncEngineDelegate) -> Void = { _ in },
        onZoneDeleted: @escaping @Sendable (PingScopeCKSyncEngineDelegate, Bool) async -> Void = { _, _ in },
        cancelSyncEngine: @escaping CKSyncEngineBoundary.SyncEngineCancellation = {
            await $0.cancelOperations()
        }
    ) {
        self.stateKey = stateKey
        self.onRemoteChanges = onRemoteChanges
        self.onAccountChange = onAccountChange
        self.onRemoteApplyFailure = onRemoteApplyFailure
        self.onZoneDeleted = onZoneDeleted
        self.cancelSyncEngine = cancelSyncEngine
    }

    func restoredStateSerialization() -> CKSyncEngine.State.Serialization? {
        guard let data = restoredStateData() else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    func restoredStateData() -> Data? {
        let key = UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay")
            ? stateKey + ".FetchCheckpoint" : stateKey
        return UserDefaults.standard.data(forKey: key)
    }

    static func clearPersistedState(for stateKey: String) {
        for key in [stateKey, stateKey + ".RequiresReplay", stateKey + ".FetchCheckpoint"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func retirePersistedStateOwnership() {
        persistenceLock.withLock { persistenceOwnership = .retired }
    }

    /// Persist encoded state only while this activation still owns the keys.
    /// The native event branch checks apply failure before reaching this write.
    func persistStateData(_ data: Data) {
        persistenceLock.withLock {
            guard case .active = persistenceOwnership else { return }
            UserDefaults.standard.set(data, forKey: stateKey)
        }
    }

    /// Preserve the last applied token before CloudKit can advance it. An
    /// interrupted/failed apply replays from this checkpoint on activation,
    /// including remote deletions that a fresh full fetch might omit.
    func beginFetchCheckpoint() {
        persistenceLock.withLock {
            guard case .active = persistenceOwnership,
                  !UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay") else { return }
            if let data = UserDefaults.standard.data(forKey: stateKey) {
                UserDefaults.standard.set(data, forKey: stateKey + ".FetchCheckpoint")
            } else {
                UserDefaults.standard.removeObject(forKey: stateKey + ".FetchCheckpoint")
            }
            UserDefaults.standard.set(true, forKey: stateKey + ".RequiresReplay")
        }
    }

    func finishFetchCheckpoint(succeeded: Bool) async {
        guard succeeded, !(await state.hasRemoteApplyFailure()) else { return }
        persistenceLock.withLock {
            guard case .active = persistenceOwnership else { return }
            UserDefaults.standard.removeObject(forKey: stateKey + ".RequiresReplay")
            UserDefaults.standard.removeObject(forKey: stateKey + ".FetchCheckpoint")
        }
    }

    func handleFetchCheckpointEvent(_ event: FetchCheckpointEvent) async {
        // CloudKit delivers these events serially. The final didFetchChanges
        // signals completion, while each zone's completion carries its error.
        switch event {
        case .willFetchChanges:
            await state.beginFetchSession()
            beginFetchCheckpoint()
        case let .didFetchRecordZoneChanges(error):
            if error != nil { await state.recordZoneFetchFailure() }
        case .didFetchChanges:
            let succeeded = !(await state.hasZoneFetchFailure())
            await finishFetchCheckpoint(succeeded: succeeded)
        }
    }

    func hasRemoteApplyFailure() async -> Bool { await state.hasRemoteApplyFailure() }

    @discardableResult
    func applyRemoteChanges(records: [CKRecord], deletions: [CloudSyncRemoteDeletion]) async -> Bool {
        beginFetchCheckpoint()
        do {
            try await onRemoteChanges(records, deletions)
            return true
        } catch {
            await state.recordRemoteApplyFailure()
            DebugLog.write("CloudKit remote apply failed; checkpoint retained for replay: \(cloudSyncErrorSummary(error))")
            onRemoteApplyFailure(self)
            return false
        }
    }

    func handleFetchedRecordZoneChanges(
        records: [CKRecord],
        deletions: [CloudSyncRemoteDeletion],
        cancelOperations: @escaping @Sendable () async -> Void
    ) async {
        if !(await applyRemoteChanges(records: records, deletions: deletions)) {
            retirePersistedStateOwnership()
            await state.scheduleCancellation(operation: cancelOperations)
        }
    }

    func setActive(_ active: Bool) async {
        if active {
            let mayActivate = persistenceLock.withLock {
                if case .retired = persistenceOwnership { return false }
                persistenceOwnership = .active
                return true
            }
            guard mayActivate else { return }
        }
        await state.setActive(active)
    }
    func awaitDeferredCancellation() async -> Bool {
        retirePersistedStateOwnership()
        return await state.deactivateAndAwaitDeferredCancellation()
    }
    func isActive() async -> Bool { await state.isActive() }
    func stage(records: [CKRecord]) async -> Bool { await state.stage(records) }
    func prepare(records: [CKRecord], deletions: [CKRecord.ID]) async -> Bool {
        await state.prepare(records: records, deletions: deletions)
    }
    func consumeSaveConfirmation(for ids: [CKRecord.ID]) async -> CloudSyncUploadConfirmation {
        await state.consumeSaveConfirmation(for: ids)
    }
    func recordSaveResultsForTesting(
        savedRecordIDs: [CKRecord.ID],
        failures: [CKRecord.ID: CKError]
    ) async {
        await state.recordSaveResults(savedRecordIDs: savedRecordIDs, failures: failures)
        await state.remove(savedRecordIDs)
    }
    func deleteFailure(for ids: [CKRecord.ID]) async -> CKError? { await state.deleteFailure(for: ids) }
    func consumeDeleteConfirmation(for ids: [CKRecord.ID]) async -> (
        allConfirmed: Bool, failure: CKError?, confirmedIDs: Set<CKRecord.ID>, failures: [CKRecord.ID: CKError]
    ) {
        await state.consumeDeleteConfirmation(for: ids)
    }
    func isStaged(_ id: CKRecord.ID) async -> Bool { await state.isStaged(id) }
    func recordDeleteSuccess(_ ids: [CKRecord.ID]) async { await state.recordDeleteSuccess(ids) }

    static func requiresConsentAfterDeletion(_ reason: CKDatabase.DatabaseChange.Deletion.Reason) -> Bool {
        // Only a deletion by the app can be recovered automatically.
        reason != .deleted
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        if case let .accountChange(change) = event {
            switch PingScopeCKSyncAccountChangePolicy.disposition(for: change.changeType) {
            case .continueSync:
                // CKSyncEngine reports the current signed-in account while a
                // newly created, active engine starts. That is confirmation of
                // the engine we just created, not a transition requiring a
                // teardown/restart. An inactive retained delegate still uses
                // sign-in to ask the coordinator to build a fresh engine.
                guard !(await state.isActive()) else { return }
                retirePersistedStateOwnership()
                await state.setActive(false)
            case .stopSync:
                retirePersistedStateOwnership()
                // CKSyncEngine traps if this callback directly awaits an
                // operation that can reenter the delegate. The state actor owns
                // the deferred task so boundary shutdown can await its lifetime.
                await state.scheduleCancellation(operation: { [cancelSyncEngine] in
                    await cancelSyncEngine(syncEngine)
                })
            }
            onAccountChange(self, change.changeType)
            return
        }
        guard await state.isActive() else { return }
        switch event {
        case .willFetchChanges:
            await handleFetchCheckpointEvent(.willFetchChanges)
        case let .didFetchRecordZoneChanges(changes):
            await handleFetchCheckpointEvent(.didFetchRecordZoneChanges(error: changes.error))
        case .didFetchChanges:
            await handleFetchCheckpointEvent(.didFetchChanges)
        case let .stateUpdate(update):
            guard !(await state.hasRemoteApplyFailure()) else { return }
            if let data = try? JSONEncoder().encode(update.stateSerialization) {
                persistStateData(data)
            }
        case let .fetchedRecordZoneChanges(changes):
            let records = changes.modifications.map(\.record)
            let deletions = changes.deletions.map {
                CloudSyncRemoteDeletion(recordID: $0.recordID, recordType: $0.recordType)
            }
            await handleFetchedRecordZoneChanges(records: records, deletions: deletions) { [cancelSyncEngine] in
                await cancelSyncEngine(syncEngine)
            }
        case let .sentRecordZoneChanges(changes):
            await state.recordSaveResults(
                savedRecordIDs: changes.savedRecords.map(\.recordID),
                failures: Dictionary(
                    changes.failedRecordSaves.map { ($0.record.recordID, $0.error) },
                    uniquingKeysWith: { first, _ in first }
                )
            )
            await state.recordDeleteSuccess(changes.deletedRecordIDs)
            await state.remove(changes.savedRecords.map(\.recordID) + changes.deletedRecordIDs)
            let confirmedAbsent = changes.failedRecordDeletes.compactMap { recordID, error in
                error.code == .unknownItem ? recordID : nil
            }
            if !confirmedAbsent.isEmpty {
                syncEngine.state.remove(pendingRecordZoneChanges: confirmedAbsent.map {
                    .deleteRecord($0)
                })
            }
            await state.recordDeleteFailures(changes.failedRecordDeletes)
        case let .fetchedDatabaseChanges(changes):
            let deleted = changes.deletions.filter { $0.zoneID == PingScopeCloudKitModel.zoneID }
            guard !deleted.isEmpty else { return }
            if deleted.contains(where: { Self.requiresConsentAfterDeletion($0.reason) }) {
                // Never recreate a user-purged zone. Cancellation must not
                // synchronously reenter CloudKit from its delegate callback.
                await state.scheduleCancellation { [cancelSyncEngine] in
                    await cancelSyncEngine(syncEngine)
                }
                await onZoneDeleted(self, true)
            } else {
                syncEngine.state.add(pendingDatabaseChanges: [
                    .saveZone(CKRecordZone(zoneID: PingScopeCloudKitModel.zoneID))
                ])
                syncEngine.state.hasPendingUntrackedChanges = true
                await onZoneDeleted(self, false)
            }
        default:
            break
        }
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard await state.isActive() else { return nil }
        let pending = syncEngine.state.pendingRecordZoneChanges.filter(context.options.scope.contains)
        // Restored pendings from a previous process have no staged record:
        // serving nil for them burns the write. Drop unstaged save pendings
        // from the engine state instead — the service outbox (unsynced
        // samples, host re-upload, pending-deletion tombstones) re-adds
        // them with fresh records on the next drain. Delete pendings need
        // no record and are always kept.
        let remover = CKSyncEngineStateRemover(state: syncEngine.state)
        let (kept, unstaged) = await state.partitionPendingSaves(pending) { changes in
            remover.remove(changes)
        }
        if !unstaged.isEmpty {
            DebugLog.write("CloudKit dropped \(unstaged.count) unstaged restored pending save(s); service outbox will re-add")
        }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: kept) { [state] recordID in
            await state.record(for: recordID)
        }
    }
}
