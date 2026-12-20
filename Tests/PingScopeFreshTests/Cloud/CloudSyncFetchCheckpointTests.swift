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

    func testStoppedDelegateCannotReleaseReplacementCheckpointOrFailedReplay() async throws {
        let stateKey = "CloudSyncRetiredCheckpoint.\(UUID().uuidString)"
        let host = FetchCheckpointEngineHost()
        let receiver = FetchCheckpointReceiver()
        let boundary = CKSyncEngineBoundary(
            engineHost: host, stateKey: stateKey, subscriptionID: stateKey + ".subscription",
            onRemoteChanges: { records, deletions in try await receiver.apply(records, deletions) }
        )
        try await boundary.start()
        let original = try XCTUnwrap(host.currentDelegate())
        let checkpoint = Data("last applied checkpoint before retirement".utf8)
        let advanced = Data("state saved during the replacement fetch".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        await original.handleFetchCheckpointEvent(.willFetchChanges)
        let cancellationStarted = XCTestExpectation(description: "stop reaches engine cancellation")
        let cancellationRelease = AsyncFirstResult<Bool>()
        host.setCancellationHook {
            cancellationStarted.fulfill()
            _ = try? await cancellationRelease.value()
        }
        let stopped = XCTestExpectation(description: "stop releases the original engine")
        let stopCleanup = XCTestExpectation(description: "stop task finishes before teardown")
        let stopTask = Task {
            await boundary.stop()
            stopped.fulfill()
            stopCleanup.fulfill()
        }
        addTeardownBlock {
            await cancellationRelease.finish(true)
            let completion = await XCTWaiter.fulfillment(of: [stopCleanup], timeout: 1)
            XCTAssertEqual(completion, .completed)
            stopTask.cancel()
            host.setCancellationHook(nil)
            await boundary.stop()
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
        }
        let cancellation = await XCTWaiter.fulfillment(of: [cancellationStarted], timeout: 1)
        guard cancellation == .completed else { return XCTFail("stop must reach the held cancellation") }
        // This is the shipping completion handler after its outer event guard.
        // Model admitted work resuming while shutdown is suspended, without
        // claiming to drive the native SDK's continuation scheduling.
        await original.handleFetchCheckpointEvent(.didFetchChanges)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), checkpoint)
        await cancellationRelease.finish(true)
        let completion = await XCTWaiter.fulfillment(of: [stopped], timeout: 1)
        guard completion == .completed else { return XCTFail("released cancellation must finish stop") }
        host.setCancellationHook(nil)
        try await boundary.start()
        let replacement = try XCTUnwrap(host.currentDelegate())
        XCTAssertFalse(replacement === original)
        await replacement.handleFetchCheckpointEvent(.willFetchChanges)
        UserDefaults.standard.set(advanced, forKey: stateKey)

        await original.finishFetchCheckpoint(succeeded: true)

        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), checkpoint)
        XCTAssertEqual(replacement.restoredStateData(), checkpoint)
        await replacement.handleFetchedRecordZoneChanges(records: [], deletions: [], cancelOperations: {})
        await replacement.handleFetchCheckpointEvent(.didFetchChanges)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), checkpoint)
        XCTAssertEqual(replacement.restoredStateData(), checkpoint,
                       "a replacement apply failure must retain the original pre-fetch checkpoint")
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey), advanced)
        XCTAssertEqual(host.engineCreationCount(), 2)
        XCTAssertEqual(host.engineReleaseCount(), 1)
    }

    func testStoppedDelegateCannotCreateCheckpointAfterReplacementSuccess() async throws {
        let stateKey = "CloudSyncRetiredCheckpointCreation.\(UUID().uuidString)"
        let host = FetchCheckpointEngineHost()
        let boundary = CKSyncEngineBoundary(
            engineHost: host, stateKey: stateKey, subscriptionID: stateKey + ".subscription",
            onRemoteChanges: { _, _ in }
        )
        addTeardownBlock {
            await boundary.stop()
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
        }
        try await boundary.start()
        let original = try XCTUnwrap(host.currentDelegate())
        await boundary.stop()
        try await boundary.start()
        let replacement = try XCTUnwrap(host.currentDelegate())
        let checkpoint = Data("replacement checkpoint".utf8)
        let saved = Data("successfully fetched replacement state".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        await replacement.handleFetchCheckpointEvent(.willFetchChanges)
        UserDefaults.standard.set(saved, forKey: stateKey)
        await replacement.handleFetchCheckpointEvent(.didFetchChanges)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
        XCTAssertEqual(replacement.restoredStateData(), saved)

        await original.handleFetchCheckpointEvent(.willFetchChanges)

        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"),
                       "retired work must not create replay metadata after a current success")
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey), saved)
        await replacement.handleFetchCheckpointEvent(.willFetchChanges)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), saved)
        await replacement.finishFetchCheckpoint(succeeded: false)
        XCTAssertEqual(replacement.restoredStateData(), saved)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        await replacement.finishFetchCheckpoint(succeeded: true)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
    }

    func testFailedStartupRetiresCheckpointOwnerBeforeCancellationAndRetry() async throws {
        let stateKey = "CloudSyncFailedStartupCheckpointOwner.\(UUID().uuidString)"
        let host = FetchCheckpointEngineHost()
        let boundary = CKSyncEngineBoundary(
            engineHost: host, stateKey: stateKey, subscriptionID: stateKey + ".subscription",
            onRemoteChanges: { _, _ in }
        )
        let checkpoint = Data("checkpoint before aborted startup".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        host.setFetchHook { delegate in
            await delegate.handleFetchCheckpointEvent(.willFetchChanges)
            await delegate.setActive(false)
        }
        let cancellationStarted = XCTestExpectation(description: "aborted startup reaches cancellation")
        let cancellationRelease = AsyncFirstResult<Bool>()
        host.setCancellationHook {
            cancellationStarted.fulfill()
            _ = try? await cancellationRelease.value()
        }
        let startupFinished = XCTestExpectation(description: "aborted startup finishes cleanup")
        let startupCleanup = XCTestExpectation(description: "startup task finishes before teardown")
        let startup = Task {
            do {
                try await boundary.start()
                XCTFail("an inactive startup must fail")
            } catch {
                XCTAssertEqual(error as? CloudSyncBoundaryError, .inactive)
            }
            startupFinished.fulfill()
            startupCleanup.fulfill()
        }
        addTeardownBlock {
            await cancellationRelease.finish(true)
            let completion = await XCTWaiter.fulfillment(of: [startupCleanup], timeout: 1)
            XCTAssertEqual(completion, .completed)
            startup.cancel()
            host.setCancellationHook(nil)
            await boundary.stop()
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
        }
        let cancellation = await XCTWaiter.fulfillment(of: [cancellationStarted], timeout: 1)
        guard cancellation == .completed else { return XCTFail("failed startup must reach held cancellation") }
        let original = try XCTUnwrap(host.currentDelegate())

        await original.finishFetchCheckpoint(succeeded: true)

        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), checkpoint)
        await cancellationRelease.finish(true)
        let completion = await XCTWaiter.fulfillment(of: [startupFinished], timeout: 1)
        guard completion == .completed else { return XCTFail("released startup cleanup must finish") }
        XCTAssertEqual(host.engineReleaseCount(), 1)
        host.setCancellationHook(nil)
        host.setFetchHook { _ in }
        try await boundary.start()
        let replacement = try XCTUnwrap(host.currentDelegate())
        XCTAssertFalse(replacement === original)
        await replacement.handleFetchCheckpointEvent(.willFetchChanges)
        await original.finishFetchCheckpoint(succeeded: true)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(replacement.restoredStateData(), checkpoint)
        await replacement.finishFetchCheckpoint(succeeded: true)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
    }

    func testStatePersistenceRequiresActivationAndRejectsRetiredOwner() async throws {
        let stateKey = "CloudSyncStatePersistenceOwner.\(UUID().uuidString)"
        let host = FetchCheckpointEngineHost()
        let boundary = CKSyncEngineBoundary(
            engineHost: host, stateKey: stateKey, subscriptionID: stateKey + ".subscription",
            onRemoteChanges: { _, _ in }
        )
        addTeardownBlock {
            await boundary.stop()
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
        }
        let stale = Data("state from an unowned callback".utf8)
        let unactivated = PingScopeCKSyncEngineDelegate(
            stateKey: stateKey, onRemoteChanges: { _, _ in }, onAccountChange: { _, _ in }
        )
        unactivated.persistStateData(stale)
        unactivated.beginFetchCheckpoint()
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey))
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
        try await boundary.start()
        let original = try XCTUnwrap(host.currentDelegate())
        let checkpoint = Data("last applied activated state".utf8)
        original.persistStateData(checkpoint)
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey), checkpoint)
        await original.handleFetchCheckpointEvent(.willFetchChanges)
        original.persistStateData(Data("interrupted original state".utf8))
        await boundary.stop()
        try await boundary.start()
        let replacement = try XCTUnwrap(host.currentDelegate())
        await replacement.handleFetchCheckpointEvent(.willFetchChanges)
        let saved = Data("successfully fetched current state".utf8)
        replacement.persistStateData(saved)

        // The native stateUpdate branch calls this method after checking
        // apply failure and encoding. Exercise the persisted-data boundary
        // directly; the SDK event payload has no public initializer.
        await original.setActive(true)
        original.persistStateData(stale)
        original.beginFetchCheckpoint()
        await original.finishFetchCheckpoint(succeeded: true)

        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey), saved)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), checkpoint)
        XCTAssertEqual(replacement.restoredStateData(), checkpoint,
                       "retired ownership cannot be reclaimed by reactivating the old delegate")
        await replacement.finishFetchCheckpoint(succeeded: true)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
        XCTAssertEqual(replacement.restoredStateData(), saved)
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
        await original.setActive(true)
        await original.handleFetchCheckpointEvent(.willFetchChanges)
        UserDefaults.standard.set(savedState, forKey: stateKey)
        let applied = await original.applyRemoteChanges(records: [], deletions: [])
        XCTAssertFalse(applied)
        await original.handleFetchCheckpointEvent(.didFetchChanges)
        XCTAssertEqual(original.restoredStateData(), checkpoint)

        _ = await original.awaitDeferredCancellation()
        let replay = PingScopeCKSyncEngineDelegate(
            stateKey: stateKey, onRemoteChanges: { _, _ in }, onAccountChange: { _, _ in }
        )
        await replay.setActive(true)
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
        await delegate.setActive(true)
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
    private var cancellationHook: (@Sendable () async -> Void)?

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
    func cancelOperations(on handle: CloudKitEngineHandle) async {
        let hook = lock.withLock { cancellationHook }
        await hook?()
    }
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
    func setCancellationHook(_ hook: (@Sendable () async -> Void)?) {
        lock.withLock { cancellationHook = hook }
    }
    func currentDelegate() -> PingScopeCKSyncEngineDelegate? { lock.withLock { delegate } }
    func engineCreationCount() -> Int { lock.withLock { creationCount } }
    func engineReleaseCount() -> Int { lock.withLock { releaseCount } }
}
