import CloudKit
import XCTest
@testable import PingScopeCloudSync

final class CloudSyncFetchCheckpointTests: XCTestCase {
    func testZoneFetchFailureDuringReplayRetainsCheckpointAcrossRelaunch() async {
        let stateKey = "CloudSyncFailedReplay.\(UUID().uuidString)"
        defer { PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey) }
        let checkpoint = Data("pre-fetch state".utf8)
        let savedState = Data("state saved during the interrupted fetch".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        let original = PingScopeCKSyncEngineDelegate(
            stateKey: stateKey,
            onRemoteChanges: { _, _ in throw CloudSyncBoundaryError.remoteApplyFailed },
            onAccountChange: {}
        )
        await original.handleFetchCheckpointEvent(.willFetchChanges)
        UserDefaults.standard.set(savedState, forKey: stateKey)
        let applied = await original.applyRemoteChanges(records: [], deletions: [])
        XCTAssertFalse(applied)
        await original.handleFetchCheckpointEvent(.didFetchChanges)
        XCTAssertEqual(original.restoredStateData(), checkpoint)

        let replay = PingScopeCKSyncEngineDelegate(
            stateKey: stateKey, onRemoteChanges: { _, _ in }, onAccountChange: {}
        )
        await replay.handleFetchCheckpointEvent(.willFetchChanges)
        await replay.handleFetchCheckpointEvent(.didFetchRecordZoneChanges(error: CKError(.networkFailure)))
        // A later successful zone must not erase another zone's failure.
        await replay.handleFetchCheckpointEvent(.didFetchRecordZoneChanges(error: nil))
        await replay.handleFetchCheckpointEvent(.didFetchChanges)

        let relaunched = PingScopeCKSyncEngineDelegate(
            stateKey: stateKey, onRemoteChanges: { _, _ in }, onAccountChange: {}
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
            stateKey: stateKey, onRemoteChanges: { _, _ in }, onAccountChange: {}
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
