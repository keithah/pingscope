import CloudKit
import XCTest
import PingScopeCore
@testable import PingScopeCloudSync

final class CloudSyncFetchCheckpointTests: XCTestCase {
    func testApplyFailureBetweenStartupValidationAndCompletionFailsStartup() {
        var startup = CloudSyncStartupState()
        startup.reset()
        // The final async failure read has already returned false. Its
        // callback then reaches the boundary before startup can complete.
        XCTAssertFalse(startup.remoteApplyFailureNeedsRecovery())

        XCTAssertThrowsError(try startup.complete()) { error in
            XCTAssertEqual(error as? CloudSyncBoundaryError, .remoteApplyFailed)
        }
        startup.reset()
        XCTAssertNoThrow(try startup.complete(), "a fresh activation must clear the retained startup failure")
    }

    func testApplyFailureAfterStartupCompletionRequestsRecovery() throws {
        var startup = CloudSyncStartupState()
        startup.reset()
        try startup.complete()

        XCTAssertTrue(startup.remoteApplyFailureNeedsRecovery())
        startup.reset()
        XCTAssertNoThrow(try startup.complete(), "a new startup must not inherit an earlier failure")
    }

    func testLateFailedActivationCallbackCannotInvalidateSuccessfulStartupRetry() async throws {
        let stateKey = "CloudSyncLateStartupFailure.\(UUID().uuidString)"
        let host = FetchCheckpointEngineHost()
        let receiver = FetchCheckpointReceiver()
        let boundary = CKSyncEngineBoundary(
            engineHost: host, stateKey: stateKey, subscriptionID: stateKey + ".subscription",
            onRemoteChanges: { records, deletions in try await receiver.apply(records, deletions) }
        )
        let originalDelegate = AsyncFirstResult<PingScopeCKSyncEngineDelegate>()
        let releaseRetry = AsyncFirstResult<Bool>()
        addTeardownBlock {
            await releaseRetry.finish(true)
            await boundary.stop()
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
        }
        let checkpoint = Data("checkpoint before the failed activation".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        host.setFetchHook { delegate in
            await originalDelegate.finish(delegate)
            await delegate.handleFetchCheckpointEvent(.willFetchChanges)
            await delegate.handleFetchedRecordZoneChanges(records: [], deletions: [], cancelOperations: {})
        }
        do {
            try await boundary.start()
            XCTFail("the original activation must report its apply failure")
        } catch {
            XCTAssertEqual(error as? CloudSyncBoundaryError, .remoteApplyFailed)
        }
        let originalOutcome = await TimeoutRace.run(.seconds(3)) { try await originalDelegate.value() }
        guard case let .success(original) = originalOutcome else {
            return XCTFail("the failed activation must deliver its fetched batch")
        }
        XCTAssertEqual(original.restoredStateData(), checkpoint)
        let retryStarted = expectation(description: "retry reaches its successful fetch")
        host.setFetchHook { delegate in
            XCTAssertEqual(delegate.restoredStateData(), checkpoint, "retiring a delegate must preserve replay state")
            await delegate.handleFetchCheckpointEvent(.willFetchChanges)
            await delegate.handleFetchedRecordZoneChanges(records: [], deletions: [], cancelOperations: {})
            retryStarted.fulfill()
            _ = try? await releaseRetry.value()
            await delegate.handleFetchCheckpointEvent(.didFetchChanges)
        }
        let retryOutcome = AsyncFirstResult<Bool>()
        let cleanupFinished = XCTestExpectation(description: "startup retry finishes after cleanup")
        let retry = Task {
            do {
                try await boundary.start()
                await retryOutcome.finish(true)
            } catch {
                await retryOutcome.finish(false)
            }
            cleanupFinished.fulfill()
        }
        defer { retry.cancel() }
        addTeardownBlock {
            await releaseRetry.finish(true)
            let completion = await XCTWaiter.fulfillment(of: [cleanupFinished], timeout: 1)
            XCTAssertEqual(completion, .completed)
        }
        await fulfillment(of: [retryStarted], timeout: 1)
        // Model the old detached callback arriving after the retry began.
        // This is the production handler; native task scheduling is not driven here.
        await boundary.handleRemoteApplyFailure(from: original)
        await releaseRetry.finish(true)
        let outcome = await TimeoutRace.run(.seconds(3)) { try await retryOutcome.value() }

        guard case .success(true) = outcome else {
            return XCTFail("a delayed callback from the failed activation must not fail the successful retry")
        }
        let batches = await receiver.batches
        XCTAssertEqual(batches.count, 2)
        XCTAssertEqual(host.engineCreationCount(), 2)
        XCTAssertEqual(host.engineReleaseCount(), 1, "the successful replacement engine must remain owned")
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
    }

    func testFetchedApplyFailureCancelsEngineAndAutomaticallyReplaysThroughCoordinator() async throws {
        let stateKey = "CloudSyncFetchedRuntimeReplay.\(UUID().uuidString)"
        let host = FetchCheckpointEngineHost()
        let receiver = FetchCheckpointReceiver()
        let boundary = CKSyncEngineBoundary(
            engineHost: host, stateKey: stateKey, subscriptionID: stateKey + ".subscription",
            onRemoteChanges: { records, deletions in try await receiver.apply(records, deletions) }
        )
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        let cancellationRelease = AsyncFirstResult<Bool>()
        addTeardownBlock {
            await cancellationRelease.finish(true)
            await coordinator.setEnabled(false)
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
        }
        let recovered = expectation(description: "coordinator recovers without an opt-in toggle")
        await coordinator.setRecoveryHandler { recovered.fulfill() }
        await coordinator.setEnabled(true)
        let original = try XCTUnwrap(host.currentDelegate())
        let checkpoint = Data("last applied runtime checkpoint".utf8)
        let advanced = Data("state saved during failed fetched batch".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        let record = try MonitoredHostRecordMapper.record(
            from: HostConfig(displayName: "Peer host", address: "peer.example"),
            modifiedAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let deletion = CloudSyncRemoteDeletion(
            recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID),
            recordType: PingScopeCloudKitModel.RecordType.pingSample
        )
        let cancellationStarted = expectation(description: "fetched failure cancels its engine")
        host.setFetchHook { delegate in
            XCTAssertEqual(delegate.restoredStateData(), checkpoint)
            await delegate.handleFetchCheckpointEvent(.willFetchChanges)
            await delegate.handleFetchedRecordZoneChanges(records: [record], deletions: [deletion]) {
                XCTFail("a successfully replayed batch must not cancel the replacement engine")
            }
            await delegate.handleFetchCheckpointEvent(.didFetchChanges)
        }

        await original.handleFetchCheckpointEvent(.willFetchChanges)
        UserDefaults.standard.set(advanced, forKey: stateKey)
        // The SDK's fetched-event payload has no public initializer. This
        // invokes the same apply-and-cancel handler as the native event branch.
        await original.handleFetchedRecordZoneChanges(records: [record], deletions: [deletion]) {
            cancellationStarted.fulfill()
            _ = try? await cancellationRelease.value()
        }
        await fulfillment(of: [cancellationStarted], timeout: 1)
        let isActive = await original.isActive()
        XCTAssertFalse(isActive, "failed fetched batches must deactivate delivery before returning")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(original.restoredStateData(), checkpoint)
        await cancellationRelease.finish(true)
        await fulfillment(of: [recovered], timeout: 3)

        let status = await coordinator.status
        let batches = await receiver.batches
        XCTAssertEqual(status, .idle)
        XCTAssertEqual(batches.map(\.recordIDs), [[record.recordID], [record.recordID]])
        XCTAssertEqual(batches.map(\.deletions), [[deletion], [deletion]])
        XCTAssertEqual(host.engineCreationCount(), 2)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
    }

    func testFetchedApplyFailureDuringStartupNeverReportsIdle() async {
        let stateKey = "CloudSyncFetchedStartupFailure.\(UUID().uuidString)"
        let host = FetchCheckpointEngineHost()
        let receiver = FetchCheckpointReceiver()
        let boundary = CKSyncEngineBoundary(
            engineHost: host, stateKey: stateKey, subscriptionID: stateKey + ".subscription",
            onRemoteChanges: { records, deletions in try await receiver.apply(records, deletions) }
        )
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        addTeardownBlock {
            await coordinator.setEnabled(false)
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
        }
        let checkpoint = Data("last applied startup checkpoint".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        let cancellationStarted = expectation(description: "startup fetched failure cancels its engine")
        host.setFetchHook { delegate in
            await delegate.handleFetchCheckpointEvent(.willFetchChanges)
            await delegate.handleFetchedRecordZoneChanges(records: [], deletions: []) {
                cancellationStarted.fulfill()
            }
        }

        await coordinator.setEnabled(true)
        await fulfillment(of: [cancellationStarted], timeout: 1)

        let status = await coordinator.status
        XCTAssertEqual(status, .failed("remoteApplyFailed"))
        XCTAssertEqual(host.engineCreationCount(), 1)
        XCTAssertEqual(host.engineReleaseCount(), 1)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), checkpoint)
    }

    func testZoneFetchFailureDuringReplayRetainsCheckpointAcrossRelaunch() async {
        let stateKey = "CloudSyncFailedReplay.\(UUID().uuidString)"
        defer { PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey) }
        let checkpoint = Data("pre-fetch state".utf8)
        let savedState = Data("state saved during the interrupted fetch".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        let original = PingScopeCKSyncEngineDelegate(
            stateKey: stateKey,
            onRemoteChanges: { _, _ in throw CloudSyncBoundaryError.remoteApplyFailed },
            onAccountChange: { _, _ in }
        )
        await original.handleFetchCheckpointEvent(.willFetchChanges)
        UserDefaults.standard.set(savedState, forKey: stateKey)
        let applied = await original.applyRemoteChanges(records: [], deletions: [])
        XCTAssertFalse(applied)
        await original.handleFetchCheckpointEvent(.didFetchChanges)
        XCTAssertEqual(original.restoredStateData(), checkpoint)

        let replay = PingScopeCKSyncEngineDelegate(
            stateKey: stateKey, onRemoteChanges: { _, _ in }, onAccountChange: { _, _ in }
        )
        await replay.handleFetchCheckpointEvent(.willFetchChanges)
        await replay.handleFetchCheckpointEvent(.didFetchRecordZoneChanges(error: CKError(.networkFailure)))
        // A later successful zone must not erase another zone's failure.
        await replay.handleFetchCheckpointEvent(.didFetchRecordZoneChanges(error: nil))
        await replay.handleFetchCheckpointEvent(.didFetchChanges)

        let relaunched = PingScopeCKSyncEngineDelegate(
            stateKey: stateKey, onRemoteChanges: { _, _ in }, onAccountChange: { _, _ in }
        )
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), checkpoint)
        XCTAssertEqual(relaunched.restoredStateData(), checkpoint,
                       "a failed replay must keep selecting the persisted checkpoint")
    }

    func testSuccessfulFetchAfterZoneFailureReleasesCheckpoint() async {
        let stateKey = "CloudSyncSuccessfulReplay.\(UUID().uuidString)"
        defer { PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey) }
        let checkpoint = Data("pre-fetch state".utf8)
        let savedState = Data("latest saved state".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        let delegate = PingScopeCKSyncEngineDelegate(
            stateKey: stateKey, onRemoteChanges: { _, _ in }, onAccountChange: { _, _ in }
        )
        await delegate.handleFetchCheckpointEvent(.willFetchChanges)
        UserDefaults.standard.set(savedState, forKey: stateKey)
        await delegate.finishFetchCheckpoint(succeeded: false)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(delegate.restoredStateData(), checkpoint,
                       "an explicit failed finish must preserve an existing replay checkpoint")

        await delegate.handleFetchCheckpointEvent(.willFetchChanges)
        await delegate.handleFetchCheckpointEvent(.didFetchRecordZoneChanges(error: CKError(.networkFailure)))
        await delegate.handleFetchCheckpointEvent(.didFetchChanges)
        await delegate.handleFetchCheckpointEvent(.willFetchChanges)
        await delegate.handleFetchCheckpointEvent(.didFetchRecordZoneChanges(error: nil))
        await delegate.handleFetchCheckpointEvent(.didFetchChanges)

        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
        XCTAssertEqual(delegate.restoredStateData(), savedState,
                       "a later successful fetch must clear the earlier fetch's error")
    }
}

private actor FetchCheckpointReceiver {
    struct Batch: Sendable {
        let recordIDs: [CKRecord.ID]
        let deletions: [CloudSyncRemoteDeletion]
    }

    private(set) var batches: [Batch] = []

    func apply(_ records: [CKRecord], _ deletions: [CloudSyncRemoteDeletion]) throws {
        batches.append(Batch(recordIDs: records.map(\.recordID), deletions: deletions))
        if batches.count == 1 { throw CloudSyncBoundaryError.remoteApplyFailed }
    }
}

private final class FetchCheckpointEngineHost: CloudKitEngineHosting, @unchecked Sendable {
    private let lock = NSLock()
    private var delegate: PingScopeCKSyncEngineDelegate?
    private var creationCount = 0
    private var releaseCount = 0
    private var fetchHook: (@Sendable (PingScopeCKSyncEngineDelegate) async -> Void)?

    func prepareResources() {}
    func accountAvailability() async -> CloudSyncAccountAvailability { .privateAccount }
    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) {}

    func createEngine(
        stateSerialization: CKSyncEngine.State.Serialization?,
        delegate: any CKSyncEngineDelegate,
        subscriptionID: CKSubscription.ID
    ) -> CloudKitEngineHandle {
        lock.withLock {
            self.delegate = delegate as? PingScopeCKSyncEngineDelegate
            creationCount += 1
        }
        return CloudKitEngineHandle()
    }

    func addPendingDatabaseChanges(_ changes: [CKSyncEngine.PendingDatabaseChange], to handle: CloudKitEngineHandle) {}
    func addPendingRecordZoneChanges(_ changes: [CKSyncEngine.PendingRecordZoneChange], to handle: CloudKitEngineHandle) {}
    func sendChanges(on handle: CloudKitEngineHandle) async {}
    func fetchChanges(on handle: CloudKitEngineHandle) async {
        let work = lock.withLock { (delegate, fetchHook) }
        if let delegate = work.0, let hook = work.1 { await hook(delegate) }
    }
    func cancelOperations(on handle: CloudKitEngineHandle) async {}
    func deleteSubscription(withID subscriptionID: CKSubscription.ID) async {}
    func releaseEngine(_ handle: CloudKitEngineHandle) {
        lock.withLock {
            delegate = nil
            releaseCount += 1
        }
    }

    func setFetchHook(_ hook: @escaping @Sendable (PingScopeCKSyncEngineDelegate) async -> Void) {
        lock.withLock { fetchHook = hook }
    }
    func currentDelegate() -> PingScopeCKSyncEngineDelegate? { lock.withLock { delegate } }
    func engineCreationCount() -> Int { lock.withLock { creationCount } }
    func engineReleaseCount() -> Int { lock.withLock { releaseCount } }
}
